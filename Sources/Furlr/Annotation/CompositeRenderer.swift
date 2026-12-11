import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText

/// Lazy non-destructive mosaic filter cache keyed by rounded pixel scale.
/// Allocates `CIContext` and renders `CIPixellate` ONLY when a mosaic annotation is actually drawn or exported.
@MainActor
public final class LazyMosaicCache {
    private struct CacheKey: Hashable {
        let scale: Int
        let style: MosaicStyle
    }

    private var cachedSourceID: ObjectIdentifier?
    private var cachedByKey: [CacheKey: CGImage] = [:]
    private var ciContext: CIContext?

    /// Diagnostic counter tracking how many times the filter actually ran (verifies lazy allocation).
    public private(set) var generationCount: Int = 0

    public init() {}

    public func pixellatedImage(
        for source: CGImage,
        pixelScale: CGFloat,
        style: MosaicStyle = .pixellate
    ) -> CGImage? {
        let sourceID = ObjectIdentifier(source)
        let scaleKey = max(4, Int(pixelScale.rounded()))
        let key = CacheKey(scale: scaleKey, style: style)

        if cachedSourceID != sourceID {
            cachedSourceID = sourceID
            cachedByKey.removeAll()
        }

        if let cached = cachedByKey[key] {
            return cached
        }

        let context = ciContext ?? CIContext(options: [.useSoftwareRenderer: false])
        ciContext = context

        let ciInput = CIImage(cgImage: source)
        let clamped = ciInput.clampedToExtent()
        let filteredOutput: CIImage?
        switch style {
        case .pixellate:
            let filter = CIFilter.pixellate()
            filter.inputImage = clamped
            filter.scale = Float(scaleKey)
            filter.center = CGPoint(x: CGFloat(source.width) / 2.0, y: CGFloat(source.height) / 2.0)
            filteredOutput = filter.outputImage
        case .blur:
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = clamped
            filter.radius = Float(max(4, Double(scaleKey) * 0.75))
            filteredOutput = filter.outputImage
        }

        guard let output = filteredOutput?.cropped(to: ciInput.extent),
              let rendered = context.createCGImage(output, from: ciInput.extent) else {
            return nil
        }

        cachedByKey[key] = rendered
        generationCount += 1
        return rendered
    }

    public func invalidate() {
        cachedSourceID = nil
        cachedByKey.removeAll()
        ciContext?.clearCaches()
        ciContext = nil
    }
}

/// High-precision Retina offscreen compositor & shared vector renderer for both live preview and clipboard export.
public enum CompositeRenderer {
    /// Allocates an 8-bit premultiplied RGBA `CGContext`, preserving `preferredColorSpace` when supported
    /// and safely falling back to Display P3 / Device RGB for HDR or non-8-bit display color spaces.
    public static func makeBitmapContext(
        width: Int,
        height: Int,
        preferredColorSpace: CGColorSpace?
    ) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        if let preferredColorSpace,
           let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredColorSpace,
            bitmapInfo: bitmapInfo
           ) {
            return ctx
        }

        let fallbackSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackSpace,
            bitmapInfo: bitmapInfo
        )
    }

    /// Renders `items` onto `source` cropped to `selectionRectInView` (in AppKit view points)
    /// at native physical pixel resolution preserving `source.colorSpace`.
    @MainActor
    public static func renderCropped(
        source: CGImage,
        viewSize: CGSize,
        selectionRectInView: CGRect,
        items: [AnnotationItem],
        mosaicCache: LazyMosaicCache? = nil,
        mosaicStyle: MosaicStyle = .pixellate
    ) -> CGImage? {
        let sel = selectionRectInView.standardized
        guard viewSize.width > 0, viewSize.height > 0, sel.width >= 1, sel.height >= 1 else {
            return nil
        }

        // Fast path: no annotations -> direct lossless crop with zero extra allocation
        if items.isEmpty {
            return ClipboardWriter.cropImage(source, selectionRectInView: sel, viewSize: viewSize)
        }

        guard let croppedBase = ClipboardWriter.cropImage(source, selectionRectInView: sel, viewSize: viewSize) else {
            return nil
        }

        let outWidth = croppedBase.width
        let outHeight = croppedBase.height
        let scaleX = CGFloat(outWidth) / sel.width
        let scaleY = CGFloat(outHeight) / sel.height
        let effectiveScale = max(scaleX, scaleY)

        guard let context = makeBitmapContext(
            width: outWidth,
            height: outHeight,
            preferredColorSpace: croppedBase.colorSpace
        ) else {
            return croppedBase
        }

        context.interpolationQuality = .high
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)

        // Draw cropped Retina base image filling the output pixel canvas
        context.draw(croppedBase, in: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))

        // Map view-point annotation coordinates into cropped output pixel space
        context.saveGState()
        context.scaleBy(x: scaleX, y: scaleY)
        context.translateBy(x: -sel.minX, y: -sel.minY)

        // Allocate LazyMosaicCache ONLY when at least one mosaic item exists
        let sharedCache = items.contains(where: \.isMosaic) ? (mosaicCache ?? LazyMosaicCache()) : nil
        let fullBounds = CGRect(origin: .zero, size: viewSize)

        for item in items {
            let pixellatedForItem: CGImage?
            if case .mosaic(_, let pixelScale) = item.kind {
                pixellatedForItem = sharedCache?.pixellatedImage(
                    for: source,
                    pixelScale: pixelScale * effectiveScale,
                    style: mosaicStyle
                )
            } else {
                pixellatedForItem = nil
            }

            draw(
                item: item,
                in: context,
                canvasBounds: fullBounds,
                pixellatedImage: pixellatedForItem
            )
        }

        context.restoreGState()
        return context.makeImage()
    }

    /// Renders `items` directly onto a full image (used by LongImageEditorWindow, shadowless snap, & tests).
    @MainActor
    public static func renderFullImage(
        source: CGImage,
        logicalSize: CGSize,
        items: [AnnotationItem],
        mosaicCache: LazyMosaicCache? = nil,
        mosaicStyle: MosaicStyle = .pixellate
    ) -> CGImage? {
        renderCropped(
            source: source,
            viewSize: logicalSize,
            selectionRectInView: CGRect(origin: .zero, size: logicalSize),
            items: items,
            mosaicCache: mosaicCache,
            mosaicStyle: mosaicStyle
        )
    }

    /// Shared vector renderer used identically for live canvas display and Retina offscreen export.
    public static func draw(
        item: AnnotationItem,
        in context: CGContext,
        canvasBounds: CGRect,
        pixellatedImage: CGImage?
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        switch item.kind {
        case .mosaic(let rect, _):
            let r = rect.standardized
            guard r.width >= 1, r.height >= 1 else { return }
            if let pixellatedImage {
                context.clip(to: r)
                context.interpolationQuality = .none
                context.draw(pixellatedImage, in: canvasBounds)
            } else {
                context.setFillColor(CGColor(red: 0.25, green: 0.25, blue: 0.27, alpha: 0.85))
                context.fill(r)
            }

        case .highlightFreehand(let points, let color, let lineWidth):
            guard !points.isEmpty else { return }
            context.setBlendMode(.multiply)
            context.setStrokeColor(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 0.48))
            context.setLineWidth(max(12, lineWidth * 4.5))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            if points.count == 1 {
                let p = points[0]
                context.move(to: p)
                context.addLine(to: CGPoint(x: p.x + 0.5, y: p.y))
            } else {
                context.move(to: points[0])
                for pt in points.dropFirst() {
                    context.addLine(to: pt)
                }
            }
            context.strokePath()

        case .highlightRect(let rect, let color):
            let r = rect.standardized
            guard r.width >= 1, r.height >= 1 else { return }
            context.setBlendMode(.multiply)
            context.setFillColor(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 0.42))
            let radius = min(3.0, min(r.width, r.height) / 2.0)
            let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(path)
            context.fillPath()

        case .rectangle(let rect, let color, let lineWidth):
            let r = rect.standardized
            guard r.width >= 1, r.height >= 1 else { return }
            let radius = min(2.0, min(r.width, r.height) / 2.0)
            let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(path)
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineJoin(.round)
            context.strokePath()

        case .ellipse(let rect, let color, let lineWidth):
            let r = rect.standardized
            guard r.width >= 1, r.height >= 1 else { return }
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.strokeEllipse(in: r)

        case .freehand(let points, let color, let lineWidth):
            guard !points.isEmpty else { return }
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            if points.count == 1 {
                let p = points[0]
                context.move(to: p)
                context.addLine(to: CGPoint(x: p.x + 0.5, y: p.y))
            } else {
                context.move(to: points[0])
                for pt in points.dropFirst() {
                    context.addLine(to: pt)
                }
            }
            context.strokePath()

        case .arrow(let start, let end, let color, let lineWidth):
            drawTaperedArrow(from: start, to: end, color: color.cgColor, lineWidth: lineWidth, in: context)

        case .text(let origin, let text, let fontSize, let color):
            guard !text.isEmpty else { return }
            drawCoreText(text, at: origin, fontSize: fontSize, color: color, in: context)

        case .counter(let center, let number, let color, let radius):
            drawCounterBadge(center: center, number: number, color: color, radius: radius, in: context)
        }
    }

    /// Draws a streamlined tapered wedge arrow (narrow tail widening smoothly to arrowhead).
    private static func drawTaperedArrow(
        from start: CGPoint,
        to end: CGPoint,
        color: CGColor,
        lineWidth: CGFloat,
        in context: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 2 else { return }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(length * 0.48, max(14, lineWidth * 4.2))
        let headHalfWidth = max(6.5, lineWidth * 2.3)
        let neckHalfWidth = max(2.2, lineWidth * 0.78)
        let tailHalfWidth = max(0.9, lineWidth * 0.28)

        let neckPoint = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: start.x + px * tailHalfWidth, y: start.y + py * tailHalfWidth))
        path.addLine(to: CGPoint(x: neckPoint.x + px * neckHalfWidth, y: neckPoint.y + py * neckHalfWidth))
        path.addLine(to: CGPoint(x: neckPoint.x + px * headHalfWidth, y: neckPoint.y + py * headHalfWidth))
        path.addLine(to: end)
        path.addLine(to: CGPoint(x: neckPoint.x - px * headHalfWidth, y: neckPoint.y - py * headHalfWidth))
        path.addLine(to: CGPoint(x: neckPoint.x - px * neckHalfWidth, y: neckPoint.y - py * neckHalfWidth))
        path.addLine(to: CGPoint(x: start.x - px * tailHalfWidth, y: start.y - py * tailHalfWidth))
        path.closeSubpath()

        context.setFillColor(color)
        context.addPath(path)
        context.fillPath()
    }

    /// Vector multiline CoreText rendering using real system SF Pro (`NSFont.systemFont`) with CJK/Latin support.
    private static func drawCoreText(
        _ text: String,
        at origin: CGPoint,
        fontSize: CGFloat,
        color: AnnotationColorPreset,
        in context: CGContext
    ) {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color.cgColor
        ]
        guard let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary) else {
            return
        }

        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let boxSize = AnnotationItem.measureText(text, fontSize: fontSize)
        let targetRect = CGRect(origin: origin, size: CGSize(width: boxSize.width + 6, height: boxSize.height + 4))
        let framePath = CGPath(rect: targetRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)

        context.textMatrix = .identity
        CTFrameDraw(frame, context)
    }

    /// Draws an incrementing step badge (`1`, `2`, `3`...) with crisp circular fill and centered SF Pro numeral.
    private static func drawCounterBadge(
        center: CGPoint,
        number: Int,
        color: AnnotationColorPreset,
        radius: CGFloat,
        in context: CGContext
    ) {
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: circle)

        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.94))
        context.setLineWidth(1.75)
        context.strokeEllipse(in: circle)

        let label = "\(number)"
        let font = NSFont.systemFont(ofSize: radius * 1.06, weight: .bold) as CTFont
        let textColor: CGColor = (color == .white || color == .yellow)
            ? CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1)
            : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor
        ]
        guard let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textMatrix = .identity
        context.textPosition = CGPoint(
            x: center.x - bounds.midX,
            y: center.y - bounds.midY
        )
        CTLineDraw(line, context)
    }

    /// Draws selection bounding box and control handles for the active item in live canvas UI.
    @MainActor
    public static func drawSelectionHandles(for item: AnnotationItem, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }

        let accentCG = AppTheme.resolvedAccentCGColor()
        let accentSoftCG = AppTheme.resolvedAccentCGColor(alpha: 0.85)
        let box = item.boundingRect
        if case .arrow = item.kind {
            // Arrow displays start/end handles only
        } else if case .counter(let center, _, _, let radius) = item.kind {
            let ringRect = CGRect(
                x: center.x - radius - 2.5,
                y: center.y - radius - 2.5,
                width: (radius + 2.5) * 2,
                height: (radius + 2.5) * 2
            )
            context.setStrokeColor(accentSoftCG)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: ringRect)
        } else {
            context.setStrokeColor(accentCG)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(box.insetBy(dx: -2, dy: -2))
            context.setLineDash(phase: 0, lengths: [])
        }

        for (_, center) in item.controlHandles {
            let dot = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fillEllipse(in: dot)
            context.setStrokeColor(accentCG)
            context.setLineWidth(1.4)
            context.strokeEllipse(in: dot)
        }
    }
}
