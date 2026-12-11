import AppKit
import CoreGraphics

/// Core baseline interactive selection surface rendered inside `SelectionOverlayWindow`.
/// Supports freehand region drag, 8-handle micro-adjustment, body translation, and live `W × H` badge.
@MainActor
public final class SelectionView: NSView {
    public var displayImage: CGImage? {
        didSet { needsDisplay = true }
    }

    public var scaleFactor: CGFloat = 2.0
    public weak var annotationCanvas: AnnotationCanvasView?

    public var selectionRect: CGRect? {
        didSet {
            if selectionRect == nil {
                invalidateSelectionDragHover()
            }
            annotationCanvas?.clipRect = selectionRect
            needsDisplay = true
            onSelectionChanged?(selectionRect)
        }
    }

    public var activeTool: ActiveTool = .pointer {
        didSet {
            if activeTool != .pointer {
                invalidateSelectionDragHover()
            }
            annotationCanvas?.activeTool = activeTool
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            refreshCursorForCurrentMouseLocation()
        }
    }

    /// When true, renders only a crisp border around the locked selection for pass-through scroll capture.
    public var isScrollPassThroughMode: Bool = false {
        didSet {
            if isScrollPassThroughMode {
                invalidateSelectionDragHover()
            }
            needsDisplay = true
        }
    }

    /// Optional lazy pixel inspector engine (nil when `plugin.inspector` is off).
    public var inspectorEngine: PixelInspectorEngine? {
        didSet {
            if inspectorEngine == nil {
                inspectorSnapshot = nil
            } else {
                invalidateSelectionDragHover()
            }
            needsDisplay = true
        }
    }

    public private(set) var inspectorSnapshot: PixelInspectorSnapshot?

    /// Optional magnetic snap window candidates (empty when `plugin.backdrop` is off).
    public var snapWindowCandidates: [SnapWindowCandidate] = [] {
        didSet {
            if snapWindowCandidates.isEmpty {
                hoveredSnapWindow = nil
            }
            needsDisplay = true
        }
    }

    public private(set) var hoveredSnapWindow: SnapWindowCandidate?
    public private(set) var snappedWindowID: CGWindowID?

    /// Optional active backdrop label displayed subtly near selection chrome when `plugin.backdrop` is on.
    public var activeBackdropTitle: String? {
        didSet { needsDisplay = true }
    }

    public var onSelectionBegan: (() -> Void)?
    public var onSelectionChanged: ((CGRect?) -> Void)?
    public var onSelectionCommitted: ((CGRect) -> Void)?
    public var onConfirmRequested: (() -> Void)?
    public var onSaveRequested: (() -> Void)?
    public var onCancelRequested: (() -> Void)?
    public var onDismissInspector: (() -> Void)?
    public var onKeyCommand: ((NSEvent) -> Bool)?
    public var onCopyInspectorHex: ((String) -> Void)?
    public var toolbarFrameProvider: (() -> CGRect?)?

    public static let selectionDragHoverDelay: TimeInterval = 1.0

    /// Becomes `true` after hovering inside the selection interior for `selectionDragHoverDelay`
    /// with no annotations present, unlocking direct drag repositioning of the selection frame.
    public private(set) var isSelectionDragUnlocked: Bool = false

    /// Returns `true` once any annotation exists inside the selection (or inline text editing is active).
    /// When `true`, moving and resizing the selection box are disabled so annotations stay pixel-aligned.
    public var hasAnnotations: Bool {
        !(annotationCanvas?.document.items.isEmpty ?? true) || (annotationCanvas?.isEditingText ?? false)
    }

    private var trackingArea: NSTrackingArea?
    private var selectionHoverTimer: Timer?

    private enum DragMode {
        case none
        case creating(origin: CGPoint)
        case adjusting(handle: SelectionHandle, initialRect: CGRect, origin: CGPoint)
    }

    public var isCreatingSelection: Bool {
        if case .creating = dragMode { return true }
        return false
    }

    private var dragMode: DragMode = .none
    private var annotationHandledCurrentDrag: Bool = false

    /// Cancels any pending 1-second hover-to-drag countdown and relocks selection body dragging.
    public func invalidateSelectionDragHover() {
        selectionHoverTimer?.invalidate()
        selectionHoverTimer = nil
        if isSelectionDragUnlocked {
            isSelectionDragUnlocked = false
            needsDisplay = true
        }
    }

    /// Deterministic test hook simulating completion of the 1-second hover delay inside the selection.
    public func unlockSelectionDragForTesting() {
        guard !isScrollPassThroughMode,
              inspectorEngine == nil,
              activeTool == .pointer,
              !hasAnnotations,
              selectionRect != nil else {
            return
        }
        selectionHoverTimer?.invalidate()
        selectionHoverTimer = nil
        isSelectionDragUnlocked = true
        needsDisplay = true
    }

    private func updateSelectionDragHover(at point: CGPoint) {
        guard !isScrollPassThroughMode,
              inspectorEngine == nil,
              activeTool == .pointer,
              !hasAnnotations,
              case .none = dragMode,
              let rect = selectionRect,
              !(toolbarFrameProvider?()?.contains(point) ?? false),
              SelectionGeometry.hitTest(point: point, in: rect) == .body else {
            invalidateSelectionDragHover()
            return
        }

        if isSelectionDragUnlocked || selectionHoverTimer != nil {
            return
        }

        let timer = Timer(timeInterval: Self.selectionDragHoverDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.selectionHoverTimer = nil
                guard !self.isScrollPassThroughMode,
                      self.inspectorEngine == nil,
                      self.activeTool == .pointer,
                      !self.hasAnnotations,
                      case .none = self.dragMode,
                      let currentRect = self.selectionRect else {
                    return
                }
                if let window = self.window, window.isVisible {
                    let currentPoint = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    if let toolbarFrame = self.toolbarFrameProvider?(), toolbarFrame.contains(currentPoint) {
                        return
                    }
                    guard SelectionGeometry.hitTest(point: currentPoint, in: currentRect) == .body else {
                        return
                    }
                }
                self.isSelectionDragUnlocked = true
                self.needsDisplay = true
                self.refreshCursorForCurrentMouseLocation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        selectionHoverTimer = timer
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public func desiredCursor(at point: CGPoint) -> NSCursor? {
        guard !isScrollPassThroughMode else { return nil }
        if let toolbarFrame = toolbarFrameProvider?(), toolbarFrame.contains(point) {
            return .arrow
        }
        if inspectorEngine != nil {
            return .crosshair
        }
        if annotationCanvas?.activeTextBoxContains(point) == true {
            return nil
        }
        if annotationCanvas?.isDraggingCounter == true {
            return .closedHand
        }
        if annotationCanvas?.isHoveringCounterCloseButton == true {
            return .pointingHand
        }
        if annotationCanvas?.hoveredCounterID != nil {
            return .openHand
        }
        if activeTool == .pointer, let rect = selectionRect {
            if !hasAnnotations {
                if let handle = SelectionGeometry.hitTest(point: point, in: rect) {
                    if handle == .body {
                        if case .adjusting(handle: .body, _, _) = dragMode {
                            return .closedHand
                        }
                        return isSelectionDragUnlocked ? .openHand : .arrow
                    }
                    return cursor(for: handle)
                }
                return .crosshair
            }
            if rect.contains(point) {
                return .arrow
            }
            return .crosshair
        }
        if activeTool != .pointer, let rect = selectionRect, rect.contains(point) {
            return ToolCursorFactory.cursor(for: activeTool)
        }
        return .crosshair
    }

    public func refreshCursorForCurrentMouseLocation() {
        guard let window, window.isVisible, !isScrollPassThroughMode else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        if let toolbarFrame = toolbarFrameProvider?(), toolbarFrame.contains(point) {
            annotationCanvas?.clearHoverState()
            NSCursor.arrow.set()
            return
        }
        annotationCanvas?.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    public override func mouseEntered(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let toolbarFrame = toolbarFrameProvider?(), toolbarFrame.contains(point) {
            invalidateSelectionDragHover()
            annotationCanvas?.clearHoverState()
            NSCursor.arrow.set()
            return
        }
        updateSelectionDragHover(at: point)
        annotationCanvas?.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    public override func mouseExited(with event: NSEvent) {
        invalidateSelectionDragHover()
        annotationCanvas?.clearHoverState()
        HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()
        if !isScrollPassThroughMode {
            NSCursor.arrow.set()
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()

        if let toolbarFrame = toolbarFrameProvider?(), toolbarFrame.contains(point) {
            invalidateSelectionDragHover()
            annotationCanvas?.clearHoverState()
            NSCursor.arrow.set()
            return
        }

        updateSelectionDragHover(at: point)
        annotationCanvas?.handleMouseMoved(to: point)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }

        if let engine = inspectorEngine {
            inspectorSnapshot = engine.inspect(
                viewPoint: point,
                viewSize: bounds.size,
                scaleFactor: scaleFactor
            )
            needsDisplay = true
        }

        if selectionRect == nil, !snapWindowCandidates.isEmpty {
            let hit = BackdropPlugin.hitTestWindow(at: point, candidates: snapWindowCandidates)
            if hit != hoveredSnapWindow {
                hoveredSnapWindow = hit
                needsDisplay = true
            }
        } else if hoveredSnapWindow != nil {
            hoveredSnapWindow = nil
            needsDisplay = true
        }
    }

    public override func resetCursorRects() {
        // Avoid legacy AppKit cursor rects fighting with direct `.activeAlways` hover/cursor tracking.
        discardCursorRects()
    }

    public override func cursorUpdate(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let nextCursor = desiredCursor(at: point) {
            nextCursor.set()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if isScrollPassThroughMode {
            drawScrollPassThroughBorder(in: context)
            return
        }

        // 1. Frozen Retina screen snapshot
        if let image = displayImage {
            context.interpolationQuality = .none
            context.draw(image, in: bounds)
        }

        // 2. Dim mask outside selection (`rgba(0,0,0,0.45)`)
        context.saveGState()
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
        if let rect = selectionRect, rect.width >= 1, rect.height >= 1 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(rect)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
        } else {
            context.fill(bounds)
        }
        context.restoreGState()

        // 3. Selection border, 8 control handles, and live dimension badge
        if let rect = selectionRect, rect.width >= 1, rect.height >= 1 {
            drawSelectionChrome(rect, in: context)
        } else if let hovered = hoveredSnapWindow {
            // Subtle magnetic window snap highlight (`plugin.backdrop`)
            context.saveGState()
            context.setStrokeColor(AppTheme.resolvedAccentCGColor(for: effectiveAppearance))
            context.setLineWidth(2.0)
            context.stroke(hovered.rectInDisplayView.insetBy(dx: 1, dy: 1))
            context.restoreGState()
        }

        // 4. Optional pixel inspector loupe & smart spacing ruler (`plugin.inspector`)
        if let snapshot = inspectorSnapshot {
            PixelInspectorEngine.drawOverlay(snapshot: snapshot, in: context, viewBounds: bounds)
        }
    }

    private func drawScrollPassThroughBorder(in context: CGContext) {
        guard let rect = selectionRect else { return }
        context.saveGState()
        context.setStrokeColor(AppTheme.resolvedAccentCGColor(for: effectiveAppearance))
        context.setLineWidth(2.0)
        context.stroke(rect.insetBy(dx: -1.0, dy: -1.0))
        context.restoreGState()
    }

    private func drawSelectionChrome(_ rect: CGRect, in context: CGContext) {
        context.saveGState()
        // Crisp 1pt border
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
        context.setLineWidth(1.0)
        context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))

        // 8 resize handles only when no annotation exists yet, no drawing tool is active, and not actively creating
        if activeTool == .pointer, !hasAnnotations {
            let isCreating: Bool
            if case .creating = dragMode { isCreating = true } else { isCreating = false }
            if !isCreating {
                for handle in SelectionHandle.resizeHandles {
                    let center = SelectionGeometry.handleCenter(for: handle, in: rect)
                    let circleRect = CGRect(x: center.x - 4.0, y: center.y - 4.0, width: 8.0, height: 8.0)
                    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    context.fillEllipse(in: circleRect)
                    context.setStrokeColor(AppTheme.resolvedAccentCGColor(for: effectiveAppearance))
                    context.setLineWidth(1.25)
                    context.strokeEllipse(in: circleRect)
                }
            }
        }
        context.restoreGState()

        drawDimensionBadge(for: rect, in: context)
        if isSelectionDragUnlocked, activeTool == .pointer, !hasAnnotations, !isCreatingSelection {
            drawDragUnlockedHintBadge(for: rect, in: context)
        }
        if let backdropTitle = activeBackdropTitle {
            drawBackdropBadge(title: "衬底 · \(backdropTitle)", for: rect, in: context)
        }
    }

    private func drawDragUnlockedHintBadge(for rect: CGRect, in context: CGContext) {
        guard rect.width >= 110, rect.height >= 40 else { return }
        let label = "可拖动选区位置" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = label.size(withAttributes: attributes)
        let badgeSize = CGSize(width: ceil(textSize.width) + 14, height: ceil(textSize.height) + 6)
        let x = (rect.midX - badgeSize.width / 2).rounded()
        let y = (rect.maxY - badgeSize.height - 10).rounded()
        let badgeRect = CGRect(x: x, y: y, width: badgeSize.width, height: badgeSize.height)

        context.saveGState()
        let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: badgeSize.height / 2, cornerHeight: badgeSize.height / 2, transform: nil)
        context.addPath(pillPath)
        context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 0.72))
        context.fillPath()
        context.addPath(pillPath)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        context.setLineWidth(0.5)
        context.strokePath()
        context.restoreGState()

        label.draw(
            in: CGRect(
                x: badgeRect.minX + 7,
                y: badgeRect.minY + (badgeRect.height - textSize.height) / 2,
                width: textSize.width,
                height: textSize.height
            ),
            withAttributes: attributes
        )
    }

    private func drawBackdropBadge(title: String, for rect: CGRect, in context: CGContext) {
        let label = title as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = label.size(withAttributes: attributes)
        let badgeSize = CGSize(width: ceil(textSize.width) + 12, height: ceil(textSize.height) + 6)
        let x = min(max(bounds.minX + 8, rect.maxX - badgeSize.width), bounds.maxX - badgeSize.width - 8)
        let aboveY = rect.maxY + 8
        let y = (aboveY + badgeSize.height <= bounds.maxY - 8) ? aboveY : max(bounds.minY + 8, rect.maxY - badgeSize.height - 8)
        let badgeRect = CGRect(x: x.rounded(), y: y.rounded(), width: badgeSize.width, height: badgeSize.height)

        context.saveGState()
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        context.addPath(path)
        context.setFillColor(AppTheme.resolvedAccentFillCGColor(for: effectiveAppearance, alpha: 0.90))
        context.fillPath()
        context.restoreGState()

        label.draw(
            in: CGRect(x: badgeRect.minX + 6, y: badgeRect.minY + (badgeRect.height - textSize.height) / 2, width: textSize.width, height: textSize.height),
            withAttributes: attributes
        )
    }

    private func drawDimensionBadge(for rect: CGRect, in context: CGContext) {
        let pixelW = Int((rect.width * scaleFactor).rounded())
        let pixelH = Int((rect.height * scaleFactor).rounded())
        let label = "\(pixelW) × \(pixelH)" as NSString

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = label.size(withAttributes: attributes)
        let badgeSize = CGSize(width: ceil(textSize.width) + 14, height: ceil(textSize.height) + 6)
        let origin = SelectionGeometry.dimensionBadgeOrigin(for: rect, badgeSize: badgeSize, in: bounds)
        let badgeRect = CGRect(origin: origin, size: badgeSize)

        context.saveGState()
        let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        context.addPath(pillPath)
        context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 0.76))
        context.fillPath()

        context.addPath(pillPath)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        context.setLineWidth(0.5)
        context.strokePath()
        context.restoreGState()

        let textRect = CGRect(
            x: badgeRect.minX + 7,
            y: badgeRect.minY + (badgeRect.height - textSize.height) / 2,
            width: textSize.width,
            height: textSize.height
        )
        label.draw(in: textRect, withAttributes: attributes)
    }

    // MARK: - Pointer Events

    public override func mouseDown(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        if let app = NSApp, !app.isActive {
            app.activate(ignoringOtherApps: true)
        }
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)

        // Unified pixel inspector behavior: clicking copies HEX (or RGB with Shift) directly
        // without clobbering existing selection or annotations.
        if let engine = inspectorEngine {
            let snap = inspectorSnapshot ?? engine.inspect(
                viewPoint: point,
                viewSize: bounds.size,
                scaleFactor: scaleFactor
            )
            if let snap {
                let value = event.modifierFlags.contains(.shift) ? snap.color.rgbString : snap.color.hexString
                onCopyInspectorHex?(value)
                return
            }
        }

        if selectionRect != nil,
           let annotationCanvas,
           annotationCanvas.handleMouseDown(at: point, clickCount: event.clickCount, modifiers: event.modifierFlags) {
            invalidateSelectionDragHover()
            annotationHandledCurrentDrag = true
            return
        }
        annotationHandledCurrentDrag = false

        if event.clickCount == 2, let rect = selectionRect, rect.contains(point), activeTool == .pointer {
            onConfirmRequested?()
            return
        }

        if let existing = selectionRect, activeTool == .pointer {
            if !hasAnnotations, let handle = SelectionGeometry.hitTest(point: point, in: existing) {
                if handle == .body {
                    if isSelectionDragUnlocked {
                        snappedWindowID = nil
                        dragMode = .adjusting(handle: .body, initialRect: existing, origin: point)
                        NSCursor.closedHand.set()
                    }
                    // Inside selection interior before 1-second hover unlock: keep selection intact without dragging.
                    return
                } else {
                    invalidateSelectionDragHover()
                    snappedWindowID = nil
                    dragMode = .adjusting(handle: handle, initialRect: existing, origin: point)
                    return
                }
            } else if SelectionGeometry.hitTest(point: point, in: existing) != nil {
                // Annotations exist inside selection: disable dragging/resizing (including border/handle hit zones)
                // and do not discard the current annotated selection.
                invalidateSelectionDragHover()
                return
            }
        }

        invalidateSelectionDragHover()
        onSelectionBegan?()
        snappedWindowID = nil
        dragMode = .creating(origin: point)
        selectionRect = CGRect(origin: point, size: .zero)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        let point = convert(event.locationInWindow, from: nil)

        if annotationHandledCurrentDrag {
            _ = annotationCanvas?.handleMouseDragged(to: point, modifiers: event.modifierFlags)
            if annotationCanvas?.isDraggingCounter == true {
                NSCursor.closedHand.set()
            }
            return
        }

        switch dragMode {
        case .none:
            break
        case .creating(let origin):
            selectionRect = SelectionGeometry.selectionRect(from: origin, to: point, clampedTo: bounds)
        case .adjusting(let handle, let initialRect, let origin):
            let delta = CGSize(width: point.x - origin.x, height: point.y - origin.y)
            selectionRect = SelectionGeometry.updatedRect(
                from: initialRect,
                dragging: handle,
                delta: delta,
                clampedTo: bounds
            )
            if handle == .body {
                NSCursor.closedHand.set()
            }
        }
    }

    public override func mouseUp(with event: NSEvent) {
        guard !isScrollPassThroughMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        if annotationHandledCurrentDrag {
            annotationHandledCurrentDrag = false
            _ = annotationCanvas?.handleMouseUp()
            annotationCanvas?.handleMouseMoved(to: point)
            if let nextCursor = desiredCursor(at: point) {
                nextCursor.set()
            }
            return
        }

        // Transition out of `.creating` BEFORE notifying `onSelectionCommitted` so the floating
        // toolbar and 8 resize handles render immediately on mouse-up.
        dragMode = .none
        needsDisplay = true
        defer {
            window?.invalidateCursorRects(for: self)
            annotationCanvas?.handleMouseMoved(to: point)
            if let nextCursor = desiredCursor(at: point) {
                nextCursor.set()
            }
        }

        guard let rect = selectionRect,
              rect.width >= SelectionGeometry.minimumSelectionSide,
              rect.height >= SelectionGeometry.minimumSelectionSide else {
            // Single click on a magnetically hovered window snaps directly to that window (`plugin.backdrop`)
            if let hovered = hoveredSnapWindow {
                snappedWindowID = hovered.windowID
                selectionRect = hovered.rectInDisplayView
                hoveredSnapWindow = nil
                onSelectionCommitted?(hovered.rectInDisplayView)
                return
            }
            selectionRect = nil
            return
        }
        onSelectionCommitted?(rect)
    }

    public override func keyDown(with event: NSEvent) {
        if handleKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    /// Handles capture keyboard shortcuts and returns `true` if consumed.
    /// Separated from `keyDown(with:)` so `SelectionOverlayWindow` can delegate without
    /// triggering responder-chain re-entrancy (`SelectionView` -> `super` -> `Window` -> `SelectionView`).
    @discardableResult
    public func handleKeyDown(_ event: NSEvent) -> Bool {
        if annotationCanvas?.handleKeyDown(event) == true {
            return true
        }

        // Press plain `C` (HEX) or `Shift+C` (RGB) while pixel inspector is active
        if inspectorEngine != nil,
           let color = inspectorSnapshot?.color,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.isEmpty {
                onCopyInspectorHex?(color.hexString)
                return true
            } else if flags == .shift {
                onCopyInspectorHex?(color.rgbString)
                return true
            }
        }

        // Arrow-key selection nudging (1pt, or 10pt with Shift) — disabled once annotations exist
        if let rect = selectionRect,
           !hasAnnotations,
           annotationCanvas?.isEditingText != true {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.isEmpty || flags == .shift {
                let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
                var delta: CGSize?
                switch event.keyCode {
                case 123: delta = CGSize(width: -step, height: 0) // Left
                case 124: delta = CGSize(width: step, height: 0)  // Right
                case 125: delta = CGSize(width: 0, height: -step) // Down (AppKit +Y is up)
                case 126: delta = CGSize(width: 0, height: step)  // Up
                default: break
                }
                if let delta {
                    snappedWindowID = nil
                    selectionRect = SelectionGeometry.updatedRect(
                        from: rect,
                        dragging: .body,
                        delta: delta,
                        clampedTo: bounds
                    )
                    return true
                }
            }
        }

        if onKeyCommand?(event) == true {
            return true
        }

        // Escape exits inspector first if active, otherwise cancels capture session
        if event.keyCode == 53 {
            if inspectorEngine != nil {
                onDismissInspector?()
                return true
            }
            onCancelRequested?()
            return true
        }

        // Return / Enter confirms
        if event.keyCode == 36 || event.keyCode == 76 {
            onConfirmRequested?()
            return true
        }

        // ⌘C confirms to clipboard; ⌘S saves PNG via NSSavePanel
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "c" {
                onConfirmRequested?()
                return true
            }
            if key == "s" {
                onSaveRequested?()
                return true
            }
        }

        return false
    }

    private func cursor(for handle: SelectionHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return .crosshair
        case .body:
            return .openHand
        }
    }
}
