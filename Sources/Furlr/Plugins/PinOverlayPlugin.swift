import AppKit
import CoreGraphics
import SwiftUI

/// Borderless always-on-top floating screenshot pin panel (`plugin.pin`).
/// Defaults to the top-right corner of the active screen with a restrained translucent grab bar
/// communicating drag-to-move, scroll-wheel opacity diffing (0.15...1.0), and instant Esc dismissal.
@MainActor
public final class PinOverlayWindow: NSPanel, NSWindowDelegate {
    public static let headerHeight: CGFloat = 26.0

    private var pinnedImage: CGImage?
    private let logicalImageSize: CGSize
    private let baseContentSize: CGSize
    private let containerView: PinContainerView
    private var onClosed: ((PinOverlayWindow) -> Void)?
    private var onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    private var onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)?
    private var isClampingMove: Bool = false

    public private(set) var currentOpacity: CGFloat = 1.0
    public private(set) var currentScale: CGFloat = 1.0
    public private(set) var isClickThrough: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// Clamps `proposed` so at most half of its width and half of its height may extend past
    /// the outer bounds of `screenVisibleFrames` (guaranteeing the pin can never be lost off-screen).
    public static func clampedFrame(
        _ proposed: CGRect,
        within screenVisibleFrames: [CGRect]
    ) -> CGRect {
        guard !screenVisibleFrames.isEmpty else { return proposed }
        let desktopUnion = screenVisibleFrames.dropFirst().reduce(screenVisibleFrames[0]) { $0.union($1) }

        let minX = desktopUnion.minX - proposed.width / 2.0
        let maxX = desktopUnion.maxX - proposed.width / 2.0
        let minY = desktopUnion.minY - proposed.height / 2.0
        let maxY = desktopUnion.maxY - proposed.height / 2.0

        let clampedX = min(max(minX, proposed.origin.x), maxX)
        let clampedY = min(max(minY, proposed.origin.y), maxY)
        return CGRect(
            x: clampedX.rounded(),
            y: clampedY.rounded(),
            width: proposed.width,
            height: proposed.height
        )
    }

    /// Computes default top-right panel frame (including grab header) within `visibleFrame`,
    /// scaling down cleanly only if oversized and cascading slightly for multiple concurrent pins.
    public static func defaultTopRightFrame(
        for imagePointSize: CGSize,
        within visibleFrame: CGRect,
        existingPinCount: Int = 0,
        margin: CGFloat = 18.0
    ) -> CGRect {
        let maxDisplayW = max(220, visibleFrame.width * 0.48)
        let maxDisplayH = max(160, visibleFrame.height * 0.58)
        let rawW = max(1, imagePointSize.width)
        let rawH = max(1, imagePointSize.height)
        let scale = min(1.0, min(maxDisplayW / rawW, maxDisplayH / rawH))

        let displayW = max(200, (rawW * scale).rounded())
        let displayH = max(64, (rawH * scale).rounded())
        let panelW = displayW
        let panelH = displayH + headerHeight

        let cascade = CGFloat(existingPinCount % 6) * 24.0
        let x = max(visibleFrame.minX + margin, visibleFrame.maxX - panelW - margin - cascade)
        let y = max(visibleFrame.minY + margin, visibleFrame.maxY - panelH - margin - cascade)

        return CGRect(x: x.rounded(), y: y.rounded(), width: panelW, height: panelH)
    }

    public init(
        image: CGImage,
        logicalImageSize: CGSize,
        panelFrame: CGRect,
        onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onClosed: @escaping (PinOverlayWindow) -> Void
    ) {
        self.pinnedImage = image
        self.logicalImageSize = logicalImageSize
        self.baseContentSize = CGSize(
            width: max(120, panelFrame.width),
            height: max(48, panelFrame.height - Self.headerHeight)
        )
        self.onSendToWorkbench = onSendToWorkbench
        self.onOpenInEditor = onOpenInEditor
        self.onClosed = onClosed

        let localBounds = CGRect(origin: .zero, size: panelFrame.size)
        self.containerView = PinContainerView(
            frame: localBounds,
            image: image,
            headerHeight: Self.headerHeight,
            canSendToWorkbench: onSendToWorkbench != nil,
            canOpenInEditor: onOpenInEditor != nil
        )
        self.containerView.autoresizingMask = [.width, .height]

        super.init(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = false
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.delegate = self
        self.contentView = containerView

        containerView.onCopyRequested = { [weak self] in
            self?.copyPinnedImage()
        }
        containerView.onSaveRequested = { [weak self] format in
            self?.savePinnedImageToFile(format: format)
        }
        containerView.onSendToWorkbenchRequested = { [weak self] in
            self?.sendToWorkbench()
        }
        containerView.onOpenInEditorRequested = { [weak self] in
            self?.openInEditor()
        }
        containerView.onResetOpacity = { [weak self] in
            self?.setOpacity(1.0)
        }
        containerView.onResetZoom = { [weak self] in
            self?.setZoomScale(1.0)
        }
        containerView.onToggleClickThrough = { [weak self] in
            guard let self else { return }
            self.setClickThrough(!self.isClickThrough)
        }
        containerView.onCloseRequested = { [weak self] in
            self?.dismissAndRelease()
        }
        containerView.onScrollDelta = { [weak self] deltaY, isOptionHeld in
            if isOptionHeld {
                self?.adjustZoom(byMultiplier: 1.0 + deltaY * 0.015)
            } else {
                self?.adjustOpacity(by: deltaY)
            }
        }
        containerView.onMagnify = { [weak self] magnification in
            self?.adjustZoom(byMultiplier: 1.0 + magnification)
        }
    }

    public func adjustZoom(byMultiplier multiplier: CGFloat) {
        setZoomScale(currentScale * multiplier)
    }

    public func setZoomScale(_ scale: CGFloat) {
        let clamped = min(max(scale, 0.35), 3.0)
        currentScale = clamped
        let nextW = max(180, (baseContentSize.width * clamped).rounded())
        let nextH = max(64, (baseContentSize.height * clamped).rounded()) + Self.headerHeight
        let oldCenter = CGPoint(x: frame.midX, y: frame.midY)
        let proposed = CGRect(
            x: (oldCenter.x - nextW / 2.0).rounded(),
            y: (oldCenter.y - nextH / 2.0).rounded(),
            width: nextW,
            height: nextH
        )
        let screenFrames = NSScreen.screens.map(\.frame)
        let finalFrame = screenFrames.isEmpty ? proposed : Self.clampedFrame(proposed, within: screenFrames)
        setFrame(finalFrame, display: true)
    }

    public func setClickThrough(_ enabled: Bool) {
        isClickThrough = enabled
        ignoresMouseEvents = enabled
        if enabled {
            FeedbackToastHUD.shared.show(
                message: "已开启贴图鼠标穿透（可在菜单栏解除）",
                symbol: "cursorarrow.click.badge.clock",
                onScreen: screen?.visibleFrame,
                duration: 2.0
            )
        }
    }

    public func savePinnedImageToFile(format: ImageExportFormat = .png) {
        guard let pinnedImage else { return }
        if ClipboardWriter.saveImageWithPanel(pinnedImage, pointSize: logicalImageSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存贴图 \(format.displayTitle) 文件", onScreen: screen?.visibleFrame)
        }
    }

    public func sendToWorkbench() {
        guard let pinnedImage, let onSendToWorkbench else { return }
        let scale = logicalImageSize.width > 0 ? max(1.0, CGFloat(pinnedImage.width) / logicalImageSize.width) : 2.0
        onSendToWorkbench(pinnedImage, logicalImageSize, scale)
        FeedbackToastHUD.shared.show(message: "已发送到工作台", symbol: "square.grid.2x2", onScreen: screen?.visibleFrame)
    }

    public func openInEditor() {
        guard let pinnedImage, let onOpenInEditor else { return }
        let scale = logicalImageSize.width > 0 ? max(1.0, CGFloat(pinnedImage.width) / logicalImageSize.width) : 2.0
        onOpenInEditor(pinnedImage, logicalImageSize, scale)
    }

    public func adjustOpacity(by scrollDeltaY: CGFloat) {
        let step = scrollDeltaY * 0.015
        setOpacity(currentOpacity + step)
    }

    public func setOpacity(_ value: CGFloat) {
        let clamped = min(max(value, 0.15), 1.0)
        currentOpacity = clamped
        alphaValue = clamped
        containerView.updateOpacityPercent(Int((clamped * 100).rounded()))
    }

    public func copyPinnedImage() {
        guard let pinnedImage else { return }
        if ClipboardWriter.writeImage(pinnedImage, pointSize: logicalImageSize) {
            FeedbackToastHUD.shared.show(message: "已复制贴图到剪贴板", onScreen: screen?.visibleFrame)
        }
    }

    public func dismissAndRelease() {
        pinnedImage = nil
        containerView.clear()
        let callback = onClosed
        onClosed = nil
        orderOut(nil)
        close()
        callback?(self)
    }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        let frames = NSScreen.screens.map(\.frame)
        guard !frames.isEmpty else { return frameRect }
        return Self.clampedFrame(frameRect, within: frames)
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isClampingMove else { return }
        let frames = NSScreen.screens.map(\.frame)
        guard !frames.isEmpty else { return }
        let clamped = Self.clampedFrame(frame, within: frames)
        if abs(clamped.origin.x - frame.origin.x) > 0.5 || abs(clamped.origin.y - frame.origin.y) > 0.5 {
            isClampingMove = true
            setFrameOrigin(clamped.origin)
            isClampingMove = false
        }
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            dismissAndRelease()
            return
        }
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "w" {
                dismissAndRelease()
                return
            }
            if key == "c" {
                copyPinnedImage()
                return
            }
            if key == "e", onOpenInEditor != nil {
                openInEditor()
                return
            }
            if key == "s" {
                savePinnedImageToFile()
                return
            }
            if key == "=" || key == "+" {
                adjustZoom(byMultiplier: 1.15)
                return
            }
            if key == "-" {
                adjustZoom(byMultiplier: 0.87)
                return
            }
            if key == "0" {
                setZoomScale(1.0)
                return
            }
        }
        super.keyDown(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        dismissAndRelease()
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            dismissAndRelease()
            return true
        }
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "w" {
                dismissAndRelease()
                return true
            }
            if key == "c" {
                copyPinnedImage()
                return true
            }
            if key == "e", onOpenInEditor != nil {
                openInEditor()
                return true
            }
            if key == "s" {
                savePinnedImageToFile()
                return true
            }
            if key == "=" || key == "+" {
                adjustZoom(byMultiplier: 1.15)
                return true
            }
            if key == "-" {
                adjustZoom(byMultiplier: 0.87)
                return true
            }
            if key == "0" {
                setZoomScale(1.0)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Manages active pinned screenshot panels without retaining any closed instances.
@MainActor
public final class PinOverlayManager {
    public static let shared = PinOverlayManager()

    public private(set) var activePins: [PinOverlayWindow] = []
    public var onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    public var onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)?
    public var onPinsChanged: (() -> Void)?

    public var hasClickThroughPins: Bool {
        activePins.contains(where: \.isClickThrough)
    }

    public init() {}

    /// Pins `image` at the top-right corner of `visibleFrame` (or explicit `overrideFrame` if provided)
    /// and focuses the panel immediately so `Esc` cancels cleanly right away.
    @discardableResult
    public func pin(
        image: CGImage,
        logicalImageSize: CGSize,
        withinScreenVisibleFrame visibleFrame: CGRect? = nil,
        overrideFrame: CGRect? = nil
    ) -> PinOverlayWindow {
        let targetVisible = visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let panelFrame = overrideFrame ?? PinOverlayWindow.defaultTopRightFrame(
            for: logicalImageSize,
            within: targetVisible,
            existingPinCount: activePins.count
        )

        let panel = PinOverlayWindow(
            image: image,
            logicalImageSize: logicalImageSize,
            panelFrame: panelFrame,
            onSendToWorkbench: onSendToWorkbench,
            onOpenInEditor: onOpenInEditor
        ) { [weak self] closed in
            self?.activePins.removeAll { $0 === closed }
            self?.onPinsChanged?()
        }
        activePins.append(panel)
        onPinsChanged?()
        panel.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
        return panel
    }

    public func disableAllClickThrough() {
        for panel in activePins where panel.isClickThrough {
            panel.setClickThrough(false)
        }
        onPinsChanged?()
    }

    /// Backwards-compatible convenience wrapper pinning at top-right of main screen.
    @discardableResult
    public func pin(image: CGImage, atGlobalFrame frame: CGRect) -> PinOverlayWindow {
        pin(image: image, logicalImageSize: frame.size, overrideFrame: frame)
    }

    public func closeAll() {
        let snapshot = activePins
        activePins.removeAll()
        for panel in snapshot {
            panel.dismissAndRelease()
        }
        onPinsChanged?()
    }
}

// MARK: - Pin Panel Content (Restrained Draggable Grab Bar + Crisp Image)

@MainActor
private final class PinContainerView: NSView {
    private var image: CGImage?
    private let headerHeight: CGFloat
    private let canSendToWorkbench: Bool
    private let canOpenInEditor: Bool
    private let headerEffectView = NSVisualEffectView()
    private let headerHairline = NSView()
    private let dragHintLabel = NSTextField(labelWithString: "拖动 · 滚轮透明 · ⌥滚轮缩放 · Esc 关")
    private let opacityLabel = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private let closeButton = NSButton()
    private let imageCanvasView: PinImageLayerView

    var onCopyRequested: (() -> Void)?
    var onSaveRequested: ((ImageExportFormat) -> Void)?
    var onSendToWorkbenchRequested: (() -> Void)?
    var onOpenInEditorRequested: (() -> Void)?
    var onResetOpacity: (() -> Void)?
    var onResetZoom: (() -> Void)?
    var onToggleClickThrough: (() -> Void)?
    var onCloseRequested: (() -> Void)?
    var onScrollDelta: ((CGFloat, Bool) -> Void)?
    var onMagnify: ((CGFloat) -> Void)?

    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?
    private var hoverTrackingArea: NSTrackingArea?

    init(
        frame: CGRect,
        image: CGImage,
        headerHeight: CGFloat,
        canSendToWorkbench: Bool = false,
        canOpenInEditor: Bool = false
    ) {
        self.image = image
        self.headerHeight = headerHeight
        self.canSendToWorkbench = canSendToWorkbench
        self.canOpenInEditor = canOpenInEditor
        self.imageCanvasView = PinImageLayerView(
            frame: CGRect(x: 0, y: 0, width: frame.width, height: max(1, frame.height - headerHeight)),
            image: image
        )
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
        layer?.borderWidth = 0.75

        setupImageView()
        setupHeaderBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupImageView() {
        imageCanvasView.autoresizingMask = [.width, .height]
        addSubview(imageCanvasView)
    }

    private func setupHeaderBar() {
        headerEffectView.frame = CGRect(
            x: 0,
            y: bounds.height - headerHeight,
            width: bounds.width,
            height: headerHeight
        )
        headerEffectView.autoresizingMask = [.width, .minYMargin]
        headerEffectView.material = .titlebar
        headerEffectView.blendingMode = .withinWindow
        headerEffectView.state = .active

        // Bottom hairline divider
        headerHairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)
        headerHairline.autoresizingMask = [.width, .maxYMargin]
        headerHairline.wantsLayer = true
        headerHairline.layer?.backgroundColor = NSColor.separatorColor.cgColor
        headerEffectView.addSubview(headerHairline)

        // Grab handle icon (SF Symbol `line.3.horizontal`)
        let grabIcon = NSImageView()
        grabIcon.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "可拖动")
        grabIcon.contentTintColor = AppTheme.textSecondaryNSColor
        grabIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        grabIcon.translatesAutoresizingMaskIntoConstraints = false

        dragHintLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        dragHintLabel.textColor = AppTheme.textSecondaryNSColor
        dragHintLabel.lineBreakMode = .byTruncatingTail
        dragHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        dragHintLabel.translatesAutoresizingMaskIntoConstraints = false

        opacityLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        opacityLabel.textColor = AppTheme.textTertiaryNSColor
        opacityLabel.isHidden = true
        opacityLabel.translatesAutoresizingMaskIntoConstraints = false

        configureHeaderButton(copyButton, symbol: "doc.on.doc", tooltip: "复制贴图 (⌘C)", action: #selector(handleCopy))
        configureHeaderButton(closeButton, symbol: "xmark", tooltip: "关闭悬浮贴图 (Esc)", action: #selector(handleClose))

        headerEffectView.addSubview(grabIcon)
        headerEffectView.addSubview(dragHintLabel)
        headerEffectView.addSubview(opacityLabel)
        headerEffectView.addSubview(copyButton)
        headerEffectView.addSubview(closeButton)

        NSLayoutConstraint.activate([
            grabIcon.leadingAnchor.constraint(equalTo: headerEffectView.leadingAnchor, constant: 8),
            grabIcon.centerYAnchor.constraint(equalTo: headerEffectView.centerYAnchor),
            grabIcon.widthAnchor.constraint(equalToConstant: 13),

            dragHintLabel.leadingAnchor.constraint(equalTo: grabIcon.trailingAnchor, constant: 5),
            dragHintLabel.centerYAnchor.constraint(equalTo: headerEffectView.centerYAnchor),
            dragHintLabel.trailingAnchor.constraint(lessThanOrEqualTo: opacityLabel.leadingAnchor, constant: -6),

            closeButton.trailingAnchor.constraint(equalTo: headerEffectView.trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: headerEffectView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),

            copyButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            copyButton.centerYAnchor.constraint(equalTo: headerEffectView.centerYAnchor),
            copyButton.widthAnchor.constraint(equalToConstant: 20),
            copyButton.heightAnchor.constraint(equalToConstant: 20),

            opacityLabel.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -6),
            opacityLabel.centerYAnchor.constraint(equalTo: headerEffectView.centerYAnchor)
        ])

        addSubview(headerEffectView)
    }

    private func configureHeaderButton(_ button: NSButton, symbol: String, tooltip: String, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        button.contentTintColor = AppTheme.textSecondaryNSColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
            self.headerHairline.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }

    func updateOpacityPercent(_ percent: Int) {
        if percent >= 100 {
            opacityLabel.isHidden = true
            opacityLabel.stringValue = ""
        } else {
            opacityLabel.stringValue = "\(percent)%"
            opacityLabel.isHidden = false
        }
    }

    func clear() {
        image = nil
        imageCanvasView.clear()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        discardCursorRects()
    }

    override func cursorUpdate(with event: NSEvent) {
        if dragStartMouseLocation != nil {
            NSCursor.closedHand.set()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let overButton = copyButton.convert(copyButton.bounds, to: self).contains(pt)
            || closeButton.convert(closeButton.bounds, to: self).contains(pt)
        (overButton ? NSCursor.pointingHand : NSCursor.openHand).set()
    }

    override func mouseEntered(with event: NSEvent) {
        if dragStartMouseLocation == nil {
            NSCursor.openHand.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard dragStartMouseLocation == nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let overButton = copyButton.convert(copyButton.bounds, to: self).contains(pt)
            || closeButton.convert(closeButton.bounds, to: self).contains(pt)
        (overButton ? NSCursor.pointingHand : NSCursor.openHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        if dragStartMouseLocation == nil {
            NSCursor.arrow.set()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let isOption = event.modifierFlags.contains(.option)
        onScrollDelta?(event.scrollingDeltaY, isOption)
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event.magnification)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
        if event.clickCount == 2 {
            onCloseRequested?()
            return
        }
        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window,
              let startMouse = dragStartMouseLocation,
              let startOrigin = dragStartWindowOrigin else {
            return
        }
        let now = NSEvent.mouseLocation
        let proposed = CGRect(
            x: startOrigin.x + (now.x - startMouse.x),
            y: startOrigin.y + (now.y - startMouse.y),
            width: window.frame.width,
            height: window.frame.height
        )
        let screenFrames = NSScreen.screens.map(\.frame)
        let clamped = screenFrames.isEmpty
            ? proposed
            : PinOverlayWindow.clampedFrame(proposed, within: screenFrames)
        window.setFrameOrigin(clamped.origin)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
        let pt = convert(event.locationInWindow, from: nil)
        (bounds.contains(pt) ? NSCursor.openHand : NSCursor.arrow).set()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "复制图像 (⌘C)", action: #selector(handleCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        if canOpenInEditor {
            let editItem = NSMenuItem(title: "在标注窗口中打开 (⌘E)", action: #selector(handleOpenInEditor), keyEquivalent: "")
            editItem.target = self
            menu.addItem(editItem)
        }

        let saveParentItem = NSMenuItem(title: "另存为图片", action: nil, keyEquivalent: "")
        let saveSubmenu = NSMenu()
        for format in ImageExportFormat.allCases {
            let item = NSMenuItem(
                title: "另存为 \(format.displayTitle)…",
                action: #selector(handleSaveFormat(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = format.rawValue
            saveSubmenu.addItem(item)
        }
        saveParentItem.submenu = saveSubmenu
        menu.addItem(saveParentItem)

        if canSendToWorkbench {
            let wbItem = NSMenuItem(title: "发送到工作台", action: #selector(handleSendToWorkbench), keyEquivalent: "")
            wbItem.target = self
            menu.addItem(wbItem)
        }

        menu.addItem(.separator())

        let resetZoomItem = NSMenuItem(title: "恢复 100% 尺寸 (⌘0)", action: #selector(handleResetZoom), keyEquivalent: "")
        resetZoomItem.target = self
        menu.addItem(resetZoomItem)

        let resetItem = NSMenuItem(title: "恢复 100% 不透明度", action: #selector(handleResetOpacity), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        let clickThroughItem = NSMenuItem(title: "锁定鼠标穿透（菜单栏可解除）", action: #selector(handleToggleClickThrough), keyEquivalent: "")
        clickThroughItem.target = self
        menu.addItem(clickThroughItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭贴图 (Esc)", action: #selector(handleClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    @objc private func handleCopy() { onCopyRequested?() }
    @objc private func handleOpenInEditor() { onOpenInEditorRequested?() }
    @objc private func handleSaveFormat(_ sender: NSMenuItem) {
        let format = (sender.representedObject as? String).flatMap(ImageExportFormat.init(rawValue:)) ?? .png
        onSaveRequested?(format)
    }
    @objc private func handleSendToWorkbench() { onSendToWorkbenchRequested?() }
    @objc private func handleResetOpacity() { onResetOpacity?() }
    @objc private func handleResetZoom() { onResetZoom?() }
    @objc private func handleToggleClickThrough() { onToggleClickThrough?() }
    @objc private func handleClose() { onCloseRequested?() }
}

@MainActor
private final class PinImageLayerView: NSView {
    private var image: CGImage?

    init(frame: CGRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        image = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let image else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
    }
}
