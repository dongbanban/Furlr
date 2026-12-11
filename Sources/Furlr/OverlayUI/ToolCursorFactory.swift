import AppKit
import CoreGraphics

/// Builds crisp Retina macOS tool cursors (100% native CoreGraphics)
/// applied directly via `.activeAlways` tracking so cursors update reliably on `.nonactivatingPanel` overlays.
@MainActor
public enum ToolCursorFactory {
    private static var mosaicCursorCache: NSCursor?
    private static var counterCursorCache: NSCursor?

    /// Clears theme-tinted cursor caches when the active palette or appearance changes.
    public static func invalidateThemeCaches() {
        counterCursorCache = nil
    }

    public static func cursor(for tool: ActiveTool) -> NSCursor {
        switch tool {
        case .pointer:
            return .arrow
        case .feature(let feature):
            switch feature {
            case .mosaic:
                return mosaicCursor()
            case .text:
                return .iBeam
            case .counter:
                return counterCursor()
            case .rectangle, .arrow, .highlight:
                return .crosshair
            default:
                return .crosshair
            }
        }
    }

    /// Crisp 28x28pt Retina 4x4 checkerboard mosaic cursor with precision aiming crosshair at hotspot (7, 7).
    public static func mosaicCursor() -> NSCursor {
        if let cached = mosaicCursorCache {
            return cached
        }

        let size = NSSize(width: 28, height: 28)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            // 1. Precision crosshair at top-left hotspot (7, 21 in AppKit unflipped coords -> (7, 7) from top-left)
            let cx: CGFloat = 7.0
            let cy: CGFloat = 21.0
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96).cgColor)
            ctx.setLineWidth(2.8)
            ctx.move(to: CGPoint(x: cx - 5, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 5, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 5))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 5))
            ctx.strokePath()

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.3)
            ctx.move(to: CGPoint(x: cx - 5, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 5, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 5))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 5))
            ctx.strokePath()
            ctx.restoreGState()

            // 2. Unmistakable 4x4 high-contrast checkerboard tile badge (14x14pt)
            let badgeRect = CGRect(x: 11, y: 2, width: 14, height: 14)
            let outerRect = badgeRect.insetBy(dx: -1.5, dy: -1.5)
            let outerPath = CGPath(roundedRect: outerRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
            ctx.saveGState()
            ctx.addPath(outerPath)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.96).cgColor)
            ctx.fillPath()
            ctx.addPath(outerPath)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(0.9)
            ctx.strokePath()

            let clipPath = CGPath(roundedRect: badgeRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            ctx.addPath(clipPath)
            ctx.clip()

            let cell: CGFloat = 3.5
            for row in 0..<4 {
                for col in 0..<4 {
                    let isDark = (row + col) % 2 == 0
                    let r = CGRect(
                        x: badgeRect.minX + CGFloat(col) * cell,
                        y: badgeRect.minY + CGFloat(row) * cell,
                        width: cell,
                        height: cell
                    )
                    ctx.setFillColor(
                        isDark
                            ? NSColor(white: 0.10, alpha: 1.0).cgColor
                            : NSColor(white: 0.88, alpha: 1.0).cgColor
                    )
                    ctx.fill(r)
                }
            }
            ctx.restoreGState()
            return true
        }

        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 7, y: 7))
        mosaicCursorCache = cursor
        return cursor
    }

    /// Clean circular badge crosshair cursor for step counter placement.
    public static func counterCursor() -> NSCursor {
        if let cached = counterCursorCache {
            return cached
        }
        let size = NSSize(width: 24, height: 24)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx: CGFloat = 6.0
            let cy: CGFloat = 18.0
            ctx.setLineCap(.round)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(2.4)
            ctx.move(to: CGPoint(x: cx - 4, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 4, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 4))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 4))
            ctx.strokePath()

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.1)
            ctx.move(to: CGPoint(x: cx - 4, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 4, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 4))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 4))
            ctx.strokePath()

            let circle = CGRect(x: 11, y: 2, width: 11, height: 11)
            ctx.setFillColor(AppTheme.resolvedAccentFillCGColor())
            ctx.fillEllipse(in: circle)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.1)
            ctx.strokeEllipse(in: circle)
            return true
        }
        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 6, y: 6))
        counterCursorCache = cursor
        return cursor
    }
}
