import CoreGraphics

/// Interactive drag target for the core baseline selection rectangle.
public enum SelectionHandle: CaseIterable, Equatable, Hashable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
    case body

    public static let resizeHandles: [SelectionHandle] = [
        .topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left
    ]
}

/// Pure, deterministic geometry engine for selection dragging, 8-handle resizing, and toolbar placement.
/// Coordinates follow AppKit view space (origin at bottom-left, +Y upward).
public enum SelectionGeometry {
    public static let minimumSelectionSide: CGFloat = 4.0
    public static let defaultHandleHitRadius: CGFloat = 10.0

    /// Computes the 8 resize handle anchor positions around `rect` in AppKit view coordinates.
    public static func handleCenter(for handle: SelectionHandle, in rect: CGRect) -> CGPoint {
        let r = rect.standardized
        switch handle {
        case .topLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .top: return CGPoint(x: r.midX, y: r.maxY)
        case .topRight: return CGPoint(x: r.maxX, y: r.maxY)
        case .right: return CGPoint(x: r.maxX, y: r.midY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.minY)
        case .bottom: return CGPoint(x: r.midX, y: r.minY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.minY)
        case .left: return CGPoint(x: r.minX, y: r.midY)
        case .body: return CGPoint(x: r.midX, y: r.midY)
        }
    }

    /// Hit-tests `point` against the 8 resize handles first, then the selection interior.
    public static func hitTest(
        point: CGPoint,
        in rect: CGRect,
        handleRadius: CGFloat = defaultHandleHitRadius
    ) -> SelectionHandle? {
        let r = rect.standardized
        guard r.width >= minimumSelectionSide, r.height >= minimumSelectionSide else { return nil }

        let radiusSquared = handleRadius * handleRadius
        for handle in SelectionHandle.resizeHandles {
            let center = handleCenter(for: handle, in: r)
            let dx = point.x - center.x
            let dy = point.y - center.y
            if (dx * dx + dy * dy) <= radiusSquared {
                return handle
            }
        }

        if r.contains(point) {
            return .body
        }
        return nil
    }

    /// Builds a normalized selection rect clamped to `bounds` from two drag endpoints.
    public static func selectionRect(from start: CGPoint, to end: CGPoint, clampedTo bounds: CGRect) -> CGRect {
        let minX = max(bounds.minX, min(start.x, end.x))
        let maxX = min(bounds.maxX, max(start.x, end.x))
        let minY = max(bounds.minY, min(start.y, end.y))
        let maxY = min(bounds.maxY, max(start.y, end.y))
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Applies a translation or 8-handle resize delta to `initialRect`, clamping safely inside `bounds`.
    public static func updatedRect(
        from initialRect: CGRect,
        dragging handle: SelectionHandle,
        delta: CGSize,
        clampedTo bounds: CGRect
    ) -> CGRect {
        let initial = initialRect.standardized
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY

        switch handle {
        case .body:
            let dx = min(max(delta.width, bounds.minX - initial.minX), bounds.maxX - initial.maxX)
            let dy = min(max(delta.height, bounds.minY - initial.minY), bounds.maxY - initial.maxY)
            return CGRect(
                x: initial.minX + dx,
                y: initial.minY + dy,
                width: initial.width,
                height: initial.height
            )

        case .topLeft:
            minX += delta.width
            maxY += delta.height
        case .top:
            maxY += delta.height
        case .topRight:
            maxX += delta.width
            maxY += delta.height
        case .right:
            maxX += delta.width
        case .bottomRight:
            maxX += delta.width
            minY += delta.height
        case .bottom:
            minY += delta.height
        case .bottomLeft:
            minX += delta.width
            minY += delta.height
        case .left:
            minX += delta.width
        }

        // Allow dragging past opposite edge cleanly, then enforce bounds and minimum side.
        let orderedMinX = max(bounds.minX, min(minX, maxX))
        let orderedMaxX = min(bounds.maxX, max(minX, maxX))
        let orderedMinY = max(bounds.minY, min(minY, maxY))
        let orderedMaxY = min(bounds.maxY, max(minY, maxY))

        let finalWidth = max(minimumSelectionSide, orderedMaxX - orderedMinX)
        let finalHeight = max(minimumSelectionSide, orderedMaxY - orderedMinY)

        let clampedX = min(orderedMinX, max(bounds.minX, bounds.maxX - finalWidth))
        let clampedY = min(orderedMinY, max(bounds.minY, bounds.maxY - finalHeight))

        return CGRect(
            x: clampedX,
            y: clampedY,
            width: min(finalWidth, bounds.width),
            height: min(finalHeight, bounds.height)
        )
    }

    /// Calculates floating toolbar origin in AppKit view coordinates (origin bottom-left).
    /// Prefers below the selection right-aligned, flipping above or inside when near screen edges.
    public static func toolbarFrame(
        for selection: CGRect,
        toolbarSize: CGSize,
        in bounds: CGRect,
        margin: CGFloat = 10.0,
        edgeInset: CGFloat = 12.0
    ) -> CGRect {
        let sel = selection.standardized
        let width = min(toolbarSize.width, max(0, bounds.width - edgeInset * 2))
        let height = toolbarSize.height

        // Horizontal: align right edge with selection right edge, then clamp within screen edges.
        var x = sel.maxX - width
        if x < bounds.minX + edgeInset {
            x = max(bounds.minX + edgeInset, sel.minX)
        }
        if x + width > bounds.maxX - edgeInset {
            x = bounds.maxX - edgeInset - width
        }
        x = max(bounds.minX + edgeInset, x)

        // Vertical (AppKit bottom-left): prefer below selection (`sel.minY - margin - height`).
        let belowY = sel.minY - margin - height
        let aboveY = sel.maxY + margin
        let y: CGFloat

        if belowY >= bounds.minY + edgeInset {
            y = belowY
        } else if aboveY + height <= bounds.maxY - edgeInset {
            y = aboveY
        } else {
            // Selection spans nearly full screen height: dock inside bottom edge of selection.
            y = max(bounds.minY + edgeInset, min(sel.minY + margin, bounds.maxY - edgeInset - height))
        }

        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Calculates the live `W × H` dimension badge origin (prefers top-left outside selection).
    public static func dimensionBadgeOrigin(
        for selection: CGRect,
        badgeSize: CGSize,
        in bounds: CGRect,
        margin: CGFloat = 8.0
    ) -> CGPoint {
        let sel = selection.standardized
        let x = min(max(bounds.minX + margin, sel.minX), max(bounds.minX + margin, bounds.maxX - badgeSize.width - margin))
        let aboveY = sel.maxY + margin
        let y: CGFloat
        if aboveY + badgeSize.height <= bounds.maxY - margin {
            y = aboveY
        } else {
            // Flip neatly inside the top-left of the selection when touching menu bar.
            y = max(bounds.minY + margin, sel.maxY - badgeSize.height - margin)
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}
