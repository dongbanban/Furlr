import AppKit
import SwiftUI

/// Adaptive scrollable editor window for stitched long images.
/// Reuses `AnnotationCanvasView`, `FeatureRegistry`, `FloatingToolbarView`, and `CompositeRenderer`
/// so all enabled annotation modules work identically to static screenshots.
@MainActor
public final class LongImageEditorWindow: NSWindow, NSWindowDelegate {
    private var stitchedImage: CGImage?
    private let logicalSize: CGSize
    private let scaleFactor: CGFloat
    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager

    private let scrollView = NSScrollView()
    private let documentContainerView: LongImageDocumentView
    private let annotationCanvas: AnnotationCanvasView
    private var toolbarHostView: NSHostingView<FloatingToolbarView>?
    private var tooltipHostView: PassthroughTooltipHostView?

    private var activeTool: ActiveTool = .pointer
    private var activeColor: AnnotationColorPreset
    private var activeStrokeWidth: StrokeWidthPreset
    private var activeFontSize: CGFloat
    private var isInspectorActive: Bool = false
    private var activeTasks: [Task<Void, Never>] = []
    private var onConfirmSaveToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    private var onFinished: (() -> Void)?

    private static let disabledActionPlugins: Set<PluggableFeature> = [.pin, .backdrop]

    public init(
        stitchedImage: CGImage,
        scaleFactor: CGFloat,
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        onConfirmSaveToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onFinished: @escaping () -> Void
    ) {
        self.stitchedImage = stitchedImage
        self.scaleFactor = max(1.0, scaleFactor)
        self.logicalSize = CGSize(
            width: CGFloat(stitchedImage.width) / max(1.0, scaleFactor),
            height: CGFloat(stitchedImage.height) / max(1.0, scaleFactor)
        )
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.activeColor = registry.defaultColor
        self.activeStrokeWidth = registry.defaultStrokeWidth
        self.activeFontSize = registry.defaultFontSize
        self.onConfirmSaveToWorkbench = onConfirmSaveToWorkbench
        self.onFinished = onFinished

        let contentBounds = CGRect(origin: .zero, size: logicalSize)
        self.annotationCanvas = AnnotationCanvasView(frame: contentBounds)
        self.annotationCanvas.backingImage = stitchedImage
        self.annotationCanvas.backingScaleFactor = max(1.0, scaleFactor)
        self.annotationCanvas.activeColor = registry.defaultColor
        self.annotationCanvas.activeStrokeWidth = registry.defaultStrokeWidth
        self.annotationCanvas.defaultFontSize = registry.defaultFontSize
        self.annotationCanvas.highlightMode = registry.highlightMode
        self.annotationCanvas.mosaicPixelScale = registry.mosaicPixelScale
        self.annotationCanvas.mosaicStyle = registry.mosaicStyle

        self.documentContainerView = LongImageDocumentView(
            frame: contentBounds,
            image: stitchedImage,
            scaleFactor: max(1.0, scaleFactor),
            annotationCanvas: annotationCanvas
        )

        let screenVisible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let windowWidth = min(max(logicalSize.width + 48, 480), screenVisible.width * 0.85)
        let windowHeight = min(max(logicalSize.height + 92, 420), screenVisible.height * 0.86)
        let windowRect = CGRect(
            x: screenVisible.midX - windowWidth / 2,
            y: screenVisible.midY - windowHeight / 2,
            width: windowWidth,
            height: windowHeight
        )

        super.init(
            contentRect: windowRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        self.title = "长截图标注（\(stitchedImage.width) × \(stitchedImage.height)）"
        self.isReleasedWhenClosed = false
        self.delegate = self

        setupContentHierarchy()
        wireCallbacks()
        refreshToolbar()
    }

    private func setupContentHierarchy() {
        let rootView = NSView(frame: contentLayoutRect)
        rootView.autoresizingMask = [.width, .height]

        scrollView.frame = CGRect(
            x: 0,
            y: 64,
            width: rootView.bounds.width,
            height: max(100, rootView.bounds.height - 64)
        )
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 4.0
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.documentView = documentContainerView

        // Scroll to top of the long image initially
        if let clipView = scrollView.contentView as NSClipView? {
            let topPoint = NSPoint(x: 0, y: max(0, logicalSize.height - scrollView.bounds.height))
            clipView.scroll(to: topPoint)
            scrollView.reflectScrolledClipView(clipView)
        }

        rootView.addSubview(scrollView)
        self.contentView = rootView
    }

    private func wireCallbacks() {
        annotationCanvas.onDocumentChanged = { [weak self] in
            self?.refreshToolbar()
        }
        annotationCanvas.onTextEditingChanged = { [weak self] isEditing in
            self?.hotkeyManager.setSuspended(isEditing, reason: .textInputActive)
        }
        documentContainerView.onConfirmRequested = { [weak self] in
            self?.confirmAndCopy()
        }
        documentContainerView.onSaveRequested = { [weak self] in
            self?.saveToFile()
        }
        documentContainerView.onCancelRequested = { [weak self] in
            self?.closeAndRelease()
        }
        documentContainerView.onCopyInspectorHex = { [weak self] value in
            ClipboardWriter.writeText(value)
            FeedbackToastHUD.shared.show(
                message: "已复制色值 \(value)",
                symbol: PluggableFeature.inspector.symbolName,
                onScreen: self?.screen?.visibleFrame
            )
        }
        documentContainerView.onShortcutKey = { [weak self] key in
            guard let self, !self.annotationCanvas.isEditingText else { return false }
            guard let feature = self.registry.feature(forShortcut: key),
                  !Self.disabledActionPlugins.contains(feature) else {
                return false
            }
            if feature.isAnnotationTool {
                let next: ActiveTool = (self.activeTool == .feature(feature)) ? .pointer : .feature(feature)
                self.selectTool(next)
                return true
            }
            if feature.isToolbarActionPlugin {
                self.triggerActionPlugin(feature)
                return true
            }
            return false
        }
    }

    private func selectTool(_ tool: ActiveTool) {
        if isInspectorActive {
            isInspectorActive = false
            documentContainerView.inspectorEngine = nil
        }
        activeTool = registry.reconciledTool(for: tool)
        annotationCanvas.activeTool = activeTool
        documentContainerView.activeTool = activeTool
        invalidateCursorRects(for: documentContainerView)
        documentContainerView.refreshCursorForCurrentMouseLocation()
        refreshToolbar()

        if activeTool == .feature(.text) {
            annotationCanvas.spawnDefaultTextEditorInSelection(preferredVisibleRect: scrollView.documentVisibleRect)
        } else if !annotationCanvas.isEditingText {
            makeFirstResponder(documentContainerView)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if annotationCanvas.isEditingText {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "z" {
                return annotationCanvas.handleKeyDown(event)
            }
            if key == "c" {
                confirmAndCopy()
                return true
            }
            if key == "s" {
                saveToFile()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Reconciles active tool, default annotation styles, and floating toolbar layout when Settings change mid-edit.
    public func syncWithRegistry() {
        activeTool = registry.reconciledTool(for: activeTool)
        if !registry.isEnabled(.inspector) && isInspectorActive {
            isInspectorActive = false
            documentContainerView.inspectorEngine = nil
        }
        annotationCanvas.activeTool = activeTool
        annotationCanvas.activeColor = registry.isPaletteVisible ? activeColor : registry.defaultColor
        annotationCanvas.activeStrokeWidth = registry.isPaletteVisible ? activeStrokeWidth : registry.defaultStrokeWidth
        annotationCanvas.defaultFontSize = activeFontSize
        annotationCanvas.highlightMode = registry.highlightMode
        annotationCanvas.mosaicPixelScale = registry.mosaicPixelScale
        annotationCanvas.mosaicStyle = registry.mosaicStyle
        refreshToolbar()
    }

    public func presentAndFocus() {
        makeKeyAndOrderFront(nil)
        makeFirstResponder(documentContainerView)
        if hotkeyManager.currentSpec == .selectAllConflictSpec {
            hotkeyManager.setSuspended(true, reason: .editorWindowActive)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if hotkeyManager.currentSpec == .selectAllConflictSpec {
            hotkeyManager.setSuspended(true, reason: .editorWindowActive)
        }
        if !annotationCanvas.isEditingText {
            makeFirstResponder(documentContainerView)
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        hotkeyManager.setSuspended(false, reason: .editorWindowActive)
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        hotkeyManager.setSuspended(false, reason: .editorWindowActive)
    }

    private func triggerActionPlugin(_ plugin: PluggableFeature) {
        guard registry.isEnabled(plugin), !Self.disabledActionPlugins.contains(plugin) else { return }
        switch plugin {
        case .ocr:
            runOCRPlugin()
        case .smartRedact:
            runSmartRedactPlugin()
        case .inspector:
            isInspectorActive.toggle()
            documentContainerView.inspectorEngine = isInspectorActive ? stitchedImage.flatMap { PixelInspectorEngine(image: $0) } : nil
            documentContainerView.refreshCursorForCurrentMouseLocation()
            refreshToolbar()
        case .tableExtract:
            runTableExtractPlugin()
        case .subjectLift:
            runSubjectLiftPlugin()
        default:
            break
        }
    }

    private func renderCurrentComposited() -> CGImage? {
        annotationCanvas.commitActiveTextEditorIfNeeded()
        guard let image = stitchedImage else { return nil }
        return CompositeRenderer.renderFullImage(
            source: image,
            logicalSize: logicalSize,
            items: annotationCanvas.document.items,
            mosaicCache: annotationCanvas.mosaicCache,
            mosaicStyle: registry.mosaicStyle
        ) ?? image
    }

    private func runOCRPlugin() {
        guard let target = renderCurrentComposited() else { return }
        let screenFrame = screen?.visibleFrame
        let task = Task { @MainActor in
            do {
                let result = try await OCRBarcodePlugin.recognize(in: target)
                guard !Task.isCancelled else { return }
                if let text = result.preferredClipboardText {
                    ClipboardWriter.writeText(text)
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
                    FeedbackToastHUD.shared.show(message: result.toastSummary, symbol: "exclamationmark.circle", onScreen: screenFrame)
                }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(message: "识别失败：\(error.localizedDescription)", symbol: "exclamationmark.triangle", onScreen: screenFrame)
            }
        }
        activeTasks.append(task)
    }

    private func runSmartRedactPlugin() {
        guard let image = stitchedImage else { return }
        let docBounds = CGRect(origin: .zero, size: logicalSize)
        let pixelScale = registry.mosaicPixelScale
        let screenFrame = screen?.visibleFrame
        FeedbackToastHUD.shared.show(message: "正在扫描长图内的敏感信息…", symbol: PluggableFeature.smartRedact.symbolName, onScreen: screenFrame, duration: 1.0)
        let task = Task { @MainActor [weak self] in
            do {
                let items = try await SmartRedactPlugin.generateMosaicItems(in: image, selectionRectInView: docBounds, pixelScale: pixelScale)
                guard let self, !Task.isCancelled else { return }
                if items.isEmpty {
                    FeedbackToastHUD.shared.show(message: "未在长图内识别到敏感信息", symbol: "info.circle.fill", onScreen: screenFrame)
                } else {
                    self.annotationCanvas.document.appendBatch(items)
                    self.annotationCanvas.needsDisplay = true
                    self.refreshToolbar()
                    FeedbackToastHUD.shared.show(message: "已智能打码 \(items.count) 处敏感信息（支持 ⌘Z 撤销）", symbol: PluggableFeature.smartRedact.symbolName, onScreen: screenFrame)
                }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(message: "智能脱敏失败：\(error.localizedDescription)", symbol: "exclamationmark.triangle", onScreen: screenFrame)
            }
        }
        activeTasks.append(task)
    }

    private func runTableExtractPlugin() {
        guard let target = renderCurrentComposited() else { return }
        let screenFrame = screen?.visibleFrame
        let task = Task { @MainActor in
            do {
                if let table = try await TableExtractPlugin.extractTable(from: target), table.isValidTable {
                    ClipboardWriter.writeTable(tsv: table.tsv, markdown: table.markdown, html: table.html, preferMarkdownAsPlainText: true)
                    FeedbackToastHUD.shared.show(message: "已提取 \(table.rowCount)×\(table.columnCount) 表格并复制", symbol: PluggableFeature.tableExtract.symbolName, onScreen: screenFrame)
                } else {
                    FeedbackToastHUD.shared.show(message: "未识别到支持的表格结构", symbol: "info.circle.fill", onScreen: screenFrame)
                }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(message: "表格提取失败：\(error.localizedDescription)", symbol: "exclamationmark.triangle", onScreen: screenFrame)
            }
        }
        activeTasks.append(task)
    }

    private func runSubjectLiftPlugin() {
        guard let target = renderCurrentComposited() else { return }
        let screenFrame = screen?.visibleFrame
        let scale = scaleFactor
        let task = Task { @MainActor in
            do {
                let lifted = try await SubjectLiftPlugin.liftSubject(from: target)
                guard !Task.isCancelled else { return }
                let ptSize = CGSize(width: CGFloat(lifted.width) / max(1, scale), height: CGFloat(lifted.height) / max(1, scale))
                ClipboardWriter.writeImage(lifted, pointSize: ptSize)
                FeedbackToastHUD.shared.show(message: "已抠出透明主体贴纸并复制", symbol: PluggableFeature.subjectLift.symbolName, onScreen: screenFrame)
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(message: error.localizedDescription, symbol: "exclamationmark.circle", onScreen: screenFrame)
            }
        }
        activeTasks.append(task)
    }

    private func refreshToolbar() {
        guard let rootView = contentView else { return }
        let doc = annotationCanvas.document
        var activePlugins: Set<PluggableFeature> = []
        if isInspectorActive {
            activePlugins.insert(.inspector)
        }
        let confirmTip = registry.isEnabled(.workbench)
            ? "确定并复制（同步存入工作台） (Return)"
            : "确定并复制到剪贴板 (Return)"

        let actions = FloatingToolbarActions(
            onSelectTool: { [weak self] tool in
                self?.selectTool(tool)
            },
            onSelectColor: { [weak self] color in
                guard let self else { return }
                self.activeColor = color
                self.annotationCanvas.activeColor = color
                self.annotationCanvas.updateActiveTextColor(color)
                if self.annotationCanvas.document.recolorSelectedItem(to: color) {
                    self.annotationCanvas.needsDisplay = true
                }
                self.refreshToolbar()
            },
            onSelectStrokeWidth: { [weak self] width in
                guard let self else { return }
                self.activeStrokeWidth = width
                self.annotationCanvas.activeStrokeWidth = width
                self.refreshToolbar()
            },
            onSelectFontSize: { [weak self] size in
                guard let self else { return }
                self.activeFontSize = size
                self.annotationCanvas.updateActiveTextFontSize(size)
                if self.annotationCanvas.document.resizeSelectedText(to: size) {
                    self.annotationCanvas.needsDisplay = true
                }
                self.refreshToolbar()
            },
            onTriggerScrollCapture: {},
            onTriggerActionPlugin: { [weak self] plugin in
                self?.triggerActionPlugin(plugin)
            },
            onSaveToFile: { [weak self] format in
                self?.saveToFile(format: format)
            },
            onUndo: { [weak self] in
                if self?.annotationCanvas.document.undo() == true {
                    self?.annotationCanvas.needsDisplay = true
                    self?.refreshToolbar()
                }
            },
            onRedo: { [weak self] in
                if self?.annotationCanvas.document.redo() == true {
                    self?.annotationCanvas.needsDisplay = true
                    self?.refreshToolbar()
                }
            },
            onCancel: { [weak self] in
                self?.closeAndRelease()
            },
            onConfirm: { [weak self] in
                self?.confirmAndCopy()
            },
            onHoverTooltipChanged: { [weak self] tooltip in
                self?.updateHoverTooltip(tooltip)
            }
        )

        let toolbarView = FloatingToolbarView(
            registry: registry,
            activeTool: activeTool,
            activeColor: activeColor,
            activeStrokeWidth: activeStrokeWidth,
            activeFontSize: activeFontSize,
            canUndo: doc.canUndo,
            canRedo: doc.canRedo,
            activePluginFeatures: activePlugins,
            isPreviewMode: false,
            hideScrollCaptureButton: true,
            hideActionPlugins: false,
            disabledActionPlugins: Self.disabledActionPlugins,
            maxWidth: max(360, rootView.bounds.width - 24),
            confirmTooltip: confirmTip,
            actions: actions
        )

        let host: NSHostingView<FloatingToolbarView>
        if let existing = toolbarHostView {
            existing.rootView = toolbarView
            host = existing
        } else {
            host = NSHostingView(rootView: toolbarView)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
            rootView.addSubview(host)
            toolbarHostView = host
        }

        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        host.frame = CGRect(
            x: max(12, (rootView.bounds.width - size.width) / 2).rounded(),
            y: 12,
            width: size.width,
            height: size.height
        )
    }

    private func updateHoverTooltip(_ tooltip: HoveredToolbarTooltip?) {
        guard let tooltip,
              let rootView = contentView,
              let toolbarHost = toolbarHostView else {
            tooltipHostView?.isHidden = true
            return
        }

        let bubble = ToolbarTooltipBubbleView(text: tooltip.text)
        let host: PassthroughTooltipHostView
        if let existing = tooltipHostView {
            existing.rootView = bubble
            host = existing
        } else {
            host = PassthroughTooltipHostView(rootView: bubble)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            rootView.addSubview(host)
            tooltipHostView = host
        }

        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = host.intrinsicContentSize
        }

        host.frame = ToolbarTooltipGeometry.tooltipFrame(
            anchorMidXInToolbar: tooltip.anchorMidXInToolbar,
            toolbarFrame: toolbarHost.frame,
            tooltipSize: size,
            in: rootView.bounds
        )
        host.isHidden = false
    }

    public func confirmAndCopy() {
        let targetScreenFrame = screen?.visibleFrame
        let workbenchEnabled = registry.isEnabled(.workbench)
        let saveCallback = onConfirmSaveToWorkbench
        var copied = false
        if let composited = renderCurrentComposited() {
            copied = ClipboardWriter.writeImage(composited, pointSize: logicalSize)
            if copied, workbenchEnabled {
                saveCallback?(composited, logicalSize, scaleFactor)
            }
        }
        closeAndRelease()
        if copied {
            let message = workbenchEnabled ? "长图已复制到剪贴板并存入工作台" : "已复制到剪贴板"
            FeedbackToastHUD.shared.show(message: message, onScreen: targetScreenFrame)
        }
    }

    public func saveToFile(format: ImageExportFormat = .png) {
        guard let composited = renderCurrentComposited() else { return }
        if ClipboardWriter.saveImageWithPanel(composited, pointSize: logicalSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存长图 \(format.displayTitle) 文件", onScreen: screen?.visibleFrame)
        }
    }

    public func closeAndRelease() {
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        for task in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        hotkeyManager.setSuspended(false, reason: .editorWindowActive)
        annotationCanvas.teardown()
        stitchedImage = nil
        documentContainerView.clearImage()
        tooltipHostView?.removeFromSuperview()
        tooltipHostView = nil
        toolbarHostView?.removeFromSuperview()
        toolbarHostView = nil
        let finish = onFinished
        onFinished = nil
        orderOut(nil)
        close()
        finish?()
    }

    public func windowWillClose(_ notification: Notification) {
        if stitchedImage != nil {
            closeAndRelease()
        }
    }
}

/// Scrollable document view drawing the stitched Retina image underneath `AnnotationCanvasView`.
@MainActor
private final class LongImageDocumentView: NSView {
    private var image: CGImage?
    private let scaleFactor: CGFloat
    private let annotationCanvas: AnnotationCanvasView
    private var hoverTrackingArea: NSTrackingArea?

    var inspectorEngine: PixelInspectorEngine? {
        didSet {
            if inspectorEngine == nil { inspectorSnapshot = nil }
            needsDisplay = true
        }
    }
    var inspectorSnapshot: PixelInspectorSnapshot? {
        didSet { needsDisplay = true }
    }

    var activeTool: ActiveTool = .pointer {
        didSet {
            window?.invalidateCursorRects(for: self)
            refreshCursorForCurrentMouseLocation()
        }
    }
    var onConfirmRequested: (() -> Void)?
    var onSaveRequested: (() -> Void)?
    var onCancelRequested: (() -> Void)?
    var onShortcutKey: ((String) -> Bool)?
    var onCopyInspectorHex: ((String) -> Void)?

    override var acceptsFirstResponder: Bool { true }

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

    func desiredCursor(at point: CGPoint) -> NSCursor? {
        if annotationCanvas.activeTextBoxContains(point) {
            return nil
        }
        if inspectorEngine != nil {
            return .crosshair
        }
        if annotationCanvas.isDraggingCounter {
            return .closedHand
        }
        if annotationCanvas.isHoveringCounterCloseButton {
            return .pointingHand
        }
        if annotationCanvas.hoveredCounterID != nil {
            return .openHand
        }
        if activeTool == .pointer {
            return .arrow
        }
        return ToolCursorFactory.cursor(for: activeTool)
    }

    func refreshCursorForCurrentMouseLocation() {
        guard let window, window.isVisible else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(point) else { return }
        annotationCanvas.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        annotationCanvas.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        annotationCanvas.clearHoverState()
        NSCursor.arrow.set()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        annotationCanvas.handleMouseMoved(to: point)
        if let engine = inspectorEngine {
            inspectorSnapshot = engine.inspect(viewPoint: point, viewSize: bounds.size, scaleFactor: scaleFactor)
        }
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    init(frame: CGRect, image: CGImage, scaleFactor: CGFloat, annotationCanvas: AnnotationCanvasView) {
        self.image = image
        self.scaleFactor = max(1.0, scaleFactor)
        self.annotationCanvas = annotationCanvas
        super.init(frame: frame)
        annotationCanvas.frame = bounds
        annotationCanvas.autoresizingMask = [.width, .height]
        addSubview(annotationCanvas)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clearImage() {
        image = nil
        inspectorEngine = nil
        inspectorSnapshot = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image else { return }
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        if let snapshot = inspectorSnapshot {
            PixelInspectorEngine.drawOverlay(snapshot: snapshot, in: context, viewBounds: bounds)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let engine = inspectorEngine {
            let snap = inspectorSnapshot ?? engine.inspect(viewPoint: point, viewSize: bounds.size, scaleFactor: scaleFactor)
            if let snap {
                let value = event.modifierFlags.contains(.shift) ? snap.color.rgbString : snap.color.hexString
                onCopyInspectorHex?(value)
                return
            }
        }
        _ = annotationCanvas.handleMouseDown(at: point, clickCount: event.clickCount, modifiers: event.modifierFlags)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        _ = annotationCanvas.handleMouseDragged(to: point, modifiers: event.modifierFlags)
        if annotationCanvas.isDraggingCounter {
            NSCursor.closedHand.set()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        _ = annotationCanvas.handleMouseUp()
        annotationCanvas.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    override func keyDown(with event: NSEvent) {
        if annotationCanvas.handleKeyDown(event) { return }
        if event.keyCode == 53 {
            onCancelRequested?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            onConfirmRequested?()
            return
        }
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "c" {
                onConfirmRequested?()
                return
            }
            if key == "s" {
                onSaveRequested?()
                return
            }
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if (flags.isEmpty || flags == .shift),
           let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           onShortcutKey?(chars) == true {
            return
        }
        super.keyDown(with: event)
    }
}
