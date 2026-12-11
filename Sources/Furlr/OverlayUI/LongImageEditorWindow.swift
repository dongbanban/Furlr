import AppKit
import SwiftUI

/// Source context for standalone `LongImageEditorWindow` annotation sessions.
public enum ImageEditorSourceKind: Equatable, Sendable {
    case longScreenshot
    case clipboardImage(filename: String?)
    case pinnedImage

    public var windowTitlePrefix: String {
        switch self {
        case .longScreenshot:
            return "长截图标注"
        case .clipboardImage(let filename):
            if let filename, !filename.isEmpty {
                return "剪贴板标注 · \(filename)"
            }
            return "剪贴板标注"
        case .pinnedImage:
            return "贴图标注"
        }
    }

    public var scanSubjectTitle: String {
        switch self {
        case .longScreenshot:
            return "长图"
        case .clipboardImage, .pinnedImage:
            return "图片"
        }
    }
}

/// Adaptive scrollable editor window for stitched long images, clipboard images, and pinned images.
/// Reuses `AnnotationCanvasView`, `FeatureRegistry`, `FloatingToolbarView`, and `CompositeRenderer`
/// so all enabled annotation modules work identically to static screenshots.
@MainActor
public final class LongImageEditorWindow: NSWindow, NSWindowDelegate {
    /// Deterministic initial/minimum content dimensions and bottom toolbar dock height for the editor window.
    public struct WindowLayoutMetrics: Equatable, Sendable {
        public let initialContentSize: CGSize
        public let minContentSize: CGSize
        public let bottomDockHeight: CGFloat

        public init(initialContentSize: CGSize, minContentSize: CGSize, bottomDockHeight: CGFloat) {
            self.initialContentSize = initialContentSize
            self.minContentSize = minContentSize
            self.bottomDockHeight = bottomDockHeight
        }
    }

    public let sourceKind: ImageEditorSourceKind
    private var stitchedImage: CGImage?
    private let logicalSize: CGSize
    private let scaleFactor: CGFloat
    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager

    private let scrollView = NSScrollView()
    private let documentContainerView: LongImageDocumentView
    private let annotationCanvas: AnnotationCanvasView
    private var editorRootView: LongImageEditorRootView?
    private var toolbarHostView: NSHostingView<FloatingToolbarView>?
    private var tooltipHostView: PassthroughTooltipHostView?
    private var currentToolbarSize: CGSize = .zero
    private var currentBottomDockHeight: CGFloat = 64.0
    private var hasCompletedInitialLayout: Bool = false

    private var activeTool: ActiveTool = .pointer
    private var activeColor: AnnotationColorPreset
    private var activeStrokeWidth: StrokeWidthPreset
    private var activeFontSize: CGFloat
    private var isInspectorActive: Bool = false
    private var isBackdropActive: Bool = false
    private var activeTasks: [Task<Void, Never>] = []
    private var onConfirmSaveToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)?
    private var onFinished: (() -> Void)?

    /// Current floating toolbar frame inside `contentView` bounds (exposed for geometry verification).
    public var toolbarFrameInContentView: CGRect? {
        toolbarHostView?.frame
    }

    /// Current image scroll viewport frame inside `contentView` bounds (exposed for geometry verification).
    public var scrollViewFrameInContentView: CGRect {
        scrollView.frame
    }

    public static func disabledActionPlugins(for sourceKind: ImageEditorSourceKind) -> Set<PluggableFeature> {
        switch sourceKind {
        case .longScreenshot:
            return [.pin, .backdrop]
        case .clipboardImage, .pinnedImage:
            return []
        }
    }

    /// Computes roomy initial and minimum content dimensions that always accommodate the full
    /// floating toolbar with generous horizontal breathing room while staying within `screenVisibleFrame`.
    public static func preferredWindowMetrics(
        logicalImageSize: CGSize,
        toolbarSize: CGSize,
        screenVisibleFrame: CGRect,
        titleBarHeight: CGFloat = 32.0
    ) -> WindowLayoutMetrics {
        let safeToolbarWidth = max(0, ceil(toolbarSize.width))
        let safeToolbarHeight = max(0, ceil(toolbarSize.height))
        let safeImageWidth = max(0, ceil(logicalImageSize.width))
        let safeImageHeight = max(0, ceil(logicalImageSize.height))
        let safeTitleBar = max(0, ceil(titleBarHeight))

        let bottomDockHeight = max(64.0, safeToolbarHeight + 24.0)
        let toolbarMinHorizontalMargin: CGFloat = 24.0
        let toolbarComfortableHorizontalMargin: CGFloat = 40.0
        let canvasHorizontalPadding: CGFloat = 64.0
        let canvasVerticalPadding: CGFloat = 48.0

        let baselineMinWidth: CGFloat = 560.0
        let baselineMinHeight: CGFloat = 460.0
        let comfortableInitialMinWidth: CGFloat = 760.0
        let comfortableInitialMinHeight: CGFloat = 540.0

        let maxScreenContentWidth = max(320.0, floor(screenVisibleFrame.width - 24.0))
        let maxScreenContentHeight = max(280.0, floor(screenVisibleFrame.height - safeTitleBar - 24.0))

        let desiredMinWidth = max(baselineMinWidth, safeToolbarWidth + toolbarMinHorizontalMargin * 2.0)
        let minWidth = min(desiredMinWidth, maxScreenContentWidth)
        let minHeight = min(baselineMinHeight, maxScreenContentHeight)

        let preferredMaxInitialWidth = max(
            minWidth,
            min(maxScreenContentWidth, floor(screenVisibleFrame.width * 0.88))
        )
        let preferredMaxInitialHeight = max(
            minHeight,
            min(maxScreenContentHeight, floor(screenVisibleFrame.height * 0.88 - safeTitleBar))
        )

        let desiredInitialWidth = max(
            safeImageWidth + canvasHorizontalPadding,
            safeToolbarWidth + toolbarComfortableHorizontalMargin * 2.0,
            comfortableInitialMinWidth,
            minWidth
        )
        let desiredInitialHeight = max(
            safeImageHeight + bottomDockHeight + canvasVerticalPadding,
            comfortableInitialMinHeight,
            minHeight
        )

        let initialWidth = min(desiredInitialWidth, preferredMaxInitialWidth)
        let initialHeight = min(desiredInitialHeight, preferredMaxInitialHeight)

        return WindowLayoutMetrics(
            initialContentSize: CGSize(width: initialWidth, height: initialHeight),
            minContentSize: CGSize(width: minWidth, height: minHeight),
            bottomDockHeight: bottomDockHeight
        )
    }

    /// Computes the exact pixel-aligned frame keeping the bottom floating toolbar strictly centered
    /// horizontally inside `contentBounds` and vertically centered inside the bottom dock area.
    public static func toolbarFrame(
        for toolbarSize: CGSize,
        in contentBounds: CGRect,
        bottomDockHeight: CGFloat = 64.0
    ) -> CGRect {
        let width = max(0, ceil(toolbarSize.width))
        let height = max(0, ceil(toolbarSize.height))
        let dockHeight = max(bottomDockHeight, height + 24.0)
        let x = ((contentBounds.width - width) / 2.0).rounded()
        let y = max(12.0, ((dockHeight - height) / 2.0).rounded())
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private var disabledActionPlugins: Set<PluggableFeature> {
        Self.disabledActionPlugins(for: sourceKind)
    }

    public init(
        stitchedImage: CGImage,
        scaleFactor: CGFloat,
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        sourceKind: ImageEditorSourceKind = .longScreenshot,
        onConfirmSaveToWorkbench: ((CGImage, CGSize, CGFloat) -> Void)? = nil,
        onFinished: @escaping () -> Void
    ) {
        self.sourceKind = sourceKind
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

        let screenVisible = Self.activeMouseScreenVisibleFrame()
        let initialSeedRect = CGRect(
            x: screenVisible.midX - 380,
            y: screenVisible.midY - 270,
            width: 760,
            height: 540
        )

        super.init(
            contentRect: initialSeedRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        self.title = "\(sourceKind.windowTitlePrefix)（\(stitchedImage.width) × \(stitchedImage.height)）"
        self.isReleasedWhenClosed = false
        self.delegate = self

        setupContentHierarchy()
        wireCallbacks()
        refreshToolbar()
        applyInitialWindowGeometry(within: screenVisible)
        hasCompletedInitialLayout = true
        layoutEditorSubviews()
        applyInitialViewportLayout()
    }

    private static func activeMouseScreenVisibleFrame() -> CGRect {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    private func currentTitleBarHeight() -> CGFloat {
        let probeContent = CGRect(x: 0, y: 0, width: 400, height: 400)
        return max(0, frameRect(forContentRect: probeContent).height - probeContent.height)
    }

    private func centeredWindowFrame(
        forContentSize contentSize: CGSize,
        within visibleFrame: CGRect,
        preservingCurrentCenter: Bool
    ) -> CGRect {
        let targetFrameSize = frameRect(forContentRect: CGRect(origin: .zero, size: contentSize)).size
        let centerX = preservingCurrentCenter ? frame.midX : visibleFrame.midX
        let centerY = preservingCurrentCenter ? frame.midY : visibleFrame.midY
        let rawX = centerX - targetFrameSize.width / 2.0
        let rawY = centerY - targetFrameSize.height / 2.0
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - targetFrameSize.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - targetFrameSize.height)
        let clampedX = min(max(visibleFrame.minX, rawX), maxX)
        let clampedY = min(max(visibleFrame.minY, rawY), maxY)
        return CGRect(
            x: clampedX.rounded(),
            y: clampedY.rounded(),
            width: targetFrameSize.width.rounded(),
            height: targetFrameSize.height.rounded()
        )
    }

    private func applyInitialWindowGeometry(within screenVisible: CGRect) {
        let metrics = Self.preferredWindowMetrics(
            logicalImageSize: logicalSize,
            toolbarSize: currentToolbarSize,
            screenVisibleFrame: screenVisible,
            titleBarHeight: currentTitleBarHeight()
        )
        currentBottomDockHeight = metrics.bottomDockHeight
        self.contentMinSize = metrics.minContentSize
        let targetFrame = centeredWindowFrame(
            forContentSize: metrics.initialContentSize,
            within: screenVisible,
            preservingCurrentCenter: false
        )
        setFrame(targetFrame, display: false)
    }

    private func updateWindowMinimumSize(for toolbarSize: CGSize, allowGrowingCurrentFrame: Bool) {
        let visibleFrame = screen?.visibleFrame ?? Self.activeMouseScreenVisibleFrame()
        let metrics = Self.preferredWindowMetrics(
            logicalImageSize: logicalSize,
            toolbarSize: toolbarSize,
            screenVisibleFrame: visibleFrame,
            titleBarHeight: currentTitleBarHeight()
        )
        currentBottomDockHeight = metrics.bottomDockHeight
        self.contentMinSize = metrics.minContentSize

        guard allowGrowingCurrentFrame, let rootBounds = contentView?.bounds else { return }
        if rootBounds.width + 0.5 < metrics.minContentSize.width
            || rootBounds.height + 0.5 < metrics.minContentSize.height {
            let expandedContent = CGSize(
                width: max(rootBounds.width, metrics.minContentSize.width),
                height: max(rootBounds.height, metrics.minContentSize.height)
            )
            let expandedFrame = centeredWindowFrame(
                forContentSize: expandedContent,
                within: visibleFrame,
                preservingCurrentCenter: true
            )
            setFrame(expandedFrame, display: true)
        }
    }

    private func setupContentHierarchy() {
        let rootView = LongImageEditorRootView(frame: contentLayoutRect)
        rootView.autoresizingMask = [.width, .height]
        rootView.onLayout = { [weak self] in
            self?.layoutEditorSubviews()
        }

        scrollView.frame = CGRect(
            x: 0,
            y: currentBottomDockHeight,
            width: rootView.bounds.width,
            height: max(100, rootView.bounds.height - currentBottomDockHeight)
        )
        scrollView.autoresizingMask = []
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.25
        scrollView.maxMagnification = 4.0
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor.windowBackgroundColor

        let centeredClipView = CenteredEditorClipView()
        centeredClipView.drawsBackground = true
        centeredClipView.backgroundColor = NSColor.windowBackgroundColor
        scrollView.contentView = centeredClipView
        scrollView.documentView = documentContainerView

        rootView.addSubview(scrollView)
        self.editorRootView = rootView
        self.contentView = rootView
    }

    private func applyInitialViewportLayout() {
        guard let centeredClipView = scrollView.contentView as? CenteredEditorClipView else { return }
        scrollView.layoutSubtreeIfNeeded()
        switch sourceKind {
        case .longScreenshot:
            // Scroll to top of the long image initially at 100% scale, keeping narrow images centered horizontally
            let proposed = NSRect(
                x: 0,
                y: max(0, logicalSize.height - scrollView.bounds.height),
                width: centeredClipView.bounds.width,
                height: centeredClipView.bounds.height
            )
            centeredClipView.scroll(to: centeredClipView.constrainBoundsRect(proposed).origin)
            scrollView.reflectScrolledClipView(centeredClipView)
        case .clipboardImage, .pinnedImage:
            // Fit oversized clipboard/pinned images cleanly inside the initial viewport without upscaling
            let availW = max(1, scrollView.bounds.width - 40)
            let availH = max(1, scrollView.bounds.height - 40)
            let fitScale = min(1.0, min(availW / max(1, logicalSize.width), availH / max(1, logicalSize.height)))
            let clampedFit = max(scrollView.minMagnification, fitScale)
            scrollView.magnification = clampedFit
            centeredClipView.scroll(to: centeredClipView.constrainBoundsRect(centeredClipView.bounds).origin)
            scrollView.reflectScrolledClipView(centeredClipView)
        }
    }

    private func layoutEditorSubviews() {
        guard let rootView = contentView else { return }
        let bounds = rootView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let dockHeight = max(currentBottomDockHeight, ceil(currentToolbarSize.height) + 24.0)
        let targetScrollFrame = CGRect(
            x: 0,
            y: dockHeight,
            width: bounds.width,
            height: max(0, bounds.height - dockHeight)
        )
        if !scrollView.frame.equalTo(targetScrollFrame) {
            scrollView.frame = targetScrollFrame
        }

        if let host = toolbarHostView {
            let measuredSize = currentToolbarSize.width > 0 && currentToolbarSize.height > 0
                ? currentToolbarSize
                : measuredSizeForToolbar(host)
            let targetToolbarFrame = Self.toolbarFrame(
                for: measuredSize,
                in: bounds,
                bottomDockHeight: dockHeight
            )
            if !host.frame.equalTo(targetToolbarFrame) {
                host.frame = targetToolbarFrame
            }
        }
    }

    private func measuredSizeForToolbar(_ host: NSHostingView<FloatingToolbarView>) -> CGSize {
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = host.intrinsicContentSize
        }
        return CGSize(width: max(0, size.width), height: max(0, size.height))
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
                  !self.disabledActionPlugins.contains(feature) else {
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
            if key == "p", flags.contains(.shift), !disabledActionPlugins.contains(.pin) {
                pinCurrentImage()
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
                setZoom(1.0)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func adjustZoom(byMultiplier multiplier: CGFloat) {
        setZoom(scrollView.magnification * multiplier)
    }

    private func setZoom(_ scale: CGFloat) {
        let clamped = min(max(scale, scrollView.minMagnification), scrollView.maxMagnification)
        scrollView.magnification = clamped
    }

    /// Reconciles active tool, default annotation styles, and floating toolbar layout when Settings change mid-edit.
    public func syncWithRegistry() {
        activeTool = registry.reconciledTool(for: activeTool)
        if !registry.isEnabled(.inspector) && isInspectorActive {
            isInspectorActive = false
            documentContainerView.inspectorEngine = nil
        }
        if !registry.isEnabled(.backdrop) && isBackdropActive {
            isBackdropActive = false
        }
        annotationCanvas.activeTool = activeTool
        annotationCanvas.activeColor = registry.isPaletteVisible ? activeColor : registry.defaultColor
        annotationCanvas.activeStrokeWidth = registry.isPaletteVisible ? activeStrokeWidth : registry.defaultStrokeWidth
        annotationCanvas.defaultFontSize = activeFontSize
        annotationCanvas.highlightMode = registry.highlightMode
        annotationCanvas.mosaicPixelScale = registry.mosaicPixelScale
        annotationCanvas.mosaicStyle = registry.mosaicStyle
        annotationCanvas.needsDisplay = true
        documentContainerView.needsDisplay = true
        refreshToolbar()
    }

    public func presentAndFocus() {
        makeKeyAndOrderFront(nil)
        makeFirstResponder(documentContainerView)
        if hotkeyManager.hasSelectAllConflictSpec {
            hotkeyManager.setSuspended(true, reason: .editorWindowActive)
        }
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if hotkeyManager.hasSelectAllConflictSpec {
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

    public func windowDidResize(_ notification: Notification) {
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        tooltipHostView?.isHidden = true
        layoutEditorSubviews()
    }

    private func triggerActionPlugin(_ plugin: PluggableFeature) {
        guard registry.isEnabled(plugin), !disabledActionPlugins.contains(plugin) else { return }
        switch plugin {
        case .ocr:
            runOCRPlugin()
        case .pin:
            pinCurrentImage()
        case .smartRedact:
            runSmartRedactPlugin()
        case .inspector:
            isInspectorActive.toggle()
            documentContainerView.inspectorEngine = isInspectorActive ? stitchedImage.flatMap { PixelInspectorEngine(image: $0) } : nil
            documentContainerView.refreshCursorForCurrentMouseLocation()
            refreshToolbar()
        case .backdrop:
            isBackdropActive.toggle()
            if isBackdropActive {
                FeedbackToastHUD.shared.show(
                    message: "已启用「\(registry.backdropPreset.title)」渐变衬底",
                    symbol: PluggableFeature.backdrop.symbolName,
                    onScreen: screen?.visibleFrame
                )
            }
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

    private func renderCurrentOutput() -> (image: CGImage, logicalSize: CGSize)? {
        guard var output = renderCurrentComposited() else { return nil }
        var outputLogicalSize = logicalSize
        if isBackdropActive,
           registry.isEnabled(.backdrop),
           !disabledActionPlugins.contains(.backdrop) {
            let padding: CGFloat = 28
            if let framed = BackdropPlugin.composeBackdrop(
                around: output,
                preset: registry.backdropPreset,
                paddingPoints: padding,
                cornerRadiusPoints: 12,
                scaleFactor: scaleFactor
            ) {
                output = framed
                outputLogicalSize = CGSize(
                    width: outputLogicalSize.width + padding * 2,
                    height: outputLogicalSize.height + padding * 2
                )
            }
        }
        return (output, outputLogicalSize)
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
        let subject = sourceKind.scanSubjectTitle
        FeedbackToastHUD.shared.show(message: "正在扫描\(subject)内的敏感信息…", symbol: PluggableFeature.smartRedact.symbolName, onScreen: screenFrame, duration: 1.0)
        let task = Task { @MainActor [weak self] in
            do {
                let items = try await SmartRedactPlugin.generateMosaicItems(in: image, selectionRectInView: docBounds, pixelScale: pixelScale)
                guard let self, !Task.isCancelled else { return }
                if items.isEmpty {
                    FeedbackToastHUD.shared.show(message: "未在\(subject)内识别到敏感信息", symbol: "info.circle.fill", onScreen: screenFrame)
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
        if isBackdropActive {
            activePlugins.insert(.backdrop)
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
            onSelectBackdropPreset: { [weak self] preset in
                guard let self else { return }
                self.registry.backdropPreset = preset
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
            activeBackdropPreset: registry.backdropPreset,
            canUndo: doc.canUndo,
            canRedo: doc.canRedo,
            activePluginFeatures: activePlugins,
            isPreviewMode: false,
            hideScrollCaptureButton: true,
            hideActionPlugins: false,
            disabledActionPlugins: disabledActionPlugins,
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
            host.sizingOptions = [.intrinsicContentSize]
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.autoresizingMask = []
            rootView.addSubview(host)
            toolbarHostView = host
        }

        let size = measuredSizeForToolbar(host)
        currentToolbarSize = size
        updateWindowMinimumSize(for: size, allowGrowingCurrentFrame: hasCompletedInitialLayout)
        layoutEditorSubviews()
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
        let isLong = (sourceKind == .longScreenshot)
        var copied = false
        if let output = renderCurrentOutput() {
            copied = ClipboardWriter.writeImage(output.image, pointSize: output.logicalSize)
            if copied, workbenchEnabled {
                saveCallback?(output.image, output.logicalSize, scaleFactor)
            }
        }
        closeAndRelease()
        if copied {
            let message: String
            if workbenchEnabled {
                message = isLong ? "长图已复制到剪贴板并存入工作台" : "已复制到剪贴板并存入工作台"
            } else {
                message = "已复制到剪贴板"
            }
            FeedbackToastHUD.shared.show(message: message, onScreen: targetScreenFrame)
        }
    }

    public func pinCurrentImage() {
        let targetScreenFrame = screen?.visibleFrame
        guard let output = renderCurrentOutput() else { return }
        closeAndRelease()
        PinOverlayManager.shared.pin(
            image: output.image,
            logicalImageSize: output.logicalSize,
            withinScreenVisibleFrame: targetScreenFrame
        )
    }

    public func saveToFile(format: ImageExportFormat = .png) {
        guard let output = renderCurrentOutput() else { return }
        if ClipboardWriter.saveImageWithPanel(output.image, pointSize: output.logicalSize, format: format) {
            let message = (sourceKind == .longScreenshot)
                ? "已保存长图 \(format.displayTitle) 文件"
                : "已保存 \(format.displayTitle) 文件"
            FeedbackToastHUD.shared.show(message: message, onScreen: screen?.visibleFrame)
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
        editorRootView?.onLayout = nil
        editorRootView = nil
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

/// Root container view that keeps the scrollable image canvas and bottom floating toolbar
/// deterministically laid out and horizontally centered across every resize and toolbar update.
@MainActor
private final class LongImageEditorRootView: NSView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// NSClipView subclass keeping smaller clipboard/pinned images centered inside the editor viewport
/// while allowing oversized or tall long images to scroll freely.
@MainActor
private final class CenteredEditorClipView: NSClipView {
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
