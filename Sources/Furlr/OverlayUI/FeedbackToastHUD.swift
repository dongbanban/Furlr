import AppKit
import Observation
import SwiftUI

/// Semantic visual tone for `FeedbackToastHUD` notifications.
public enum FeedbackToastTone: Equatable, Sendable {
    case success
    case info
    case warning
    case error

    /// Infers an appropriate semantic tone from legacy SF Symbol + message conventions
    /// so every existing call site automatically receives accurate high-contrast styling.
    public static func infer(symbol: String, message: String) -> FeedbackToastTone {
        if message.contains("冲突") {
            return .warning
        }
        if symbol.contains("xmark")
            || message.contains("失败")
            || message.contains("错误")
            || message.contains("权限") {
            return .error
        }
        if symbol.contains("exclamationmark.triangle") {
            return (message.contains("不支持") || message.contains("无法")) ? .warning : .error
        }
        if symbol.contains("exclamationmark") {
            return .warning
        }
        if symbol.contains("info.circle")
            || symbol == "doc.on.clipboard"
            || message.hasPrefix("正在")
            || message.hasPrefix("未")
            || message.hasPrefix("当前") {
            return .info
        }
        return .success
    }
}

@MainActor
@Observable
private final class ToastPresentationState {
    var isPresented: Bool = false
    var pulseExpanded: Bool = false
    var progress: CGFloat = 1.0
    var isHovered: Bool = false
}

/// Prominent, refined macOS floating HUD capsule displaying operation feedback
/// (e.g. "已复制到剪贴板", "已保存 PNG 文件", OCR actions, or in-selection Smart Redact notices).
///
/// Docks cleanly at top-center below the menu bar (or centered inside `anchorRect` during
/// in-selection operations), adapts to Light/Dark mode and Furlr's active noble theme palette,
/// and floats above `.screenSaver` overlays with zero retained capture buffers.
@MainActor
public final class FeedbackToastHUD {
    public static let shared = FeedbackToastHUD()

    /// Vertical inset below the top edge of `screenFrame` (typically `visibleFrame` beneath the menu bar).
    public static let topScreenInset: CGFloat = 24.0
    /// Default display duration for standard feedback toasts.
    public static let defaultDuration: TimeInterval = 2.2
    /// Minimum display duration when an interactive action button is shown.
    public static let minimumActionDuration: TimeInterval = 4.5

    /// Transparent outer padding inside the borderless NSPanel so multi-layer shadows and
    /// spring entrance motion are never clipped by window bounds.
    private static let shadowInsetHorizontal: CGFloat = 28.0
    private static let shadowInsetTop: CGFloat = 20.0
    private static let shadowInsetBottom: CGFloat = 34.0

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var presentationState: ToastPresentationState?
    private var activeDismissDuration: TimeInterval = defaultDuration
    private var isDismissing: Bool = false

    public var activeWindowID: CGWindowID? {
        guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    /// Current panel frame in screen coordinates while a toast is presented (includes transparent shadow margin).
    public var activePanelFrame: CGRect? {
        panel?.frame
    }

    public init() {}

    /// Pure deterministic origin placement for the visible toast capsule (AppKit global coordinates).
    /// When `anchorRect` (e.g. the active screenshot selection) is supplied, centers cleanly
    /// inside the selection rect; otherwise docks prominently at top-center below the menu bar.
    public static func computeOrigin(
        toastSize: CGSize,
        in screenFrame: CGRect,
        anchorRect: CGRect? = nil,
        edgeInset: CGFloat = 12.0
    ) -> CGPoint {
        let rawX: CGFloat
        let rawY: CGFloat

        if let anchor = anchorRect, anchor.width >= 1, anchor.height >= 1 {
            rawX = anchor.midX - toastSize.width / 2.0
            rawY = anchor.midY - toastSize.height / 2.0
        } else {
            rawX = screenFrame.midX - toastSize.width / 2.0
            rawY = screenFrame.maxY - topScreenInset - toastSize.height
        }

        let maxX = max(screenFrame.minX + edgeInset, screenFrame.maxX - edgeInset - toastSize.width)
        let maxY = max(screenFrame.minY + edgeInset, screenFrame.maxY - edgeInset - toastSize.height)
        let clampedX = min(max(screenFrame.minX + edgeInset, rawX), maxX)
        let clampedY = min(max(screenFrame.minY + edgeInset, rawY), maxY)
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    /// Maps full display `screen.frame` inputs (which include the menu bar / notch) to
    /// `screen.visibleFrame` when placing a top-center global toast so it never overlaps the menu bar.
    private static func resolveSafeScreenFrame(_ requested: CGRect?, hasAnchor: Bool) -> CGRect {
        if let requested {
            if !hasAnchor,
               let match = NSScreen.screens.first(where: {
                   abs($0.frame.origin.x - requested.origin.x) <= 2 &&
                   abs($0.frame.origin.y - requested.origin.y) <= 2 &&
                   abs($0.frame.width - requested.width) <= 2 &&
                   abs($0.frame.height - requested.height) <= 2
               }) {
                return match.visibleFrame
            }
            return requested
        }

        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    public func show(
        message: String,
        symbol: String = "checkmark.circle.fill",
        tone: FeedbackToastTone? = nil,
        onScreen screenFrame: CGRect? = nil,
        anchorRect: CGRect? = nil,
        duration: TimeInterval = FeedbackToastHUD.defaultDuration,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        dismissImmediately()

        let resolvedTone = tone ?? FeedbackToastTone.infer(symbol: symbol, message: message)
        let hasAnchor = (anchorRect != nil && (anchorRect?.width ?? 0) >= 1 && (anchorRect?.height ?? 0) >= 1)
        let targetFrame = Self.resolveSafeScreenFrame(screenFrame, hasAnchor: hasAnchor)
        let hasAction = (actionTitle != nil && onAction != nil)

        var effectiveDuration = duration
        if hasAction {
            effectiveDuration = max(effectiveDuration, Self.minimumActionDuration)
        } else if resolvedTone == .error || resolvedTone == .warning {
            effectiveDuration = max(effectiveDuration, 2.8)
        }
        effectiveDuration = max(0.8, effectiveDuration)
        self.activeDismissDuration = effectiveDuration
        self.isDismissing = false

        var wrappedAction: (@MainActor () -> Void)? = nil
        if let onAction {
            wrappedAction = { [weak self] in
                onAction()
                self?.dismissImmediately()
            }
        }

        let state = ToastPresentationState()
        self.presentationState = state

        let view = ToastHUDContainerView(
            symbol: symbol,
            message: message,
            tone: resolvedTone,
            isTopDocked: !hasAnchor,
            duration: effectiveDuration,
            actionTitle: actionTitle,
            onAction: wrappedAction,
            state: state,
            shadowInsetHorizontal: Self.shadowInsetHorizontal,
            shadowInsetTop: Self.shadowInsetTop,
            shadowInsetBottom: Self.shadowInsetBottom,
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            }
        )
        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layoutSubtreeIfNeeded()
        let paddedSize = host.fittingSize

        let capsuleSize = CGSize(
            width: max(1, paddedSize.width - Self.shadowInsetHorizontal * 2),
            height: max(1, paddedSize.height - Self.shadowInsetTop - Self.shadowInsetBottom)
        )
        let capsuleOrigin = Self.computeOrigin(
            toastSize: capsuleSize,
            in: targetFrame,
            anchorRect: anchorRect
        )
        let panelOrigin = CGPoint(
            x: (capsuleOrigin.x - Self.shadowInsetHorizontal).rounded(),
            y: (capsuleOrigin.y - Self.shadowInsetBottom).rounded()
        )

        let hudPanel = NSPanel(
            contentRect: CGRect(origin: panelOrigin, size: paddedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Must float strictly above SelectionOverlayWindow (.screenSaver) so in-overlay notices
        // (e.g. Smart Redact "未在选区内识别到敏感信息") are always visible immediately.
        hudPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = false
        hudPanel.ignoresMouseEvents = !hasAction
        hudPanel.hidesOnDeactivate = false
        hudPanel.isReleasedWhenClosed = false
        hudPanel.animationBehavior = .none
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hudPanel.contentView = host
        hudPanel.alphaValue = 1.0

        self.panel = hudPanel
        hudPanel.orderFrontRegardless()

        // Trigger SwiftUI spring entrance + one-shot radiant icon medallion pulse + progress bar depletion
        DispatchQueue.main.async { [weak state] in
            guard let state else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                state.isPresented = true
            }
            withAnimation(.easeOut(duration: 0.52)) {
                state.pulseExpanded = true
            }
            withAnimation(.linear(duration: effectiveDuration)) {
                state.progress = 0.0
            }
        }

        scheduleAutoDismiss(after: effectiveDuration)
    }

    public func dismissImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        isDismissing = false
        presentationState = nil
        panel?.contentView = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func handleHoverChanged(_ hovering: Bool) {
        guard !isDismissing, let state = presentationState else { return }
        state.isHovered = hovering
        if hovering {
            dismissTask?.cancel()
            dismissTask = nil
            withAnimation(.easeOut(duration: 0.15)) {
                state.progress = 1.0
            }
        } else {
            let resumeDuration = max(1.6, activeDismissDuration * 0.55)
            withAnimation(.linear(duration: resumeDuration)) {
                state.progress = 0.0
            }
            scheduleAutoDismiss(after: resumeDuration)
        }
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.animateOutAndClose()
        }
    }

    private func animateOutAndClose() {
        guard let activePanel = panel, !isDismissing else { return }
        isDismissing = true
        if let state = presentationState {
            withAnimation(.easeIn(duration: 0.20)) {
                state.isPresented = false
            }
        }
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self, weak activePanel] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, let activePanel, self.panel === activePanel else { return }
            self.dismissImmediately()
        }
    }
}

private struct ToastHUDContainerView: View {
    let symbol: String
    let message: String
    let tone: FeedbackToastTone
    let isTopDocked: Bool
    let duration: TimeInterval
    let actionTitle: String?
    let onAction: (@MainActor () -> Void)?
    let state: ToastPresentationState
    let shadowInsetHorizontal: CGFloat
    let shadowInsetTop: CGFloat
    let shadowInsetBottom: CGFloat
    let onHoverChanged: @MainActor (Bool) -> Void

    var body: some View {
        ToastPillView(
            symbol: symbol,
            message: message,
            tone: tone,
            isTopDocked: isTopDocked,
            actionTitle: actionTitle,
            onAction: onAction,
            state: state,
            onHoverChanged: onHoverChanged
        )
        .padding(.top, shadowInsetTop)
        .padding(.bottom, shadowInsetBottom)
        .padding(.horizontal, shadowInsetHorizontal)
        .furlrThemed()
    }
}

private struct ToastPillView: View {
    let symbol: String
    let message: String
    let tone: FeedbackToastTone
    let isTopDocked: Bool
    var actionTitle: String? = nil
    var onAction: (@MainActor () -> Void)? = nil
    let state: ToastPresentationState
    let onHoverChanged: @MainActor (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isActionHovered: Bool = false

    private var isDark: Bool { colorScheme == .dark }

    private var themeTokens: FurlrThemeTokens {
        FeatureRegistry.shared.themePalette.tokens(for: colorScheme)
    }

    /// Clean inner symbol rendered inside the circular semantic medallion.
    private var medallionSymbol: String {
        switch symbol {
        case "checkmark.circle.fill", "checkmark.circle":
            return "checkmark"
        case "info.circle.fill", "info.circle":
            return "info"
        case "exclamationmark.circle", "exclamationmark.circle.fill":
            return "exclamationmark"
        case "exclamationmark.triangle":
            return "exclamationmark.triangle.fill"
        default:
            return symbol
        }
    }

    private var medallionSymbolSize: CGFloat {
        switch medallionSymbol {
        case "checkmark", "info", "exclamationmark":
            return 13.0
        case "exclamationmark.triangle.fill":
            return 12.0
        default:
            return 12.5
        }
    }

    private var toneGradientColors: [Color] {
        switch tone {
        case .success:
            return [themeTokens.accentSecondary, themeTokens.accentFill]
        case .info:
            return [
                themeTokens.accent.opacity(isDark ? 0.26 : 0.16),
                themeTokens.accentFill.opacity(isDark ? 0.18 : 0.10)
            ]
        case .warning:
            return isDark
                ? [Color(red: 0.96, green: 0.69, blue: 0.25), Color(red: 0.80, green: 0.50, blue: 0.10)]
                : [Color(red: 0.88, green: 0.56, blue: 0.12), Color(red: 0.72, green: 0.41, blue: 0.06)]
        case .error:
            return isDark
                ? [Color(red: 0.94, green: 0.38, blue: 0.48), Color(red: 0.76, green: 0.20, blue: 0.31)]
                : [Color(red: 0.84, green: 0.22, blue: 0.33), Color(red: 0.68, green: 0.13, blue: 0.24)]
        }
    }

    private var toneAccent: Color {
        switch tone {
        case .success, .info:
            return themeTokens.accent
        case .warning:
            return isDark
                ? Color(red: 0.98, green: 0.72, blue: 0.30)
                : Color(red: 0.80, green: 0.48, blue: 0.08)
        case .error:
            return isDark
                ? Color(red: 0.96, green: 0.44, blue: 0.53)
                : Color(red: 0.78, green: 0.18, blue: 0.29)
        }
    }

    private var medallionGlyphColor: Color {
        tone == .info ? themeTokens.accent : Color.white
    }

    private var medallionStrokeColor: Color {
        tone == .info
            ? themeTokens.accent.opacity(isDark ? 0.55 : 0.38)
            : Color.white.opacity(isDark ? 0.30 : 0.45)
    }

    private var surfaceVeil: LinearGradient {
        if isDark {
            return LinearGradient(
                colors: [
                    Color(red: 0.145, green: 0.130, blue: 0.195).opacity(0.68),
                    Color(red: 0.085, green: 0.078, blue: 0.120).opacity(0.76)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.74),
                    Color(red: 0.968, green: 0.962, blue: 0.988).opacity(0.64)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var borderGradient: LinearGradient {
        if isDark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.32),
                    toneAccent.opacity(0.50),
                    Color.white.opacity(0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.96),
                    toneAccent.opacity(0.36),
                    Color.black.opacity(0.11)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    var body: some View {
        let capsuleShape = Capsule(style: .continuous)

        HStack(spacing: 11) {
            // Luminous circular status medallion with one-shot entrance pulse ring
            ZStack {
                Circle()
                    .strokeBorder(toneAccent.opacity(state.pulseExpanded ? 0.0 : (isDark ? 0.65 : 0.50)), lineWidth: 1.8)
                    .frame(width: 28, height: 28)
                    .scaleEffect(state.pulseExpanded ? 1.68 : 0.92)

                Circle()
                    .fill(
                        LinearGradient(
                            colors: toneGradientColors,
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 28, height: 28)
                    .overlay(
                        Circle()
                            .strokeBorder(medallionStrokeColor, lineWidth: 0.75)
                    )
                    .shadow(
                        color: toneAccent.opacity(tone == .info ? (isDark ? 0.22 : 0.12) : (isDark ? 0.46 : 0.32)),
                        radius: 6,
                        x: 0,
                        y: 2
                    )

                Image(systemName: medallionSymbol)
                    .font(.system(size: medallionSymbolSize, weight: .bold))
                    .foregroundStyle(medallionGlyphColor)
                    .shadow(color: tone == .info ? .clear : Color.black.opacity(0.18), radius: 1, x: 0, y: 0.5)
            }
            .frame(width: 28, height: 28)

            Text(message)
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.1)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let actionTitle, let onAction {
                Rectangle()
                    .fill(Color.primary.opacity(isDark ? 0.16 : 0.12))
                    .frame(width: 0.5, height: 18)
                    .padding(.horizontal, 1)

                Button {
                    onAction()
                } label: {
                    HStack(spacing: 3.5) {
                        Text(actionTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                    .foregroundStyle(isActionHovered ? Color.white : themeTokens.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                isActionHovered
                                    ? themeTokens.accentFill
                                    : themeTokens.accent.opacity(isDark ? 0.18 : 0.12)
                            )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                themeTokens.accent.opacity(isActionHovered ? 0.0 : (isDark ? 0.36 : 0.24)),
                                lineWidth: 0.75
                            )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .overlay(
                    AlwaysActiveHoverDetector { hovering in
                        isActionHovered = hovering
                    }
                )
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, actionTitle != nil ? 10 : 18)
        .padding(.vertical, 9)
        .frame(minWidth: 156, maxWidth: 520)
        .background {
            ZStack {
                capsuleShape
                    .fill(isDark ? .ultraThickMaterial : .thickMaterial)
                capsuleShape
                    .fill(surfaceVeil)
                // Subtle leading semantic radiance wash
                capsuleShape
                    .fill(
                        LinearGradient(
                            colors: [
                                toneAccent.opacity(isDark ? 0.16 : 0.09),
                                Color.clear
                            ],
                            startPoint: .leading,
                            endPoint: .center
                        )
                    )
                // Subtle top glass specular sheen
                capsuleShape
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isDark ? 0.10 : 0.50),
                                Color.clear
                            ],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
            }
        }
        .overlay(alignment: .bottom) {
            // Subtle auto-dismiss cadence bar inset neatly along the capsule base
            GeometryReader { geo in
                let trackWidth = max(24, geo.size.width - 42)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(toneAccent.opacity(isDark ? 0.16 : 0.12))
                        .frame(width: trackWidth, height: 2)
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [toneAccent, themeTokens.accentSecondary],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: trackWidth, height: 2)
                        .scaleEffect(x: max(0.001, state.progress), y: 1.0, anchor: .leading)
                }
                .frame(width: geo.size.width, height: 2, alignment: .center)
            }
            .frame(height: 2)
            .padding(.bottom, 2.5)
            .allowsHitTesting(false)
        }
        .clipShape(capsuleShape)
        .overlay(
            capsuleShape
                .strokeBorder(borderGradient, lineWidth: 1.0)
        )
        .shadow(
            color: toneAccent.opacity(isDark ? 0.24 : 0.16),
            radius: 18,
            x: 0,
            y: 7
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.48 : 0.16),
            radius: 14,
            x: 0,
            y: 6
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.28 : 0.08),
            radius: 3,
            x: 0,
            y: 1.5
        )
        .scaleEffect(state.isPresented ? 1.0 : 0.92)
        .offset(y: state.isPresented ? 0 : (isTopDocked ? -12 : 4))
        .opacity(state.isPresented ? 1.0 : 0.0)
        .overlay {
            if actionTitle != nil {
                AlwaysActiveHoverDetector { hovering in
                    onHoverChanged(hovering)
                }
            }
        }
    }
}

/// Lightweight selectable text viewer window opened on demand from OCR Toast ("查看全文").
@MainActor
public final class OCRTextPreviewWindowController {
    public static let shared = OCRTextPreviewWindowController()
    private var window: NSWindow?

    public func present(text: String, detectedURL: URL? = nil) {
        window?.orderOut(nil)
        window?.close()
        window = nil

        let view = OCRTextPreviewSheetView(
            text: text,
            detectedURL: detectedURL,
            onCopyAll: {
                ClipboardWriter.writeText(text)
                FeedbackToastHUD.shared.show(message: "已复制全部文本")
            },
            onOpenURL: { url in
                NSWorkspace.shared.open(url)
            },
            onClose: { [weak self] in
                self?.window?.orderOut(nil)
                self?.window?.close()
                self?.window = nil
            }
        )
        let hosting = NSHostingController(rootView: view)
        let panel = NSWindow(contentViewController: hosting)
        panel.title = "OCR 识别结果"
        panel.styleMask = [.titled, .closable, .resizable]
        panel.setContentSize(NSSize(width: 460, height: 320))
        panel.minSize = NSSize(width: 320, height: 200)
        panel.center()
        panel.isReleasedWhenClosed = false
        self.window = panel
        panel.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    public func close() {
        window?.orderOut(nil)
        window?.close()
        window = nil
    }
}

private struct OCRTextPreviewSheetView: View {
    let text: String
    let detectedURL: URL?
    let onCopyAll: @MainActor () -> Void
    let onOpenURL: @MainActor (URL) -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            HStack(spacing: 8) {
                if let detectedURL {
                    Button {
                        onOpenURL(detectedURL)
                    } label: {
                        Label("打开链接", systemImage: "safari")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                Button("复制全部") {
                    onCopyAll()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("关闭") {
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial)
        }
        .furlrThemed()
    }
}
