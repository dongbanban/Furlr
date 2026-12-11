import AppKit
import CoreGraphics
import CoreText
import Foundation

/// Immutable configuration passed to `WatermarkPlugin` when stamping exported images.
public struct WatermarkConfig: Equatable, Sendable {
    public var text: String
    public var includeTimestamp: Bool
    public var position: WatermarkPosition
    public var opacity: CGFloat

    public init(
        text: String = "内部资料 · 仅限参考",
        includeTimestamp: Bool = true,
        position: WatermarkPosition = .bottomRight,
        opacity: CGFloat = 0.42
    ) {
        self.text = text
        self.includeTimestamp = includeTimestamp
        self.position = position
        self.opacity = min(max(opacity, 0.15), 0.85)
    }

    /// Composes the final rendered label (combining custom text and formatted timestamp cleanly).
    public func resolvedLabel(at date: Date = Date()) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !trimmed.isEmpty {
            parts.append(trimmed)
        }
        if includeTimestamp {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            parts.append(formatter.string(from: date))
        }
        return parts.joined(separator: " · ")
    }
}

/// Pure CoreGraphics / CoreText restrained watermark & timestamp compositor (`plugin.watermark`).
public enum WatermarkPlugin {
    /// Composites a restrained corner pill or subtle diagonal tiled watermark onto `image` at native pixel resolution.
    public static func applyWatermark(
        to image: CGImage,
        scaleFactor: CGFloat = 2.0,
        config: WatermarkConfig,
        date: Date = Date()
    ) -> CGImage? {
        let label = config.resolvedLabel(at: date)
        guard !label.isEmpty, image.width > 0, image.height > 0 else {
            return image
        }

        let safeScale = max(1.0, scaleFactor)
        let logicalWidth = CGFloat(image.width) / safeScale
        let logicalHeight = CGFloat(image.height) / safeScale
        guard logicalWidth >= 32, logicalHeight >= 20 else { return image }

        guard let ctx = CompositeRenderer.makeBitmapContext(
            width: image.width,
            height: image.height,
            preferredColorSpace: image.colorSpace
        ) else {
            return image
        }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

        ctx.saveGState()
        ctx.scaleBy(x: safeScale, y: safeScale)

        let bounds = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
        switch config.position {
        case .bottomRight, .bottomLeft, .topRight, .topLeft:
            drawCornerPillWatermark(
                label: label,
                position: config.position,
                opacity: config.opacity,
                in: bounds,
                context: ctx
            )
        case .tiledDiagonal:
            drawTiledDiagonalWatermark(
                label: label,
                opacity: config.opacity,
                in: bounds,
                context: ctx
            )
        }

        ctx.restoreGState()
        return ctx.makeImage() ?? image
    }

    private static func drawCornerPillWatermark(
        label: String,
        position: WatermarkPosition,
        opacity: CGFloat,
        in bounds: CGRect,
        context: CGContext
    ) {
        let fontSize: CGFloat = max(10.0, min(12.0, bounds.width * 0.022))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium) as CTFont
        let textAlpha = min(0.95, opacity + 0.35)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: textAlpha)
        ]
        guard let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let textBounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)

        let padX: CGFloat = 9.0
        let padY: CGFloat = 4.5
        let pillW = ceil(textBounds.width) + padX * 2.0
        let pillH = ceil(max(fontSize * 1.25, textBounds.height)) + padY * 2.0
        let margin: CGFloat = 10.0

        let pillX: CGFloat
        let pillY: CGFloat
        switch position {
        case .bottomRight, .tiledDiagonal:
            pillX = max(margin, bounds.maxX - margin - pillW)
            pillY = margin
        case .bottomLeft:
            pillX = margin
            pillY = margin
        case .topRight:
            pillX = max(margin, bounds.maxX - margin - pillW)
            pillY = max(margin, bounds.maxY - margin - pillH)
        case .topLeft:
            pillX = margin
            pillY = max(margin, bounds.maxY - margin - pillH)
        }

        let pillRect = CGRect(x: pillX.rounded(), y: pillY.rounded(), width: pillW, height: pillH)
        let corner = pillH / 2.0
        let path = CGPath(roundedRect: pillRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

        context.saveGState()
        context.addPath(path)
        context.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: min(0.72, opacity * 0.95)))
        context.fillPath()

        context.addPath(path)
        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: min(0.35, opacity * 0.55)))
        context.setLineWidth(0.6)
        context.strokePath()

        context.textMatrix = .identity
        context.textPosition = CGPoint(
            x: pillRect.minX + padX - textBounds.minX,
            y: pillRect.midY - textBounds.midY
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func drawTiledDiagonalWatermark(
        label: String,
        opacity: CGFloat,
        in bounds: CGRect,
        context: CGContext
    ) {
        let fontSize: CGFloat = max(12.0, min(16.0, bounds.width * 0.025))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let darkAlpha = min(0.32, opacity * 0.45)
        let lightAlpha = min(0.32, opacity * 0.45)

        let darkAttrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: darkAlpha)
        ]
        let lightAttrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: lightAlpha)
        ]
        guard let darkStr = CFAttributedStringCreate(nil, label as CFString, darkAttrs as CFDictionary),
              let lightStr = CFAttributedStringCreate(nil, label as CFString, lightAttrs as CFDictionary) else {
            return
        }
        let darkLine = CTLineCreateWithAttributedString(darkStr)
        let lightLine = CTLineCreateWithAttributedString(lightStr)
        let textBounds = CTLineGetBoundsWithOptions(darkLine, .useOpticalBounds)

        let stepX = max(140.0, textBounds.width + 72.0)
        let stepY = max(92.0, textBounds.height + 76.0)
        let diag = hypot(bounds.width, bounds.height)

        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: -24.0 * .pi / 180.0)
        context.textMatrix = .identity

        var rowIndex = 0
        var y = -diag * 0.65
        while y <= diag * 0.65 {
            let xOffset = (rowIndex % 2 == 0) ? 0.0 : stepX * 0.5
            var x = -diag * 0.65 - xOffset
            while x <= diag * 0.65 {
                // Draw subtle light + dark pair so watermark remains legible on both light & dark UIs
                context.textPosition = CGPoint(x: x + 0.75, y: y - 0.75)
                CTLineDraw(lightLine, context)
                context.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(darkLine, context)
                x += stepX
            }
            y += stepY
            rowIndex += 1
        }
        context.restoreGState()
    }
}
