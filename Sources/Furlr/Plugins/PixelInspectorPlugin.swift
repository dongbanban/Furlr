import AppKit
import CoreGraphics
import Foundation

/// Sampled pixel color read directly from frozen in-memory Retina CGImage data.
public struct SampledPixelColor: Equatable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }

    public var rgbString: String {
        "rgb(\(red), \(green), \(blue))"
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(red) / 255.0,
            green: CGFloat(green) / 255.0,
            blue: CGFloat(blue) / 255.0,
            alpha: 1.0
        )
    }
}

/// Edge-to-edge UI element spacing measured from a cursor pixel position.
public struct EdgeDistanceMeasurement: Equatable, Sendable {
    public let leftPixels: Int
    public let rightPixels: Int
    public let upPixels: Int
    public let downPixels: Int

    public var horizontalSpanPixels: Int { leftPixels + rightPixels + 1 }
    public var verticalSpanPixels: Int { upPixels + downPixels + 1 }
}

/// Snapshot emitted for rendering the pixel loupe & smart spacing ruler (`plugin.inspector`).
public struct PixelInspectorSnapshot: @unchecked Sendable {
    public let viewPoint: CGPoint
    public let pixelX: Int
    public let pixelY: Int
    public let color: SampledPixelColor
    public let distances: EdgeDistanceMeasurement
    public let loupePatch: CGImage?
    public let patchOriginX: Int
    public let patchOriginY: Int
    public let scaleFactor: CGFloat
}

/// Zero-syscall in-memory pixel sampler and smart edge-distance ruler (`plugin.inspector`).
/// Instantiated lazily ONLY when `plugin.inspector` is toggled active during a session.
public final class PixelInspectorEngine: @unchecked Sendable {
    public let width: Int
    public let height: Int
    private let rgba: [UInt8]
    private let bytesPerRow: Int
    private let sourceImage: CGImage

    public init?(image: CGImage) {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let bpr = w * 4
        var buffer = [UInt8](repeating: 0, count: bpr * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        self.width = w
        self.height = h
        self.bytesPerRow = bpr
        self.rgba = buffer
        self.sourceImage = image
    }

    /// Reads the exact RGB color at CGImage pixel coordinates (`(0, 0)` top-left).
    public func colorAt(pixelX: Int, pixelY: Int) -> SampledPixelColor? {
        guard pixelX >= 0, pixelX < width, pixelY >= 0, pixelY < height else { return nil }
        let idx = pixelY * bytesPerRow + pixelX * 4
        return SampledPixelColor(red: rgba[idx], green: rgba[idx + 1], blue: rgba[idx + 2])
    }

    /// Scans outward along 4 cardinal rays until encountering a color edge (`|ΔR|+|ΔG|+|ΔB| > tolerance`).
    public func measureEdges(
        pixelX: Int,
        pixelY: Int,
        colorTolerance: Int = 24,
        maxScanPixels: Int = 1200
    ) -> EdgeDistanceMeasurement {
        guard let origin = colorAt(pixelX: pixelX, pixelY: pixelY) else {
            return EdgeDistanceMeasurement(leftPixels: 0, rightPixels: 0, upPixels: 0, downPixels: 0)
        }

        func differs(_ x: Int, _ y: Int) -> Bool {
            let idx = y * bytesPerRow + x * 4
            let diff = abs(Int(rgba[idx]) - Int(origin.red))
                + abs(Int(rgba[idx + 1]) - Int(origin.green))
                + abs(Int(rgba[idx + 2]) - Int(origin.blue))
            return diff > colorTolerance
        }

        var left = 0
        while pixelX - left - 1 >= 0 && left < maxScanPixels && !differs(pixelX - left - 1, pixelY) {
            left += 1
        }
        var right = 0
        while pixelX + right + 1 < width && right < maxScanPixels && !differs(pixelX + right + 1, pixelY) {
            right += 1
        }
        var up = 0
        while pixelY - up - 1 >= 0 && up < maxScanPixels && !differs(pixelX, pixelY - up - 1) {
            up += 1
        }
        var down = 0
        while pixelY + down + 1 < height && down < maxScanPixels && !differs(pixelX, pixelY + down + 1) {
            down += 1
        }

        return EdgeDistanceMeasurement(leftPixels: left, rightPixels: right, upPixels: up, downPixels: down)
    }

    /// Builds a complete inspector snapshot from an AppKit view point (origin bottom-left).
    public func inspect(viewPoint: CGPoint, viewSize: CGSize, scaleFactor: CGFloat, loupeRadius: Int = 6) -> PixelInspectorSnapshot? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let px = min(max(0, Int((viewPoint.x * CGFloat(width) / viewSize.width).rounded(.down))), width - 1)
        let py = min(max(0, Int(((viewSize.height - viewPoint.y) * CGFloat(height) / viewSize.height).rounded(.down))), height - 1)

        guard let color = colorAt(pixelX: px, pixelY: py) else { return nil }
        let distances = measureEdges(pixelX: px, pixelY: py)

        let patchSide = loupeRadius * 2 + 1
        let patchOriginX = max(0, min(width - min(patchSide, width), px - loupeRadius))
        let patchOriginY = max(0, min(height - min(patchSide, height), py - loupeRadius))
        let patchRect = CGRect(
            x: patchOriginX,
            y: patchOriginY,
            width: min(patchSide, width),
            height: min(patchSide, height)
        )
        let patch = sourceImage.cropping(to: patchRect)

        return PixelInspectorSnapshot(
            viewPoint: viewPoint,
            pixelX: px,
            pixelY: py,
            color: color,
            distances: distances,
            loupePatch: patch,
            patchOriginX: patchOriginX,
            patchOriginY: patchOriginY,
            scaleFactor: max(1.0, scaleFactor)
        )
    }

    /// Renders crisp restrained pixel loupe + smart edge distance guide lines directly inside `SelectionView`.
    public static func drawOverlay(snapshot: PixelInspectorSnapshot, in context: CGContext, viewBounds: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }

        let scale = snapshot.scaleFactor
        let pt = snapshot.viewPoint
        let leftPt = CGFloat(snapshot.distances.leftPixels) / scale
        let rightPt = CGFloat(snapshot.distances.rightPixels) / scale
        let upPt = CGFloat(snapshot.distances.upPixels) / scale
        let downPt = CGFloat(snapshot.distances.downPixels) / scale

        // 1. Hairline smart ruler guide lines to detected adjacent edges
        context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(1.0)
        // Horizontal line
        context.move(to: CGPoint(x: pt.x - leftPt, y: pt.y))
        context.addLine(to: CGPoint(x: pt.x + rightPt, y: pt.y))
        // Vertical line (AppKit +Y is up, CGImage -Y is up)
        context.move(to: CGPoint(x: pt.x, y: pt.y - downPt))
        context.addLine(to: CGPoint(x: pt.x, y: pt.y + upPt))
        context.strokePath()

        // 2. Loupe panel positioned cleanly offset from cursor without escaping screen bounds
        let loupeW: CGFloat = 132
        let loupeH: CGFloat = 166
        let offset: CGFloat = 20
        var lx = pt.x + offset
        var ly = pt.y + offset
        if lx + loupeW > viewBounds.maxX - 8 { lx = pt.x - offset - loupeW }
        if ly + loupeH > viewBounds.maxY - 8 { ly = pt.y - offset - loupeH }
        lx = max(viewBounds.minX + 8, lx)
        ly = max(viewBounds.minY + 8, ly)

        let cardRect = CGRect(x: lx.rounded(), y: ly.rounded(), width: loupeW, height: loupeH)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.addPath(cardPath)
        context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.11, alpha: 0.88))
        context.fillPath()
        context.addPath(cardPath)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
        context.setLineWidth(0.5)
        context.strokePath()

        // Pixel-magnified grid preview
        let gridRect = CGRect(x: cardRect.minX + 8, y: cardRect.maxY - 124, width: 116, height: 116)
        if let patch = snapshot.loupePatch {
            context.saveGState()
            let clipPath = CGPath(roundedRect: gridRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.addPath(clipPath)
            context.clip()
            context.interpolationQuality = .none
            context.draw(patch, in: gridRect)

            // Exact sampled pixel reticle (remains accurate even when clamped at display edges)
            let patchW = max(1, patch.width)
            let patchH = max(1, patch.height)
            let cellW = gridRect.width / CGFloat(patchW)
            let cellH = gridRect.height / CGFloat(patchH)
            let relX = min(max(0, snapshot.pixelX - snapshot.patchOriginX), patchW - 1)
            let relYTop = min(max(0, snapshot.pixelY - snapshot.patchOriginY), patchH - 1)
            let relYBottom = (patchH - 1) - relYTop
            let reticle = CGRect(
                x: gridRect.minX + CGFloat(relX) * cellW,
                y: gridRect.minY + CGFloat(relYBottom) * cellH,
                width: cellW,
                height: cellH
            )
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
            context.setLineWidth(1.2)
            context.stroke(reticle)
            context.restoreGState()
        }

        // Color swatch + HEX + ruler span text
        let swatchRect = CGRect(x: cardRect.minX + 10, y: cardRect.minY + 22, width: 12, height: 12)
        context.setFillColor(snapshot.color.cgColor)
        context.fill(swatchRect)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.4))
        context.setLineWidth(0.5)
        context.stroke(swatchRect)

        let hexStr = "\(snapshot.color.hexString)  (C)" as NSString
        let hexAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        hexStr.draw(at: CGPoint(x: cardRect.minX + 27, y: cardRect.minY + 21), withAttributes: hexAttrs)

        let spanStr = "W:\(snapshot.distances.horizontalSpanPixels)px  H:\(snapshot.distances.verticalSpanPixels)px" as NSString
        let spanAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.76)
        ]
        spanStr.draw(at: CGPoint(x: cardRect.minX + 10, y: cardRect.minY + 6), withAttributes: spanAttrs)
    }
}
