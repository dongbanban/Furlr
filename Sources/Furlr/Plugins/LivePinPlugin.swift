import AppKit
import CoreGraphics

/// Borderless always-on-top live-streaming region overlay (`plugin.livePin`).
/// Reuses `RegionStreamService` at low-power 8fps while hardware-excluding its own window ID
/// to prevent mirror feedback loops even when dragged over the watched area.
@MainActor
public final class LivePinWindow: NSPanel, NSWindowDelegate {
    public static let headerHeight: CGFloat = 26.0
    public static let defaultFrameRate: Int = 8

    private var latestImage: CGImage?
    private let logicalRegionSize: CGSize
    private let baseContentSize: CGSize
    private let containerView: LivePinContainerView
    private var streamService: RegionStreamService?
    private var streamTask: Task<Void, Never>?
    private var onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    private var onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)?
    private var onClosed: ((LivePinWindow) -> Void)?
    private var isClampingMove: Bool = false

    public private(set) var currentOpacity: CGFloat = 1.0
    public private(set) var currentScale: CGFloat = 1.0
    public private(set) var isClickThrough: Bool = false
    public private(set) var isPaused: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        initialImage: CGImage,
        logicalRegionSize: CGSize,
        panelFrame: CGRect,
        onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onClosed: @escaping (LivePinWindow) -> Void
    ) {
        self.latestImage = initialImage
        self.logicalRegionSize = logicalRegionSize
        self.baseContentSize = CGSize(
            width: max(120, panelFrame.width),
            height: max(48, panelFrame.height - Self.headerHeight)
        )
        self.onSendToWorkbench = onSendToWorkbench
        self.onOpenInEditor = onOpenInEditor
        self.onClosed = onClosed

        let localBounds = CGRect(origin: .zero, size: panelFrame.size)
        self.containerView = LivePinContainerView(
            frame: localBounds,
            image: initialImage,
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

        containerView.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        containerView.onCopyRequested = { [weak self] in
            self?.copyCurrentFrame()
        }
        containerView.onOpenInEditorRequested = { [weak self] in
            self?.openCurrentFrameInEditor()
        }
        containerView.onSaveRequested = { [weak self] format in
            self?.saveCurrentFrameToFile(format: format)
        }
        containerView.onSendToWorkbenchRequested = { [weak self] in
            self?.sendCurrentFrameToWorkbench()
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

    /// Starts streaming live frames for `selectionRectInView` on `display` while excluding this panel's own window ID.
    public func startLiveStream(
        display: CapturedDisplay,
        selectionRectInView: CGRect,
        frameRate: Int = LivePinWindow.defaultFrameRate,
        extraExcludedWindowIDs: Set<CGWindowID> = []
    ) {
        stopLiveStream()
        let service = RegionStreamService()
        service.onFrame = { [weak self] frame in
            Task { @MainActor [weak self] in
                guard let self, self.streamService != nil, !self.isPaused else { return }
                self.latestImage = frame
                self.containerView.updateImage(frame)
            }
        }
        service.onError = { [weak self] error in
            FeedbackToastHUD.shared.show(
                message: "实时画面中断：\(error.localizedDescription)",
                symbol: "exclamationmark.triangle",
                onScreen: self?.screen?.visibleFrame,
                duration: 2.0
            )
        }
        self.streamService = service

        var excluded = extraExcludedWindowIDs
        if windowNumber > 0 {
            excluded.insert(CGWindowID(windowNumber))
        }
        let targetPixelSize = CGSize(
            width: max(1, (selectionRectInView.standardized.width * display.scaleFactor).rounded()),
            height: max(1, (selectionRectInView.standardized.height * display.scaleFactor).rounded())
        )
        let capturedExcluded = excluded
        streamTask = Task { [weak self] in
            do {
                try await service.start(
                    display: display,
                    selectionRectInView: selectionRectInView,
                    targetPixelSize: targetPixelSize,
                    excludingWindowNumbers: capturedExcluded,
                    frameRate: frameRate,
                    showsCursor: false
                )
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(
                    message: "无法启动实时画面：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: self?.screen?.visibleFrame,
                    duration: 2.2
                )
            }
        }
    }

    public func stopLiveStream() {
        streamTask?.cancel()
        streamTask = nil
        let service = streamService
        streamService = nil
        if let service {
            Task { await service.stop() }
        }
    }

    public func togglePause() {
        isPaused.toggle()
        containerView.updatePausedState(isPaused)
    }

    public func adjustZoom(byMultiplier multiplier: CGFloat) {
        setZoomScale(currentScale * multiplier)
    }

    public func setZoomScale(_ scale: CGFloat) {
        let clamped = min(max(scale, 0.35), 3.0)
        currentScale = clamped
        let nextW = max(200, (baseContentSize.width * clamped).rounded())
        let nextH = max(64, (baseContentSize.height * clamped).rounded()) + Self.headerHeight
        let oldCenter = CGPoint(x: frame.midX, y: frame.midY)
        let proposed = CGRect(
            x: (oldCenter.x - nextW / 2.0).rounded(),
            y: (oldCenter.y - nextH / 2.0).rounded(),
            width: nextW,
            height: nextH
        )
        let screenFrames = NSScreen.screens.map(\.frame)
        let finalFrame = screenFrames.isEmpty ? proposed : PinOverlayWindow.clampedFrame(proposed, within: screenFrames)
        setFrame(finalFrame, display: true)
    }

    public func setOpacity(_ value: CGFloat) {
        let clamped = min(max(value, 0.15), 1.0)
        currentOpacity = clamped
        alphaValue = clamped
        containerView.updateOpacityPercent(Int((clamped * 100).rounded()))
    }

    public func adjustOpacity(by scrollDeltaY: CGFloat) {
        setOpacity(currentOpacity + scrollDeltaY * 0.015)
    }

    public func setClickThrough(_ enabled: Bool) {
        isClickThrough = enabled
        ignoresMouseEvents = enabled
        if enabled {
            FeedbackToastHUD.shared.show(
                message: "已开启实时悬浮窗鼠标穿透（可在菜单栏解除）",
                symbol: "cursorarrow.click.badge.clock",
                onScreen: screen?.visibleFrame,
                duration: 2.0
            )
        }
    }

    public func copyCurrentFrame() {
        guard let latestImage else { return }
        if ClipboardWriter.writeImage(latestImage, pointSize: logicalRegionSize) {
            FeedbackToastHUD.shared.show(message: "已定格复制当前画面", onScreen: screen?.visibleFrame)
        }
    }

    public func saveCurrentFrameToFile(format: ImageExportFormat = .png) {
        guard let latestImage else { return }
        if ClipboardWriter.saveImageWithPanel(latestImage, pointSize: logicalRegionSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存实时定格 \(format.displayTitle) 文件", onScreen: screen?.visibleFrame)
        }
    }

    public func sendCurrentFrameToWorkbench() {
        guard let latestImage, let onSendToWorkbench else { return }
        let scale = logicalRegionSize.width > 0 ? max(1.0, CGFloat(latestImage.width) / logicalRegionSize.width) : 2.0
        onSendToWorkbench(latestImage, logicalRegionSize, scale)
        FeedbackToastHUD.shared.show(message: "已定格发送到工作台", symbol: "square.grid.2x2", onScreen: screen?.visibleFrame)
    }

    public func openCurrentFrameInEditor() {
        guard let latestImage, let onOpenInEditor else { return }
        let scale = logicalRegionSize.width > 0 ? max(1.0, CGFloat(latestImage.width) / logicalRegionSize.width) : 2.0
        onOpenInEditor(latestImage, logicalRegionSize, scale)
    }

    public func dismissAndRelease() {
        stopLiveStream()
        latestImage = nil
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
        return PinOverlayWindow.clampedFrame(frameRect, within: frames)
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isClampingMove else { return }
        let frames = NSScreen.screens.map(\.frame)
        guard !frames.isEmpty else { return }
        let clamped = PinOverlayWindow.clampedFrame(frame, within: frames)
        if abs(clamped.origin.x - frame.origin.x) > 0.5 || abs(clamped.origin.y - frame.origin.y) > 0.5 {
            isClampingMove = true
            setFrameOrigin(clamped.origin)
            isClampingMove = false
        }
    }

    public override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) { return }
        super.keyDown(with: event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        dismissAndRelease()
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Esc
            dismissAndRelease()
            return true
        }
        if event.keyCode == 49 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { // Space
            togglePause()
            return true
        }
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "w" { dismissAndRelease(); return true }
            if key == "c" { copyCurrentFrame(); return true }
            if key == "e", onOpenInEditor != nil { openCurrentFrameInEditor(); return true }
            if key == "s" { saveCurrentFrameToFile(); return true }
            if key == "=" || key == "+" { adjustZoom(byMultiplier: 1.15); return true }
            if key == "-" { adjustZoom(byMultiplier: 0.87); return true }
            if key == "0" { setZoomScale(1.0); return true }
        }
        return false
    }
}

/// Manages active live-streaming floating overlays without retaining closed instances.
@MainActor
public final class LivePinManager {
    public static let shared = LivePinManager()

    public private(set) var activeWindows: [LivePinWindow] = []
    public var onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    public var onOpenInEditor: ((CGImage, CGSize, CGFloat) -> Void)?
    public var onWindowsChanged: (() -> Void)?

    public var hasClickThroughWindows: Bool {
        activeWindows.contains(where: \.isClickThrough)
    }

    public init() {}

    /// Creates a live-streaming floating overlay watching `selectionRectInView` on `display`.
    @discardableResult
    public func pinLive(
        initialImage: CGImage,
        display: CapturedDisplay,
        selectionRectInView: CGRect,
        withinScreenVisibleFrame visibleFrame: CGRect? = nil,
        frameRate: Int = LivePinWindow.defaultFrameRate,
        startStream: Bool = true
    ) -> LivePinWindow {
        let logicalSize = selectionRectInView.standardized.size
        let targetVisible = visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let existingCount = PinOverlayManager.shared.activePins.count + activeWindows.count
        let panelFrame = PinOverlayWindow.defaultTopRightFrame(
            for: logicalSize,
            within: targetVisible,
            existingPinCount: existingCount
        )

        let window = LivePinWindow(
            initialImage: initialImage,
            logicalRegionSize: logicalSize,
            panelFrame: panelFrame,
            onSendToWorkbench: onSendToWorkbench,
            onOpenInEditor: onOpenInEditor
        ) { [weak self] closed in
            self?.activeWindows.removeAll { $0 === closed }
            self?.onWindowsChanged?()
        }
        activeWindows.append(window)
        onWindowsChanged?()
        window.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
        if startStream {
            let otherLiveIDs = Set(activeWindows.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
            window.startLiveStream(
                display: display,
                selectionRectInView: selectionRectInView,
                frameRate: frameRate,
                extraExcludedWindowIDs: otherLiveIDs
            )
        }
        return window
    }

    public func disableAllClickThrough() {
        for win in activeWindows where win.isClickThrough {
            win.setClickThrough(false)
        }
        onWindowsChanged?()
    }

    public func closeAll() {
        let snapshot = activeWindows
        activeWindows.removeAll()
        for win in snapshot {
            win.dismissAndRelease()
        }
        onWindowsChanged?()
    }
}

// MARK: - Live Pin Container UI

@MainActor
private final class LivePinContainerView: NSView {
    private let headerHeight: CGFloat
    private let canSendToWorkbench: Bool
    private let canOpenInEditor: Bool
    private let headerEffectView = NSVisualEffectView()
    private let statusDotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "实时画面 · 空格暂停 · Esc 关")
    private let opacityLabel = NSTextField(labelWithString: "")
    private let pauseButton = NSButton()
    private let copyButton = NSButton()
    private let closeButton = NSButton()
    private let frameCanvasView: LivePinFrameView

    var onTogglePause: (() -> Void)?
    var onCopyRequested: (() -> Void)?
    var onOpenInEditorRequested: (() -> Void)?
    var onSaveRequested: ((ImageExportFormat) -> Void)?
    var onSendToWorkbenchRequested: (() -> Void)?
    var onResetOpacity: (() -> Void)?
    var onResetZoom: (() -> Void)?
    var onToggleClickThrough: (() -> Void)?
    var onCloseRequested: (() -> Void)?
    var onScrollDelta: ((CGFloat, Bool) -> Void)?
    var onMagnify: ((CGFloat) -> Void)?

    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?

    init(
        frame: CGRect,
        image: CGImage,
        headerHeight: CGFloat,
        canSendToWorkbench: Bool,
        canOpenInEditor: Bool
    ) {
        self.headerHeight = headerHeight
        self.canSendToWorkbench = canSendToWorkbench
        self.canOpenInEditor = canOpenInEditor
        self.frameCanvasView = LivePinFrameView(
            frame: CGRect(x: 0, y: 0, width: frame.width, height: max(1, frame.height - headerHeight)),
            image: image
        )
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
        layer?.borderWidth = 0.75

        frameCanvasView.autoresizingMask = [.width, .height]
        addSubview(frameCanvasView)
        setupHeaderBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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

        let hairline = NSView(frame: CGRect(x: 0, y: 0, width: bounds.width, height: 0.5))
        hairline.autoresizingMask = [.width, .maxYMargin]
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = NSColor.separatorColor.cgColor
        headerEffectView.addSubview(hairline)

        statusDotView.frame = CGRect(x: 10, y: (headerHeight - 7) / 2.0, width: 7, height: 7)
        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = 3.5
        statusDotView.layer?.backgroundColor = NSColor.systemGreen.cgColor
        headerEffectView.addSubview(statusDotView)

        titleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        titleLabel.textColor = AppTheme.textSecondaryNSColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = CGRect(
            x: 22,
            y: (headerHeight - 14) / 2.0,
            width: max(40, bounds.width - 118),
            height: 14
        )
        titleLabel.autoresizingMask = [.width]
        headerEffectView.addSubview(titleLabel)

        opacityLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        opacityLabel.textColor = AppTheme.textTertiaryNSColor
        opacityLabel.alignment = .right
        opacityLabel.frame = CGRect(x: bounds.width - 104, y: (headerHeight - 14) / 2.0, width: 34, height: 14)
        opacityLabel.autoresizingMask = [.minXMargin]
        headerEffectView.addSubview(opacityLabel)

        configureButton(pauseButton, symbol: "pause.fill", tooltip: "暂停 / 恢复实时刷新 (Space)", action: #selector(handleTogglePause))
        pauseButton.frame = CGRect(x: bounds.width - 66, y: (headerHeight - 18) / 2.0, width: 18, height: 18)
        pauseButton.autoresizingMask = [.minXMargin]
        headerEffectView.addSubview(pauseButton)

        configureButton(copyButton, symbol: "doc.on.doc", tooltip: "定格复制当前画面 (⌘C)", action: #selector(handleCopy))
        copyButton.frame = CGRect(x: bounds.width - 45, y: (headerHeight - 18) / 2.0, width: 18, height: 18)
        copyButton.autoresizingMask = [.minXMargin]
        headerEffectView.addSubview(copyButton)

        configureButton(closeButton, symbol: "xmark", tooltip: "关闭实时悬浮窗 (Esc)", action: #selector(handleClose))
        closeButton.frame = CGRect(x: bounds.width - 24, y: (headerHeight - 18) / 2.0, width: 18, height: 18)
        closeButton.autoresizingMask = [.minXMargin]
        headerEffectView.addSubview(closeButton)

        addSubview(headerEffectView)
    }

    private func configureButton(_ button: NSButton, symbol: String, tooltip: String, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.contentTintColor = AppTheme.textSecondaryNSColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
    }

    func updateImage(_ image: CGImage) {
        frameCanvasView.updateImage(image)
    }

    func updatePausedState(_ paused: Bool) {
        statusDotView.layer?.backgroundColor = (paused ? NSColor.systemOrange : NSColor.systemGreen).cgColor
        titleLabel.stringValue = paused ? "已暂停 · 空格恢复 · Esc 关" : "实时画面 · 空格暂停 · Esc 关"
        pauseButton.image = NSImage(
            systemSymbolName: paused ? "play.fill" : "pause.fill",
            accessibilityDescription: paused ? "恢复实时刷新" : "暂停实时刷新"
        )
    }

    func updateOpacityPercent(_ percent: Int) {
        opacityLabel.stringValue = percent < 100 ? "\(percent)%" : ""
    }

    func clear() {
        frameCanvasView.clear()
    }

    override func scrollWheel(with event: NSEvent) {
        onScrollDelta?(event.scrollingDeltaY, event.modifierFlags.contains(.option))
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
              let startOrigin = dragStartWindowOrigin else { return }
        let now = NSEvent.mouseLocation
        let proposed = CGRect(
            x: startOrigin.x + (now.x - startMouse.x),
            y: startOrigin.y + (now.y - startMouse.y),
            width: window.frame.width,
            height: window.frame.height
        )
        let screenFrames = NSScreen.screens.map(\.frame)
        let clamped = screenFrames.isEmpty ? proposed : PinOverlayWindow.clampedFrame(proposed, within: screenFrames)
        window.setFrameOrigin(clamped.origin)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
        NSCursor.arrow.set()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let pauseItem = NSMenuItem(title: "暂停 / 恢复刷新 (Space)", action: #selector(handleTogglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let copyItem = NSMenuItem(title: "定格复制当前画面 (⌘C)", action: #selector(handleCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        if canOpenInEditor {
            let editItem = NSMenuItem(title: "定格并在标注窗口打开 (⌘E)", action: #selector(handleOpenInEditor), keyEquivalent: "")
            editItem.target = self
            menu.addItem(editItem)
        }

        let saveParentItem = NSMenuItem(title: "定格另存为图片", action: nil, keyEquivalent: "")
        let saveSubmenu = NSMenu()
        for format in ImageExportFormat.allCases {
            let item = NSMenuItem(title: "另存为 \(format.displayTitle)…", action: #selector(handleSaveFormat(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = format.rawValue
            saveSubmenu.addItem(item)
        }
        saveParentItem.submenu = saveSubmenu
        menu.addItem(saveParentItem)

        if canSendToWorkbench {
            let wbItem = NSMenuItem(title: "定格发送到工作台", action: #selector(handleSendToWorkbench), keyEquivalent: "")
            wbItem.target = self
            menu.addItem(wbItem)
        }

        menu.addItem(.separator())

        let resetZoom = NSMenuItem(title: "恢复 100% 尺寸 (⌘0)", action: #selector(handleResetZoom), keyEquivalent: "")
        resetZoom.target = self
        menu.addItem(resetZoom)

        let resetOpacity = NSMenuItem(title: "恢复 100% 不透明度", action: #selector(handleResetOpacity), keyEquivalent: "")
        resetOpacity.target = self
        menu.addItem(resetOpacity)

        let clickThrough = NSMenuItem(title: "锁定鼠标穿透（菜单栏可解除）", action: #selector(handleToggleClickThrough), keyEquivalent: "")
        clickThrough.target = self
        menu.addItem(clickThrough)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭实时悬浮窗 (Esc)", action: #selector(handleClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    @objc private func handleTogglePause() { onTogglePause?() }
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
private final class LivePinFrameView: NSView {
    private var image: CGImage?

    init(frame: CGRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateImage(_ next: CGImage) {
        image = next
        needsDisplay = true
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
