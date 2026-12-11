import AppKit
import Observation
import SwiftUI

/// Observable view model driving `ScrollCaptureHUDView` while manual scrolling capture is active.
@MainActor
@Observable
public final class ScrollCaptureHUDModel {
    public var previewImage: CGImage?
    public var pixelWidth: Int = 0
    public var totalPixelHeight: Int = 0
    public var stickyHeaderPixels: Int = 0
    public var stickyFooterPixels: Int = 0
    public var statusText: String = "向下缓慢滚动内容…"
    public var warningMessage: String?

    public init() {}

    public func apply(_ update: ScrollStitchUpdate) {
        self.pixelWidth = update.pixelWidth
        self.totalPixelHeight = update.totalPixelHeight
        self.stickyHeaderPixels = update.stickyHeaderPixels
        self.stickyFooterPixels = update.stickyFooterPixels
        if let thumb = update.previewImage {
            self.previewImage = thumb
        }
        if let warning = update.warningMessage {
            self.warningMessage = warning
        } else if update.accepted && update.deltaY > 0 {
            self.warningMessage = nil
        }
        if update.accepted && update.deltaY > 0 {
            self.statusText = "已拼接 \(update.pixelWidth) × \(update.totalPixelHeight) px"
        }
    }

    public func clear() {
        previewImage = nil
        pixelWidth = 0
        totalPixelHeight = 0
        stickyHeaderPixels = 0
        stickyFooterPixels = 0
        warningMessage = nil
    }
}

/// Restrained floating control HUD shown beside the pass-through scroll capture region.
public struct ScrollCaptureHUDView: View {
    public let model: ScrollCaptureHUDModel
    public let includesWorkbenchSave: Bool
    public let onCancel: () -> Void
    public let onEdit: () -> Void
    public let onConfirmCopy: () -> Void

    public init(
        model: ScrollCaptureHUDModel,
        includesWorkbenchSave: Bool = false,
        onCancel: @escaping () -> Void,
        onEdit: @escaping () -> Void,
        onConfirmCopy: @escaping () -> Void
    ) {
        self.model = model
        self.includesWorkbenchSave = includesWorkbenchSave
        self.onCancel = onCancel
        self.onEdit = onEdit
        self.onConfirmCopy = onConfirmCopy
    }

    public var body: some View {
        VStack(spacing: 10) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: PluggableFeature.scrollCapture.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("手动纵向长截屏")
                        .font(.system(size: 12, weight: .semibold))
                    Text(model.statusText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            // Live stitched thumbnail preview
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))

                if let cgImage = model.previewImage {
                    let nsImage = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    ScrollView(.vertical, showsIndicators: true) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .padding(4)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                        Text("滚动目标窗口开始拼接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 280)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
            )

            if let warning = model.warningMessage {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            // Action row — uniform 28×28 icon-only controls with instant hover tooltips
            HStack(spacing: 12) {
                UniformIconButton(
                    symbol: "xmark",
                    tooltipTitle: "取消长截屏 (Esc)",
                    tone: .destructive,
                    action: onCancel
                )

                UniformIconButton(
                    symbol: "pencil.and.outline",
                    tooltipTitle: "进入长图标注编辑",
                    tooltipDetail: "完成后可对拼接长图添加标注或 AI 处理",
                    action: onEdit
                )

                UniformIconButton(
                    symbol: "checkmark",
                    tooltipTitle: includesWorkbenchSave ? "确定并复制 (Return)" : "确定并复制到剪贴板 (Return)",
                    tooltipDetail: includesWorkbenchSave ? "同步保存到工作台与系统剪贴板" : nil,
                    tone: .accentProminent,
                    action: onConfirmCopy
                )
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 236)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 12, x: 0, y: 4)
        .furlrThemed()
    }
}

/// Independent floating HUD panel docked to the right of the selection (flips left when near screen edge).
@MainActor
public final class ScrollCaptureHUDPanel: NSPanel {
    public let model = ScrollCaptureHUDModel()
    private var onCancelHandler: (() -> Void)?
    private var onConfirmHandler: (() -> Void)?
    private var hoverSyncTimer: Timer?

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        selectionGlobalFrame: CGRect,
        screenFrame: CGRect,
        includesWorkbenchSave: Bool = false,
        onCancel: @escaping () -> Void,
        onEdit: @escaping () -> Void,
        onConfirmCopy: @escaping () -> Void
    ) {
        self.onCancelHandler = onCancel
        self.onConfirmHandler = onConfirmCopy
        let hudSize = CGSize(width: 248, height: 422)
        let origin = Self.computeOrigin(
            for: selectionGlobalFrame,
            hudSize: hudSize,
            within: screenFrame
        )

        super.init(
            contentRect: CGRect(origin: origin, size: hudSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.acceptsMouseMovedEvents = true
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let root = ScrollCaptureHUDView(
            model: model,
            includesWorkbenchSave: includesWorkbenchSave,
            onCancel: onCancel,
            onEdit: onEdit,
            onConfirmCopy: onConfirmCopy
        )
        let hosting = NSHostingView(rootView: root)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        self.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // While another app owns focus during pass-through scrolling, periodically synchronize hover hit-testing
        // against NSEvent.mouseLocation so all 3 HUD buttons show hover styles & tooltips even under Secure Input.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.hoverSyncTimer = timer
    }

    public static func computeOrigin(
        for selectionGlobalFrame: CGRect,
        hudSize: CGSize,
        within screenFrame: CGRect,
        margin: CGFloat = 12
    ) -> CGPoint {
        let rightX = selectionGlobalFrame.maxX + margin
        let leftX = selectionGlobalFrame.minX - margin - hudSize.width
        let x: CGFloat
        if rightX + hudSize.width <= screenFrame.maxX - margin {
            x = rightX
        } else if leftX >= screenFrame.minX + margin {
            x = leftX
        } else {
            x = max(screenFrame.minX + margin, screenFrame.maxX - hudSize.width - margin)
        }

        let desiredY = selectionGlobalFrame.maxY - hudSize.height
        let clampedY = min(
            max(screenFrame.minY + margin, desiredY),
            max(screenFrame.minY + margin, screenFrame.maxY - hudSize.height - margin)
        )
        return CGPoint(x: x.rounded(), y: clampedY.rounded())
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancelHandler?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            onConfirmHandler?()
            return
        }
        super.keyDown(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        onCancelHandler?()
    }

    public func teardown() {
        hoverSyncTimer?.invalidate()
        hoverSyncTimer = nil
        FloatingHoverTooltipManager.shared.hide()
        onCancelHandler = nil
        onConfirmHandler = nil
        model.clear()
        contentView = nil
        orderOut(nil)
        close()
    }
}
