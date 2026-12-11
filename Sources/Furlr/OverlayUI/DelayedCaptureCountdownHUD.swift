import AppKit
import QuartzCore
import SwiftUI

/// Restrained native floating countdown capsule displayed during delayed self-timer capture.
/// Always hides with zero animation before `ScreenSnapshotService` freezes the displays so
/// the countdown pill itself never appears in the captured screenshot.
@MainActor
public final class DelayedCaptureCountdownHUD {
    public static let shared = DelayedCaptureCountdownHUD()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<DelayedCountdownPillView>?
    private var localKeyMonitor: Any?

    public var activeWindowID: CGWindowID? {
        guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    public init() {}

    /// Shows or updates the countdown HUD at the top-center of `screenFrame`.
    public func show(
        secondsRemaining: Int,
        onScreen screenFrame: CGRect? = nil,
        onCancel: @escaping @MainActor () -> Void
    ) {
        let clamped = max(1, secondsRemaining)
        let view = DelayedCountdownPillView(
            secondsRemaining: clamped,
            onCancel: onCancel
        )

        let targetFrame = screenFrame ?? Self.activeScreenVisibleFrame()

        if let existingPanel = panel, let host = hostingView {
            host.rootView = view
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            let origin = Self.computeOrigin(size: size, in: targetFrame)
            existingPanel.setFrame(CGRect(origin: origin, size: size), display: true)
            existingPanel.orderFrontRegardless()
            return
        }

        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let origin = Self.computeOrigin(size: size, in: targetFrame)

        let hudPanel = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hudPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = false
        hudPanel.ignoresMouseEvents = false
        hudPanel.hidesOnDeactivate = false
        hudPanel.isReleasedWhenClosed = false
        hudPanel.animationBehavior = .none
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hudPanel.contentView = host

        self.panel = hudPanel
        self.hostingView = host
        hudPanel.orderFrontRegardless()

        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if event.keyCode == 53 { // Esc cancels delayed capture
                    onCancel()
                    return nil
                }
                return event
            }
        }
    }

    /// Immediately hides and destroys the countdown panel with zero fade animation.
    public func dismissImmediately() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let panel {
            panel.animationBehavior = .none
            panel.alphaValue = 0
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
        hostingView = nil
        CATransaction.flush()
    }

    public static func computeOrigin(size: CGSize, in screenFrame: CGRect, topInset: CGFloat = 24.0) -> CGPoint {
        let x = screenFrame.midX - size.width / 2.0
        let y = screenFrame.maxY - topInset - size.height
        let clampedX = min(max(screenFrame.minX + 12.0, x), max(screenFrame.minX + 12.0, screenFrame.maxX - 12.0 - size.width))
        let clampedY = min(max(screenFrame.minY + 12.0, y), max(screenFrame.minY + 12.0, screenFrame.maxY - 12.0 - size.height))
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    private static func activeScreenVisibleFrame() -> CGRect {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }
}

private struct DelayedCountdownPillView: View {
    let secondsRemaining: Int
    let onCancel: @MainActor () -> Void

    @State private var isCancelHovered: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "timer")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AppTheme.accent)

            HStack(spacing: 4) {
                Text("\(secondsRemaining)")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.accent)
                Text("秒后定格屏幕")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary)
            }

            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 0.5, height: 14)

            Button {
                onCancel()
            } label: {
                Text("取消")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isCancelHovered ? Color.red : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isCancelHovered ? Color.red.opacity(0.12) : Color.primary.opacity(0.06))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isCancelHovered = hovering
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 10, x: 0, y: 4)
        .fixedSize()
        .padding(8)
        .furlrThemed()
    }
}
