import AppKit
import Observation

/// Thread-safe non-blocking frame gate preventing unbounded scroll frame backlog in RAM
/// and throttling HUD thumbnail refreshes to ~6 Hz.
private final class ScrollFrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var lastPreviewTimestamp: CFAbsoluteTime = 0
    private let previewInterval: CFAbsoluteTime = 0.16

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }

    func shouldGeneratePreview(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if now - lastPreviewTimestamp >= previewInterval {
            lastPreviewTimestamp = now
            return true
        }
        return false
    }
}

/// Master state machine coordinating freeze-frame capture, multi-display overlays,
/// pluggable tool reconciliation, async plugin cancellation, and zero-trace clipboard output.
@MainActor
@Observable
public final class CaptureSessionCoordinator {
    public enum SessionState: Equatable, Sendable {
        case idle
        case capturing
        case selecting
        case scrolling
    }

    public private(set) var state: SessionState = .idle
    public var activeTool: ActiveTool = .pointer
    public var activeColor: AnnotationColorPreset
    public var activeStrokeWidth: StrokeWidthPreset
    public var activeFontSize: CGFloat
    public var activeTextStyle: TextAnnotationStyle
    public private(set) var activePluginFeatures: Set<PluggableFeature> = []
    public private(set) var lastErrorMessage: String?
    public private(set) var pendingDelayedCaptureSecondsRemaining: Int?

    /// Invoked right before screen freeze starts (e.g. to temporarily hide the Workbench window).
    public var onBeforeCaptureSession: (() -> Void)?

    /// Optional provider returning window IDs that must be hardware-excluded by ScreenCaptureKit
    /// during the upcoming screen freeze (e.g. an auto-hidden Workbench window & attached popovers).
    public var onCollectExcludedWindowIDs: (() -> Set<CGWindowID>)?

    /// Invoked after a capture session finishes or cancels (e.g. to restore the Workbench window).
    public var onAfterCaptureSession: (() -> Void)?

    /// Invoked whenever a regular area capture succeeds and copies to clipboard.
    public var onAreaCaptureSucceeded: ((CGImage, CGSize, CGFloat) -> Void)?

    /// Invoked when the user explicitly sends an image (e.g. long capture) to the Workbench.
    public var onSendToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?

    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager
    private var overlayWindows: [SelectionOverlayWindow] = []
    private weak var activeOverlayWindow: SelectionOverlayWindow?
    private var previousFrontmostApp: NSRunningApplication?

    /// Monotonically incremented on every session start/cancel to discard stale async task results.
    private var sessionGeneration: UInt64 = 0
    private var activeSessionTasks: [Task<Void, Never>] = []
    private var delayedCaptureTask: Task<Void, Never>?

    // Lazily allocated ONLY when `capture.scroll` module is enabled and triggered
    private var scrollStitcher: ScrollStitcher?
    private var regionStreamService: RegionStreamService?
    private var scrollHUDPanel: ScrollCaptureHUDPanel?
    private var longImageEditorWindow: LongImageEditorWindow?
    private let stitchQueue = DispatchQueue(label: "com.furlr.scroll-stitcher", qos: .userInitiated)
    private var scrollDisplayScaleFactor: CGFloat = 2.0

    public init(registry: FeatureRegistry, hotkeyManager: HotkeyManager) {
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.activeColor = registry.defaultColor
        self.activeStrokeWidth = registry.defaultStrokeWidth
        self.activeFontSize = registry.defaultFontSize
        self.activeTextStyle = registry.defaultTextStyle

        self.registry.onFeaturesChanged = { [weak self] in
            self?.handleFeaturesChanged()
        }
    }

    /// Starts a self-timer countdown (defaulting to `registry.delayedCaptureSeconds`) and freezes
    /// the screen right after dismissing the countdown HUD with zero fade animation.
    public func beginDelayedCaptureSession(delaySeconds: Int? = nil) {
        if delaySeconds == nil, delayedCaptureTask != nil {
            cancelDelayedCapture()
            return
        }
        cancelDelayedCapture()
        if state != .idle {
            cancelSession(restorePreviousApp: false)
        }

        let totalSeconds = min(max(delaySeconds ?? registry.delayedCaptureSeconds, 1), 15)
        let screenFrame = activeMouseScreenVisibleFrame()
        pendingDelayedCaptureSecondsRemaining = totalSeconds
        DelayedCaptureCountdownHUD.shared.show(
            secondsRemaining: totalSeconds,
            onScreen: screenFrame
        ) { [weak self] in
            self?.cancelDelayedCapture()
        }

        delayedCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var remaining = totalSeconds
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                remaining -= 1
                if remaining > 0 {
                    self.pendingDelayedCaptureSecondsRemaining = remaining
                    DelayedCaptureCountdownHUD.shared.show(
                        secondsRemaining: remaining,
                        onScreen: screenFrame
                    ) { [weak self] in
                        self?.cancelDelayedCapture()
                    }
                }
            }

            self.pendingDelayedCaptureSecondsRemaining = nil
            self.delayedCaptureTask = nil
            DelayedCaptureCountdownHUD.shared.dismissImmediately()
            // Wait ~45ms so WindowServer completely flushes the dismissed HUD before freezing displays
            try? await Task.sleep(nanoseconds: 45_000_000)
            guard !Task.isCancelled else { return }
            self.beginCaptureSession()
        }
    }

    /// Cancels any active self-timer countdown immediately without triggering a capture.
    public func cancelDelayedCapture() {
        delayedCaptureTask?.cancel()
        delayedCaptureTask = nil
        pendingDelayedCaptureSecondsRemaining = nil
        DelayedCaptureCountdownHUD.shared.dismissImmediately()
    }

    public func beginCaptureSession() {
        if delayedCaptureTask != nil {
            cancelDelayedCapture()
        }
        guard state == .idle else {
            cancelSession()
            return
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        cancelActiveTasks()

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontmostApp = frontmost
        } else {
            previousFrontmostApp = nil
        }

        var excludedWindowIDs: Set<CGWindowID> = []
        if let id = FloatingHoverTooltipManager.shared.activeWindowID {
            excludedWindowIDs.insert(id)
        }
        if let id = HoverSaveFormatMenuManager.shared.activeWindowID {
            excludedWindowIDs.insert(id)
        }
        if let id = FeedbackToastHUD.shared.activeWindowID {
            excludedWindowIDs.insert(id)
        }
        if let id = DelayedCaptureCountdownHUD.shared.activeWindowID {
            excludedWindowIDs.insert(id)
        }
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        FeedbackToastHUD.shared.dismissImmediately()
        DelayedCaptureCountdownHUD.shared.dismissImmediately()

        onBeforeCaptureSession?()
        if let extraExcluded = onCollectExcludedWindowIDs?() {
            excludedWindowIDs.formUnion(extraExcluded)
        }

        state = .capturing
        lastErrorMessage = nil
        activeTool = .pointer
        activeColor = registry.defaultColor
        activeStrokeWidth = registry.defaultStrokeWidth
        activeFontSize = registry.defaultFontSize
        activeTextStyle = registry.defaultTextStyle
        activePluginFeatures = []
        hotkeyManager.setSuspended(true, reason: .captureSessionActive)

        let capturedExcludedWindowIDs = excludedWindowIDs
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let displays = try await ScreenSnapshotService.captureAllDisplays(
                    excludingWindowNumbers: capturedExcludedWindowIDs
                )
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.presentOverlays(for: displays, generation: generation)
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.lastErrorMessage = error.localizedDescription
                self.cancelSession()
                if case ScreenSnapshotError.permissionDenied = error {
                    self.presentPermissionAlert()
                } else {
                    FeedbackToastHUD.shared.show(
                        message: error.localizedDescription,
                        symbol: "exclamationmark.triangle",
                        duration: 2.4
                    )
                }
            }
        }
        activeSessionTasks.append(task)
    }

    public func cancelSession(restorePreviousApp: Bool = true) {
        cancelDelayedCapture()
        sessionGeneration &+= 1
        cancelActiveTasks()
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        stopScrollCaptureResources()
        tearDownOverlays()
        activePluginFeatures = []
        activeTool = .pointer
        state = .idle
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        hotkeyManager.setSuspended(false, reason: .captureSessionActive)
        onAfterCaptureSession?()
        let appToRestore = previousFrontmostApp
        previousFrontmostApp = nil
        if restorePreviousApp, let appToRestore, !appToRestore.isTerminated {
            appToRestore.activate()
        }
    }

    /// Currently open standalone annotation editor window (long screenshot, clipboard image, or pinned image).
    public var activeImageEditorWindow: LongImageEditorWindow? {
        longImageEditorWindow
    }

    /// Reads the current system clipboard image directly into the standalone annotation editor
    /// (with full annotation tools, OCR, Smart Redact, Table Extract, Subject Lift, Backdrop, and Pin).
    @discardableResult
    public func openClipboardImageForAnnotation(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let clip = ClipboardImageReader.readImage(from: pasteboard) else {
            FeedbackToastHUD.shared.show(
                message: "剪贴板中没有可用图片",
                symbol: "doc.on.clipboard",
                onScreen: activeMouseScreenVisibleFrame(),
                duration: 1.6
            )
            return false
        }
        return openImageForAnnotation(
            clip.image,
            logicalSize: clip.logicalSize,
            scaleFactor: clip.scaleFactor,
            sourceKind: .clipboardImage(filename: clip.sourceFilename)
        )
    }

    /// Opens an in-memory `CGImage` directly inside the standalone annotation editor window.
    @discardableResult
    public func openImageForAnnotation(
        _ image: CGImage,
        logicalSize: CGSize,
        scaleFactor: CGFloat,
        sourceKind: ImageEditorSourceKind = .pinnedImage
    ) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        if state != .idle {
            cancelSession(restorePreviousApp: false)
        }
        longImageEditorWindow?.closeAndRelease()
        let saveToWorkbenchCallback = onAreaCaptureSucceeded ?? onSendToWorkbench
        let resolvedScale: CGFloat
        if scaleFactor >= 1.0 {
            resolvedScale = scaleFactor
        } else if logicalSize.width > 0 {
            resolvedScale = max(1.0, CGFloat(image.width) / logicalSize.width)
        } else {
            resolvedScale = 1.0
        }
        let editor = LongImageEditorWindow(
            stitchedImage: image,
            scaleFactor: resolvedScale,
            registry: registry,
            hotkeyManager: hotkeyManager,
            sourceKind: sourceKind,
            onConfirmSaveToWorkbench: saveToWorkbenchCallback,
            onFinished: { [weak self] in
                self?.longImageEditorWindow = nil
            }
        )
        longImageEditorWindow = editor
        editor.presentAndFocus()
        return true
    }

    /// Reads the current system clipboard image and immediately pins it as an always-on-top floating overlay.
    @discardableResult
    public func pinClipboardImage(
        from pasteboard: NSPasteboard = .general,
        pinManager: PinOverlayManager = .shared
    ) -> Bool {
        guard let clip = ClipboardImageReader.readImage(from: pasteboard) else {
            FeedbackToastHUD.shared.show(
                message: "剪贴板中没有可用图片",
                symbol: "doc.on.clipboard",
                onScreen: activeMouseScreenVisibleFrame(),
                duration: 1.6
            )
            return false
        }
        if state != .idle {
            cancelSession(restorePreviousApp: false)
        }
        pinManager.pin(
            image: clip.image,
            logicalImageSize: clip.logicalSize,
            withinScreenVisibleFrame: activeMouseScreenVisibleFrame()
        )
        return true
    }

    private func activeMouseScreenVisibleFrame() -> CGRect {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// Full teardown invoked on application termination (also closes standalone image editor window).
    public func tearDownAllTransientWindows() {
        cancelSession()
        longImageEditorWindow?.closeAndRelease()
        longImageEditorWindow = nil
    }

    public func confirmSelection() {
        guard let window = activeOverlayWindow,
              let rect = window.selectionView.selectionRect,
              rect.width >= SelectionGeometry.minimumSelectionSide,
              rect.height >= SelectionGeometry.minimumSelectionSide else {
            cancelSession()
            return
        }

        window.annotationCanvas.commitActiveTextEditorIfNeeded()

        let generation = sessionGeneration
        let items = window.annotationCanvas.document.items
        let scaleFactor = window.display.scaleFactor
        let screenFrame = window.display.screenFrame
        let applyBackdrop = registry.isEnabled(.backdrop) && activePluginFeatures.contains(.backdrop)
        let backdropPreset = registry.backdropPreset
        let applyWatermark = registry.isEnabled(.watermark) && activePluginFeatures.contains(.watermark)
        let watermarkConfig = registry.watermarkConfig

        // Shadowless single-window capture path (`plugin.backdrop` + magnetically snapped window)
        if registry.isEnabled(.backdrop), let snappedID = window.selectionView.snappedWindowID {
            let sourceImage = window.display.image
            let viewSize = window.selectionView.bounds.size
            let mosaicCache = window.annotationCanvas.mosaicCache
            let task = Task { [weak self] in
                guard let self else { return }
                var baseImage: CGImage?
                if let shadowless = try? await BackdropPlugin.captureWindowWithoutShadow(
                    windowID: snappedID,
                    scaleFactor: scaleFactor
                ) {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    let shiftedItems = items.map { $0.translated(by: CGSize(width: -rect.minX, height: -rect.minY)) }
                    let logicalSize = CGSize(
                        width: CGFloat(shadowless.width) / max(1.0, scaleFactor),
                        height: CGFloat(shadowless.height) / max(1.0, scaleFactor)
                    )
                    baseImage = CompositeRenderer.renderFullImage(
                        source: shadowless,
                        logicalSize: logicalSize,
                        items: shiftedItems,
                        mosaicCache: nil,
                        mosaicStyle: self.registry.mosaicStyle
                    )
                } else {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    baseImage = CompositeRenderer.renderCropped(
                        source: sourceImage,
                        viewSize: viewSize,
                        selectionRectInView: rect,
                        items: items,
                        mosaicCache: mosaicCache,
                        mosaicStyle: self.registry.mosaicStyle
                    )
                }

                guard !Task.isCancelled, self.sessionGeneration == generation, var output = baseImage else {
                    if self.sessionGeneration == generation {
                        self.cancelSession()
                    }
                    return
                }

                if applyWatermark, let stamped = WatermarkPlugin.applyWatermark(
                    to: output,
                    scaleFactor: scaleFactor,
                    config: watermarkConfig
                ) {
                    output = stamped
                }

                var pointSize = CGSize(
                    width: CGFloat(output.width) / max(1.0, scaleFactor),
                    height: CGFloat(output.height) / max(1.0, scaleFactor)
                )
                if applyBackdrop {
                    let padding: CGFloat = 28
                    if let framed = BackdropPlugin.composeBackdrop(
                        around: output,
                        preset: backdropPreset,
                        paddingPoints: padding,
                        cornerRadiusPoints: 12,
                        scaleFactor: scaleFactor
                    ) {
                        output = framed
                        pointSize = CGSize(width: pointSize.width + padding * 2, height: pointSize.height + padding * 2)
                    }
                }

                let copied = ClipboardWriter.writeImage(output, pointSize: pointSize)
                let workbenchEnabled = self.registry.isEnabled(.workbench)
                if copied, workbenchEnabled {
                    self.onAreaCaptureSucceeded?(output, pointSize, scaleFactor)
                }
                self.cancelSession()
                if copied {
                    let message = workbenchEnabled ? "已复制到剪贴板并存入工作台" : "已复制到剪贴板"
                    FeedbackToastHUD.shared.show(message: message, onScreen: screenFrame)
                }
            }
            activeSessionTasks.append(task)
            return
        }

        // Standard instant in-memory Retina crop & composite path
        guard var rendered = CompositeRenderer.renderCropped(
            source: window.display.image,
            viewSize: window.selectionView.bounds.size,
            selectionRectInView: rect,
            items: items,
            mosaicCache: window.annotationCanvas.mosaicCache,
            mosaicStyle: registry.mosaicStyle
        ) else {
            cancelSession()
            return
        }

        if applyWatermark, let stamped = WatermarkPlugin.applyWatermark(
            to: rendered,
            scaleFactor: scaleFactor,
            config: watermarkConfig
        ) {
            rendered = stamped
        }

        var outputPointSize = rect.size
        if applyBackdrop {
            let padding: CGFloat = 28
            if let framed = BackdropPlugin.composeBackdrop(
                around: rendered,
                preset: backdropPreset,
                paddingPoints: padding,
                cornerRadiusPoints: 12,
                scaleFactor: scaleFactor
            ) {
                rendered = framed
                outputPointSize = CGSize(
                    width: rect.width + padding * 2,
                    height: rect.height + padding * 2
                )
            }
        }

        let copied = ClipboardWriter.writeImage(rendered, pointSize: outputPointSize)
        let workbenchEnabled = registry.isEnabled(.workbench)
        if copied, workbenchEnabled {
            onAreaCaptureSucceeded?(rendered, outputPointSize, scaleFactor)
        }
        cancelSession()
        if copied {
            let message = workbenchEnabled ? "已复制到剪贴板并存入工作台" : "已复制到剪贴板"
            FeedbackToastHUD.shared.show(message: message, onScreen: screenFrame)
        }
    }

    /// Explicitly exports the current selection (with annotations, watermark & backdrop) to PNG / JPG / JPEG via NSSavePanel.
    public func saveSelectionToFile(format: ImageExportFormat = .png) {
        guard let window = activeOverlayWindow,
              let rect = window.selectionView.selectionRect,
              rect.width >= SelectionGeometry.minimumSelectionSide,
              rect.height >= SelectionGeometry.minimumSelectionSide else {
            return
        }

        window.annotationCanvas.commitActiveTextEditorIfNeeded()
        let items = window.annotationCanvas.document.items
        let scaleFactor = window.display.scaleFactor
        let screenFrame = window.display.screenFrame
        let applyBackdrop = registry.isEnabled(.backdrop) && activePluginFeatures.contains(.backdrop)
        let backdropPreset = registry.backdropPreset
        let applyWatermark = registry.isEnabled(.watermark) && activePluginFeatures.contains(.watermark)
        let watermarkConfig = registry.watermarkConfig

        guard var rendered = CompositeRenderer.renderCropped(
            source: window.display.image,
            viewSize: window.selectionView.bounds.size,
            selectionRectInView: rect,
            items: items,
            mosaicCache: window.annotationCanvas.mosaicCache,
            mosaicStyle: registry.mosaicStyle
        ) else {
            return
        }

        if applyWatermark, let stamped = WatermarkPlugin.applyWatermark(
            to: rendered,
            scaleFactor: scaleFactor,
            config: watermarkConfig
        ) {
            rendered = stamped
        }

        var outputPointSize = rect.size
        if applyBackdrop {
            let padding: CGFloat = 28
            if let framed = BackdropPlugin.composeBackdrop(
                around: rendered,
                preset: backdropPreset,
                paddingPoints: padding,
                cornerRadiusPoints: 12,
                scaleFactor: scaleFactor
            ) {
                rendered = framed
                outputPointSize = CGSize(width: rect.width + padding * 2, height: rect.height + padding * 2)
            }
        }

        cancelSession(restorePreviousApp: false)
        if ClipboardWriter.saveImageWithPanel(rendered, pointSize: outputPointSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存 \(format.displayTitle) 文件", onScreen: screenFrame)
        }
    }

    /// Reconciles active tool, default styles, open overlays, and standalone long-image editor
    /// whenever settings toggles or default styles change mid-session.
    public func handleFeaturesChanged() {
        if state == .scrolling && !registry.isScrollCaptureEnabled {
            cancelSession()
            return
        }
        activeTool = registry.reconciledTool(for: activeTool)
        activePluginFeatures = activePluginFeatures.filter { registry.isEnabled($0) }
        for window in overlayWindows {
            if !registry.isEnabled(.inspector) {
                window.selectionView.inspectorEngine = nil
            }
            if !registry.isEnabled(.backdrop) {
                window.selectionView.snapWindowCandidates = []
            }
            window.selectionView.needsDisplay = true
            window.annotationCanvas.needsDisplay = true
        }
        syncStyleToOverlays()
        refreshActiveToolbar()
        longImageEditorWindow?.syncWithRegistry()
    }

    /// Dispatches single-key shortcut through `FeatureRegistry` so disabled modules never trigger.
    public func handleShortcutKey(_ key: String) -> Bool {
        if activeOverlayWindow?.annotationCanvas.isEditingText == true {
            return false
        }
        guard let feature = registry.feature(forShortcut: key) else {
            return false
        }
        if feature.isAnnotationTool {
            let next: ActiveTool = (activeTool == .feature(feature)) ? .pointer : .feature(feature)
            selectTool(next)
            return true
        }
        if feature == .scrollCapture {
            beginScrollCapture()
            return true
        }
        if feature.isToolbarActionPlugin {
            triggerActionPlugin(feature)
            return true
        }
        return false
    }

    // MARK: - Pluggable Extension & AI Action Dispatch (M5 / M6)

    public func triggerActionPlugin(_ plugin: PluggableFeature) {
        guard registry.isEnabled(plugin), let window = activeOverlayWindow else { return }

        switch plugin {
        case .ocr:
            runOCRPlugin(on: window)
        case .pin:
            runPinPlugin(on: window)
        case .livePin:
            runLivePinPlugin(on: window)
        case .smartRedact:
            runSmartRedactPlugin(on: window)
        case .inspector:
            toggleInspectorPlugin(on: window)
        case .backdrop:
            toggleBackdropPlugin(on: window)
        case .watermark:
            toggleWatermarkPlugin(on: window)
        case .tableExtract:
            runTableExtractPlugin(on: window)
        case .subjectLift:
            runSubjectLiftPlugin(on: window)
        default:
            break
        }
    }

    // MARK: - M6 Native AI Vision Plugins

    private func runTableExtractPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect else {
            return
        }
        let screenFrame = window.display.screenFrame
        let anchor = selectionGlobalFrame(for: window, rect: rect)

        guard rect.width >= 24, rect.height >= 24,
              let cropped = ClipboardWriter.cropImage(
                window.display.image,
                selectionRectInView: rect,
                viewSize: window.selectionView.bounds.size
              ) else {
            FeedbackToastHUD.shared.show(
                message: "当前选区过小，不支持表格提取",
                symbol: "info.circle.fill",
                onScreen: screenFrame,
                anchorRect: anchor,
                duration: 2.2
            )
            return
        }

        let generation = sessionGeneration
        FeedbackToastHUD.shared.show(
            message: "正在识别选区内的表格结构…",
            symbol: PluggableFeature.tableExtract.symbolName,
            onScreen: screenFrame,
            anchorRect: anchor,
            duration: 1.0
        )

        let task = Task { [weak self, weak window] in
            do {
                let table = try await TableExtractPlugin.extractTable(from: cropped)
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                let liveAnchor = window.flatMap { self.selectionGlobalFrame(for: $0) } ?? anchor
                if let table, table.isValidTable {
                    ClipboardWriter.writeTable(
                        tsv: table.tsv,
                        markdown: table.markdown,
                        html: table.html,
                        preferMarkdownAsPlainText: true
                    )
                    self.cancelSession()
                    FeedbackToastHUD.shared.show(
                        message: "已提取 \(table.rowCount)×\(table.columnCount) 表格并复制",
                        symbol: PluggableFeature.tableExtract.symbolName,
                        onScreen: screenFrame
                    )
                } else {
                    FeedbackToastHUD.shared.show(
                        message: "当前选区未识别到支持的表格结构",
                        symbol: "info.circle.fill",
                        onScreen: screenFrame,
                        anchorRect: liveAnchor,
                        duration: 2.4
                    )
                }
            } catch {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                let liveAnchor = window.flatMap { self.selectionGlobalFrame(for: $0) } ?? anchor
                FeedbackToastHUD.shared.show(
                    message: "当前选区不支持表格提取：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: liveAnchor,
                    duration: 2.5
                )
            }
        }
        activeSessionTasks.append(task)
    }

    private func runSubjectLiftPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect,
              let cropped = ClipboardWriter.cropImage(
                window.display.image,
                selectionRectInView: rect,
                viewSize: window.selectionView.bounds.size
              ) else {
            return
        }
        let generation = sessionGeneration
        let scale = window.display.scaleFactor
        let screenFrame = window.display.screenFrame
        let anchor = selectionGlobalFrame(for: window, rect: rect)
        let task = Task { [weak self] in
            do {
                let lifted = try await SubjectLiftPlugin.liftSubject(from: cropped)
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                let pointSize = CGSize(
                    width: CGFloat(lifted.width) / max(1.0, scale),
                    height: CGFloat(lifted.height) / max(1.0, scale)
                )
                ClipboardWriter.writeImage(lifted, pointSize: pointSize)
                self.cancelSession()
                FeedbackToastHUD.shared.show(
                    message: "已抠出透明主体贴纸并复制",
                    symbol: PluggableFeature.subjectLift.symbolName,
                    onScreen: screenFrame
                )
            } catch {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                FeedbackToastHUD.shared.show(
                    message: error.localizedDescription,
                    symbol: "exclamationmark.circle",
                    onScreen: screenFrame,
                    anchorRect: anchor
                )
            }
        }
        activeSessionTasks.append(task)
    }

    // MARK: - M5 Extension Plugins

    private func runOCRPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect,
              let cropped = ClipboardWriter.cropImage(
                window.display.image,
                selectionRectInView: rect,
                viewSize: window.selectionView.bounds.size
              ) else {
            return
        }
        let generation = sessionGeneration
        let screenFrame = window.display.screenFrame
        let anchor = selectionGlobalFrame(for: window, rect: rect)
        let task = Task { [weak self] in
            do {
                let result = try await OCRBarcodePlugin.recognize(in: cropped)
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                if let text = result.preferredClipboardText {
                    ClipboardWriter.writeText(text)
                    self.cancelSession()
                    let detectedURL = result.detectedURL
                    FeedbackToastHUD.shared.show(
                        message: result.toastSummary,
                        symbol: result.toastSymbolName,
                        onScreen: screenFrame,
                        actionTitle: detectedURL != nil ? "打开链接" : "查看全文",
                        onAction: {
                            if let url = detectedURL {
                                NSWorkspace.shared.open(url)
                            } else {
                                OCRTextPreviewWindowController.shared.present(text: text, detectedURL: nil)
                            }
                        }
                    )
                } else {
                    FeedbackToastHUD.shared.show(
                        message: result.toastSummary,
                        symbol: "exclamationmark.circle",
                        onScreen: screenFrame,
                        anchorRect: anchor
                    )
                }
            } catch {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                FeedbackToastHUD.shared.show(
                    message: "识别失败：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: anchor
                )
            }
        }
        activeSessionTasks.append(task)
    }

    private func runPinPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect else { return }
        window.annotationCanvas.commitActiveTextEditorIfNeeded()

        let generation = sessionGeneration
        let items = window.annotationCanvas.document.items
        let scaleFactor = window.display.scaleFactor
        let applyBackdrop = registry.isEnabled(.backdrop) && activePluginFeatures.contains(.backdrop)
        let backdropPreset = registry.backdropPreset
        let applyWatermark = registry.isEnabled(.watermark) && activePluginFeatures.contains(.watermark)
        let watermarkConfig = registry.watermarkConfig
        let targetVisibleFrame = visibleFrame(for: window.display)

        // Support shadowless snapped window pin when `plugin.backdrop` snapped a window
        if registry.isEnabled(.backdrop), let snappedID = window.selectionView.snappedWindowID {
            let sourceImage = window.display.image
            let viewSize = window.selectionView.bounds.size
            let mosaicCache = window.annotationCanvas.mosaicCache
            let task = Task { [weak self] in
                guard let self else { return }
                var baseImage: CGImage?
                if let shadowless = try? await BackdropPlugin.captureWindowWithoutShadow(
                    windowID: snappedID,
                    scaleFactor: scaleFactor
                ) {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    let shifted = items.map { $0.translated(by: CGSize(width: -rect.minX, height: -rect.minY)) }
                    let logicalSize = CGSize(
                        width: CGFloat(shadowless.width) / max(1.0, scaleFactor),
                        height: CGFloat(shadowless.height) / max(1.0, scaleFactor)
                    )
                    baseImage = CompositeRenderer.renderFullImage(
                        source: shadowless,
                        logicalSize: logicalSize,
                        items: shifted,
                        mosaicCache: nil,
                        mosaicStyle: self.registry.mosaicStyle
                    )
                } else {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    baseImage = CompositeRenderer.renderCropped(
                        source: sourceImage,
                        viewSize: viewSize,
                        selectionRectInView: rect,
                        items: items,
                        mosaicCache: mosaicCache,
                        mosaicStyle: self.registry.mosaicStyle
                    )
                }

                guard !Task.isCancelled, self.sessionGeneration == generation, var rendered = baseImage else { return }
                if applyWatermark, let stamped = WatermarkPlugin.applyWatermark(
                    to: rendered,
                    scaleFactor: scaleFactor,
                    config: watermarkConfig
                ) {
                    rendered = stamped
                }
                var logicalSize = CGSize(
                    width: CGFloat(rendered.width) / max(1.0, scaleFactor),
                    height: CGFloat(rendered.height) / max(1.0, scaleFactor)
                )
                if applyBackdrop {
                    let padding: CGFloat = 28
                    if let framed = BackdropPlugin.composeBackdrop(
                        around: rendered,
                        preset: backdropPreset,
                        paddingPoints: padding,
                        cornerRadiusPoints: 12,
                        scaleFactor: scaleFactor
                    ) {
                        rendered = framed
                        logicalSize = CGSize(width: logicalSize.width + padding * 2, height: logicalSize.height + padding * 2)
                    }
                }
                self.cancelSession(restorePreviousApp: false)
                PinOverlayManager.shared.pin(
                    image: rendered,
                    logicalImageSize: logicalSize,
                    withinScreenVisibleFrame: targetVisibleFrame
                )
            }
            activeSessionTasks.append(task)
            return
        }

        guard var rendered = CompositeRenderer.renderCropped(
            source: window.display.image,
            viewSize: window.selectionView.bounds.size,
            selectionRectInView: rect,
            items: items,
            mosaicCache: window.annotationCanvas.mosaicCache,
            mosaicStyle: registry.mosaicStyle
        ) else {
            return
        }

        if applyWatermark, let stamped = WatermarkPlugin.applyWatermark(
            to: rendered,
            scaleFactor: scaleFactor,
            config: watermarkConfig
        ) {
            rendered = stamped
        }

        var pinLogicalSize = rect.size
        if applyBackdrop {
            let padding: CGFloat = 28
            if let framed = BackdropPlugin.composeBackdrop(
                around: rendered,
                preset: backdropPreset,
                paddingPoints: padding,
                cornerRadiusPoints: 12,
                scaleFactor: scaleFactor
            ) {
                rendered = framed
                pinLogicalSize = CGSize(width: rect.width + padding * 2, height: rect.height + padding * 2)
            }
        }

        cancelSession(restorePreviousApp: false)
        PinOverlayManager.shared.pin(
            image: rendered,
            logicalImageSize: pinLogicalSize,
            withinScreenVisibleFrame: targetVisibleFrame
        )
    }

    private func runLivePinPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect,
              rect.width >= 24,
              rect.height >= 24,
              let initialCrop = ClipboardWriter.cropImage(
                window.display.image,
                selectionRectInView: rect,
                viewSize: window.selectionView.bounds.size
              ) else {
            return
        }

        let display = window.display
        let targetVisibleFrame = visibleFrame(for: display)
        cancelSession(restorePreviousApp: false)
        LivePinManager.shared.pinLive(
            initialImage: initialCrop,
            display: display,
            selectionRectInView: rect,
            withinScreenVisibleFrame: targetVisibleFrame
        )
    }

    private func selectionGlobalFrame(for window: SelectionOverlayWindow, rect: CGRect? = nil) -> CGRect? {
        guard let activeRect = rect ?? window.selectionView.selectionRect,
              activeRect.width >= 1, activeRect.height >= 1 else {
            return nil
        }
        return CGRect(
            x: window.display.screenFrame.minX + activeRect.minX,
            y: window.display.screenFrame.minY + activeRect.minY,
            width: activeRect.width,
            height: activeRect.height
        )
    }

    private func visibleFrame(for display: CapturedDisplay) -> CGRect {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == display.displayID {
                return screen.visibleFrame
            }
        }
        return display.screenFrame
    }

    private func runSmartRedactPlugin(on window: SelectionOverlayWindow) {
        guard let rect = window.selectionView.selectionRect,
              let cropped = ClipboardWriter.cropImage(
                window.display.image,
                selectionRectInView: rect,
                viewSize: window.selectionView.bounds.size
              ) else {
            return
        }

        let generation = sessionGeneration
        let screenFrame = window.display.screenFrame
        let anchor = selectionGlobalFrame(for: window, rect: rect)
        let pixelScale = registry.mosaicPixelScale
        let includeFaces = registry.smartRedactIncludeFaces
        FeedbackToastHUD.shared.show(
            message: includeFaces ? "正在扫描敏感信息与人脸头像…" : "正在扫描选区内的敏感信息…",
            symbol: PluggableFeature.smartRedact.symbolName,
            onScreen: screenFrame,
            anchorRect: anchor,
            duration: 1.0
        )

        let task = Task { [weak self, weak window] in
            do {
                let result = try await SmartRedactPlugin.generateRedactionResult(
                    in: cropped,
                    selectionRectInView: rect,
                    pixelScale: pixelScale,
                    includeFaces: includeFaces
                )
                guard let self, let window, !Task.isCancelled, self.sessionGeneration == generation else { return }
                let liveAnchor = self.selectionGlobalFrame(for: window, rect: window.selectionView.selectionRect ?? rect)
                let mosaicItems = result.allItems
                if mosaicItems.isEmpty {
                    FeedbackToastHUD.shared.show(
                        message: includeFaces ? "未在选区内识别到敏感信息或人脸头像" : "未在选区内识别到敏感信息",
                        symbol: "info.circle.fill",
                        onScreen: screenFrame,
                        anchorRect: liveAnchor,
                        duration: 2.0
                    )
                } else {
                    window.annotationCanvas.document.appendBatch(mosaicItems)
                    window.annotationCanvas.needsDisplay = true
                    window.selectionView.invalidateSelectionDragHover()
                    window.selectionView.needsDisplay = true
                    self.refreshActiveToolbar()
                    FeedbackToastHUD.shared.show(
                        message: result.toastSummary,
                        symbol: PluggableFeature.smartRedact.symbolName,
                        onScreen: screenFrame,
                        anchorRect: liveAnchor,
                        duration: 2.0
                    )
                }
            } catch {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                FeedbackToastHUD.shared.show(
                    message: "智能脱敏失败：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: anchor,
                    duration: 2.2
                )
            }
        }
        activeSessionTasks.append(task)
    }

    private func toggleInspectorPlugin(on window: SelectionOverlayWindow) {
        if activePluginFeatures.contains(.inspector) {
            activePluginFeatures.remove(.inspector)
            for overlay in overlayWindows {
                overlay.selectionView.inspectorEngine = nil
            }
        } else {
            activePluginFeatures.insert(.inspector)
            for overlay in overlayWindows where overlay !== window {
                overlay.selectionView.inspectorEngine = nil
            }
            window.selectionView.inspectorEngine = PixelInspectorEngine(image: window.display.image)
        }
        refreshActiveToolbar()
    }

    private func toggleBackdropPlugin(on window: SelectionOverlayWindow) {
        if activePluginFeatures.contains(.backdrop) {
            activePluginFeatures.remove(.backdrop)
            for overlay in overlayWindows {
                overlay.selectionView.activeBackdropTitle = nil
            }
        } else {
            activePluginFeatures.insert(.backdrop)
            for overlay in overlayWindows {
                overlay.selectionView.activeBackdropTitle = registry.backdropPreset.title
            }
            FeedbackToastHUD.shared.show(
                message: "已启用「\(registry.backdropPreset.title)」衬底，点击确定输出",
                symbol: PluggableFeature.backdrop.symbolName,
                onScreen: window.display.screenFrame,
                anchorRect: selectionGlobalFrame(for: window)
            )
        }
        refreshActiveToolbar()
    }

    private func toggleWatermarkPlugin(on window: SelectionOverlayWindow) {
        if activePluginFeatures.contains(.watermark) {
            activePluginFeatures.remove(.watermark)
            FeedbackToastHUD.shared.show(
                message: "已关闭本次输出水印",
                symbol: PluggableFeature.watermark.symbolName,
                onScreen: window.display.screenFrame,
                anchorRect: selectionGlobalFrame(for: window),
                duration: 1.4
            )
        } else {
            activePluginFeatures.insert(.watermark)
            let positionTitle = registry.watermarkPosition.title
            FeedbackToastHUD.shared.show(
                message: "已开启「\(positionTitle)」水印，输出时自动叠加",
                symbol: PluggableFeature.watermark.symbolName,
                onScreen: window.display.screenFrame,
                anchorRect: selectionGlobalFrame(for: window),
                duration: 1.6
            )
        }
        refreshActiveToolbar()
    }

    public func selectBackdropPreset(_ preset: BackdropPreset) {
        registry.backdropPreset = preset
        if activePluginFeatures.contains(.backdrop) {
            for overlay in overlayWindows {
                overlay.selectionView.activeBackdropTitle = preset.title
            }
        }
        refreshActiveToolbar()
    }

    // MARK: - Pluggable Manual Vertical Scroll Capture (M3)

    public func beginScrollCapture() {
        guard registry.isScrollCaptureEnabled,
              state == .selecting,
              let window = activeOverlayWindow,
              let selRect = window.selectionView.selectionRect,
              selRect.width >= 24,
              selRect.height >= 24 else {
            return
        }

        let generation = sessionGeneration
        state = .scrolling
        activePluginFeatures.insert(.scrollCapture)
        scrollDisplayScaleFactor = window.display.scaleFactor

        // Crop initial seed frame BEFORE setScrollPassThrough releases the frozen desktop buffer
        let initialCrop = ClipboardWriter.cropImage(
            window.display.image,
            selectionRectInView: selRect,
            viewSize: window.selectionView.bounds.size
        )

        // Hide secondary display overlays and release frozen image memory on active overlay
        for other in overlayWindows where other !== window {
            other.teardown()
        }
        overlayWindows = [window]
        window.setScrollPassThrough(true)

        let globalSelection = CGRect(
            x: window.display.screenFrame.minX + selRect.minX,
            y: window.display.screenFrame.minY + selRect.minY,
            width: selRect.width,
            height: selRect.height
        )

        let includesWorkbenchSave = registry.isEnabled(.workbench) && (onAreaCaptureSucceeded != nil || onSendToWorkbench != nil)
        let hud = ScrollCaptureHUDPanel(
            selectionGlobalFrame: globalSelection,
            screenFrame: window.display.screenFrame,
            includesWorkbenchSave: includesWorkbenchSave,
            onCancel: { [weak self] in
                self?.cancelSession()
            },
            onEdit: { [weak self] in
                self?.finishScrollCapture(openEditor: true)
            },
            onConfirmCopy: { [weak self] in
                self?.finishScrollCapture(openEditor: false)
            }
        )
        hud.orderFrontRegardless()
        self.scrollHUDPanel = hud

        // Restore the underlying target app so wheel/trackpad/keyboard scrolling goes straight to it
        if let appToRestore = previousFrontmostApp, !appToRestore.isTerminated {
            appToRestore.activate()
        }

        // Lazily allocate stitcher & SCStream only now
        let stitcher = ScrollStitcher(
            configuration: ScrollStitcher.Configuration(scaleFactor: window.display.scaleFactor)
        )
        self.scrollStitcher = stitcher

        var targetPixelSize: CGSize?
        if let initialCrop {
            targetPixelSize = CGSize(width: initialCrop.width, height: initialCrop.height)
            let seedUpdate = stitcher.appendFrame(initialCrop, generatePreview: true)
            hud.model.apply(seedUpdate)
        }

        let streamService = RegionStreamService()
        let queue = self.stitchQueue
        let frameGate = ScrollFrameGate()
        streamService.onFrame = { [weak self, weak stitcher] frame in
            guard frameGate.tryAcquire() else { return }
            guard let stitcher, let coordinator = self else {
                frameGate.release()
                return
            }
            queue.async {
                defer { frameGate.release() }
                let wantPreview = frameGate.shouldGeneratePreview()
                let update = stitcher.appendFrame(frame, generatePreview: wantPreview)
                if update.accepted || update.warningMessage != nil {
                    Task { @MainActor in
                        guard coordinator.sessionGeneration == generation else { return }
                        coordinator.scrollHUDPanel?.model.apply(update)
                    }
                }
            }
        }
        streamService.onError = { [weak self] error in
            guard let self, self.sessionGeneration == generation else { return }
            self.lastErrorMessage = error.localizedDescription
            self.cancelSession()
        }
        self.regionStreamService = streamService

        let excludedWindowIDs: Set<CGWindowID> = [
            CGWindowID(window.windowNumber),
            CGWindowID(hud.windowNumber)
        ]

        let task = Task { [weak self, display = window.display] in
            do {
                try await streamService.start(
                    display: display,
                    selectionRectInView: selRect,
                    targetPixelSize: targetPixelSize,
                    excludingWindowNumbers: excludedWindowIDs
                )
            } catch {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.lastErrorMessage = error.localizedDescription
                self.cancelSession()
            }
        }
        activeSessionTasks.append(task)
    }

    private func finishScrollCapture(openEditor: Bool) {
        guard state == .scrolling else { return }
        let generation = sessionGeneration
        let stream = regionStreamService
        let stitcher = scrollStitcher
        let scaleFactor = scrollDisplayScaleFactor

        regionStreamService = nil
        scrollStitcher = nil
        scrollHUDPanel?.teardown()
        scrollHUDPanel = nil
        tearDownOverlays()
        activePluginFeatures.remove(.scrollCapture)

        // Transition capture overlay state to idle immediately so LongImageEditorWindow runs independently
        state = .idle
        hotkeyManager.setSuspended(false, reason: .captureSessionActive)
        onAfterCaptureSession?()

        let task = Task { [weak self] in
            await stream?.stop()
            guard let self, !Task.isCancelled, self.sessionGeneration == generation else {
                if let stitcher {
                    self?.stitchQueue.async { stitcher.reset() }
                }
                return
            }

            let finalImage: CGImage? = await withCheckedContinuation { continuation in
                self.stitchQueue.async {
                    let result = stitcher?.finalize()
                    stitcher?.reset()
                    continuation.resume(returning: result)
                }
            }

            guard !Task.isCancelled, self.sessionGeneration == generation, let finalImage else {
                return
            }

            let pointSize = CGSize(
                width: CGFloat(finalImage.width) / max(1.0, scaleFactor),
                height: CGFloat(finalImage.height) / max(1.0, scaleFactor)
            )

            let saveToWorkbenchCallback = self.onAreaCaptureSucceeded ?? self.onSendToWorkbench

            if openEditor {
                self.longImageEditorWindow?.closeAndRelease()
                let editor = LongImageEditorWindow(
                    stitchedImage: finalImage,
                    scaleFactor: scaleFactor,
                    registry: self.registry,
                    hotkeyManager: self.hotkeyManager,
                    onConfirmSaveToWorkbench: saveToWorkbenchCallback,
                    onFinished: { [weak self] in
                        self?.longImageEditorWindow = nil
                    }
                )
                self.longImageEditorWindow = editor
                editor.presentAndFocus()
            } else {
                let copied = ClipboardWriter.writeImage(finalImage, pointSize: pointSize)
                let workbenchEnabled = self.registry.isEnabled(.workbench)
                if copied, workbenchEnabled {
                    saveToWorkbenchCallback?(finalImage, pointSize, scaleFactor)
                }
                if copied {
                    let msg = workbenchEnabled ? "长截屏已复制到剪贴板并存入工作台" : "长截屏已复制到剪贴板"
                    FeedbackToastHUD.shared.show(message: msg)
                }
            }
        }
        activeSessionTasks.append(task)
    }

    private func stopScrollCaptureResources() {
        let stream = regionStreamService
        let stitcher = scrollStitcher
        regionStreamService = nil
        scrollStitcher = nil
        scrollHUDPanel?.teardown()
        scrollHUDPanel = nil

        if let stream {
            Task { await stream.stop() }
        }
        if let stitcher {
            stitchQueue.async { stitcher.reset() }
        }
    }

    public func selectTool(_ tool: ActiveTool) {
        activeTool = registry.reconciledTool(for: tool)
        syncStyleToOverlays()
        refreshActiveToolbar()

        if activeTool == .feature(.text), let window = activeOverlayWindow, window.selectionView.selectionRect != nil {
            window.makeKey()
            window.annotationCanvas.spawnDefaultTextEditorInSelection()
        } else if let window = activeOverlayWindow, !window.annotationCanvas.isEditingText {
            window.makeFirstResponder(window.selectionView)
        }
    }

    public func selectColor(_ color: AnnotationColorPreset) {
        activeColor = color
        if let canvas = activeOverlayWindow?.annotationCanvas {
            canvas.activeColor = color
            canvas.updateActiveTextColor(color)
            if canvas.document.recolorSelectedItem(to: color) {
                canvas.needsDisplay = true
            }
        }
        syncStyleToOverlays()
        refreshActiveToolbar()
    }

    public func selectStrokeWidth(_ width: StrokeWidthPreset) {
        activeStrokeWidth = width
        syncStyleToOverlays()
        refreshActiveToolbar()
    }

    public func selectFontSize(_ size: CGFloat) {
        activeFontSize = min(max(12, size), 32)
        if let canvas = activeOverlayWindow?.annotationCanvas {
            canvas.updateActiveTextFontSize(activeFontSize)
            if canvas.document.resizeSelectedText(to: activeFontSize) {
                canvas.needsDisplay = true
            }
        }
        syncStyleToOverlays()
        refreshActiveToolbar()
    }

    public func selectTextStyle(_ style: TextAnnotationStyle) {
        activeTextStyle = style
        if let canvas = activeOverlayWindow?.annotationCanvas {
            canvas.updateActiveTextStyle(style)
            let clampBounds = canvas.clipRect ?? canvas.bounds
            if canvas.document.restyleSelectedText(to: style, clampedTo: clampBounds) {
                canvas.needsDisplay = true
            }
        }
        syncStyleToOverlays()
        refreshActiveToolbar()
    }

    private func syncStyleToOverlays() {
        let effectiveColor = registry.isPaletteVisible ? activeColor : registry.defaultColor
        let effectiveStroke = registry.isPaletteVisible ? activeStrokeWidth : registry.defaultStrokeWidth
        let effectiveTextStyle = registry.isPaletteVisible ? activeTextStyle : registry.defaultTextStyle
        let effectiveBackdropTitle = (registry.isEnabled(.backdrop) && activePluginFeatures.contains(.backdrop))
            ? registry.backdropPreset.title
            : nil
        for window in overlayWindows {
            window.selectionView.activeTool = activeTool
            window.selectionView.activeBackdropTitle = effectiveBackdropTitle
            window.annotationCanvas.activeTool = activeTool
            window.annotationCanvas.activeColor = effectiveColor
            window.annotationCanvas.activeStrokeWidth = effectiveStroke
            window.annotationCanvas.defaultFontSize = activeFontSize
            window.annotationCanvas.activeTextStyle = effectiveTextStyle
            window.annotationCanvas.highlightMode = registry.highlightMode
            window.annotationCanvas.mosaicPixelScale = registry.mosaicPixelScale
            window.annotationCanvas.mosaicStyle = registry.mosaicStyle
        }
    }

    // MARK: - Private Overlay Management

    private func presentOverlays(for displays: [CapturedDisplay], generation: UInt64) {
        guard state == .capturing, sessionGeneration == generation else { return }
        tearDownOverlays()

        for display in displays {
            let overlay = SelectionOverlayWindow(display: display)
            configureCallbacks(for: overlay)
            overlay.orderFrontRegardless()
            overlayWindows.append(overlay)

            // Lazily discover on-screen windows for magnetic snap ONLY if `plugin.backdrop` is enabled
            if registry.isEnabled(.backdrop) {
                let task = Task { [weak self, weak overlay] in
                    let candidates = await BackdropPlugin.discoverWindows(on: display)
                    guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                    overlay?.selectionView.snapWindowCandidates = candidates
                }
                activeSessionTasks.append(task)
            }
        }

        state = .selecting

        // Activate Furlr (accessory policy — stays on current Space without switching Spaces)
        // so WindowServer honors custom tool cursors (Mosaic checkerboard, Counter drag hand, etc.)
        // and keyboard shortcuts (`Esc`, `⌘Z`, `⌫`, inline text typing) immediately.
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }

        // Focus overlay containing current mouse pointer so keyboard shortcuts (`Esc`, `I`, `B`, etc.) work immediately.
        let mouseLocation = NSEvent.mouseLocation
        let target = overlayWindows.first { $0.frame.contains(mouseLocation) } ?? overlayWindows.first
        activeOverlayWindow = target
        target?.makeKey()
        if let selectionView = target?.selectionView {
            target?.makeFirstResponder(selectionView)
            selectionView.refreshCursorForCurrentMouseLocation()
        }
    }

    private func configureCallbacks(for overlay: SelectionOverlayWindow) {
        let view = overlay.selectionView
        let canvas = overlay.annotationCanvas

        canvas.activeColor = registry.isPaletteVisible ? activeColor : registry.defaultColor
        canvas.activeStrokeWidth = registry.isPaletteVisible ? activeStrokeWidth : registry.defaultStrokeWidth
        canvas.defaultFontSize = activeFontSize
        canvas.activeTextStyle = registry.isPaletteVisible ? activeTextStyle : registry.defaultTextStyle
        canvas.highlightMode = registry.highlightMode
        canvas.mosaicPixelScale = registry.mosaicPixelScale
        canvas.mosaicStyle = registry.mosaicStyle

        canvas.onDocumentChanged = { [weak self, weak overlay] in
            overlay?.selectionView.invalidateSelectionDragHover()
            overlay?.selectionView.needsDisplay = true
            overlay?.selectionView.refreshCursorForCurrentMouseLocation()
            self?.refreshActiveToolbar()
        }

        canvas.onTextEditingChanged = { [weak self, weak overlay] isEditing in
            self?.hotkeyManager.setSuspended(isEditing, reason: .textInputActive)
            if isEditing {
                overlay?.selectionView.invalidateSelectionDragHover()
            }
            overlay?.selectionView.needsDisplay = true
        }

        view.onSelectionBegan = { [weak self, weak overlay] in
            guard let self, let overlay else { return }
            self.activeOverlayWindow = overlay
            // Clear stale annotations & mosaic caches on BOTH current and other displays when starting a brand-new selection
            overlay.annotationCanvas.document.clearAll()
            overlay.annotationCanvas.mosaicCache.invalidate()
            overlay.annotationCanvas.needsDisplay = true
            for other in self.overlayWindows where other !== overlay {
                other.selectionView.selectionRect = nil
                other.selectionView.inspectorEngine = nil
                other.annotationCanvas.document.clearAll()
                other.annotationCanvas.mosaicCache.invalidate()
                other.hideToolbar()
            }
            if self.activePluginFeatures.contains(.inspector), overlay.selectionView.inspectorEngine == nil {
                overlay.selectionView.inspectorEngine = PixelInspectorEngine(image: overlay.display.image)
            }
            overlay.hideToolbar()
        }

        view.onSelectionChanged = { [weak self, weak overlay] rect in
            guard let self, let overlay else { return }
            if rect == nil || overlay.selectionView.isCreatingSelection {
                overlay.hideToolbar()
            } else if self.activeOverlayWindow === overlay {
                self.refreshActiveToolbar()
            }
        }

        view.onSelectionCommitted = { [weak self, weak overlay] _ in
            guard let self, let overlay else { return }
            self.activeOverlayWindow = overlay
            overlay.makeKey()
            overlay.makeFirstResponder(overlay.selectionView)
            self.refreshActiveToolbar()
        }

        view.onConfirmRequested = { [weak self] in
            self?.confirmSelection()
        }

        view.onSaveRequested = { [weak self] in
            self?.saveSelectionToFile()
        }

        view.onCancelRequested = { [weak self] in
            self?.cancelSession()
        }

        view.onDismissInspector = { [weak self, weak overlay] in
            guard let self, let overlay, self.activePluginFeatures.contains(.inspector) else { return }
            self.toggleInspectorPlugin(on: overlay)
        }

        view.onKeyCommand = { [weak self] event in
            guard let self else { return false }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.isEmpty || flags == .shift,
                  let chars = event.charactersIgnoringModifiers,
                  chars.count == 1 else {
                return false
            }
            return self.handleShortcutKey(chars)
        }

        view.onCopyInspectorHex = { [weak self, weak overlay] hex in
            ClipboardWriter.writeText(hex)
            let anchor = overlay.flatMap { self?.selectionGlobalFrame(for: $0) }
            FeedbackToastHUD.shared.show(
                message: "已复制色值 \(hex)",
                symbol: PluggableFeature.inspector.symbolName,
                onScreen: overlay?.display.screenFrame,
                anchorRect: anchor
            )
        }
    }

    private func refreshActiveToolbar() {
        guard let window = activeOverlayWindow else { return }
        if window.selectionView.isCreatingSelection {
            window.hideToolbar()
            return
        }
        let doc = window.annotationCanvas.document
        let actions = FloatingToolbarActions(
            onSelectTool: { [weak self] tool in
                self?.selectTool(tool)
            },
            onSelectColor: { [weak self] color in
                self?.selectColor(color)
            },
            onSelectStrokeWidth: { [weak self] width in
                self?.selectStrokeWidth(width)
            },
            onSelectFontSize: { [weak self] size in
                self?.selectFontSize(size)
            },
            onSelectTextStyle: { [weak self] style in
                self?.selectTextStyle(style)
            },
            onSelectBackdropPreset: { [weak self] preset in
                self?.selectBackdropPreset(preset)
            },
            onTriggerScrollCapture: { [weak self] in
                guard let self, self.registry.isScrollCaptureEnabled else { return }
                self.beginScrollCapture()
            },
            onTriggerActionPlugin: { [weak self] plugin in
                guard let self, self.registry.isEnabled(plugin) else { return }
                self.triggerActionPlugin(plugin)
            },
            onSaveToFile: { [weak self] format in
                self?.saveSelectionToFile(format: format)
            },
            onUndo: { [weak self, weak window] in
                guard let window else { return }
                if window.annotationCanvas.document.undo() {
                    window.annotationCanvas.needsDisplay = true
                    self?.refreshActiveToolbar()
                }
            },
            onRedo: { [weak self, weak window] in
                guard let window else { return }
                if window.annotationCanvas.document.redo() {
                    window.annotationCanvas.needsDisplay = true
                    self?.refreshActiveToolbar()
                }
            },
            onCancel: { [weak self] in
                self?.cancelSession()
            },
            onConfirm: { [weak self] in
                self?.confirmSelection()
            }
        )

        window.updateToolbar(
            registry: registry,
            activeTool: activeTool,
            activeColor: activeColor,
            activeStrokeWidth: activeStrokeWidth,
            activeFontSize: activeFontSize,
            activeTextStyle: activeTextStyle,
            activeBackdropPreset: registry.backdropPreset,
            canUndo: doc.canUndo,
            canRedo: doc.canRedo,
            activePluginFeatures: activePluginFeatures,
            actions: actions
        )
    }

    private func cancelActiveTasks() {
        for task in activeSessionTasks {
            task.cancel()
        }
        activeSessionTasks.removeAll()
    }

    private func tearDownOverlays() {
        for window in overlayWindows {
            window.teardown()
        }
        overlayWindows.removeAll()
        activeOverlayWindow = nil
    }

    private func presentPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "需要「录屏与系统音频录音」权限"
        alert.informativeText = """
        Furlr 仅使用此权限在内存中定格屏幕画面，不会写入磁盘。
        请在「系统设置 → 隐私与安全性 → 录屏与系统音频录音」中勾选 Furlr。

        如果列表中已勾选 Furlr 仍反复提示（常见于本地重新编译覆盖安装后旧签名哈希失效），请先选中列表中的 Furlr 点击左下角「-」移除旧条目，再点击「+」重新添加 /Applications/Furlr.app 后重启应用。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenSnapshotService.openScreenRecordingSettings()
        }
    }
}
