import CoreGraphics
import Foundation

/// Output of a vertical fold / tear-out cut operation on a long image.
public struct FoldCutResult: @unchecked Sendable {
    public let image: CGImage
    public let removedPoints: CGFloat
    public let seamGapPoints: CGFloat
    public let newLogicalSize: CGSize

    public init(image: CGImage, removedPoints: CGFloat, seamGapPoints: CGFloat, newLogicalSize: CGSize) {
        self.image = image
        self.removedPoints = removedPoints
        self.seamGapPoints = seamGapPoints
        self.newLogicalSize = newLogicalSize
    }
}

/// Pure CoreGraphics vertical fold / tear-out cut engine for long screenshots.
/// Removes an unwanted middle horizontal band and rejoins the upper & lower halves
/// with a restrained torn-paper zigzag or wave omission seam.
public enum LongImageFoldEngine {
    public static let minimumCutPoints: CGFloat = 18.0
    public static let minimumRemainingEdgePoints: CGFloat = 16.0
    public static let defaultSeamGapPoints: CGFloat = 10.0

    /// Removes the horizontal band `cutRangeInView` (AppKit bottom-left logical points, `lowerBound...upperBound`)
    /// from `source` and stitches the top & bottom portions with a crisp tear seam.
    public static func foldCut(
        source: CGImage,
        scaleFactor: CGFloat,
        cutRangeInView: ClosedRange<CGFloat>,
        tearStyle: TearEdgeStyle = .zigzag,
        seamGapPoints: CGFloat = LongImageFoldEngine.defaultSeamGapPoints
    ) -> FoldCutResult? {
        let safeScale = max(1.0, scaleFactor)
        let totalHeightPts = CGFloat(source.height) / safeScale
        let totalWidthPts = CGFloat(source.width) / safeScale
        guard totalWidthPts >= 8, totalHeightPts >= (minimumCutPoints + minimumRemainingEdgePoints * 2) else {
            return nil
        }

        // Clamp cut band so at least `minimumRemainingEdgePoints` remain at both top and bottom
        let clampedMinY = min(
            max(minimumRemainingEdgePoints, cutRangeInView.lowerBound),
            totalHeightPts - minimumRemainingEdgePoints - minimumCutPoints
        )
        let clampedMaxY = max(
            clampedMinY,
            min(totalHeightPts - minimumRemainingEdgePoints, cutRangeInView.upperBound)
        )
        let removedPts = clampedMaxY - clampedMinY
        guard removedPts >= minimumCutPoints else { return nil }

        // Convert AppKit bottom-left logical points to CGImage top-left pixel rows
        // Bottom half in view: [0, clampedMinY] -> CGImage bottom rows [source.height - bottomPx, source.height)
        // Top half in view: [clampedMaxY, totalHeightPts] -> CGImage top rows [0, topPx)
        let topHeightPts = totalHeightPts - clampedMaxY
        let bottomHeightPts = clampedMinY

        let topPx = max(1, Int((topHeightPts * safeScale).rounded()))
        let bottomPx = max(1, Int((bottomHeightPts * safeScale).rounded()))
        let gapPx = max(2, Int((seamGapPoints * safeScale).rounded()))
        let newPixelHeight = topPx + gapPx + bottomPx
        guard newPixelHeight > 0, newPixelHeight < source.height + gapPx else { return nil }

        let topCropRect = CGRect(x: 0, y: 0, width: source.width, height: min(source.height, topPx))
        let bottomStartY = max(0, source.height - bottomPx)
        let bottomCropRect = CGRect(
            x: 0,
            y: bottomStartY,
            width: source.width,
            height: min(source.height - bottomStartY, bottomPx)
        )

        guard let topSlice = source.cropping(to: topCropRect),
              let bottomSlice = source.cropping(to: bottomCropRect),
              let ctx = CompositeRenderer.makeBitmapContext(
                width: source.width,
                height: newPixelHeight,
                preferredColorSpace: source.colorSpace
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        // Soft neutral backdrop visible inside the narrow tear gap
        ctx.setFillColor(CGColor(srgbRed: 0.94, green: 0.945, blue: 0.955, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: source.width, height: newPixelHeight))

        let w = CGFloat(source.width)
        let toothAmp = max(2.5, 3.0 * safeScale)
        let toothPeriod = max(10.0, 12.0 * safeScale)

        // 1. Draw bottom half (AppKit/CGContext bottom-left origin: y = 0...bottomPx)
        //    with a crisp torn top edge along `y = bottomPx`
        let bottomTearPath = makeTornBandPath(
            width: w,
            baseY: 0,
            tearY: CGFloat(bottomPx),
            isTopPiece: false,
            amplitude: toothAmp,
            period: toothPeriod,
            style: tearStyle
        )
        ctx.saveGState()
        ctx.addPath(bottomTearPath)
        ctx.clip()
        ctx.draw(bottomSlice, in: CGRect(x: 0, y: 0, width: w, height: CGFloat(bottomPx)))
        ctx.restoreGState()

        // 2. Draw top half (CGContext y = (bottomPx + gapPx)...newPixelHeight)
        //    with a matching torn bottom edge along `y = bottomPx + gapPx`
        let topBaseY = CGFloat(bottomPx + gapPx)
        let topTearPath = makeTornBandPath(
            width: w,
            baseY: CGFloat(newPixelHeight),
            tearY: topBaseY,
            isTopPiece: true,
            amplitude: toothAmp,
            period: toothPeriod,
            style: tearStyle
        )
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5 * safeScale),
            blur: 3.0 * safeScale,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.14)
        )
        ctx.addPath(topTearPath)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(topTearPath)
        ctx.clip()
        ctx.draw(topSlice, in: CGRect(x: 0, y: topBaseY, width: w, height: CGFloat(topPx)))
        ctx.restoreGState()

        // 3. Crisp subtle hairline strokes tracing both torn edges
        let strokeColor = CGColor(srgbRed: 0.62, green: 0.64, blue: 0.68, alpha: 0.55)
        ctx.saveGState()
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(max(1.0, 0.75 * safeScale))
        ctx.addPath(makeTearEdgeCurve(width: w, y: CGFloat(bottomPx), amplitude: toothAmp, period: toothPeriod, style: tearStyle))
        ctx.strokePath()
        ctx.addPath(makeTearEdgeCurve(width: w, y: topBaseY, amplitude: toothAmp, period: toothPeriod, style: tearStyle))
        ctx.strokePath()
        ctx.restoreGState()

        guard let outImage = ctx.makeImage() else { return nil }
        let newLogical = CGSize(
            width: CGFloat(outImage.width) / safeScale,
            height: CGFloat(outImage.height) / safeScale
        )
        return FoldCutResult(
            image: outImage,
            removedPoints: removedPts,
            seamGapPoints: CGFloat(gapPx) / safeScale,
            newLogicalSize: newLogical
        )
    }

    /// Shifts existing annotations after removing the vertical band `cutRangeInView` so items
    /// above the cut move downward cleanly, items below remain stationary, and items strictly
    /// inside the removed band are pruned.
    public static func adjustAnnotations(
        _ items: [AnnotationItem],
        afterRemovingBand cutRangeInView: ClosedRange<CGFloat>,
        seamGapPoints: CGFloat
    ) -> [AnnotationItem] {
        let cutMinY = cutRangeInView.lowerBound
        let cutMaxY = cutRangeInView.upperBound
        let shiftDown = (cutMaxY - cutMinY) - seamGapPoints

        var result: [AnnotationItem] = []
        for item in items {
            let box = item.boundingRect
            if box.minY >= cutMaxY {
                result.append(item.translated(by: CGSize(width: 0, height: -shiftDown)))
            } else if box.maxY <= cutMinY {
                result.append(item)
            } else if box.minY >= cutMinY && box.maxY <= cutMaxY {
                // Entirely inside removed section -> prune
                continue
            } else if box.midY >= (cutMinY + cutMaxY) / 2.0 {
                result.append(item.translated(by: CGSize(width: 0, height: -shiftDown)))
            } else {
                result.append(item)
            }
        }
        return result
    }

    // MARK: - Tear Geometry Helpers

    private static func makeTearEdgeCurve(
        width: CGFloat,
        y: CGFloat,
        amplitude: CGFloat,
        period: CGFloat,
        style: TearEdgeStyle
    ) -> CGPath {
        let path = CGMutablePath()
        let halfPeriod = period / 2.0
        var x: CGFloat = 0
        path.move(to: CGPoint(x: 0, y: y))

        switch style {
        case .zigzag:
            var goingUp = true
            while x < width {
                let nextX = min(width, x + halfPeriod)
                let peakY = y + (goingUp ? amplitude : -amplitude)
                path.addLine(to: CGPoint(x: nextX, y: peakY))
                goingUp.toggle()
                x = nextX
            }
        case .wave:
            var goingUp = true
            while x < width {
                let nextX = min(width, x + halfPeriod)
                let midX = (x + nextX) / 2.0
                let ctrlY = y + (goingUp ? amplitude * 1.45 : -amplitude * 1.45)
                path.addQuadCurve(to: CGPoint(x: nextX, y: y), control: CGPoint(x: midX, y: ctrlY))
                goingUp.toggle()
                x = nextX
            }
        }
        return path
    }

    private static func makeTornBandPath(
        width: CGFloat,
        baseY: CGFloat,
        tearY: CGFloat,
        isTopPiece: Bool,
        amplitude: CGFloat,
        period: CGFloat,
        style: TearEdgeStyle
    ) -> CGPath {
        let path = CGMutablePath()
        let curve = makeTearEdgeCurve(width: width, y: tearY, amplitude: amplitude, period: period, style: style)
        path.addPath(curve)
        path.addLine(to: CGPoint(x: width, y: baseY))
        path.addLine(to: CGPoint(x: 0, y: baseY))
        path.closeSubpath()
        _ = isTopPiece
        return path
    }
}
