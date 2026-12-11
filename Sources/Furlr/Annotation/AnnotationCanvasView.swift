import AppKit
import CoreGraphics

/// Interactive non-destructive annotation canvas supporting:
/// - Creating Rectangle, Arrow, Highlight (freehand + Shift horizontal lock / rect),
///   auto-spawned draggable & removable Text box, Mosaic, and direct-draggable Counter badges
/// - Secondary click selection, dragging, handle resizing, text double-click re-editing,
///   recoloring, deletion (`⌫`), and snapshot `⌘Z` / `⇧⌘Z` undo/redo
/// - Lazy mosaic texture caching allocated strictly on demand
@MainActor
public final class AnnotationCanvasView: NSView, NSTextViewDelegate {
    public let document: AnnotationDocument
    public let mosaicCache = LazyMosaicCache()

    /// Backing full-canvas image used exclusively when lazily generating mosaic preview textures.
    public var backingImage: CGImage? {
        didSet {
            if backingImage == nil {
                mosaicCache.invalidate()
            }
            cachedTextSnapBoxes = nil
            cachedTextSnapBounds = nil
            textSnapTask?.cancel()
            textSnapTask = nil
            needsDisplay = true
        }
    }

    public var backingScaleFactor: CGFloat = 2.0

    /// Optional clip region (e.g. active selection rect in screen overlay; nil in full-image LongImageEditorWindow).
    public var clipRect: CGRect? {
        didSet {
            if clipRect != oldValue {
                cachedTextSnapBoxes = nil
                cachedTextSnapBounds = nil
                textSnapTask?.cancel()
                textSnapTask = nil
            }
            needsDisplay = true
        }
    }

    public var activeTool: ActiveTool = .pointer {
        didSet {
            if activeTool != .feature(.text) {
                commitActiveTextEditorIfNeeded()
            }
            if activeTool != .pointer && activeTool != .feature(.counter) {
                hoveredCounterID = nil
                isHoveringCounterCloseButton = false
            }
            needsDisplay = true
        }
    }

    public var activeColor: AnnotationColorPreset = .red
    public var activeStrokeWidth: StrokeWidthPreset = .medium
    public var defaultFontSize: CGFloat = 16.0
    public var activeTextStyle: TextAnnotationStyle = .plain
    public var highlightMode: HighlightMode = .freehand
    public var mosaicPixelScale: CGFloat = 12.0
    public var mosaicStyle: MosaicStyle = .pixellate

    /// When `false` (e.g. Workbench enlarged view), disables selecting, moving, resizing,
    /// or re-editing already committed annotations while keeping creation & Undo/Redo active.
    public var allowsSecondaryManipulation: Bool = true {
        didSet {
            if !allowsSecondaryManipulation {
                clearHoverState()
                if document.selectedItemID != nil {
                    document.selectedItemID = nil
                }
            }
            needsDisplay = true
        }
    }

    public var onDocumentChanged: (() -> Void)?
    public var onTextEditingChanged: ((Bool) -> Void)?

    private enum Interaction {
        case none
        case creating(item: AnnotationItem, origin: CGPoint)
        case editing(itemID: UUID, handle: AnnotationHandle, initialItem: AnnotationItem, origin: CGPoint)
        case positioningNewCounter(itemID: UUID, initialItem: AnnotationItem, origin: CGPoint)
    }

    private var interaction: Interaction = .none
    private var activeTextBox: DraggableTextEditorBox?
    private var editingTextItemID: UUID?
    private var editingTextOrigin: CGPoint = .zero
    private var editingTextFontSize: CGFloat = 16.0
    private var editingTextColor: AnnotationColorPreset = .red
    private var editingTextStyle: TextAnnotationStyle = .plain
    private var editingCalloutTailPoint: CGPoint?

    // Lazy Vision text-line cache for Click-to-Snap redaction in Mosaic mode
    private var cachedTextSnapBoxes: [SmartRedactPlugin.DetectedTextLineBox]?
    private var cachedTextSnapBounds: CGRect?
    private var textSnapTask: Task<Void, Never>?

    public var isEditingText: Bool {
        activeTextBox != nil
    }

    public var activeTextEditorShowsPlaceholder: Bool {
        activeTextBox?.textView.showsPlaceholder ?? false
    }

    public var activeTextEditorString: String? {
        get { activeTextBox?.textView.string }
        set {
            guard let textBox = activeTextBox, let newValue else { return }
            textBox.textView.string = newValue
            textBox.textView.didChangeText()
        }
    }

    public private(set) var hoveredCounterID: UUID?
    public private(set) var isHoveringCounterCloseButton: Bool = false

    public var isDraggingCounter: Bool {
        switch interaction {
        case .positioningNewCounter:
            return true
        case .editing(_, _, let initialItem, _):
            return initialItem.isCounter
        default:
            return false
        }
    }

    public func activeTextBoxContains(_ point: CGPoint) -> Bool {
        guard let textBox = activeTextBox else { return false }
        return textBox.containsPointInSuperview(point)
    }

    /// Tracks pointer hover over existing counter badges (and their top-right `×` close button)
    /// when in Pointer or Counter mode so overlays can switch to `.openHand` / `.pointingHand` cursors.
    public func handleMouseMoved(to point: CGPoint) {
        if !allowsSecondaryManipulation {
            clearHoverState()
            return
        }
        if isDraggingCounter {
            return
        }
        guard activeTool == .pointer || activeTool == .feature(.counter) else {
            clearHoverState()
            return
        }
        if activeTextBoxContains(point) {
            clearHoverState()
            return
        }

        var nextHoveredID: UUID?
        var nextHoveringClose = false

        // Prefer close-button hit on currently hovered/selected counters first
        for item in document.items.reversed() where item.isCounter {
            let showsClose = (item.id == hoveredCounterID || item.id == document.selectedItemID)
            if showsClose, item.hitTestCounterCloseButton(at: point) {
                nextHoveredID = item.id
                nextHoveringClose = true
                break
            }
        }

        if nextHoveredID == nil {
            for item in document.items.reversed() where item.isCounter {
                if item.hitTestCounterHoverZone(at: point) {
                    nextHoveredID = item.id
                    nextHoveringClose = item.hitTestCounterCloseButton(at: point)
                    break
                }
            }
        }

        if nextHoveredID != hoveredCounterID || nextHoveringClose != isHoveringCounterCloseButton {
            hoveredCounterID = nextHoveredID
            isHoveringCounterCloseButton = nextHoveringClose
            needsDisplay = true
        }
    }

    public func clearHoverState() {
        if hoveredCounterID != nil || isHoveringCounterCloseButton {
            hoveredCounterID = nil
            isHoveringCounterCloseButton = false
            needsDisplay = true
        }
    }

    public init(frame: CGRect, document: AnnotationDocument = AnnotationDocument()) {
        self.document = document
        super.init(frame: frame)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        if let textBox = activeTextBox {
            let local = convert(point, from: superview)
            if textBox.containsPointInSuperview(local) {
                return textBox.hitTest(local)
            }
        }
        return nil
    }

    /// Auto-spawns a focused, draggable & removable text input box centered inside the active selection
    /// (or visible viewport in long-image editor) immediately when the user selects the Text tool.
    public func spawnDefaultTextEditorInSelection(preferredVisibleRect: CGRect? = nil) {
        if activeTextBox != nil {
            window?.makeFirstResponder(activeTextBox?.textView)
            return
        }

        let targetBounds = clipRect ?? preferredVisibleRect ?? bounds
        guard targetBounds.width >= 20, targetBounds.height >= 20 else { return }

        let initialWidth = min(max(180, targetBounds.width * 0.42), max(128, targetBounds.width - 16))
        let bodyHeight = max(defaultFontSize * 1.6 + 14, 38)
        let totalHeight = bodyHeight + DraggableTextEditorBox.topAccessoryHeight

        let desiredOrigin = CGPoint(
            x: (targetBounds.midX - initialWidth / 2.0).rounded(),
            y: (targetBounds.midY - bodyHeight / 2.0).rounded()
        )
        let clampedOrigin = clampTextBoxOrigin(
            desiredOrigin,
            boxSize: CGSize(width: initialWidth, height: totalHeight),
            within: targetBounds
        )

        beginInlineTextEditing(
            existingItemID: nil,
            origin: clampedOrigin,
            initialText: "",
            fontSize: defaultFontSize,
            color: activeColor,
            textStyle: activeTextStyle,
            calloutTailPoint: nil,
            preferredWidth: initialWidth
        )
    }

    // MARK: - Rendering

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 1. Clipped non-destructive annotation content (identical to final export)
        context.saveGState()
        if let clipRect {
            context.clip(to: clipRect)
        }

        let previewItem: AnnotationItem?
        if case .creating(let item, _) = interaction {
            previewItem = item
        } else {
            previewItem = nil
        }

        // Render unified Spotlight scrim first (including any live spotlight being dragged)
        var allSpotlights = document.items.filter(\.isSpotlight)
        if let previewItem, previewItem.isSpotlight {
            allSpotlights.append(previewItem)
        }
        if !allSpotlights.isEmpty {
            CompositeRenderer.drawSpotlights(allSpotlights, in: context, scrimBounds: clipRect ?? bounds)
        }

        func pixellated(for item: AnnotationItem) -> CGImage? {
            guard case .mosaic(_, let itemScale) = item.kind, let backingImage else {
                return nil
            }
            return mosaicCache.pixellatedImage(
                for: backingImage,
                pixelScale: itemScale * backingScaleFactor,
                style: mosaicStyle
            )
        }

        for item in document.items where !item.isSpotlight {
            if item.id == editingTextItemID {
                continue // Draggable inline text box renders while editing
            }
            CompositeRenderer.draw(
                item: item,
                in: context,
                canvasBounds: bounds,
                pixellatedImage: pixellated(for: item),
                sourceImage: backingImage
            )
        }

        if let previewItem, !previewItem.isSpotlight {
            CompositeRenderer.draw(
                item: previewItem,
                in: context,
                canvasBounds: bounds,
                pixellatedImage: pixellated(for: previewItem),
                sourceImage: backingImage
            )
        }
        context.restoreGState()

        // 2. Unclipped live-only interactive chrome (selection handles + counter hover/close buttons)
        // Never drawn in `CompositeRenderer` exports or when secondary manipulation is disabled.
        if allowsSecondaryManipulation {
            if let selected = document.selectedItem, selected.id != editingTextItemID {
                CompositeRenderer.drawSelectionHandles(for: selected, in: context)
            }

            if !isDraggingCounter {
                for item in document.items {
                    guard case .counter(let center, _, _, let radius) = item.kind else { continue }
                    let isHovered = (item.id == hoveredCounterID)
                    let isSelected = (item.id == document.selectedItemID)
                    guard isHovered || isSelected else { continue }

                    if isHovered && !isSelected {
                        drawCounterHoverRing(center: center, radius: radius, in: context)
                    }
                    drawCounterCloseButton(
                        badgeCenter: center,
                        badgeRadius: radius,
                        highlighted: isHovered && isHoveringCounterCloseButton,
                        in: context
                    )
                }
            }
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func drawCounterHoverRing(center: CGPoint, radius: CGFloat, in context: CGContext) {
        context.saveGState()
        let ringRect = CGRect(
            x: center.x - radius - 2.5,
            y: center.y - radius - 2.5,
            width: (radius + 2.5) * 2,
            height: (radius + 2.5) * 2
        )
        context.setStrokeColor(AppTheme.resolvedAccentCGColor(for: effectiveAppearance, alpha: 0.78))
        context.setLineWidth(1.5)
        context.strokeEllipse(in: ringRect)
        context.restoreGState()
    }

    private func drawCounterCloseButton(
        badgeCenter: CGPoint,
        badgeRadius: CGFloat,
        highlighted: Bool,
        in context: CGContext
    ) {
        let closeCenter = AnnotationItem.counterCloseButtonCenter(for: badgeCenter, radius: badgeRadius)
        let r = AnnotationItem.counterCloseButtonRadius
        let circle = CGRect(x: closeCenter.x - r, y: closeCenter.y - r, width: r * 2, height: r * 2)

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -0.75),
            blur: 2.5,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
        )
        let fillColor = highlighted
            ? NSColor.systemRed.cgColor
            : CGColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 0.90)
        context.setFillColor(fillColor)
        context.fillEllipse(in: circle)
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        context.setLineWidth(1.1)
        context.strokeEllipse(in: circle)

        let arm: CGFloat = 2.55
        context.setLineWidth(1.4)
        context.setLineCap(.round)
        context.move(to: CGPoint(x: closeCenter.x - arm, y: closeCenter.y - arm))
        context.addLine(to: CGPoint(x: closeCenter.x + arm, y: closeCenter.y + arm))
        context.move(to: CGPoint(x: closeCenter.x - arm, y: closeCenter.y + arm))
        context.addLine(to: CGPoint(x: closeCenter.x + arm, y: closeCenter.y - arm))
        context.strokePath()
        context.restoreGState()
    }

    // MARK: - Pointer Handling (Returns true when event was handled by annotation layer)

    public func handleMouseDown(at point: CGPoint, clickCount: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        if let textBox = activeTextBox {
            if textBox.containsPointInSuperview(point) {
                return true
            }
            commitActiveTextEditorIfNeeded()
        }

        // Check counter top-right close (`×`) button FIRST (even if it slightly overhangs clipRect)
        if allowsSecondaryManipulation && (activeTool == .pointer || activeTool == .feature(.counter)) {
            for item in document.items.reversed() where item.isCounter {
                let showsClose = (item.id == hoveredCounterID || item.id == document.selectedItemID)
                if showsClose, item.hitTestCounterCloseButton(at: point) {
                    if document.deleteItem(id: item.id) {
                        hoveredCounterID = nil
                        isHoveringCounterCloseButton = false
                        needsDisplay = true
                        onDocumentChanged?()
                        return true
                    }
                }
            }
        }

        // Restrict annotation interaction to clipRect if one is active
        if let clipRect, !clipRect.insetBy(dx: -10, dy: -10).contains(point) {
            if document.selectedItemID != nil {
                document.selectedItemID = nil
                needsDisplay = true
                onDocumentChanged?()
            }
            return false
        }

        // In pointer mode, try hitting existing annotations first; otherwise return false so SelectionView handles selection resize/move.
        if activeTool == .pointer {
            guard allowsSecondaryManipulation else {
                if document.selectedItemID != nil {
                    document.selectedItemID = nil
                    needsDisplay = true
                }
                return false
            }
            guard let hit = document.hitTest(at: point) else {
                if document.selectedItemID != nil {
                    document.selectedItemID = nil
                    needsDisplay = true
                    onDocumentChanged?()
                }
                return false
            }

            document.selectedItemID = hit.item.id
            needsDisplay = true
            onDocumentChanged?()

            // Double-click text item to re-edit (or delete/reposition) via DraggableTextEditorBox
            if clickCount == 2, case .text(let origin, let existing, let fontSize, let color) = hit.item.kind {
                beginInlineTextEditing(
                    existingItemID: hit.item.id,
                    origin: origin,
                    initialText: existing,
                    fontSize: fontSize,
                    color: color,
                    textStyle: hit.item.textStyle,
                    calloutTailPoint: hit.item.calloutTailPoint
                )
                return true
            }

            document.beginInteractiveEdit()
            interaction = .editing(itemID: hit.item.id, handle: hit.handle, initialItem: hit.item, origin: point)
            if hit.item.isCounter {
                NSCursor.closedHand.set()
            }
            return true
        }

        // Allow grabbing control handles of currently selected item without switching tools
        if allowsSecondaryManipulation, let selected = document.selectedItem, let handle = selected.hitTestHandle(at: point) {
            document.beginInteractiveEdit()
            interaction = .editing(itemID: selected.id, handle: handle, initialItem: selected, origin: point)
            return true
        }

        guard case .feature(let feature) = activeTool else { return false }

        switch feature {
        case .rectangle:
            let item = AnnotationItem(kind: .rectangle(
                rect: CGRect(origin: point, size: .zero),
                color: activeColor,
                lineWidth: activeStrokeWidth.lineWidth
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .ellipse:
            let item = AnnotationItem(kind: .ellipse(
                rect: CGRect(origin: point, size: .zero),
                color: activeColor,
                lineWidth: activeStrokeWidth.lineWidth
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .freehand:
            let item = AnnotationItem(kind: .freehand(
                points: [point],
                color: activeColor,
                lineWidth: activeStrokeWidth.lineWidth
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .arrow:
            let item = AnnotationItem(kind: .arrow(
                start: point,
                end: point,
                color: activeColor,
                lineWidth: activeStrokeWidth.lineWidth
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .highlight:
            let item: AnnotationItem
            switch highlightMode {
            case .freehand:
                item = AnnotationItem(kind: .highlightFreehand(
                    points: [point],
                    color: activeColor,
                    lineWidth: activeStrokeWidth.lineWidth
                ))
            case .rectangle:
                item = AnnotationItem(kind: .highlightRect(
                    rect: CGRect(origin: point, size: .zero),
                    color: activeColor
                ))
            }
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .mosaic:
            let item = AnnotationItem(kind: .mosaic(
                rect: CGRect(origin: point, size: .zero),
                pixelScale: mosaicPixelScale
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .spotlight:
            let item = AnnotationItem(kind: .spotlight(
                rect: CGRect(origin: point, size: .zero),
                dimOpacity: AnnotationItem.defaultSpotlightDimOpacity
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .loupe:
            // Clicking an existing loupe lens allows immediately dragging/detaching it!
            if allowsSecondaryManipulation, let hit = document.hitTest(at: point), hit.item.isLoupe {
                document.selectedItemID = hit.item.id
                document.beginInteractiveEdit()
                interaction = .editing(itemID: hit.item.id, handle: hit.handle, initialItem: hit.item, origin: point)
                needsDisplay = true
                onDocumentChanged?()
                return true
            }
            let item = AnnotationItem(kind: .loupe(
                sourceCenter: point,
                loupeCenter: point,
                radius: 44.0,
                magnification: AnnotationItem.defaultLoupeMagnification,
                color: activeColor
            ))
            interaction = .creating(item: item, origin: point)
            needsDisplay = true
            return true

        case .text:
            // Clicking an existing text annotation opens the draggable/removable editor for it
            if allowsSecondaryManipulation,
               let hit = document.hitTest(at: point),
               case .text(let origin, let existing, let fontSize, let color) = hit.item.kind {
                document.selectedItemID = hit.item.id
                beginInlineTextEditing(
                    existingItemID: hit.item.id,
                    origin: origin,
                    initialText: existing,
                    fontSize: fontSize,
                    color: color,
                    textStyle: hit.item.textStyle,
                    calloutTailPoint: hit.item.calloutTailPoint
                )
                return true
            }
            let targetBounds = clipRect ?? bounds
            let bodyHeight = max(defaultFontSize * 1.6 + 14, 38)
            let totalHeight = bodyHeight + DraggableTextEditorBox.topAccessoryHeight
            let origin = clampTextBoxOrigin(
                CGPoint(x: point.x, y: point.y - bodyHeight * 0.5),
                boxSize: CGSize(width: 180, height: totalHeight),
                within: targetBounds
            )
            beginInlineTextEditing(
                existingItemID: nil,
                origin: origin,
                initialText: "",
                fontSize: defaultFontSize,
                color: activeColor,
                textStyle: activeTextStyle,
                calloutTailPoint: nil
            )
            return true

        case .counter:
            // Clicking an existing counter badge selects & drags it directly without creating a duplicate!
            if allowsSecondaryManipulation, let hit = document.hitTest(at: point), hit.item.isCounter {
                document.selectedItemID = hit.item.id
                document.beginInteractiveEdit()
                interaction = .editing(itemID: hit.item.id, handle: .body, initialItem: hit.item, origin: point)
                NSCursor.closedHand.set()
                needsDisplay = true
                onDocumentChanged?()
                return true
            }

            let clampedBounds = clipRect ?? bounds
            let radius = AnnotationItem.defaultCounterRadius
            let clampedCenter = CGPoint(
                x: min(max(clampedBounds.minX + radius, point.x), max(clampedBounds.minX + radius, clampedBounds.maxX - radius)),
                y: min(max(clampedBounds.minY + radius, point.y), max(clampedBounds.minY + radius, clampedBounds.maxY - radius))
            )
            let badge = AnnotationItem(kind: .counter(
                center: clampedCenter,
                number: document.nextCounterNumber,
                color: activeColor,
                radius: radius
            ))
            document.append(badge)
            if allowsSecondaryManipulation {
                // Allow dragging right after click to fine-tune the newly placed badge in a single undo step
                interaction = .positioningNewCounter(itemID: badge.id, initialItem: badge, origin: point)
                NSCursor.closedHand.set()
            } else {
                document.selectedItemID = nil
                interaction = .none
            }
            needsDisplay = true
            onDocumentChanged?()
            return true

        default:
            return false
        }
    }

    public func handleMouseDragged(to point: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
        let clampedBounds = clipRect ?? bounds

        switch interaction {
        case .none:
            return false

        case .creating(var item, let origin):
            switch item.kind {
            case .rectangle(_, let color, let lineWidth):
                let rect = SelectionGeometry.selectionRect(from: origin, to: point, clampedTo: clampedBounds)
                item.kind = .rectangle(rect: rect, color: color, lineWidth: lineWidth)

            case .ellipse(_, let color, let lineWidth):
                var target = point
                if modifiers.contains(.shift) {
                    let dx = point.x - origin.x
                    let dy = point.y - origin.y
                    let side = max(abs(dx), abs(dy))
                    target = CGPoint(
                        x: origin.x + (dx >= 0 ? side : -side),
                        y: origin.y + (dy >= 0 ? side : -side)
                    )
                }
                let rect = SelectionGeometry.selectionRect(from: origin, to: target, clampedTo: clampedBounds)
                item.kind = .ellipse(rect: rect, color: color, lineWidth: lineWidth)

            case .freehand(var points, let color, let lineWidth):
                let clampedX = min(max(clampedBounds.minX, point.x), clampedBounds.maxX)
                let clampedY = min(max(clampedBounds.minY, point.y), clampedBounds.maxY)
                let nextPt = CGPoint(x: clampedX, y: clampedY)
                if let last = points.last, hypot(nextPt.x - last.x, nextPt.y - last.y) >= 1.8 {
                    points.append(nextPt)
                }
                item.kind = .freehand(points: points, color: color, lineWidth: lineWidth)

            case .arrow(let start, _, let color, let lineWidth):
                var target = CGPoint(
                    x: min(max(clampedBounds.minX, point.x), clampedBounds.maxX),
                    y: min(max(clampedBounds.minY, point.y), clampedBounds.maxY)
                )
                if modifiers.contains(.shift) {
                    let dx = abs(target.x - start.x)
                    let dy = abs(target.y - start.y)
                    if dx > dy * 2 {
                        target.y = start.y
                    } else if dy > dx * 2 {
                        target.x = start.x
                    }
                }
                item.kind = .arrow(start: start, end: target, color: color, lineWidth: lineWidth)

            case .highlightFreehand(var points, let color, let lineWidth):
                let clampedX = min(max(clampedBounds.minX, point.x), clampedBounds.maxX)
                let clampedY = modifiers.contains(.shift)
                    ? origin.y // Shift locks horizontal straight highlighter stroke
                    : min(max(clampedBounds.minY, point.y), clampedBounds.maxY)
                let nextPt = CGPoint(x: clampedX, y: clampedY)
                if let last = points.last, hypot(nextPt.x - last.x, nextPt.y - last.y) >= 2.0 {
                    points.append(nextPt)
                }
                item.kind = .highlightFreehand(points: points, color: color, lineWidth: lineWidth)

            case .highlightRect(_, let color):
                let rect = SelectionGeometry.selectionRect(from: origin, to: point, clampedTo: clampedBounds)
                item.kind = .highlightRect(rect: rect, color: color)

            case .mosaic(_, let pixelScale):
                let rect = SelectionGeometry.selectionRect(from: origin, to: point, clampedTo: clampedBounds)
                item.kind = .mosaic(rect: rect, pixelScale: pixelScale)

            case .spotlight(_, let dimOpacity):
                let rect = SelectionGeometry.selectionRect(from: origin, to: point, clampedTo: clampedBounds)
                item.kind = .spotlight(rect: rect, dimOpacity: dimOpacity)

            case .loupe(let sourceCenter, _, _, let magnification, let color):
                let dragRadius = hypot(point.x - sourceCenter.x, point.y - sourceCenter.y)
                if dragRadius >= 8 {
                    let clampedRadius = min(max(AnnotationItem.minLoupeRadius, dragRadius), AnnotationItem.maxLoupeRadius)
                    item.kind = .loupe(
                        sourceCenter: sourceCenter,
                        loupeCenter: sourceCenter,
                        radius: clampedRadius.rounded(),
                        magnification: magnification,
                        color: color
                    )
                }

            default:
                break
            }
            interaction = .creating(item: item, origin: origin)
            needsDisplay = true
            return true

        case .editing(_, let handle, let initialItem, let origin):
            let delta = CGSize(width: point.x - origin.x, height: point.y - origin.y)
            let updated = clampedTransformedItem(initialItem, handle: handle, delta: delta, within: clampedBounds)
            document.updateInteractiveItem(updated)
            needsDisplay = true
            return true

        case .positioningNewCounter(_, let initialItem, let origin):
            let delta = CGSize(width: point.x - origin.x, height: point.y - origin.y)
            let updated = clampedTransformedItem(initialItem, handle: .body, delta: delta, within: clampedBounds)
            document.updateInteractiveItem(updated)
            needsDisplay = true
            return true
        }
    }

    public func handleMouseUp() -> Bool {
        switch interaction {
        case .none:
            return false

        case .creating(let item, let origin):
            interaction = .none
            if isMeaningful(item) {
                document.append(item)
                if !allowsSecondaryManipulation {
                    document.selectedItemID = nil
                }
                onDocumentChanged?()
            } else if case .mosaic = item.kind {
                // Single click in Mosaic mode: snap tight redaction bar onto any text line under cursor!
                attemptTextSnapMosaic(at: origin)
            }
            needsDisplay = true
            return true

        case .editing:
            interaction = .none
            document.commitInteractiveEdit()
            needsDisplay = true
            onDocumentChanged?()
            return true

        case .positioningNewCounter:
            interaction = .none
            needsDisplay = true
            onDocumentChanged?()
            return true
        }
    }

    // MARK: - Keyboard Commands (Undo/Redo/Delete)

    public func handleKeyDown(_ event: NSEvent) -> Bool {
        if isEditingText {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Delete / Backspace removes selected annotation item (auto-renumbering counters)
        if event.keyCode == 51 || event.keyCode == 117 {
            if document.deleteSelectedItem() {
                needsDisplay = true
                onDocumentChanged?()
                return true
            }
        }

        // ⌘Z undo / ⇧⌘Z redo
        if flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            let changed = flags.contains(.shift) ? document.redo() : document.undo()
            if changed {
                needsDisplay = true
                onDocumentChanged?()
            }
            return true
        }

        return false
    }

    // MARK: - Draggable & Removable Inline Text Editor

    private func beginInlineTextEditing(
        existingItemID: UUID?,
        origin: CGPoint,
        initialText: String,
        fontSize: CGFloat,
        color: AnnotationColorPreset,
        textStyle: TextAnnotationStyle = .plain,
        calloutTailPoint: CGPoint? = nil,
        preferredWidth: CGFloat? = nil
    ) {
        commitActiveTextEditorIfNeeded()

        editingTextItemID = existingItemID
        editingTextOrigin = origin
        editingTextFontSize = fontSize
        editingTextColor = color
        editingTextStyle = textStyle
        editingCalloutTailPoint = calloutTailPoint

        let initialSize = AnnotationItem.measureText(initialText.isEmpty ? "输入文字…" : initialText, fontSize: fontSize)
        let boxWidth = max(preferredWidth ?? 180, initialSize.width + 28)
        let bodyHeight = max(fontSize * 1.6 + 14, initialSize.height + 16)
        let totalHeight = bodyHeight + DraggableTextEditorBox.topAccessoryHeight

        let targetBounds = clipRect ?? bounds
        // When re-editing committed text, invert the text-inset offset so the editor opens right over the glyphs
        let adjustedBoxOrigin: CGPoint = existingItemID != nil
            ? CGPoint(
                x: origin.x - DraggableTextEditorBox.textHorizontalInset,
                y: origin.y - DraggableTextEditorBox.textVerticalInset
            )
            : origin
        let clampedOrigin = clampTextBoxOrigin(
            adjustedBoxOrigin,
            boxSize: CGSize(width: boxWidth, height: totalHeight),
            within: targetBounds
        )
        editingTextOrigin = clampedOrigin

        let boxFrame = CGRect(x: clampedOrigin.x, y: clampedOrigin.y, width: boxWidth, height: totalHeight)
        let textBox = DraggableTextEditorBox(
            frame: boxFrame,
            initialText: initialText,
            fontSize: fontSize,
            color: color.nsColor
        )
        textBox.textView.delegate = self

        textBox.onDraggedDelta = { [weak self, weak textBox] delta in
            guard let self, let textBox else { return }
            let boundsToClamp = self.clipRect ?? self.bounds
            let proposedOrigin = CGPoint(
                x: textBox.frame.origin.x + delta.width,
                y: textBox.frame.origin.y + delta.height
            )
            let clamped = self.clampTextBoxOrigin(proposedOrigin, boxSize: textBox.frame.size, within: boundsToClamp)
            textBox.frame.origin = clamped
            self.editingTextOrigin = clamped
        }

        textBox.onRemoveRequested = { [weak self] in
            self?.removeActiveTextEditor()
        }

        textBox.onCommitRequested = { [weak self] in
            self?.commitActiveTextEditorIfNeeded()
        }

        textBox.onCancelRequested = { [weak self] in
            self?.cancelActiveTextEditor()
        }

        textBox.onContentChanged = { [weak self] in
            self?.relayoutActiveTextBoxForContent()
        }

        addSubview(textBox)
        activeTextBox = textBox
        onTextEditingChanged?(true)
        window?.makeFirstResponder(textBox.textView)
        if !initialText.isEmpty {
            textBox.textView.selectAll(nil)
        }
        needsDisplay = true
    }

    public func textDidChange(_ notification: Notification) {
        relayoutActiveTextBoxForContent()
    }

    private func relayoutActiveTextBoxForContent() {
        guard let textBox = activeTextBox else { return }
        textBox.textView.needsDisplay = true
        let content = textBox.textView.string

        let measured = AnnotationItem.measureText(content.isEmpty ? "输入文字…" : content, fontSize: editingTextFontSize)
        let targetBounds = clipRect ?? bounds
        let maxAllowedW = max(128, targetBounds.width - 12)
        let maxAllowedH = max(72, targetBounds.height - 12)

        let nextWidth = min(max(180, measured.width + 30), maxAllowedW)
        let nextBodyHeight = min(
            max(editingTextFontSize * 1.6 + 14, measured.height + 16),
            max(38, maxAllowedH - DraggableTextEditorBox.topAccessoryHeight)
        )
        let nextTotalHeight = nextBodyHeight + DraggableTextEditorBox.topAccessoryHeight

        var frame = textBox.frame
        frame.size = CGSize(width: nextWidth, height: nextTotalHeight)
        frame.origin = clampTextBoxOrigin(frame.origin, boxSize: frame.size, within: targetBounds)
        textBox.frame = frame
        editingTextOrigin = frame.origin
    }

    public func commitActiveTextEditorIfNeeded() {
        guard let textBox = activeTextBox else { return }
        let committedText = textBox.textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingID = editingTextItemID
        let fontSize = editingTextFontSize
        let color = editingTextColor
        let textStyle = editingTextStyle
        let tailPoint = editingCalloutTailPoint
        // Align CoreText draw origin directly with the NSTextView glyph box inside DraggableTextEditorBox (zero commit jump)
        let bodyHeight = max(32, textBox.frame.height - DraggableTextEditorBox.topAccessoryHeight)
        let measured = AnnotationItem.measureText(committedText, fontSize: fontSize)
        let bodyTopY = textBox.frame.minY + bodyHeight
        let alignedOrigin = CGPoint(
            x: (textBox.frame.minX + DraggableTextEditorBox.textHorizontalInset).rounded(),
            y: (bodyTopY - DraggableTextEditorBox.textVerticalInset - measured.height).rounded()
        )
        let origin = alignedOrigin
        let targetBounds = clipRect ?? bounds

        textBox.removeFromSuperview()
        activeTextBox = nil
        editingTextItemID = nil
        editingCalloutTailPoint = nil
        onTextEditingChanged?(false)

        if let existingID {
            if committedText.isEmpty {
                document.deleteItem(id: existingID)
            } else {
                let rawUpdated = AnnotationItem(
                    id: existingID,
                    kind: .text(origin: origin, text: committedText, fontSize: fontSize, color: color),
                    textStyle: textStyle,
                    calloutTailPoint: tailPoint
                )
                let updated = textStyle == .callout
                    ? rawUpdated.withTextStyle(.callout, clampedTo: targetBounds)
                    : rawUpdated
                document.replaceItem(updated)
            }
        } else if !committedText.isEmpty {
            let rawItem = AnnotationItem(
                kind: .text(
                    origin: origin,
                    text: committedText,
                    fontSize: fontSize,
                    color: color
                ),
                textStyle: textStyle,
                calloutTailPoint: tailPoint
            )
            let item = textStyle == .callout
                ? rawItem.withTextStyle(.callout, clampedTo: targetBounds)
                : rawItem
            document.append(item)
            if !allowsSecondaryManipulation {
                document.selectedItemID = nil
            }
        }

        needsDisplay = true
        if let parent = superview {
            window?.makeFirstResponder(parent)
        }
        onDocumentChanged?()
    }

    /// Removes the active text editor and deletes the underlying committed text item if re-editing.
    public func removeActiveTextEditor() {
        guard let textBox = activeTextBox else { return }
        let existingID = editingTextItemID
        textBox.removeFromSuperview()
        activeTextBox = nil
        editingTextItemID = nil
        editingCalloutTailPoint = nil
        onTextEditingChanged?(false)

        if let existingID {
            document.deleteItem(id: existingID)
        }

        if let parent = superview {
            window?.makeFirstResponder(parent)
        }
        needsDisplay = true
        onDocumentChanged?()
    }

    public func cancelActiveTextEditor() {
        guard let textBox = activeTextBox else { return }
        textBox.removeFromSuperview()
        activeTextBox = nil
        editingTextItemID = nil
        editingCalloutTailPoint = nil
        onTextEditingChanged?(false)
        if let parent = superview {
            window?.makeFirstResponder(parent)
        }
        needsDisplay = true
    }

    /// Updates color of the currently open inline text editor, if any.
    public func updateActiveTextColor(_ color: AnnotationColorPreset) {
        editingTextColor = color
        activeTextBox?.updateTextColor(color.nsColor)
    }

    /// Updates font size of the currently open inline text editor, if any.
    public func updateActiveTextFontSize(_ fontSize: CGFloat) {
        let clamped = min(max(10, fontSize), 72)
        editingTextFontSize = clamped
        defaultFontSize = clamped
        if let textBox = activeTextBox {
            textBox.updateFontSize(clamped)
            relayoutActiveTextBoxForContent()
        }
    }

    /// Updates presentation style (`.plain` / `.pill` / `.callout`) for active & newly created text annotations.
    public func updateActiveTextStyle(_ style: TextAnnotationStyle) {
        activeTextStyle = style
        editingTextStyle = style
        if style != .callout {
            editingCalloutTailPoint = nil
        }
        needsDisplay = true
    }

    // MARK: - Click-to-Snap Text Line Redaction (Mosaic Single Click)

    private func attemptTextSnapMosaic(at point: CGPoint) {
        guard let sourceImage = backingImage else { return }
        let targetBounds = clipRect ?? bounds
        guard targetBounds.width >= 8, targetBounds.height >= 8, targetBounds.contains(point) else { return }

        if let cached = cachedTextSnapBoxes, cachedTextSnapBounds == targetBounds {
            applyTextSnapMosaic(at: point, in: cached)
            return
        }

        let cropped: CGImage? = (targetBounds == bounds)
            ? sourceImage
            : ClipboardWriter.cropImage(sourceImage, selectionRectInView: targetBounds, viewSize: bounds.size)
        guard let cropped else { return }

        textSnapTask?.cancel()
        textSnapTask = Task { @MainActor [weak self] in
            do {
                let boxes = try await SmartRedactPlugin.detectTextLineBoxes(
                    in: cropped,
                    selectionRectInView: targetBounds
                )
                guard !Task.isCancelled, let self else { return }
                let currentBounds = self.clipRect ?? self.bounds
                guard currentBounds == targetBounds else { return }
                self.cachedTextSnapBoxes = boxes
                self.cachedTextSnapBounds = targetBounds
                self.applyTextSnapMosaic(at: point, in: boxes)
            } catch {
                // Non-fatal: click-to-snap silently degrades to normal drag redaction
            }
        }
    }

    private func applyTextSnapMosaic(at point: CGPoint, in boxes: [SmartRedactPlugin.DetectedTextLineBox]) {
        guard let hit = SmartRedactPlugin.hitTestTextLineBox(at: point, in: boxes) else { return }
        let alreadyCovered = document.items.contains { existing in
            if case .mosaic(let rect, _) = existing.kind {
                return abs(rect.minX - hit.rectInView.minX) < 2 &&
                    abs(rect.minY - hit.rectInView.minY) < 2 &&
                    abs(rect.width - hit.rectInView.width) < 2 &&
                    abs(rect.height - hit.rectInView.height) < 2
            }
            return false
        }
        guard !alreadyCovered else { return }
        let item = AnnotationItem(kind: .mosaic(rect: hit.rectInView, pixelScale: mosaicPixelScale))
        document.append(item)
        if !allowsSecondaryManipulation {
            document.selectedItemID = nil
        }
        needsDisplay = true
        onDocumentChanged?()
    }

    public func teardown() {
        cancelActiveTextEditor()
        textSnapTask?.cancel()
        textSnapTask = nil
        cachedTextSnapBoxes = nil
        cachedTextSnapBounds = nil
        interaction = .none
        hoveredCounterID = nil
        isHoveringCounterCloseButton = false
        document.clearAll()
        backingImage = nil
        mosaicCache.invalidate()
    }

    // MARK: - Geometry Helpers

    private func clampTextBoxOrigin(_ origin: CGPoint, boxSize: CGSize, within bounds: CGRect) -> CGPoint {
        let minX = bounds.minX + 4
        let maxX = max(minX, bounds.maxX - boxSize.width - 4)
        let minY = bounds.minY + 4
        let maxY = max(minY, bounds.maxY - boxSize.height - 4)
        return CGPoint(
            x: min(max(minX, origin.x), maxX).rounded(),
            y: min(max(minY, origin.y), maxY).rounded()
        )
    }

    private func clampedTransformedItem(
        _ initialItem: AnnotationItem,
        handle: AnnotationHandle,
        delta: CGSize,
        within bounds: CGRect
    ) -> AnnotationItem {
        if handle == .body, case .counter(let center, let number, let color, let radius) = initialItem.kind {
            let nx = min(max(bounds.minX + radius, center.x + delta.width), max(bounds.minX + radius, bounds.maxX - radius))
            let ny = min(max(bounds.minY + radius, center.y + delta.height), max(bounds.minY + radius, bounds.maxY - radius))
            return AnnotationItem(id: initialItem.id, kind: .counter(center: CGPoint(x: nx, y: ny), number: number, color: color, radius: radius))
        }
        return initialItem.applyingHandleDrag(handle, delta: delta, clampedTo: bounds)
    }

    private func isMeaningful(_ item: AnnotationItem) -> Bool {
        switch item.kind {
        case .rectangle(let rect, _, _),
             .ellipse(let rect, _, _),
             .highlightRect(let rect, _),
             .mosaic(let rect, _):
            return rect.width >= 3 && rect.height >= 3
        case .spotlight(let rect, _):
            return rect.width >= 6 && rect.height >= 6
        case .loupe(_, _, let radius, _, _):
            return radius >= AnnotationItem.minLoupeRadius
        case .arrow(let start, let end, _, _):
            return hypot(end.x - start.x, end.y - start.y) >= 4
        case .freehand(let points, _, _),
             .highlightFreehand(let points, _, _):
            return points.count >= 2
        case .text(_, let text, _, _):
            return !text.isEmpty
        case .counter:
            return true
        }
    }
}

// MARK: - Restrained Native macOS Draggable & Removable Inline Text Editor

@MainActor
private final class DraggableTextEditorBox: NSView {
    static let pillHeight: CGFloat = 24.0
    static let pillWidth: CGFloat = 82.0
    static let pillGap: CGFloat = 6.0
    static let topAccessoryHeight: CGFloat = pillHeight + pillGap
    static let textHorizontalInset: CGFloat = 13.0 // textContainerInset.width (8) + lineFragmentPadding (5)
    static let textVerticalInset: CGFloat = 6.0    // textContainerInset.height (6)

    let textView: InlineAnnotationTextView
    private let inputShadowContainer = NSView()
    private let inputCardView = NSView()
    private let pillShadowContainer = NSView()
    private let controlPillView: TextBoxControlPillView
    private var inputTrackingArea: NSTrackingArea?

    var onDraggedDelta: ((CGSize) -> Void)?
    var onRemoveRequested: (() -> Void)?
    var onCommitRequested: (() -> Void)?
    var onCancelRequested: (() -> Void)?
    var onContentChanged: (() -> Void)?

    init(frame: CGRect, initialText: String, fontSize: CGFloat, color: NSColor) {
        let bodyHeight = max(32, frame.height - Self.topAccessoryHeight)
        self.textView = InlineAnnotationTextView(frame: CGRect(x: 0, y: 0, width: frame.width, height: bodyHeight))
        self.controlPillView = TextBoxControlPillView(frame: CGRect(x: 0, y: 0, width: Self.pillWidth, height: Self.pillHeight))
        super.init(frame: frame)

        wantsLayer = true
        layer?.masksToBounds = false

        // 1. Clean crisp white text input card with restrained focus border & soft shadow
        inputShadowContainer.frame = CGRect(x: 0, y: 0, width: frame.width, height: bodyHeight)
        inputShadowContainer.autoresizingMask = [.width, .height]
        inputShadowContainer.wantsLayer = true
        inputShadowContainer.layer?.masksToBounds = false
        inputShadowContainer.layer?.shadowColor = NSColor.black.cgColor
        inputShadowContainer.layer?.shadowOpacity = 0.14
        inputShadowContainer.layer?.shadowRadius = 8
        inputShadowContainer.layer?.shadowOffset = CGSize(width: 0, height: -2)

        inputCardView.frame = inputShadowContainer.bounds
        inputCardView.autoresizingMask = [.width, .height]
        inputCardView.wantsLayer = true
        inputCardView.layer?.backgroundColor = NSColor.white.cgColor
        inputCardView.layer?.cornerRadius = 8.0
        inputCardView.layer?.masksToBounds = true
        inputCardView.layer?.borderColor = AppTheme.resolvedAccentCGColor(for: effectiveAppearance, alpha: 0.65)
        inputCardView.layer?.borderWidth = 1.0

        textView.frame = inputCardView.bounds
        textView.autoresizingMask = [.width, .height]
        textView.string = initialText
        textView.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        textView.drawsBackground = true
        textView.backgroundColor = .white
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.placeholderText = "输入文字…"
        applyInkStyling(color: color)

        textView.onCommit = { [weak self] in
            self?.onCommitRequested?()
        }
        textView.onCancel = { [weak self] in
            self?.onCancelRequested?()
        }
        textView.onContentChanged = { [weak self] in
            self?.onContentChanged?()
        }

        inputCardView.addSubview(textView)
        inputShadowContainer.addSubview(inputCardView)
        addSubview(inputShadowContainer)

        // 2. Compact floating white control capsule docked neatly at top-right
        let pillX = max(0, frame.width - Self.pillWidth)
        pillShadowContainer.frame = CGRect(
            x: pillX,
            y: bodyHeight + Self.pillGap,
            width: Self.pillWidth,
            height: Self.pillHeight
        )
        pillShadowContainer.autoresizingMask = [.minXMargin, .minYMargin]
        pillShadowContainer.wantsLayer = true
        pillShadowContainer.layer?.masksToBounds = false
        pillShadowContainer.layer?.shadowColor = NSColor.black.cgColor
        pillShadowContainer.layer?.shadowOpacity = 0.14
        pillShadowContainer.layer?.shadowRadius = 6
        pillShadowContainer.layer?.shadowOffset = CGSize(width: 0, height: -1.5)

        controlPillView.frame = pillShadowContainer.bounds
        controlPillView.autoresizingMask = [.width, .height]
        controlPillView.onDragDelta = { [weak self] delta in
            self?.onDraggedDelta?(delta)
        }
        controlPillView.onCommitClicked = { [weak self] in
            self?.onCommitRequested?()
        }
        controlPillView.onRemoveClicked = { [weak self] in
            self?.onRemoveRequested?()
        }

        pillShadowContainer.addSubview(controlPillView)
        addSubview(pillShadowContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = inputTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: inputShadowContainer.frame,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        inputTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.iBeam.set()
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if inputShadowContainer.frame.contains(local) {
            NSCursor.iBeam.set()
        }
    }

    /// Returns true strictly for the visible white input card or floating control pill
    /// (empty transparent space beside the compact capsule passes clicks through to commit).
    func containsPointInSuperview(_ pointInSuperview: CGPoint) -> Bool {
        let local = CGPoint(x: pointInSuperview.x - frame.origin.x, y: pointInSuperview.y - frame.origin.y)
        return inputShadowContainer.frame.contains(local) || pillShadowContainer.frame.contains(local)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard inputShadowContainer.frame.contains(local) || pillShadowContainer.frame.contains(local) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        inputCardView.layer?.borderColor = AppTheme.resolvedAccentCGColor(for: effectiveAppearance, alpha: 0.65)
    }

    func updateTextColor(_ color: NSColor) {
        applyInkStyling(color: color)
    }

    func updateFontSize(_ fontSize: CGFloat) {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        textView.font = font
        textView.typingAttributes[.font] = font
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
        }
        textView.needsDisplay = true
    }

    private func applyInkStyling(color: NSColor) {
        textView.textColor = color
        textView.insertionPointColor = color

        // Subtle shadow only for near-white ink so it remains crisp over the white input card
        let srgb = color.usingColorSpace(.sRGB)
        let luminance = srgb.map { 0.2126 * $0.redComponent + 0.7152 * $0.greenComponent + 0.0722 * $0.blueComponent } ?? 0.5
        if luminance > 0.85 {
            let subtleShadow = NSShadow()
            subtleShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
            subtleShadow.shadowBlurRadius = 2.0
            subtleShadow.shadowOffset = NSSize(width: 0, height: -0.5)
            textView.typingAttributes[.shadow] = subtleShadow
            if let storage = textView.textStorage, storage.length > 0 {
                storage.addAttribute(.shadow, value: subtleShadow, range: NSRange(location: 0, length: storage.length))
            }
            textView.insertionPointColor = AppTheme.accentNSColor
        } else {
            textView.typingAttributes.removeValue(forKey: .shadow)
            if let storage = textView.textStorage, storage.length > 0 {
                storage.removeAttribute(.shadow, range: NSRange(location: 0, length: storage.length))
            }
        }
    }
}

/// Compact white accessory pill floating above the inline text input box:
/// `[Move Grip] | [✓] [×]` using 100% native SF Symbols and hairline divider.
@MainActor
private final class TextBoxControlPillView: NSView {
    var onDragDelta: ((CGSize) -> Void)?
    var onCommitClicked: (() -> Void)?
    var onRemoveClicked: (() -> Void)?

    private let dragGrip = TextBoxDragGripView()
    private let confirmButton: TextBoxHoverIconButton
    private let removeButton: TextBoxHoverIconButton

    override init(frame frameRect: NSRect) {
        self.confirmButton = TextBoxHoverIconButton(
            symbolName: "checkmark",
            tooltip: "完成输入 (⌘Return)",
            hoverTint: AppTheme.accentNSColor
        )
        self.removeButton = TextBoxHoverIconButton(
            symbolName: "xmark",
            tooltip: "移除文字",
            hoverTint: .systemRed
        )
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = 7.0
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 0.5

        dragGrip.translatesAutoresizingMaskIntoConstraints = false
        dragGrip.onDragDelta = { [weak self] delta in
            self?.onDragDelta?(delta)
        }

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.12).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        confirmButton.translatesAutoresizingMaskIntoConstraints = false
        confirmButton.onClick = { [weak self] in
            self?.onCommitClicked?()
        }

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.onClick = { [weak self] in
            self?.onRemoveClicked?()
        }

        addSubview(dragGrip)
        addSubview(divider)
        addSubview(confirmButton)
        addSubview(removeButton)

        NSLayoutConstraint.activate([
            dragGrip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            dragGrip.centerYAnchor.constraint(equalTo: centerYAnchor),
            dragGrip.widthAnchor.constraint(equalToConstant: 24),
            dragGrip.heightAnchor.constraint(equalToConstant: 20),

            divider.leadingAnchor.constraint(equalTo: dragGrip.trailingAnchor, constant: 2),
            divider.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.widthAnchor.constraint(equalToConstant: 0.5),
            divider.heightAnchor.constraint(equalToConstant: 12),

            confirmButton.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 2),
            confirmButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            confirmButton.widthAnchor.constraint(equalToConstant: 24),
            confirmButton.heightAnchor.constraint(equalToConstant: 20),

            removeButton.leadingAnchor.constraint(equalTo: confirmButton.trailingAnchor, constant: 1),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 24),
            removeButton.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class TextBoxDragGripView: NSView {
    var onDragDelta: ((CGSize) -> Void)?

    private var lastDragScreenPoint: CGPoint?
    private var isHovered: Bool = false
    private var trackingArea: NSTrackingArea?
    private let iconView = NSImageView()
    private let restingTint = NSColor(white: 0.34, alpha: 1.0)
    private let activeTint = NSColor(white: 0.12, alpha: 1.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        toolTip = "拖动定位"

        iconView.image = NSImage(
            systemSymbolName: "arrow.up.and.down.and.arrow.left.and.right",
            accessibilityDescription: "拖动定位"
        )
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        iconView.contentTintColor = restingTint
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
        if lastDragScreenPoint == nil {
            NSCursor.openHand.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        lastDragScreenPoint = NSEvent.mouseLocation
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        let now = NSEvent.mouseLocation
        if let prev = lastDragScreenPoint {
            onDragDelta?(CGSize(width: now.x - prev.x, height: now.y - prev.y))
        }
        lastDragScreenPoint = now
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        lastDragScreenPoint = nil
        (isHovered ? NSCursor.openHand : NSCursor.arrow).set()
    }

    private func updateAppearance() {
        layer?.backgroundColor = isHovered
            ? NSColor.black.withAlphaComponent(0.07).cgColor
            : NSColor.clear.cgColor
        iconView.contentTintColor = isHovered ? activeTint : restingTint
    }
}

@MainActor
private final class TextBoxHoverIconButton: NSView {
    var onClick: (() -> Void)?

    private let hoverTint: NSColor
    private let restingTint = NSColor(white: 0.34, alpha: 1.0)
    private let iconView = NSImageView()
    private var isHovered: Bool = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, tooltip: String, hoverTint: NSColor) {
        self.hoverTint = hoverTint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        toolTip = tooltip

        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        iconView.contentTintColor = restingTint
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.07).cgColor
        iconView.contentTintColor = hoverTint
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
        iconView.contentTintColor = restingTint
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

/// Inline NSTextView with native draw-time placeholder (automatically disappears the instant
/// any character or CJK IME marked composition text is entered).
/// Escape cancels, ⌘Return commits, plain Return inserts newline.
@MainActor
private final class InlineAnnotationTextView: NSTextView {
    var placeholderText: String = "" {
        didSet { needsDisplay = true }
    }
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onContentChanged: (() -> Void)?

    var showsPlaceholder: Bool {
        string.isEmpty && !hasMarkedText() && !placeholderText.isEmpty
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsPlaceholder else { return }
        let inset = textContainerInset
        let pad = textContainer?.lineFragmentPadding ?? 5.0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: min(font?.pointSize ?? 16.0, 14.0), weight: .regular),
            .foregroundColor: NSColor(white: 0.60, alpha: 1.0)
        ]
        (placeholderText as NSString).draw(
            at: NSPoint(x: inset.width + pad, y: inset.height),
            withAttributes: attrs
        )
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onContentChanged?()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onContentChanged?()
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        onContentChanged?()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        needsDisplay = true
        onContentChanged?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76),
           event.modifierFlags.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }
}
