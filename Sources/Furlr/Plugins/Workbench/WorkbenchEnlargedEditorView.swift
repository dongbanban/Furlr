import AppKit
import SwiftUI

/// Bridge allowing `WorkbenchWindow` and `WorkbenchWindowController` to forward
/// key equivalents, Settings changes, and teardown directly to the active enlarged editor.
@MainActor
public final class WorkbenchEnlargedEditorBridge {
    weak var editorView: WorkbenchEnlargedEditorContainerView?

    public init() {}

    public func syncWithRegistry() {
        editorView?.syncWithRegistry()
    }

    public func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        editorView?.handleKeyEquivalent(event) ?? false
    }

    public func teardown() {
        editorView?.teardown()
    }
}

/// SwiftUI wrapper embedding the native AppKit enlarged image editor inside the Workbench window.
public struct WorkbenchEnlargedEditorRepresentable: NSViewRepresentable {
    public let item: WorkbenchItem
    public let registry: FeatureRegistry
    public let hotkeyManager: HotkeyManager
    public let bridge: WorkbenchEnlargedEditorBridge
    public let onSaveEditedImage: @MainActor (CGImage, CGSize, CGFloat) -> Void
    public let onCancel: @MainActor () -> Void

    public init(
        item: WorkbenchItem,
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        bridge: WorkbenchEnlargedEditorBridge,
        onSaveEditedImage: @escaping @MainActor (CGImage, CGSize, CGFloat) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.item = item
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.bridge = bridge
        self.onSaveEditedImage = onSaveEditedImage
        self.onCancel = onCancel
    }

    public func makeNSView(context: Context) -> WorkbenchEnlargedEditorContainerView {
        let view = WorkbenchEnlargedEditorContainerView(
            item: item,
            registry: registry,
            hotkeyManager: hotkeyManager,
            onSaveEditedImage: onSaveEditedImage,
            onCancel: onCancel
        )
        bridge.editorView = view
        return view
    }

    public func updateNSView(_ nsView: WorkbenchEnlargedEditorContainerView, context: Context) {
        bridge.editorView = nsView
        if nsView.currentItemID != item.id {
            nsView.loadItem(item)
        }
        nsView.syncWithRegistry()
    }

    public static func dismantleNSView(_ nsView: WorkbenchEnlargedEditorContainerView, coordinator: ()) {
        nsView.teardown()
    }
}

/// NSClipView subclass that keeps the enlarged image centered inside the scroll viewport
/// whenever the zoomed document is smaller than the window.
@MainActor
private final class CenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return rect }
        let docFrame = documentView.frame
        if docFrame.width < rect.width {
            rect.origin.x = ((docFrame.width - rect.width) / 2.0).rounded()
        }
        if docFrame.height < rect.height {
            rect.origin.y = ((docFrame.height - rect.height) / 2.0).rounded()
        }
        return rect
    }
}

/// AppKit host view providing zoomed image editing, non-draggable annotation creation,
/// filtered floating toolbar (no pointer, scroll capture, pin, or live pin), and AI/OCR plugins.
@MainActor
public final class WorkbenchEnlargedEditorContainerView: NSView {
    public private(set) var currentItemID: UUID
    private var sourceImage: CGImage?
    private var logicalSize: CGSize
    private var scaleFactor: CGFloat

    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager
    private let onSaveEditedImage: @MainActor (CGImage, CGSize, CGFloat) -> Void
    private let onCancel: @MainActor () -> Void

    private let scrollView = NSScrollView()
    private let documentView: WorkbenchEnlargedDocumentView
    private let annotationCanvas: AnnotationCanvasView
    private var toolbarHostView: NSHostingView<FloatingToolbarView>?
    private var tooltipHostView: PassthroughTooltipHostView?

    private var activeTool: ActiveTool = .pointer
    private var activeColor: AnnotationColorPreset
    private var activeStrokeWidth: StrokeWidthPreset
    private var activeFontSize: CGFloat
    private var activeTextStyle: TextAnnotationStyle
    private var isInspectorActive: Bool = false
    private var isWatermarkActive: Bool = false
    private var activeTasks: [Task<Void, Never>] = []
    private var hasPerformedInitialFit: Bool = false

    private static let disabledPlugins: Set<PluggableFeature> = [.pin, .livePin]

    public init(
        item: WorkbenchItem,
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        onSaveEditedImage: @escaping @MainActor (CGImage, CGSize, CGFloat) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.currentItemID = item.id
        self.sourceImage = item.image
        self.logicalSize = item.logicalSize
        self.scaleFactor = max(1.0, item.scaleFactor)
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.onSaveEditedImage = onSaveEditedImage
        self.onCancel = onCancel
        self.activeColor = registry.defaultColor
        self.activeStrokeWidth = registry.defaultStrokeWidth
        self.activeFontSize = registry.defaultFontSize
        self.activeTextStyle = registry.defaultTextStyle

        let docBounds = CGRect(origin: .zero, size: item.logicalSize)
        let canvas = AnnotationCanvasView(frame: docBounds)
        canvas.allowsSecondaryManipulation = false
        canvas.backingImage = item.image
        canvas.backingScaleFactor = max(1.0, item.scaleFactor)
        canvas.activeColor = registry.defaultColor
        canvas.activeStrokeWidth = registry.defaultStrokeWidth
        canvas.defaultFontSize = registry.defaultFontSize
        canvas.activeTextStyle = registry.defaultTextStyle
        canvas.highlightMode = registry.highlightMode
        canvas.mosaicPixelScale = registry.mosaicPixelScale
        canvas.mosaicStyle = registry.mosaicStyle
        self.annotationCanvas = canvas

        self.documentView = WorkbenchEnlargedDocumentView(
            frame: docBounds,
            image: item.image,
            scaleFactor: max(1.0, item.scaleFactor),
            annotationCanvas: canvas
        )

        super.init(frame: CGRect(x: 0, y: 0, width: 720, height: 500))
        setupHierarchy()
        wireCallbacks()
        selectInitialDefaultToolIfNeeded()
        refreshToolbar()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func loadItem(_ item: WorkbenchItem) {
        cancelActiveTasks()
        annotationCanvas.teardown()
        isInspectorActive = false
        isWatermarkActive = false
        documentView.inspectorEngine = nil
        documentView.inspectorSnapshot = nil

        currentItemID = item.id
        sourceImage = item.image
        logicalSize = item.logicalSize
        scaleFactor = max(1.0, item.scaleFactor)

        let docBounds = CGRect(origin: .zero, size: item.logicalSize)
        documentView.updateImage(item.image, logicalSize: item.logicalSize, scaleFactor: scaleFactor)
        annotationCanvas.frame = docBounds
        annotationCanvas.backingImage = item.image
        annotationCanvas.backingScaleFactor = scaleFactor
        hasPerformedInitialFit = false
        fitDocumentInViewportIfNeeded()
        selectInitialDefaultToolIfNeeded()
        refreshToolbar()
    }

    private func setupHierarchy() {
        wantsLayer = true
        autoresizingMask = [.width, .height]

        let clipView = CenteredClipView()
        clipView.drawsBackground = true
        clipView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.contentView = clipView
        scrollView.frame = CGRect(x: 0, y: 66, width: bounds.width, height: max(120, bounds.height - 66))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.2
        scrollView.maxMagnification = 4.0
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.documentView = documentView

        addSubview(scrollView)
    }

    public override func layout() {
        super.layout()
        fitDocumentInViewportIfNeeded()
        layoutToolbarFrame()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            fitDocumentInViewportIfNeeded()
            if !annotationCanvas.isEditingText {
                window?.makeFirstResponder(documentView)
            }
        }
    }

    private func fitDocumentInViewportIfNeeded() {
        guard !hasPerformedInitialFit,
              scrollView.bounds.width > 40,
              scrollView.bounds.height > 40,
              logicalSize.width > 0,
              logicalSize.height > 0 else {
            return
        }
        hasPerformedInitialFit = true
        let availW = max(80, scrollView.bounds.width - 40)
        let availH = max(80, scrollView.bounds.height - 40)
        let fit = min(1.0, min(availW / logicalSize.width, availH / logicalSize.height))
        scrollView.magnification = max(scrollView.minMagnification, fit)
    }

    private func wireCallbacks() {
        annotationCanvas.onDocumentChanged = { [weak self] in
            self?.refreshToolbar()
        }
        annotationCanvas.onTextEditingChanged = { [weak self] isEditing in
            self?.hotkeyManager.setSuspended(isEditing, reason: .textInputActive)
        }
        documentView.onConfirmRequested = { [weak self] in
            self?.confirmAndSave()
        }
        documentView.onSaveRequested = { [weak self] in
            self?.saveImageToFile()
        }
        documentView.onCancelRequested = { [weak self] in
            self?.cancelEditing()
        }
        documentView.onShortcutKey = { [weak self] key in
            self?.handleShortcutKey(key) ?? false
        }
        documentView.onCopyInspectorHex = { [weak self] hex in
            ClipboardWriter.writeText(hex)
            FeedbackToastHUD.shared.show(
                message: "已复制色值 \(hex)",
                symbol: PluggableFeature.inspector.symbolName,
                onScreen: self?.window?.screen?.visibleFrame
            )
        }
    }

    /// Starts in neutral browse mode (no drawing tool active) so viewing/scrolling never accidentally draws.
    private func selectInitialDefaultToolIfNeeded() {
        activeTool = .pointer
        annotationCanvas.activeTool = activeTool
        documentView.activeTool = activeTool
    }

    public func syncWithRegistry() {
        if case .feature(let feature) = activeTool, !registry.isEnabled(feature) {
            activeTool = .pointer
        }
        if !registry.isEnabled(.inspector) && isInspectorActive {
            isInspectorActive = false
            documentView.inspectorEngine = nil
            documentView.inspectorSnapshot = nil
        }
        if !registry.isEnabled(.watermark) && isWatermarkActive {
            isWatermarkActive = false
        }
        annotationCanvas.activeTool = activeTool
        documentView.activeTool = activeTool
        annotationCanvas.activeColor = registry.isPaletteVisible ? activeColor : registry.defaultColor
        annotationCanvas.activeStrokeWidth = registry.isPaletteVisible ? activeStrokeWidth : registry.defaultStrokeWidth
        annotationCanvas.defaultFontSize = activeFontSize
        annotationCanvas.activeTextStyle = registry.isPaletteVisible ? activeTextStyle : registry.defaultTextStyle
        annotationCanvas.highlightMode = registry.highlightMode
        annotationCanvas.mosaicPixelScale = registry.mosaicPixelScale
        annotationCanvas.mosaicStyle = registry.mosaicStyle
        annotationCanvas.needsDisplay = true
        documentView.needsDisplay = true
        refreshToolbar()
    }

    public func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        if annotationCanvas.isEditingText {
            return false
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "z" {
                let handled = annotationCanvas.handleKeyDown(event)
                if handled { refreshToolbar() }
                return handled
            }
            if key == "c" {
                confirmAndSave()
                return true
            }
            if key == "s" {
                saveImageToFile()
                return true
            }
        }
        return false
    }

    private func handleShortcutKey(_ key: String) -> Bool {
        guard !annotationCanvas.isEditingText,
              let feature = registry.feature(forShortcut: key),
              !Self.disabledPlugins.contains(feature) else {
            return false
        }
        if feature.isAnnotationTool {
            let next: ActiveTool = (activeTool == .feature(feature)) ? .pointer : .feature(feature)
            selectTool(next)
            return true
        }
        if feature.isToolbarActionPlugin {
            triggerActionPlugin(feature)
            return true
        }
        return false
    }

    private func selectTool(_ tool: ActiveTool) {
        if isInspectorActive {
            isInspectorActive = false
            documentView.inspectorEngine = nil
            documentView.inspectorSnapshot = nil
        }
        activeTool = registry.reconciledTool(for: tool)
        annotationCanvas.activeTool = activeTool
        documentView.activeTool = activeTool
        window?.invalidateCursorRects(for: documentView)
        documentView.refreshCursorForCurrentMouseLocation()
        refreshToolbar()

        if activeTool == .feature(.text) {
            annotationCanvas.spawnDefaultTextEditorInSelection(preferredVisibleRect: scrollView.documentVisibleRect)
        } else if !annotationCanvas.isEditingText {
            window?.makeFirstResponder(documentView)
        }
    }

    private func triggerActionPlugin(_ plugin: PluggableFeature) {
        guard registry.isEnabled(plugin), !Self.disabledPlugins.contains(plugin) else { return }
        switch plugin {
        case .ocr:
            runOCRPlugin()
        case .smartRedact:
            runSmartRedactPlugin()
        case .inspector:
            toggleInspectorPlugin()
        case .watermark:
            isWatermarkActive.toggle()
            FeedbackToastHUD.shared.show(
                message: isWatermarkActive ? "已开启「\(registry.watermarkPosition.title)」水印，保存/导出时自动叠加" : "已关闭本次输出水印",
                symbol: PluggableFeature.watermark.symbolName,
                onScreen: window?.screen?.visibleFrame,
                anchorRect: window?.frame,
                duration: 1.5
            )
            refreshToolbar()
        case .tableExtract:
            runTableExtractPlugin()
        case .subjectLift:
            runSubjectLiftPlugin()
        default:
            break
        }
    }

    private func currentRenderedImageForVision() -> CGImage? {
        guard let sourceImage else { return nil }
        annotationCanvas.commitActiveTextEditorIfNeeded()
        return CompositeRenderer.renderFullImage(
            source: sourceImage,
            logicalSize: logicalSize,
            items: annotationCanvas.document.items,
            mosaicCache: annotationCanvas.mosaicCache,
            mosaicStyle: registry.mosaicStyle
        ) ?? sourceImage
    }

    private func currentRenderedOutputImage() -> CGImage? {
        guard var output = currentRenderedImageForVision() else { return nil }
        if isWatermarkActive,
           registry.isEnabled(.watermark),
           let stamped = WatermarkPlugin.applyWatermark(
            to: output,
            scaleFactor: scaleFactor,
            config: registry.watermarkConfig
           ) {
            output = stamped
        }
        return output
    }

    private func runOCRPlugin() {
        guard let targetImage = currentRenderedImageForVision() else { return }
        let screenFrame = window?.screen?.visibleFrame
        let anchor = window?.frame
        let task = Task { @MainActor [weak self] in
            do {
                let result = try await OCRBarcodePlugin.recognize(in: targetImage)
                guard !Task.isCancelled else { return }
                let _ = self
                if let text = result.preferredClipboardText {
                    ClipboardWriter.writeText(text)
                    let detectedURL = result.detectedURL
                    FeedbackToastHUD.shared.show(
                        message: result.toastSummary,
                        symbol: result.toastSymbolName,
                        onScreen: screenFrame,
                        anchorRect: anchor,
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
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(
                    message: "识别失败：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: anchor
                )
            }
        }
        activeTasks.append(task)
    }

    private func runSmartRedactPlugin() {
        guard let sourceImage else { return }
        let docBounds = CGRect(origin: .zero, size: logicalSize)
        let pixelScale = registry.mosaicPixelScale
        let includeFaces = registry.smartRedactIncludeFaces
        let screenFrame = window?.screen?.visibleFrame
        let anchor = window?.frame
        FeedbackToastHUD.shared.show(
            message: includeFaces ? "正在扫描图片内的敏感信息与人脸头像…" : "正在扫描图片内的敏感信息…",
            symbol: PluggableFeature.smartRedact.symbolName,
            onScreen: screenFrame,
            anchorRect: anchor,
            duration: 1.0
        )

        let task = Task { @MainActor [weak self] in
            do {
                let result = try await SmartRedactPlugin.generateRedactionResult(
                    in: sourceImage,
                    selectionRectInView: docBounds,
                    pixelScale: pixelScale,
                    includeFaces: includeFaces
                )
                guard let self, !Task.isCancelled else { return }
                let mosaicItems = result.allItems
                if mosaicItems.isEmpty {
                    FeedbackToastHUD.shared.show(
                        message: includeFaces ? "未在图片内识别到敏感信息或人脸头像" : "未在图片内识别到敏感信息",
                        symbol: "info.circle.fill",
                        onScreen: screenFrame,
                        anchorRect: anchor,
                        duration: 2.0
                    )
                } else {
                    self.annotationCanvas.document.appendBatch(mosaicItems)
                    self.annotationCanvas.document.selectedItemID = nil
                    self.annotationCanvas.needsDisplay = true
                    self.refreshToolbar()
                    FeedbackToastHUD.shared.show(
                        message: result.toastSummary,
                        symbol: PluggableFeature.smartRedact.symbolName,
                        onScreen: screenFrame,
                        anchorRect: anchor,
                        duration: 2.0
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(
                    message: "智能脱敏失败：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: anchor,
                    duration: 2.2
                )
            }
        }
        activeTasks.append(task)
    }

    private func toggleInspectorPlugin() {
        isInspectorActive.toggle()
        if isInspectorActive, let sourceImage {
            documentView.inspectorEngine = PixelInspectorEngine(image: sourceImage)
            documentView.refreshCursorForCurrentMouseLocation()
        } else {
            documentView.inspectorEngine = nil
            documentView.inspectorSnapshot = nil
            documentView.refreshCursorForCurrentMouseLocation()
        }
        refreshToolbar()
    }

    private func runTableExtractPlugin() {
        guard let targetImage = currentRenderedImageForVision() else { return }
        let screenFrame = window?.screen?.visibleFrame
        let anchor = window?.frame
        guard targetImage.width >= 48, targetImage.height >= 48 else {
            FeedbackToastHUD.shared.show(
                message: "当前图片过小，不支持表格提取",
                symbol: "info.circle.fill",
                onScreen: screenFrame,
                anchorRect: anchor,
                duration: 2.2
            )
            return
        }

        FeedbackToastHUD.shared.show(
            message: "正在识别图片内的表格结构…",
            symbol: PluggableFeature.tableExtract.symbolName,
            onScreen: screenFrame,
            anchorRect: anchor,
            duration: 1.0
        )

        let task = Task { @MainActor in
            do {
                let table = try await TableExtractPlugin.extractTable(from: targetImage)
                guard !Task.isCancelled else { return }
                if let table, table.isValidTable {
                    ClipboardWriter.writeTable(
                        tsv: table.tsv,
                        markdown: table.markdown,
                        html: table.html,
                        preferMarkdownAsPlainText: true
                    )
                    FeedbackToastHUD.shared.show(
                        message: "已提取 \(table.rowCount)×\(table.columnCount) 表格并复制",
                        symbol: PluggableFeature.tableExtract.symbolName,
                        onScreen: screenFrame,
                        anchorRect: anchor
                    )
                } else {
                    FeedbackToastHUD.shared.show(
                        message: "当前图片未识别到支持的表格结构",
                        symbol: "info.circle.fill",
                        onScreen: screenFrame,
                        anchorRect: anchor,
                        duration: 2.4
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(
                    message: "当前图片不支持表格提取：\(error.localizedDescription)",
                    symbol: "exclamationmark.triangle",
                    onScreen: screenFrame,
                    anchorRect: anchor,
                    duration: 2.5
                )
            }
        }
        activeTasks.append(task)
    }

    private func runSubjectLiftPlugin() {
        guard let targetImage = currentRenderedImageForVision() else { return }
        let screenFrame = window?.screen?.visibleFrame
        let anchor = window?.frame
        let scale = scaleFactor
        let task = Task { @MainActor in
            do {
                let lifted = try await SubjectLiftPlugin.liftSubject(from: targetImage)
                guard !Task.isCancelled else { return }
                let pointSize = CGSize(
                    width: CGFloat(lifted.width) / max(1.0, scale),
                    height: CGFloat(lifted.height) / max(1.0, scale)
                )
                ClipboardWriter.writeImage(lifted, pointSize: pointSize)
                FeedbackToastHUD.shared.show(
                    message: "已抠出透明主体贴纸并复制",
                    symbol: PluggableFeature.subjectLift.symbolName,
                    onScreen: screenFrame,
                    anchorRect: anchor
                )
            } catch {
                guard !Task.isCancelled else { return }
                FeedbackToastHUD.shared.show(
                    message: error.localizedDescription,
                    symbol: "exclamationmark.circle",
                    onScreen: screenFrame,
                    anchorRect: anchor
                )
            }
        }
        activeTasks.append(task)
    }

    private func refreshToolbar() {
        let doc = annotationCanvas.document
        var activePlugins: Set<PluggableFeature> = []
        if isInspectorActive {
            activePlugins.insert(.inspector)
        }
        if isWatermarkActive {
            activePlugins.insert(.watermark)
        }

        let actions = FloatingToolbarActions(
            onSelectTool: { [weak self] tool in
                self?.selectTool(tool)
            },
            onSelectColor: { [weak self] color in
                guard let self else { return }
                self.activeColor = color
                self.annotationCanvas.activeColor = color
                self.annotationCanvas.updateActiveTextColor(color)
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
                self.refreshToolbar()
            },
            onSelectTextStyle: { [weak self] style in
                guard let self else { return }
                self.activeTextStyle = style
                self.annotationCanvas.updateActiveTextStyle(style)
                self.refreshToolbar()
            },
            onTriggerScrollCapture: {},
            onTriggerActionPlugin: { [weak self] plugin in
                self?.triggerActionPlugin(plugin)
            },
            onSaveToFile: { [weak self] format in
                self?.saveImageToFile(format: format)
            },
            onUndo: { [weak self] in
                if self?.annotationCanvas.document.undo() == true {
                    self?.annotationCanvas.document.selectedItemID = nil
                    self?.annotationCanvas.needsDisplay = true
                    self?.refreshToolbar()
                }
            },
            onRedo: { [weak self] in
                if self?.annotationCanvas.document.redo() == true {
                    self?.annotationCanvas.document.selectedItemID = nil
                    self?.annotationCanvas.needsDisplay = true
                    self?.refreshToolbar()
                }
            },
            onCancel: { [weak self] in
                self?.cancelEditing()
            },
            onConfirm: { [weak self] in
                self?.confirmAndSave()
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
            activeTextStyle: activeTextStyle,
            canUndo: doc.canUndo,
            canRedo: doc.canRedo,
            activePluginFeatures: activePlugins,
            isPreviewMode: false,
            hidePointerTool: true,
            hideScrollCaptureButton: true,
            hideActionPlugins: false,
            disabledActionPlugins: Self.disabledPlugins,
            maxWidth: max(360, bounds.width - 24),
            confirmTooltip: "保存修改并复制到剪贴板 (Return)",
            cancelTooltip: "返回工作台 (Esc)",
            actions: actions
        )

        if let existing = toolbarHostView {
            existing.rootView = toolbarView
        } else {
            let host = NSHostingView(rootView: toolbarView)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(host)
            toolbarHostView = host
        }
        layoutToolbarFrame()
    }

    private func layoutToolbarFrame() {
        guard let host = toolbarHostView else { return }
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = host.intrinsicContentSize
        }
        let dockHeight = max(66.0, ceil(size.height) + 24.0)
        scrollView.frame = CGRect(
            x: 0,
            y: dockHeight,
            width: bounds.width,
            height: max(120, bounds.height - dockHeight)
        )
        host.frame = CGRect(
            x: max(12, (bounds.width - size.width) / 2.0).rounded(),
            y: max(12, ((dockHeight - size.height) / 2.0).rounded()),
            width: size.width,
            height: size.height
        )
    }

    private func updateHoverTooltip(_ tooltip: HoveredToolbarTooltip?) {
        guard let tooltip, let toolbarHost = toolbarHostView else {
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
            addSubview(host)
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
            in: bounds
        )
        host.isHidden = false
    }

    public func confirmAndSave() {
        let screenFrame = window?.screen?.visibleFrame
        guard let composited = currentRenderedOutputImage() else {
            onCancel()
            return
        }

        let copied = ClipboardWriter.writeImage(composited, pointSize: logicalSize)
        onSaveEditedImage(composited, logicalSize, scaleFactor)
        teardown()
        onCancel()
        if copied {
            FeedbackToastHUD.shared.show(message: "已更新工作台图片并复制到剪贴板", onScreen: screenFrame)
        }
    }

    public func saveImageToFile(format: ImageExportFormat = .png) {
        guard let composited = currentRenderedOutputImage() else { return }
        if ClipboardWriter.saveImageWithPanel(composited, pointSize: logicalSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存 \(format.displayTitle) 文件", onScreen: window?.screen?.visibleFrame)
        }
    }

    public func cancelEditing() {
        teardown()
        onCancel()
    }

    public func teardown() {
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        cancelActiveTasks()
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        annotationCanvas.teardown()
        documentView.clearImage()
        sourceImage = nil
        tooltipHostView?.removeFromSuperview()
        tooltipHostView = nil
    }

    private func cancelActiveTasks() {
        for task in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
    }
}

/// Document view inside the enlarged editor hosting the image, non-draggable `AnnotationCanvasView`,
/// and optional `PixelInspectorEngine` loupe overlay.
@MainActor
private final class WorkbenchEnlargedDocumentView: NSView {
    private var image: CGImage?
    private var scaleFactor: CGFloat
    private let annotationCanvas: AnnotationCanvasView
    private var hoverTrackingArea: NSTrackingArea?

    var activeTool: ActiveTool = .pointer {
        didSet {
            window?.invalidateCursorRects(for: self)
            refreshCursorForCurrentMouseLocation()
        }
    }
    var inspectorEngine: PixelInspectorEngine? {
        didSet {
            if inspectorEngine == nil {
                inspectorSnapshot = nil
            }
            needsDisplay = true
        }
    }
    var inspectorSnapshot: PixelInspectorSnapshot? {
        didSet { needsDisplay = true }
    }

    var onConfirmRequested: (() -> Void)?
    var onSaveRequested: (() -> Void)?
    var onCancelRequested: (() -> Void)?
    var onShortcutKey: ((String) -> Bool)?
    var onCopyInspectorHex: ((String) -> Void)?

    override var acceptsFirstResponder: Bool { true }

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

    func updateImage(_ newImage: CGImage, logicalSize: CGSize, scaleFactor: CGFloat) {
        self.image = newImage
        self.scaleFactor = max(1.0, scaleFactor)
        self.frame = CGRect(origin: .zero, size: logicalSize)
        needsDisplay = true
    }

    func clearImage() {
        image = nil
        inspectorEngine = nil
        inspectorSnapshot = nil
        needsDisplay = true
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

    func desiredCursor(at point: CGPoint) -> NSCursor? {
        if annotationCanvas.activeTextBoxContains(point) {
            return nil
        }
        if inspectorEngine != nil {
            return .crosshair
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
        if let engine = inspectorEngine {
            inspectorSnapshot = engine.inspect(viewPoint: point, viewSize: bounds.size, scaleFactor: scaleFactor)
        }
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
        if let engine = inspectorEngine {
            inspectorSnapshot = engine.inspect(viewPoint: point, viewSize: bounds.size, scaleFactor: scaleFactor)
        }
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        inspectorSnapshot = nil
        NSCursor.arrow.set()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let engine = inspectorEngine {
            inspectorSnapshot = engine.inspect(viewPoint: point, viewSize: bounds.size, scaleFactor: scaleFactor)
        }
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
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
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        _ = annotationCanvas.handleMouseUp()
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
        if let snapshot = inspectorSnapshot,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.isEmpty {
                onCopyInspectorHex?(snapshot.color.hexString)
                return
            } else if flags == .shift {
                onCopyInspectorHex?(snapshot.color.rgbString)
                return
            }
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

// MARK: - Read-Only Enlarged Preview (Combi Mode — No Toolbar / No Editing)

/// SwiftUI wrapper presenting a crisp zoomable read-only preview of a Workbench item
/// when enlarged inside Combi Mode (no toolbar or editing tools).
public struct WorkbenchReadOnlyPreviewRepresentable: NSViewRepresentable {
    public let item: WorkbenchItem
    public let onClose: @MainActor () -> Void

    public init(item: WorkbenchItem, onClose: @escaping @MainActor () -> Void) {
        self.item = item
        self.onClose = onClose
    }

    public func makeNSView(context: Context) -> WorkbenchReadOnlyPreviewContainerView {
        WorkbenchReadOnlyPreviewContainerView(item: item, onClose: onClose)
    }

    public func updateNSView(_ nsView: WorkbenchReadOnlyPreviewContainerView, context: Context) {
        if nsView.currentItemID != item.id {
            nsView.loadItem(item)
        }
    }

    public static func dismantleNSView(_ nsView: WorkbenchReadOnlyPreviewContainerView, coordinator: ()) {
        nsView.teardown()
    }
}

@MainActor
public final class WorkbenchReadOnlyPreviewContainerView: NSView {
    public private(set) var currentItemID: UUID
    private var logicalSize: CGSize
    private let onClose: @MainActor () -> Void
    private let scrollView = NSScrollView()
    private let documentView: WorkbenchReadOnlyDocumentView
    private var hasPerformedInitialFit: Bool = false

    public init(item: WorkbenchItem, onClose: @escaping @MainActor () -> Void) {
        self.currentItemID = item.id
        self.logicalSize = item.logicalSize
        self.onClose = onClose
        self.documentView = WorkbenchReadOnlyDocumentView(
            frame: CGRect(origin: .zero, size: item.logicalSize),
            image: item.image
        )
        super.init(frame: CGRect(x: 0, y: 0, width: 720, height: 500))

        wantsLayer = true
        autoresizingMask = [.width, .height]

        let clipView = CenteredClipView()
        clipView.drawsBackground = true
        clipView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.contentView = clipView
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.2
        scrollView.maxMagnification = 4.0
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.documentView = documentView

        documentView.onCancelRequested = { [weak self] in
            self?.onClose()
        }
        addSubview(scrollView)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func loadItem(_ item: WorkbenchItem) {
        currentItemID = item.id
        logicalSize = item.logicalSize
        documentView.updateImage(item.image, logicalSize: item.logicalSize)
        hasPerformedInitialFit = false
        fitDocumentIfNeeded()
    }

    public override func layout() {
        super.layout()
        fitDocumentIfNeeded()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            fitDocumentIfNeeded()
            window?.makeFirstResponder(documentView)
        }
    }

    private func fitDocumentIfNeeded() {
        guard !hasPerformedInitialFit,
              scrollView.bounds.width > 40,
              scrollView.bounds.height > 40,
              logicalSize.width > 0,
              logicalSize.height > 0 else {
            return
        }
        hasPerformedInitialFit = true
        let availW = max(80, scrollView.bounds.width - 40)
        let availH = max(80, scrollView.bounds.height - 40)
        let fit = min(1.0, min(availW / logicalSize.width, availH / logicalSize.height))
        scrollView.magnification = max(scrollView.minMagnification, fit)
    }

    public func teardown() {
        documentView.clearImage()
    }
}

@MainActor
private final class WorkbenchReadOnlyDocumentView: NSView {
    private var image: CGImage?
    var onCancelRequested: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    init(frame: CGRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateImage(_ newImage: CGImage, logicalSize: CGSize) {
        self.image = newImage
        self.frame = CGRect(origin: .zero, size: logicalSize)
        needsDisplay = true
    }

    func clearImage() {
        image = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let image else { return }
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancelRequested?()
            return
        }
        super.keyDown(with: event)
    }
}
