import AppKit
import SwiftUI

/// Restrained native HUD pill displaying brief non-intrusive feedback (e.g. "已复制到剪贴板"
/// or in-selection Smart Redact notices). Always floats above `.screenSaver` overlays and
/// auto-dismisses cleanly with zero retained capture buffers.
@MainActor
public final class FeedbackToastHUD {
    public static let shared = FeedbackToastHUD()

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    public var activeWindowID: CGWindowID? {
        guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    public init() {}

    /// Pure deterministic origin placement (AppKit global screen coordinates).
    /// When `anchorRect` (e.g. the active screenshot selection) is supplied, centers cleanly
    /// inside the selection rect; otherwise docks neatly near the bottom-center of `screenFrame`.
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
            rawY = screenFrame.minY + 64.0
        }

        let maxX = max(screenFrame.minX + edgeInset, screenFrame.maxX - edgeInset - toastSize.width)
        let maxY = max(screenFrame.minY + edgeInset, screenFrame.maxY - edgeInset - toastSize.height)
        let clampedX = min(max(screenFrame.minX + edgeInset, rawX), maxX)
        let clampedY = min(max(screenFrame.minY + edgeInset, rawY), maxY)
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    public func show(
        message: String,
        symbol: String = "checkmark.circle.fill",
        onScreen screenFrame: CGRect? = nil,
        anchorRect: CGRect? = nil,
        duration: TimeInterval = 1.15,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        dismissImmediately()

        let targetFrame = screenFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let hasAction = (actionTitle != nil && onAction != nil)
        let effectiveDuration = hasAction ? max(duration, 3.6) : duration

        var wrappedAction: (@MainActor () -> Void)? = nil
        if let onAction {
            wrappedAction = { [weak self] in
                onAction()
                self?.dismissImmediately()
            }
        }

        let view = ToastPillView(
            symbol: symbol,
            message: message,
            actionTitle: actionTitle,
            onAction: wrappedAction
        )
        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize

        let origin = Self.computeOrigin(
            toastSize: size,
            in: targetFrame,
            anchorRect: anchorRect
        )

        let hudPanel = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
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
        hudPanel.alphaValue = 0

        self.panel = hudPanel
        hudPanel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hudPanel.animator().alphaValue = 1.0
        }

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(effectiveDuration))
            guard !Task.isCancelled else { return }
            self?.fadeOutAndClose()
        }
    }

    public func dismissImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.contentView = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func fadeOutAndClose() {
        guard let activePanel = panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            activePanel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak activePanel] in
            Task { @MainActor in
                guard let self, let activePanel, self.panel === activePanel else { return }
                self.dismissImmediately()
            }
        })
    }
}

private struct ToastPillView: View {
    let symbol: String
    let message: String
    var actionTitle: String? = nil
    var onAction: (@MainActor () -> Void)? = nil

    @State private var isActionHovered: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)

            if let actionTitle, let onAction {
                Rectangle()
                    .fill(Color.primary.opacity(0.16))
                    .frame(width: 0.5, height: 14)
                    .padding(.horizontal, 1)

                Button {
                    onAction()
                } label: {
                    HStack(spacing: 3) {
                        Text(actionTitle)
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(isActionHovered ? 0.22 : 0.12))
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
        .padding(.leading, 13)
        .padding(.trailing, actionTitle != nil ? 8 : 13)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
        .fixedSize()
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
    }
}
