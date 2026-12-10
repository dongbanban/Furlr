import AppKit
import CoreGraphics
import Foundation

/// Interactive manipulation handle for a selected `AnnotationItem`.
public enum AnnotationHandle: Equatable, Hashable, Sendable {
    case body
    case arrowStart
    case arrowEnd
    case resize(SelectionHandle)
    case textScale
}

/// Immutable value model for all non-destructive vector & lazy-filter annotations.
/// Coordinates are stored in canvas point space (AppKit origin bottom-left, +Y upward).
public struct AnnotationItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case rectangle(rect: CGRect, color: AnnotationColorPreset, lineWidth: CGFloat)
        case ellipse(rect: CGRect, color: AnnotationColorPreset, lineWidth: CGFloat)
        case arrow(start: CGPoint, end: CGPoint, color: AnnotationColorPreset, lineWidth: CGFloat)
        case freehand(points: [CGPoint], color: AnnotationColorPreset, lineWidth: CGFloat)
        case highlightFreehand(points: [CGPoint], color: AnnotationColorPreset, lineWidth: CGFloat)
        case highlightRect(rect: CGRect, color: AnnotationColorPreset)
        case text(origin: CGPoint, text: String, fontSize: CGFloat, color: AnnotationColorPreset)
        case mosaic(rect: CGRect, pixelScale: CGFloat)
        case counter(center: CGPoint, number: Int, color: AnnotationColorPreset, radius: CGFloat)
    }

    public let id: UUID
    public var kind: Kind

    public init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }

    public var isMosaic: Bool {
        if case .mosaic = kind { return true }
        return false
    }

    public var isCounter: Bool {
        if case .counter = kind { return true }
        return false
    }

    public static let defaultCounterRadius: CGFloat = 16.0
    public static let counterCloseButtonRadius: CGFloat = 7.0

    /// Center of the mini top-right delete button shown on hover/selection for counter badges (AppKit bottom-left coords).
    /// Positioned cleanly outside the upper-right rim (`1.02 * radius`) so it never overlaps the badge's drag core.
    public static func counterCloseButtonCenter(for badgeCenter: CGPoint, radius: CGFloat) -> CGPoint {
        CGPoint(
            x: badgeCenter.x + radius * 1.02,
            y: badgeCenter.y + radius * 1.02
        )
    }

    /// Hit-tests the mini top-right delete button of a counter badge with a tight, non-overlapping hit zone.
    public func hitTestCounterCloseButton(at point: CGPoint, tolerance: CGFloat = 1.5) -> Bool {
        guard case .counter(let center, _, _, let radius) = kind else { return false }
        let closeCenter = Self.counterCloseButtonCenter(for: center, radius: radius)
        return hypot(point.x - closeCenter.x, point.y - closeCenter.y) <= (Self.counterCloseButtonRadius + tolerance)
    }

    /// Continuous hover region covering the counter badge, its separated top-right close button,
    /// and the short diagonal bridge between them so gliding to `×` never drops hover or flickers.
    public func hitTestCounterHoverZone(at point: CGPoint) -> Bool {
        guard case .counter(let center, _, _, let radius) = kind else { return false }
        if hypot(point.x - center.x, point.y - center.y) <= (radius + 4.0) {
            return true
        }
        if hitTestCounterCloseButton(at: point, tolerance: 2.5) {
            return true
        }
        let closeCenter = Self.counterCloseButtonCenter(for: center, radius: radius)
        return Self.distanceFromPoint(point, toSegmentStart: center, end: closeCenter) <= 7.0
    }

    public var color: AnnotationColorPreset? {
        switch kind {
        case .rectangle(_, let color, _),
             .ellipse(_, let color, _),
             .arrow(_, _, let color, _),
             .freehand(_, let color, _),
             .highlightFreehand(_, let color, _),
             .highlightRect(_, let color),
             .text(_, _, _, let color),
             .counter(_, _, let color, _):
            return color
        case .mosaic:
            return nil
        }
    }

    /// Bounding rectangle in canvas point coordinates used for selection chrome, hit testing, and scaling.
    public var boundingRect: CGRect {
        switch kind {
        case .rectangle(let rect, _, _),
             .ellipse(let rect, _, _):
            return rect.standardized
        case .arrow(let start, let end, _, _):
            let minX = min(start.x, end.x)
            let minY = min(start.y, end.y)
            return CGRect(
                x: minX,
                y: minY,
                width: max(1, abs(end.x - start.x)),
                height: max(1, abs(end.y - start.y))
            )
        case .freehand(let points, _, let lineWidth):
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            let pad = max(4, lineWidth * 0.5)
            return CGRect(x: minX - pad, y: minY - pad, width: (maxX - minX) + pad * 2, height: (maxY - minY) + pad * 2)
        case .highlightFreehand(let points, _, let lineWidth):
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            let pad = max(8, lineWidth * 0.5)
            return CGRect(x: minX - pad, y: minY - pad, width: (maxX - minX) + pad * 2, height: (maxY - minY) + pad * 2)
        case .highlightRect(let rect, _):
            return rect.standardized
        case .text(let origin, let text, let fontSize, _):
            let size = Self.measureText(text, fontSize: fontSize)
            return CGRect(origin: origin, size: size)
        case .mosaic(let rect, _):
            return rect.standardized
        case .counter(let center, _, _, let radius):
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        }
    }

    /// Computes exact text box size via CoreText-backed NSAttributedString metrics.
    public static func measureText(_ text: String, fontSize: CGFloat) -> CGSize {
        let display = text.isEmpty ? " " : text
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let nsString = display as NSString
        let raw = nsString.boundingRect(
            with: CGSize(width: 1200, height: 1200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return CGSize(width: max(24, ceil(raw.width) + 8), height: max(fontSize * 1.35, ceil(raw.height) + 6))
    }

    // MARK: - Control Handles & Hit Testing

    /// Returns interactive control handle positions for the currently selected item.
    public var controlHandles: [(AnnotationHandle, CGPoint)] {
        switch kind {
        case .rectangle(let rect, _, _),
             .ellipse(let rect, _, _),
             .highlightRect(let rect, _),
             .mosaic(let rect, _):
            let r = rect.standardized
            return SelectionHandle.resizeHandles.map { (.resize($0), SelectionGeometry.handleCenter(for: $0, in: r)) }

        case .freehand, .highlightFreehand:
            let r = boundingRect
            return SelectionHandle.resizeHandles.map { (.resize($0), SelectionGeometry.handleCenter(for: $0, in: r)) }

        case .arrow(let start, let end, _, _):
            return [(.arrowStart, start), (.arrowEnd, end)]

        case .text:
            let r = boundingRect
            return [(.textScale, CGPoint(x: r.maxX, y: r.minY))]

        case .counter:
            return []
        }
    }

    /// Hit-tests control handles (used only when this item is already selected).
    public func hitTestHandle(at point: CGPoint, radius: CGFloat = 9.0) -> AnnotationHandle? {
        let r2 = radius * radius
        for (handle, center) in controlHandles {
            let dx = point.x - center.x
            let dy = point.y - center.y
            if (dx * dx + dy * dy) <= r2 {
                return handle
            }
        }
        return nil
    }

    /// Hit-tests the item body for selection / dragging.
    public func hitTestBody(at point: CGPoint, tolerance: CGFloat = 8.0) -> Bool {
        switch kind {
        case .rectangle(let rect, _, let lineWidth):
            let r = rect.standardized
            let hitMargin = max(tolerance, lineWidth * 0.5 + 4)
            let outer = r.insetBy(dx: -hitMargin, dy: -hitMargin)
            guard outer.contains(point) else { return false }
            if r.width <= hitMargin * 2 || r.height <= hitMargin * 2 {
                return true
            }
            let inner = r.insetBy(dx: hitMargin, dy: hitMargin)
            return !inner.contains(point)

        case .ellipse(let rect, _, let lineWidth):
            let r = rect.standardized
            guard r.width >= 2, r.height >= 2 else { return false }
            let rx = r.width / 2.0
            let ry = r.height / 2.0
            let hitMargin = max(tolerance, lineWidth * 0.5 + 4)
            let dx = point.x - r.midX
            let dy = point.y - r.midY
            let outerNorm = (dx * dx) / ((rx + hitMargin) * (rx + hitMargin)) + (dy * dy) / ((ry + hitMargin) * (ry + hitMargin))
            guard outerNorm <= 1.0 else { return false }
            if rx <= hitMargin || ry <= hitMargin {
                return true
            }
            let innerRx = rx - hitMargin
            let innerRy = ry - hitMargin
            let innerNorm = (dx * dx) / (innerRx * innerRx) + (dy * dy) / (innerRy * innerRy)
            return innerNorm >= 1.0

        case .arrow(let start, let end, _, let lineWidth):
            let dist = Self.distanceFromPoint(point, toSegmentStart: start, end: end)
            return dist <= max(tolerance, lineWidth * 1.6 + 6)

        case .freehand(let points, _, let lineWidth),
             .highlightFreehand(let points, _, let lineWidth):
            guard !points.isEmpty else { return false }
            let threshold = max(tolerance, lineWidth * 0.6)
            if points.count == 1 {
                return hypot(point.x - points[0].x, point.y - points[0].y) <= threshold
            }
            for idx in 0..<(points.count - 1) {
                if Self.distanceFromPoint(point, toSegmentStart: points[idx], end: points[idx + 1]) <= threshold {
                    return true
                }
            }
            return false

        case .highlightRect(let rect, _),
             .mosaic(let rect, _):
            return rect.standardized.insetBy(dx: -4, dy: -4).contains(point)

        case .text:
            return boundingRect.insetBy(dx: -4, dy: -4).contains(point)

        case .counter(let center, _, _, let radius):
            return hypot(point.x - center.x, point.y - center.y) <= (radius + 3.0)
        }
    }

    // MARK: - Pure Immutable Transformations

    public func translated(by delta: CGSize) -> AnnotationItem {
        var copy = self
        switch kind {
        case .rectangle(let rect, let color, let lineWidth):
            copy.kind = .rectangle(rect: rect.offsetBy(dx: delta.width, dy: delta.height), color: color, lineWidth: lineWidth)
        case .ellipse(let rect, let color, let lineWidth):
            copy.kind = .ellipse(rect: rect.offsetBy(dx: delta.width, dy: delta.height), color: color, lineWidth: lineWidth)
        case .arrow(let start, let end, let color, let lineWidth):
            copy.kind = .arrow(
                start: CGPoint(x: start.x + delta.width, y: start.y + delta.height),
                end: CGPoint(x: end.x + delta.width, y: end.y + delta.height),
                color: color,
                lineWidth: lineWidth
            )
        case .freehand(let points, let color, let lineWidth):
            copy.kind = .freehand(
                points: points.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) },
                color: color,
                lineWidth: lineWidth
            )
        case .highlightFreehand(let points, let color, let lineWidth):
            copy.kind = .highlightFreehand(
                points: points.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) },
                color: color,
                lineWidth: lineWidth
            )
        case .highlightRect(let rect, let color):
            copy.kind = .highlightRect(rect: rect.offsetBy(dx: delta.width, dy: delta.height), color: color)
        case .text(let origin, let text, let fontSize, let color):
            copy.kind = .text(
                origin: CGPoint(x: origin.x + delta.width, y: origin.y + delta.height),
                text: text,
                fontSize: fontSize,
                color: color
            )
        case .mosaic(let rect, let pixelScale):
            copy.kind = .mosaic(rect: rect.offsetBy(dx: delta.width, dy: delta.height), pixelScale: pixelScale)
        case .counter(let center, let number, let color, let radius):
            copy.kind = .counter(
                center: CGPoint(x: center.x + delta.width, y: center.y + delta.height),
                number: number,
                color: color,
                radius: radius
            )
        }
        return copy
    }

    public func applyingHandleDrag(
        _ handle: AnnotationHandle,
        delta: CGSize,
        clampedTo bounds: CGRect
    ) -> AnnotationItem {
        if handle == .body {
            return translated(by: delta)
        }

        var copy = self
        switch (kind, handle) {
        case (.rectangle(let rect, let color, let lineWidth), .resize(let selHandle)):
            let updated = SelectionGeometry.updatedRect(from: rect, dragging: selHandle, delta: delta, clampedTo: bounds)
            copy.kind = .rectangle(rect: updated, color: color, lineWidth: lineWidth)

        case (.ellipse(let rect, let color, let lineWidth), .resize(let selHandle)):
            let updated = SelectionGeometry.updatedRect(from: rect, dragging: selHandle, delta: delta, clampedTo: bounds)
            copy.kind = .ellipse(rect: updated, color: color, lineWidth: lineWidth)

        case (.freehand(let points, let color, let lineWidth), .resize(let selHandle)):
            let oldBox = boundingRect
            let newBox = SelectionGeometry.updatedRect(from: oldBox, dragging: selHandle, delta: delta, clampedTo: bounds)
            guard oldBox.width > 1, oldBox.height > 1 else { return copy }
            let sx = newBox.width / oldBox.width
            let sy = newBox.height / oldBox.height
            let scaled = points.map { pt in
                CGPoint(
                    x: newBox.minX + (pt.x - oldBox.minX) * sx,
                    y: newBox.minY + (pt.y - oldBox.minY) * sy
                )
            }
            copy.kind = .freehand(points: scaled, color: color, lineWidth: lineWidth)

        case (.highlightRect(let rect, let color), .resize(let selHandle)):
            let updated = SelectionGeometry.updatedRect(from: rect, dragging: selHandle, delta: delta, clampedTo: bounds)
            copy.kind = .highlightRect(rect: updated, color: color)

        case (.mosaic(let rect, let pixelScale), .resize(let selHandle)):
            let updated = SelectionGeometry.updatedRect(from: rect, dragging: selHandle, delta: delta, clampedTo: bounds)
            copy.kind = .mosaic(rect: updated, pixelScale: pixelScale)

        case (.highlightFreehand(let points, let color, let lineWidth), .resize(let selHandle)):
            let oldBox = boundingRect
            let newBox = SelectionGeometry.updatedRect(from: oldBox, dragging: selHandle, delta: delta, clampedTo: bounds)
            guard oldBox.width > 1, oldBox.height > 1 else { return copy }
            let sx = newBox.width / oldBox.width
            let sy = newBox.height / oldBox.height
            let scaled = points.map { pt in
                CGPoint(
                    x: newBox.minX + (pt.x - oldBox.minX) * sx,
                    y: newBox.minY + (pt.y - oldBox.minY) * sy
                )
            }
            copy.kind = .highlightFreehand(points: scaled, color: color, lineWidth: lineWidth)

        case (.arrow(let start, let end, let color, let lineWidth), .arrowStart):
            let nextStart = CGPoint(
                x: min(max(bounds.minX, start.x + delta.width), bounds.maxX),
                y: min(max(bounds.minY, start.y + delta.height), bounds.maxY)
            )
            copy.kind = .arrow(start: nextStart, end: end, color: color, lineWidth: lineWidth)

        case (.arrow(let start, let end, let color, let lineWidth), .arrowEnd):
            let nextEnd = CGPoint(
                x: min(max(bounds.minX, end.x + delta.width), bounds.maxX),
                y: min(max(bounds.minY, end.y + delta.height), bounds.maxY)
            )
            copy.kind = .arrow(start: start, end: nextEnd, color: color, lineWidth: lineWidth)

        case (.text(let origin, let text, let fontSize, let color), .textScale):
            let scaleDelta = (delta.width - delta.height) * 0.15
            let nextSize = min(max(10, fontSize + scaleDelta), 72)
            copy.kind = .text(origin: origin, text: text, fontSize: nextSize.rounded(), color: color)

        default:
            break
        }
        return copy
    }

    public func withColor(_ newColor: AnnotationColorPreset) -> AnnotationItem {
        var copy = self
        switch kind {
        case .rectangle(let rect, _, let lineWidth):
            copy.kind = .rectangle(rect: rect, color: newColor, lineWidth: lineWidth)
        case .ellipse(let rect, _, let lineWidth):
            copy.kind = .ellipse(rect: rect, color: newColor, lineWidth: lineWidth)
        case .arrow(let start, let end, _, let lineWidth):
            copy.kind = .arrow(start: start, end: end, color: newColor, lineWidth: lineWidth)
        case .freehand(let points, _, let lineWidth):
            copy.kind = .freehand(points: points, color: newColor, lineWidth: lineWidth)
        case .highlightFreehand(let points, _, let lineWidth):
            copy.kind = .highlightFreehand(points: points, color: newColor, lineWidth: lineWidth)
        case .highlightRect(let rect, _):
            copy.kind = .highlightRect(rect: rect, color: newColor)
        case .text(let origin, let text, let fontSize, _):
            copy.kind = .text(origin: origin, text: text, fontSize: fontSize, color: newColor)
        case .counter(let center, let number, _, let radius):
            copy.kind = .counter(center: center, number: number, color: newColor, radius: radius)
        case .mosaic:
            break
        }
        return copy
    }

    public func withFontSize(_ newFontSize: CGFloat) -> AnnotationItem {
        var copy = self
        if case .text(let origin, let text, _, let color) = kind {
            let clamped = min(max(10, newFontSize), 72)
            copy.kind = .text(origin: origin, text: text, fontSize: clamped, color: color)
        }
        return copy
    }

    public func withText(_ newText: String) -> AnnotationItem {
        var copy = self
        if case .text(let origin, _, let fontSize, let color) = kind {
            copy.kind = .text(origin: origin, text: newText, fontSize: fontSize, color: color)
        }
        return copy
    }

    public static func distanceFromPoint(_ p: CGPoint, toSegmentStart a: CGPoint, end b: CGPoint) -> CGFloat {
        let vx = b.x - a.x
        let vy = b.y - a.y
        let wx = p.x - a.x
        let wy = p.y - a.y
        let lenSq = vx * vx + vy * vy
        if lenSq < 1e-6 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = min(max(0, (wx * vx + wy * vy) / lenSq), 1)
        let projX = a.x + t * vx
        let projY = a.y + t * vy
        return hypot(p.x - projX, p.y - projY)
    }
}
