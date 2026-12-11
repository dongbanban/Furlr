import AppKit
import Observation
import SwiftUI

/// Semantic visual tone for `FeedbackToastHUD` notifications.
public enum FeedbackToastTone: Equatable, Sendable {
    case success
    case info
    case warning
    case error

    /// Infers an appropriate semantic tone from SF Symbol + message conventions.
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
    var isHovered: Bool = false
}

/// Clean native macOS floating HUD pill displaying concise operation feedback.
/// Docks at top-center below the menu bar (or centered inside `anchorRect`),
/// adapts cleanly to Light/Dark Mode, and floats above `.screenSaver` overlays.
@MainActor
public final class FeedbackToastHUD {
    public static let shared = FeedbackToastHUD()

    /// Vertical inset below the top edge of `screenFrame` (typically `visibleFrame` beneath the menu bar).
    public static let topScreenInset: CGFloat = 24.0
    /// Default display duration for standard feedback toasts.
    public static let defaultDuration: TimeInterval = 2.0
    /// Minimum display duration when an interactive action button is shown.
    public static let minimumActionDuration: TimeInterval = 4.2

    /// Transparent outer padding inside the borderless NSPanel so the soft shadow is never clipped.
    private static let shadowInsetHorizontal: CGFloat = 18.0
    private static let shadowInsetTop: CGFloat = 14.0
    private static let shadowInsetBottom: CGFloat = 20.0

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

    /// Pure deterministic origin placement for the visible toast pill (AppKit global coordinates).
    /// When `anchorRect` (e.g. the active screenshot selection) is supplied, centers cleanly
    /// inside the selection rect; otherwise docks at top-center below the menu bar.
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
            effectiveDuration = max(effectiveDuration, 2.6)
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
        hudPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = false
        hudPanel.ignoresMouseEvents = !hasAction
        hudPanel.hidesOnDeactivate = false
        hudPanel.isReleasedWhenClosed = false
        hudPanel.animationBehavior = .none
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hudPanel.appearance = AppTheme.appearanceMode.nsAppearance
        hudPanel.contentView = host
        hudPanel.alphaValue = 1.0

        self.panel = hudPanel
        hudPanel.orderFrontRegardless()

        DispatchQueue.main.async { [weak state] in
            guard let state else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                state.isPresented = true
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
        } else {
            scheduleAutoDismiss(after: max(1.4, activeDismissDuration * 0.5))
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
            withAnimation(.easeIn(duration: 0.14)) {
                state.isPresented = false
            }
        }
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self, weak activePanel] in
            try? await Task.sleep(for: .milliseconds(160))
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

/// Restrained native macOS HUD pill: plain SF Symbol + crisp label + optional flat action button.
private struct ToastPillView: View {
    let symbol: String
    let message: String
    let tone: FeedbackToastTone
    let isTopDocked: Bool
    var actionTitle: String? = nil
    var onAction: (@MainActor () -> Void)? = nil
    let state: ToastPresentationState
    let onHoverChanged: @MainActor (Bool) -> Void

    @State private var isActionHovered: Bool = false

    private var iconColor: Color {
        switch tone {
        case .success:
            return Color(nsColor: .systemGreen)
        case .info:
            return AppTheme.accent
        case .warning:
            return Color(nsColor: .systemOrange)
        case .error:
            return Color(nsColor: .systemRed)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(iconColor)

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let actionTitle, let onAction {
                Rectangle()
                    .fill(AppTheme.floatingGlassBorder)
                    .frame(width: 0.5, height: 15)
                    .padding(.horizontal, 1)

                Button {
                    onAction()
                } label: {
                    Text(actionTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isActionHovered ? Color.white : AppTheme.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isActionHovered ? AppTheme.accentFill : AppTheme.subtleChipFill)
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
        .padding(.leading, 12)
        .padding(.trailing, actionTitle != nil ? 8 : 14)
        .padding(.vertical, 8)
        .frame(minWidth: 136, maxWidth: 500)
        .furlrFloatingCapsuleGlass()
        .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
        .offset(y: state.isPresented ? 0 : (isTopDocked ? -5 : 3))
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
        panel.appearance = AppTheme.appearanceMode.nsAppearance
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
                    .foregroundStyle(AppTheme.textPrimary)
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
