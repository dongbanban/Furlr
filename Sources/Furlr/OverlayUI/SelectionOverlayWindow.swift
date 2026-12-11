import AppKit
import SwiftUI

/// Borderless full-screen panel covering a single display for zero-latency frozen selection.
@MainActor
public final class SelectionOverlayWindow: NSPanel {
    public let display: CapturedDisplay
    public let selectionView: SelectionView
    public let annotationCanvas: AnnotationCanvasView

    private var toolbarHostView: NSHostingView<FloatingToolbarView>?
    private var tooltipHostView: PassthroughTooltipHostView?
    private var lastToolbarRegistry: FeatureRegistry?
    private var isForwardingKeyDown: Bool = false

    public override var canBecomeKey: Bool { !ignoresMouseEvents }
    public override var canBecomeMain: Bool { false }

    public init(display: CapturedDisplay) {
        self.display = display
        let frame = display.screenFrame
        let localBounds = CGRect(origin: .zero, size: frame.size)
        self.selectionView = SelectionView(frame: localBounds)
        self.selectionView.displayImage = display.image
        self.selectionView.scaleFactor = display.scaleFactor
        self.selectionView.autoresizingMask = [.width, .height]

        self.annotationCanvas = AnnotationCanvasView(frame: localBounds)
        self.annotationCanvas.backingImage = display.image
        self.annotationCanvas.backingScaleFactor = display.scaleFactor
        self.annotationCanvas.autoresizingMask = [.width, .height]
        self.selectionView.annotationCanvas = annotationCanvas
        self.selectionView.addSubview(annotationCanvas)

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.acceptsMouseMovedEvents = true
        self.isOpaque = true
        self.backgroundColor = .clear
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        self.contentView = selectionView
        self.selectionView.toolbarFrameProvider = { [weak self] in
            guard let host = self?.toolbarHostView, !host.isHidden else { return nil }
            return host.frame
        }
    }

    /// Ensures ⌘Z / ⇧⌘Z / ⌘C / ⌫ / Esc / Return work reliably even right after clicking a toolbar button
    /// (when firstResponder may temporarily belong to the SwiftUI NSHostingView).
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
                selectionView.onConfirmRequested?()
                return true
            }
            if key == "s" {
                selectionView.onSaveRequested?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        // Guard against responder-chain re-entrancy (`SelectionView.keyDown` -> `super.keyDown` -> `SelectionOverlayWindow.keyDown`)
        // which previously caused stack overflow crashes on unhandled keys!
        if !isForwardingKeyDown,
           !annotationCanvas.isEditingText,
           firstResponder !== selectionView {
            isForwardingKeyDown = true
            let handled = selectionView.handleKeyDown(event)
            isForwardingKeyDown = false
            if handled {
                return
            }
        }
        super.keyDown(with: event)
    }

    public func updateToolbar(
        registry: FeatureRegistry,
        activeTool: ActiveTool,
        activeColor: AnnotationColorPreset,
        activeStrokeWidth: StrokeWidthPreset,
        activeFontSize: CGFloat,
        activeTextStyle: TextAnnotationStyle = .plain,
        activeBackdropPreset: BackdropPreset,
        canUndo: Bool,
        canRedo: Bool,
        activePluginFeatures: Set<PluggableFeature>,
        actions: FloatingToolbarActions
    ) {
        lastToolbarRegistry = registry

        guard let rect = selectionView.selectionRect,
              rect.width >= SelectionGeometry.minimumSelectionSide,
              rect.height >= SelectionGeometry.minimumSelectionSide,
              !selectionView.isScrollPassThroughMode else {
            hideToolbar()
            return
        }

        var wiredActions = actions
        wiredActions.onHoverTooltipChanged = { [weak self] tooltip in
            self?.updateHoverTooltip(tooltip)
        }

        let confirmTip = registry.isEnabled(.workbench)
            ? "确定并复制（同步存入工作台） (Return)"
            : "确定并复制到剪贴板 (Return)"

        let rootView = FloatingToolbarView(
            registry: registry,
            activeTool: activeTool,
            activeColor: activeColor,
            activeStrokeWidth: activeStrokeWidth,
            activeFontSize: activeFontSize,
            activeTextStyle: activeTextStyle,
            activeBackdropPreset: activeBackdropPreset,
            canUndo: canUndo,
            canRedo: canRedo,
            activePluginFeatures: activePluginFeatures,
            isPreviewMode: false,
            maxWidth: max(320, selectionView.bounds.width - 24),
            confirmTooltip: confirmTip,
            actions: wiredActions
        )

        let host: NSHostingView<FloatingToolbarView>
        if let existing = toolbarHostView {
            existing.rootView = rootView
            host = existing
        } else {
            host = NSHostingView(rootView: rootView)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            selectionView.addSubview(host)
            toolbarHostView = host
        }

        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        var fittingSize = host.fittingSize
        if fittingSize.width <= 0 || fittingSize.height <= 0 {
            fittingSize = host.intrinsicContentSize
        }
        let toolbarFrame = SelectionGeometry.toolbarFrame(
            for: rect,
            toolbarSize: fittingSize,
            in: selectionView.bounds
        )
        host.frame = toolbarFrame
        host.isHidden = false
        host.layoutSubtreeIfNeeded()
    }

    public func hideToolbar() {
        toolbarHostView?.isHidden = true
        updateHoverTooltip(nil)
        HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()
        FloatingHoverTooltipManager.shared.hide()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
    }

    public func updateHoverTooltip(_ tooltip: HoveredToolbarTooltip?) {
        guard let tooltip,
              let toolbarHost = toolbarHostView,
              !toolbarHost.isHidden else {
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
            selectionView.addSubview(host)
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
            in: selectionView.bounds
        )
        host.isHidden = false
    }

    /// Switches between frozen interactive capture mode and transparent mouse-pass-through scroll border.
    /// Releases the heavy frozen desktop Retina image & lazy mosaic cache immediately once in scroll mode.
    public func setScrollPassThrough(_ enabled: Bool) {
        selectionView.isScrollPassThroughMode = enabled
        annotationCanvas.isHidden = enabled
        ignoresMouseEvents = enabled
        isOpaque = !enabled
        backgroundColor = .clear
        if enabled {
            hideToolbar()
            selectionView.invalidateSelectionDragHover()
            selectionView.displayImage = nil
            selectionView.inspectorEngine = nil
            selectionView.snapWindowCandidates = []
            annotationCanvas.backingImage = nil
            annotationCanvas.mosaicCache.invalidate()
        }
    }

    /// Zero-trace teardown: releases display image, annotation buffers, lazy mosaic cache, and closes panel immediately.
    public func teardown() {
        hideToolbar()
        selectionView.invalidateSelectionDragHover()
        tooltipHostView?.removeFromSuperview()
        tooltipHostView = nil
        toolbarHostView?.removeFromSuperview()
        toolbarHostView = nil
        lastToolbarRegistry = nil
        annotationCanvas.teardown()
        annotationCanvas.removeFromSuperview()
        selectionView.annotationCanvas = nil
        selectionView.displayImage = nil
        selectionView.selectionRect = nil
        selectionView.inspectorEngine = nil
        selectionView.snapWindowCandidates = []
        selectionView.onSelectionBegan = nil
        selectionView.onSelectionChanged = nil
        selectionView.onSelectionCommitted = nil
        selectionView.onConfirmRequested = nil
        selectionView.onSaveRequested = nil
        selectionView.onCancelRequested = nil
        selectionView.onDismissInspector = nil
        selectionView.onKeyCommand = nil
        selectionView.onCopyInspectorHex = nil
        selectionView.toolbarFrameProvider = nil
        orderOut(nil)
        close()
    }
}
