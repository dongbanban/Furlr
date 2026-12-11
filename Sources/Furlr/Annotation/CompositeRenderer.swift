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

        // 1. Render unified Spotlight scrim underneath all other annotations
        let spotlights = items.filter(\.isSpotlight)
        if !spotlights.isEmpty {
            drawSpotlights(spotlights, in: context, scrimBounds: sel)
        }

        // 2. Render all remaining vector / mosaic / loupe / styled-text items above the scrim
        for item in items where !item.isSpotlight {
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
                pixellatedImage: pixellatedForItem,
                sourceImage: source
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

    /// Renders one unified darkened scrim across `scrimBounds` with every valid spotlight rectangle
    /// punched out cleanly via even-odd fill (preventing overlapping double-dimming).
    public static func drawSpotlights(
        _ spotlights: [AnnotationItem],
        in context: CGContext,
        scrimBounds: CGRect
    ) {
        var holes: [CGRect] = []
        var maxOpacity: CGFloat = AnnotationItem.defaultSpotlightDimOpacity
        for item in spotlights {
            if case .spotlight(let rect, let dimOpacity) = item.kind {
                let r = rect.standardized
                if r.width >= 2, r.height >= 2 {
                    holes.append(r)
                    maxOpacity = max(maxOpacity, min(max(0.2, dimOpacity), 0.85))
                }
            }
        }
        guard !holes.isEmpty else { return }

        context.saveGState()
        defer { context.restoreGState() }

        let scrimPath = CGMutablePath()
        scrimPath.addRect(scrimBounds)
        for hole in holes {
            let corner = min(8.0, min(hole.width, hole.height) / 4.0)
            scrimPath.addRoundedRect(in: hole, cornerWidth: corner, cornerHeight: corner)
        }

        context.addPath(scrimPath)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: maxOpacity))
        context.fillPath(using: .evenOdd)

        // Subtle crisp luminous edge around each focal cutout
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.72))
        context.setLineWidth(1.25)
        for hole in holes {
            let corner = min(8.0, min(hole.width, hole.height) / 4.0)
            let rim = CGPath(roundedRect: hole, cornerWidth: corner, cornerHeight: corner, transform: nil)
            context.addPath(rim)
            context.strokePath()
        }
    }

    /// Shared vector renderer used identically for live canvas display and Retina offscreen export.
    public static func draw(
        item: AnnotationItem,
        in context: CGContext,
        canvasBounds: CGRect,
        pixellatedImage: CGImage?,
        sourceImage: CGImage? = nil
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        switch item.kind {
        case .spotlight:
            // Spotlights are composited in a single unified even-odd pass via `drawSpotlights(_:in:scrimBounds:)`
            break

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
            drawStyledText(
                text,
                at: origin,
                fontSize: fontSize,
                color: color,
                style: item.textStyle,
                calloutTailPoint: item.effectiveCalloutTailPoint(),
                in: context
            )

        case .counter(let center, let number, let color, let radius):
            drawCounterBadge(center: center, number: number, color: color, radius: radius, in: context)

        case .loupe(let sourceCenter, let loupeCenter, let radius, let magnification, let color):
            drawLoupe(
                sourceCenter: sourceCenter,
                loupeCenter: loupeCenter,
                radius: radius,
                magnification: magnification,
                color: color,
                canvasBounds: canvasBounds,
                sourceImage: sourceImage,
                in: context
            )
        }
    }

    /// Draws a 2× magnified circular callout loupe, automatically rendering a target reticle and
    /// clean connector line whenever the lens is pulled away from `sourceCenter`.
    private static func drawLoupe(
        sourceCenter: CGPoint,
        loupeCenter: CGPoint,
        radius: CGFloat,
        magnification: CGFloat,
        color: AnnotationColorPreset,
        canvasBounds: CGRect,
        sourceImage: CGImage?,
        in context: CGContext
    ) {
        let safeRadius = max(AnnotationItem.minLoupeRadius, radius)
        let safeMag = max(1.25, min(magnification, 4.0))
        let sampleRadius = safeRadius / safeMag
        let dist = hypot(loupeCenter.x - sourceCenter.x, loupeCenter.y - sourceCenter.y)
        let isDetached = dist > max(12.0, safeRadius * 0.25)

        // 1. Source reticle + connecting line when detached
        if isDetached {
            let srcRect = CGRect(
                x: sourceCenter.x - sampleRadius,
                y: sourceCenter.y - sampleRadius,
                width: sampleRadius * 2.0,
                height: sampleRadius * 2.0
            )
            let ux = (loupeCenter.x - sourceCenter.x) / dist
            let uy = (loupeCenter.y - sourceCenter.y) / dist
            let lineStart = CGPoint(x: sourceCenter.x + ux * sampleRadius, y: sourceCenter.y + uy * sampleRadius)
            let lineEnd = CGPoint(x: loupeCenter.x - ux * safeRadius, y: loupeCenter.y - uy * safeRadius)

            if dist > (sampleRadius + safeRadius + 2.0) {
                context.saveGState()
                context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
                context.setLineWidth(3.4)
                context.setLineCap(.round)
                context.move(to: lineStart)
                context.addLine(to: lineEnd)
                context.strokePath()

                context.setStrokeColor(color.cgColor)
                context.setLineWidth(1.8)
                context.move(to: lineStart)
                context.addLine(to: lineEnd)
                context.strokePath()
                context.restoreGState()
            }

            context.saveGState()
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.88))
            context.setLineWidth(3.0)
            context.strokeEllipse(in: srcRect)
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(1.6)
            context.strokeEllipse(in: srcRect)
            context.restoreGState()
        }

        let lensRect = CGRect(
            x: loupeCenter.x - safeRadius,
            y: loupeCenter.y - safeRadius,
            width: safeRadius * 2.0,
            height: safeRadius * 2.0
        )

        // 2. Subtle drop shadow under lens
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -2.5),
            blur: 9.0,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
        )
        context.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1.0))
        context.fillEllipse(in: lensRect)
        context.restoreGState()

        // 3. Clipped magnified image patch from Retina source
        context.saveGState()
        let clipPath = CGPath(ellipseIn: lensRect, transform: nil)
        context.addPath(clipPath)
        context.clip()

        if let sourceImage, canvasBounds.width > 0, canvasBounds.height > 0 {
            let drawRect = CGRect(
                x: loupeCenter.x - (sourceCenter.x - canvasBounds.minX) * safeMag,
                y: loupeCenter.y - (sourceCenter.y - canvasBounds.minY) * safeMag,
                width: canvasBounds.width * safeMag,
                height: canvasBounds.height * safeMag
            )
            context.interpolationQuality = .high
            context.draw(sourceImage, in: drawRect)
        } else {
            context.setFillColor(CGColor(red: 0.94, green: 0.94, blue: 0.96, alpha: 1.0))
            context.fill(lensRect)
        }
        context.restoreGState()

        // 4. Crisp double ring border (inner white halo + colored outer rim)
        context.saveGState()
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
        context.setLineWidth(3.8)
        context.strokeEllipse(in: lensRect)

        context.setStrokeColor(color.cgColor)
        context.setLineWidth(2.2)
        context.strokeEllipse(in: lensRect)
        context.restoreGState()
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

    /// Draws text annotations in `.plain`, `.pill`, or `.callout` (speech bubble with pointer tail) presentation.
    private static func drawStyledText(
        _ text: String,
        at origin: CGPoint,
        fontSize: CGFloat,
        color: AnnotationColorPreset,
        style: TextAnnotationStyle,
        calloutTailPoint: CGPoint?,
        in context: CGContext
    ) {
        switch style {
        case .plain:
            drawCoreText(text, at: origin, fontSize: fontSize, textColor: color.cgColor, in: context)

        case .pill, .callout:
            let pillRect = AnnotationItem.textContainerRect(text: text, origin: origin, fontSize: fontSize, style: style)
            let corner = min(10.0, min(pillRect.width, pillRect.height) * 0.36)
            let luminance = 0.299 * color.red + 0.587 * color.green + 0.114 * color.blue
            let contrastingTextColor: CGColor = luminance > 0.72
                ? CGColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1.0)
                : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

            // Draw callout pointer triangle underneath the pill when in `.callout` mode
            if style == .callout, let tail = calloutTailPoint, !pillRect.contains(tail) {
                let anchor = closestPointOnRectPerimeter(to: tail, in: pillRect)
                let vx = tail.x - anchor.x
                let vy = tail.y - anchor.y
                let len = hypot(vx, vy)
                if len >= 4.0 {
                    let px = -vy / len
                    let py = vx / len
                    let halfBase = min(8.0, min(pillRect.width, pillRect.height) * 0.28)
                    // Pull base slightly inward into the pill so there is zero hairline gap
                    let insetAnchor = CGPoint(
                        x: anchor.x - (vx / len) * 2.5,
                        y: anchor.y - (vy / len) * 2.5
                    )
                    let tailPath = CGMutablePath()
                    tailPath.move(to: CGPoint(x: insetAnchor.x + px * halfBase, y: insetAnchor.y + py * halfBase))
                    tailPath.addLine(to: tail)
                    tailPath.addLine(to: CGPoint(x: insetAnchor.x - px * halfBase, y: insetAnchor.y - py * halfBase))
                    tailPath.closeSubpath()

                    context.saveGState()
                    context.setShadow(
                        offset: CGSize(width: 0, height: -1.5),
                        blur: 4.5,
                        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22)
                    )
                    context.addPath(tailPath)
                    context.setFillColor(color.cgColor)
                    context.fillPath()
                    context.restoreGState()
                }
            }

            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -1.5),
                blur: 5.0,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22)
            )
            context.addPath(pillPath)
            context.setFillColor(color.cgColor)
            context.fillPath()
            context.restoreGState()

            context.saveGState()
            context.addPath(pillPath)
            context.setStrokeColor(
                luminance > 0.72
                    ? CGColor(red: 0, green: 0, blue: 0, alpha: 0.14)
                    : CGColor(red: 1, green: 1, blue: 1, alpha: 0.26)
            )
            context.setLineWidth(0.75)
            context.strokePath()
            context.restoreGState()

            drawCoreText(text, at: origin, fontSize: fontSize, textColor: contrastingTextColor, in: context)
        }
    }

    private static func closestPointOnRectPerimeter(to target: CGPoint, in rect: CGRect) -> CGPoint {
        let clampedX = min(max(rect.minX + 8, target.x), max(rect.minX + 8, rect.maxX - 8))
        let clampedY = min(max(rect.minY + 6, target.y), max(rect.minY + 6, rect.maxY - 6))
        if target.y < rect.minY {
            return CGPoint(x: clampedX, y: rect.minY)
        }
        if target.y > rect.maxY {
            return CGPoint(x: clampedX, y: rect.maxY)
        }
        if target.x < rect.minX {
            return CGPoint(x: rect.minX, y: clampedY)
        }
        return CGPoint(x: rect.maxX, y: clampedY)
    }

    /// Vector multiline CoreText rendering using real system SF Pro (`NSFont.systemFont`) with CJK/Latin support.
    private static func drawCoreText(
        _ text: String,
        at origin: CGPoint,
        fontSize: CGFloat,
        textColor: CGColor,
        in context: CGContext
    ) {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor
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
        } else if case .loupe = item.kind {
            // Loupe displays source & radius handles only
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

        for (handle, center) in item.controlHandles {
            let dot = CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
            let isSpecial = (handle == .calloutTail || handle == .loupeSource)
            context.setFillColor(
                isSpecial
                    ? accentCG
                    : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            )
            context.fillEllipse(in: dot)
            context.setStrokeColor(
                isSpecial
                    ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.96)
                    : accentCG
            )
            context.setLineWidth(1.4)
            context.strokeEllipse(in: dot)
        }
    }
}
