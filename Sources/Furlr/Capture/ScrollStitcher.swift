import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Summary emitted after each frame processed by `ScrollStitcher`.
public struct ScrollStitchUpdate: @unchecked Sendable {
    public let accepted: Bool
    public let deltaY: Int
    public let totalPixelHeight: Int
    public let pixelWidth: Int
    public let stickyHeaderPixels: Int
    public let stickyFooterPixels: Int
    public let previewImage: CGImage?
    public let warningMessage: String?

    public init(
        accepted: Bool,
        deltaY: Int,
        totalPixelHeight: Int,
        pixelWidth: Int,
        stickyHeaderPixels: Int,
        stickyFooterPixels: Int,
        previewImage: CGImage?,
        warningMessage: String? = nil
    ) {
        self.accepted = accepted
        self.deltaY = deltaY
        self.totalPixelHeight = totalPixelHeight
        self.pixelWidth = pixelWidth
        self.stickyHeaderPixels = stickyHeaderPixels
        self.stickyFooterPixels = stickyFooterPixels
        self.previewImage = previewImage
        self.warningMessage = warningMessage
    }
}

/// Hardware-accelerated vertical scrolling stitcher using Vision `VNTranslationalImageRegistrationRequest`
/// with scrollbar stripping, automatic sticky header/footer removal, and rollback jitter suppression.
///
/// Instantiated lazily ONLY when the pluggable `capture.scroll` module is enabled and triggered.
public final class ScrollStitcher: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Scrollbar track width on the right edge ignored during registration (in points).
        public var scrollbarIgnorePoints: CGFloat
        /// Display backing scale factor (e.g. 2.0 on Retina).
        public var scaleFactor: CGFloat
        /// Maximum vertical pixels allowed for a single stitched capture.
        public var maxTotalPixelHeight: Int
        /// Minimum downward scroll pixels required before appending a new strip.
        public var minAppendDeltaPixels: Int
        /// Mean absolute channel delta (0...255) below which two frames are treated as stationary.
        public var stationaryThreshold: Double

        public init(
            scrollbarIgnorePoints: CGFloat = 14.0,
            scaleFactor: CGFloat = 2.0,
            maxTotalPixelHeight: Int = 32_000,
            minAppendDeltaPixels: Int = 2,
            stationaryThreshold: Double = 1.5
        ) {
            self.scrollbarIgnorePoints = scrollbarIgnorePoints
            self.scaleFactor = scaleFactor
            self.maxTotalPixelHeight = maxTotalPixelHeight
            self.minAppendDeltaPixels = minAppendDeltaPixels
            self.stationaryThreshold = stationaryThreshold
        }
    }

    private struct RawFrame {
        let image: CGImage
        let width: Int
        let height: Int
        /// Packed RGBA8 pixel buffer (top-to-bottom row order matching CGImage coordinates).
        let rgba: [UInt8]
        let bytesPerRow: Int
    }

    private let config: Configuration
    private var baseFrame: RawFrame?
    private var previousFrame: RawFrame?
    private var latestFrame: RawFrame?

    /// Incremental horizontal strips appended below the initial frame's scrollable body.
    private var appendedStrips: [CGImage] = []
    private var stitchedBodyHeight: Int = 0

    /// Detected sticky top bar & bottom bar heights in physical pixels.
    public private(set) var stickyHeaderPixels: Int = 0
    public private(set) var stickyFooterPixels: Int = 0

    /// Virtual scroll cursor & deepest stitched watermark (for upward rollback jitter suppression).
    private var currentCursorY: Int = 0
    private var highWaterMarkY: Int = 0
    private var consecutiveRegistrationMisses: Int = 0

    public var pixelWidth: Int { baseFrame?.width ?? 0 }

    public var totalPixelHeight: Int {
        guard baseFrame != nil else { return 0 }
        return stickyHeaderPixels + stitchedBodyHeight + stickyFooterPixels
    }

    public init(configuration: Configuration = Configuration()) {
        self.config = configuration
    }

    /// Processes a new top-left-origin `CGImage` frame captured from the locked scroll viewport.
    @discardableResult
    public func appendFrame(_ image: CGImage, generatePreview: Bool = true) -> ScrollStitchUpdate {
        guard image.width >= 8, image.height >= 16, let current = Self.decodeRawFrame(image) else {
            return makeUpdate(accepted: false, deltaY: 0, includePreview: false)
        }

        // First frame initializes baseline canvas
        guard let previous = previousFrame, let base = baseFrame else {
            baseFrame = current
            previousFrame = current
            latestFrame = current
            stitchedBodyHeight = current.height
            stickyHeaderPixels = 0
            stickyFooterPixels = 0
            currentCursorY = 0
            highWaterMarkY = 0
            consecutiveRegistrationMisses = 0
            return makeUpdate(accepted: true, deltaY: 0, includePreview: generatePreview)
        }

        // Dimension mismatch guard
        guard current.width == base.width, current.height == base.height else {
            return makeUpdate(accepted: false, deltaY: 0, includePreview: false)
        }

        let scrollbarPx = min(Int((config.scrollbarIgnorePoints * config.scaleFactor).rounded()), current.width / 6)
        let activeWidth = max(1, min(current.width, current.width - scrollbarPx))

        // 1. Stationary frame filter (fast sampled MAD excluding scrollbar)
        let mad = Self.sampledMAD(previous, current, activeWidth: activeWidth)
        if mad < config.stationaryThreshold {
            return makeUpdate(accepted: false, deltaY: 0, includePreview: false)
        }

        // 2. Detect sticky header/footer ONCE on first real motion (locked after first strip is appended
        // so baseFrame crop, stitchedBodyHeight, and finalize() never diverge).
        if appendedStrips.isEmpty && stickyHeaderPixels == 0 && stickyFooterPixels == 0 {
            let (detectedHeader, detectedFooter) = Self.detectStickyChrome(
                previous: previous,
                current: current,
                activeWidth: activeWidth
            )
            if detectedHeader + detectedFooter < current.height / 2 {
                stickyHeaderPixels = detectedHeader
                stickyFooterPixels = detectedFooter
                stitchedBodyHeight = max(1, current.height - stickyHeaderPixels - stickyFooterPixels)
            }
        }

        let bodyTop = stickyHeaderPixels
        let bodyBottom = current.height - stickyFooterPixels
        let bodyHeight = bodyBottom - bodyTop
        guard bodyHeight >= 16 else {
            previousFrame = current
            return makeUpdate(accepted: false, deltaY: 0, includePreview: false)
        }

        // 3. Estimate vertical scroll displacement Δy (positive = scrolled downward, revealing new bottom content)
        guard let deltaY = estimateVerticalScrollDelta(
            previous: previous,
            current: current,
            activeWidth: activeWidth,
            bodyTop: bodyTop,
            bodyHeight: bodyHeight
        ) else {
            consecutiveRegistrationMisses += 1
            if consecutiveRegistrationMisses >= 2 {
                // Prevent permanent registration wedge after a very fast scroll jump (>85% viewport)
                previousFrame = current
                consecutiveRegistrationMisses = 0
                return makeUpdate(
                    accepted: false,
                    deltaY: 0,
                    includePreview: false,
                    warningMessage: "滚动过快，建议稍慢回滚以防画面断层"
                )
            }
            return makeUpdate(accepted: false, deltaY: 0, includePreview: false)
        }

        consecutiveRegistrationMisses = 0
        previousFrame = current
        latestFrame = current

        // 4. Upward rollback / jitter suppression via cursor & high-water mark
        currentCursorY += deltaY
        if currentCursorY < 0 {
            currentCursorY = 0
        }

        let newlyRevealed = currentCursorY - highWaterMarkY
        guard newlyRevealed >= config.minAppendDeltaPixels else {
            return makeUpdate(accepted: false, deltaY: deltaY, includePreview: false)
        }

        let maxAllowedAppend = max(0, config.maxTotalPixelHeight - totalPixelHeight)
        let clampedAppend = min(newlyRevealed, min(bodyHeight, maxAllowedAppend))
        guard clampedAppend > 0 else {
            return makeUpdate(accepted: false, deltaY: deltaY, includePreview: false)
        }

        // Crop newly exposed bottom strip right above the sticky footer (preserving full width)
        let stripTopY = bodyBottom - clampedAppend
        let stripRect = CGRect(x: 0, y: stripTopY, width: current.width, height: clampedAppend)
        guard let strip = current.image.cropping(to: stripRect) else {
            return makeUpdate(accepted: false, deltaY: deltaY, includePreview: false)
        }

        appendedStrips.append(strip)
        stitchedBodyHeight += clampedAppend
        highWaterMarkY += clampedAppend

        let nearLimitWarning: String? = (totalPixelHeight >= Int(Double(config.maxTotalPixelHeight) * 0.9))
            ? "已接近长图最大高度上限（\(config.maxTotalPixelHeight)px）"
            : nil
        return makeUpdate(
            accepted: true,
            deltaY: deltaY,
            includePreview: generatePreview,
            warningMessage: nearLimitWarning
        )
    }

    /// Assembles the seamless final Retina long `CGImage` (sticky header once + full body + final sticky footer seal).
    public func finalize() -> CGImage? {
        guard let base = baseFrame else { return nil }
        if appendedStrips.isEmpty {
            return base.image
        }

        let width = base.width
        let initialBodyHeight = max(0, base.height - stickyHeaderPixels - stickyFooterPixels)
        let finalHeight = stickyHeaderPixels + initialBodyHeight + appendedStrips.reduce(0) { $0 + $1.height } + stickyFooterPixels
        guard width > 0, finalHeight > 0 else { return base.image }

        guard let ctx = CompositeRenderer.makeBitmapContext(
            width: width,
            height: finalHeight,
            preferredColorSpace: base.image.colorSpace
        ) else {
            return nil
        }

        ctx.interpolationQuality = .none

        // Helper drawing a CGImage at top-left-origin `topY` inside bottom-left-origin CGContext
        func drawTopAligned(_ img: CGImage, topY: Int) {
            let cgY = finalHeight - topY - img.height
            ctx.draw(img, in: CGRect(x: 0, y: cgY, width: img.width, height: img.height))
        }

        var cursorTop = 0

        // 1. Top portion of base frame (sticky header + initial scrollable body)
        let baseTopHeight = stickyHeaderPixels + initialBodyHeight
        if baseTopHeight > 0,
           let topChunk = base.image.cropping(to: CGRect(x: 0, y: 0, width: width, height: baseTopHeight)) {
            drawTopAligned(topChunk, topY: cursorTop)
            cursorTop += topChunk.height
        }

        // 2. Incremental stitched strips
        for strip in appendedStrips {
            drawTopAligned(strip, topY: cursorTop)
            cursorTop += strip.height
        }

        // 3. Seal final sticky footer once from the latest frame
        if stickyFooterPixels > 0,
           let tailSource = (latestFrame ?? baseFrame)?.image,
           let footerChunk = tailSource.cropping(
            to: CGRect(x: 0, y: base.height - stickyFooterPixels, width: width, height: stickyFooterPixels)
           ) {
            drawTopAligned(footerChunk, topY: cursorTop)
        }

        return ctx.makeImage()
    }

    /// Generates a lightweight thumbnail preview directly into a small thumbnail canvas (O(thumbSize),
    /// never allocating a full-Retina intermediate buffer during live scrolling).
    public func makePreviewThumbnail(maxWidth: Int = 220, maxHeight: Int = 480) -> CGImage? {
        guard let base = baseFrame else { return nil }
        let fullW = base.width
        let initialBodyHeight = max(0, base.height - stickyHeaderPixels - stickyFooterPixels)
        let fullH = appendedStrips.isEmpty
            ? base.height
            : (stickyHeaderPixels + initialBodyHeight + appendedStrips.reduce(0) { $0 + $1.height } + stickyFooterPixels)
        guard fullW > 0, fullH > 0 else { return nil }

        let scale = min(
            1.0,
            min(CGFloat(maxWidth) / CGFloat(fullW), CGFloat(maxHeight) / CGFloat(fullH))
        )
        let thumbW = max(1, Int((CGFloat(fullW) * scale).rounded()))
        let thumbH = max(1, Int((CGFloat(fullH) * scale).rounded()))

        guard let ctx = CompositeRenderer.makeBitmapContext(
            width: thumbW,
            height: thumbH,
            preferredColorSpace: base.image.colorSpace
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low

        if appendedStrips.isEmpty {
            ctx.draw(base.image, in: CGRect(x: 0, y: 0, width: thumbW, height: thumbH))
            return ctx.makeImage()
        }

        func drawScaledTopAligned(_ img: CGImage, topY: CGFloat, sourceHeight: CGFloat) {
            let scaledH = sourceHeight * scale
            let cgY = CGFloat(thumbH) - (topY + sourceHeight) * scale
            ctx.draw(img, in: CGRect(x: 0, y: cgY, width: CGFloat(thumbW), height: max(0.5, scaledH)))
        }

        var cursorTop: CGFloat = 0
        let baseTopHeight = stickyHeaderPixels + initialBodyHeight
        if baseTopHeight > 0,
           let topChunk = base.image.cropping(to: CGRect(x: 0, y: 0, width: fullW, height: baseTopHeight)) {
            drawScaledTopAligned(topChunk, topY: cursorTop, sourceHeight: CGFloat(topChunk.height))
            cursorTop += CGFloat(topChunk.height)
        }

        for strip in appendedStrips {
            drawScaledTopAligned(strip, topY: cursorTop, sourceHeight: CGFloat(strip.height))
            cursorTop += CGFloat(strip.height)
        }

        if stickyFooterPixels > 0,
           let tailSource = (latestFrame ?? baseFrame)?.image,
           let footerChunk = tailSource.cropping(
            to: CGRect(x: 0, y: base.height - stickyFooterPixels, width: fullW, height: stickyFooterPixels)
           ) {
            drawScaledTopAligned(footerChunk, topY: cursorTop, sourceHeight: CGFloat(footerChunk.height))
        }

        return ctx.makeImage()
    }

    /// Immediately releases all retained frame buffers and strips.
    public func reset() {
        baseFrame = nil
        previousFrame = nil
        latestFrame = nil
        appendedStrips.removeAll(keepingCapacity: false)
        stitchedBodyHeight = 0
        stickyHeaderPixels = 0
        stickyFooterPixels = 0
        currentCursorY = 0
        highWaterMarkY = 0
        consecutiveRegistrationMisses = 0
    }

    // MARK: - Vision Registration + Deterministic Strip Verification

    private func estimateVerticalScrollDelta(
        previous: RawFrame,
        current: RawFrame,
        activeWidth: Int,
        bodyTop: Int,
        bodyHeight: Int
    ) -> Int? {
        let bandRect = CGRect(x: 0, y: bodyTop, width: activeWidth, height: bodyHeight)
        guard let prevBandImg = previous.image.cropping(to: bandRect),
              let currBandImg = current.image.cropping(to: bandRect) else {
            return nil
        }

        // Primary estimator: Vision hardware-accelerated translational registration
        var candidates: [Int] = []
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: currBandImg)
        let handler = VNImageRequestHandler(cgImage: prevBandImg, options: [:])
        if (try? handler.perform([request])) != nil,
           let observation = request.results?.first as? VNImageTranslationAlignmentObservation {
            let ty = observation.alignmentTransform.ty
            let tx = observation.alignmentTransform.tx
            // Guard against large horizontal shifts (e.g. tab switch)
            if abs(tx) <= CGFloat(activeWidth) * 0.15 {
                let rounded = Int(ty.rounded())
                if rounded != 0, abs(rounded) < bodyHeight - 8 {
                    // Test both sign conventions + ±1px refinement against actual pixel overlap
                    candidates.append(contentsOf: [rounded, -rounded, rounded - 1, rounded + 1, -rounded - 1, -rounded + 1])
                }
            }
        }

        // Verify Vision candidate(s) with exact overlapping row-band MAD so displacement is pixel-exact
        let maxSearchDelta = max(1, Int(Double(bodyHeight) * 0.85))
        var bestDelta: Int?
        var bestScore = Double.greatestFiniteMagnitude

        var evaluated = Set<Int>()
        for candidate in candidates where candidate != 0 && abs(candidate) <= maxSearchDelta {
            if evaluated.insert(candidate).inserted {
                let score = Self.overlapMAD(
                    previous: previous,
                    current: current,
                    activeWidth: activeWidth,
                    bodyTop: bodyTop,
                    bodyHeight: bodyHeight,
                    deltaY: candidate
                )
                if score < bestScore {
                    bestScore = score
                    bestDelta = candidate
                }
            }
        }

        // If Vision estimate was uncertain or rejected on synthetic/low-texture strips, run coarse-to-fine fallback search
        if bestScore > 6.0 {
            let step = max(2, bodyHeight / 80)
            var coarseBestDelta = bestDelta ?? 0
            var coarseBestScore = bestScore

            for d in stride(from: -maxSearchDelta, through: maxSearchDelta, by: step) where d != 0 {
                let score = Self.overlapMAD(
                    previous: previous,
                    current: current,
                    activeWidth: activeWidth,
                    bodyTop: bodyTop,
                    bodyHeight: bodyHeight,
                    deltaY: d
                )
                if score < coarseBestScore {
                    coarseBestScore = score
                    coarseBestDelta = d
                }
            }

            if coarseBestDelta != 0 {
                let lo = max(-maxSearchDelta, coarseBestDelta - step)
                let hi = min(maxSearchDelta, coarseBestDelta + step)
                for d in lo...hi where d != 0 {
                    let score = Self.overlapMAD(
                        previous: previous,
                        current: current,
                        activeWidth: activeWidth,
                        bodyTop: bodyTop,
                        bodyHeight: bodyHeight,
                        deltaY: d
                    )
                    if score < bestScore {
                        bestScore = score
                        bestDelta = d
                    }
                }
            }
        }

        // Reject completely unrelated frames (e.g., user switched window)
        guard let matched = bestDelta, bestScore < 24.0 else {
            return nil
        }
        return matched
    }

    // MARK: - Pixel Buffer Utilities

    private static func decodeRawFrame(_ image: CGImage) -> RawFrame? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RawFrame(image: image, width: width, height: height, rgba: rgba, bytesPerRow: bytesPerRow)
    }

    private static func rowMAD(_ a: RawFrame, _ b: RawFrame, row: Int, activeWidth: Int) -> Double {
        let rowOffset = row * a.bytesPerRow
        let xStep = max(1, activeWidth / 64)
        var sum = 0
        var samples = 0
        var x = 0
        while x < activeWidth {
            let idx = rowOffset + x * 4
            sum += abs(Int(a.rgba[idx]) - Int(b.rgba[idx]))
            sum += abs(Int(a.rgba[idx + 1]) - Int(b.rgba[idx + 1]))
            sum += abs(Int(a.rgba[idx + 2]) - Int(b.rgba[idx + 2]))
            samples += 3
            x += xStep
        }
        return samples > 0 ? Double(sum) / Double(samples) : 0
    }

    private static func sampledMAD(_ a: RawFrame, _ b: RawFrame, activeWidth: Int) -> Double {
        let yStep = max(1, a.height / 48)
        var total = 0.0
        var rows = 0
        var y = 0
        while y < a.height {
            total += rowMAD(a, b, row: y, activeWidth: activeWidth)
            rows += 1
            y += yStep
        }
        return rows > 0 ? total / Double(rows) : 0
    }

    /// Scans inward from top and bottom edges to detect pixel-identical sticky header/footer bars.
    private static func detectStickyChrome(
        previous: RawFrame,
        current: RawFrame,
        activeWidth: Int
    ) -> (header: Int, footer: Int) {
        let maxHeader = min(previous.height / 3, 240)
        let maxFooter = min(previous.height / 3, 200)
        let threshold = 1.5

        var header = 0
        while header < maxHeader {
            if rowMAD(previous, current, row: header, activeWidth: activeWidth) > threshold {
                break
            }
            header += 1
        }

        var footer = 0
        while footer < maxFooter {
            let row = previous.height - 1 - footer
            if row <= header { break }
            if rowMAD(previous, current, row: row, activeWidth: activeWidth) > threshold {
                break
            }
            footer += 1
        }

        // Ignore tiny 1-3px coincidental matching margins
        if header < 6 { header = 0 }
        if footer < 6 { footer = 0 }
        return (header, footer)
    }

    /// Computes overlap MAD for candidate `deltaY` (positive = scrolled down: row `y + deltaY` in previous matches row `y` in current).
    private static func overlapMAD(
        previous: RawFrame,
        current: RawFrame,
        activeWidth: Int,
        bodyTop: Int,
        bodyHeight: Int,
        deltaY: Int
    ) -> Double {
        let overlap = bodyHeight - abs(deltaY)
        guard overlap >= 8 else { return Double.greatestFiniteMagnitude }

        let prevStart = deltaY > 0 ? (bodyTop + deltaY) : bodyTop
        let currStart = deltaY > 0 ? bodyTop : (bodyTop - deltaY)

        let yStep = max(1, overlap / 32)
        let xStep = max(1, activeWidth / 48)

        var sum = 0
        var samples = 0
        var dy = 0
        while dy < overlap {
            let prevRowOff = (prevStart + dy) * previous.bytesPerRow
            let currRowOff = (currStart + dy) * current.bytesPerRow
            var x = 0
            while x < activeWidth {
                let pIdx = prevRowOff + x * 4
                let cIdx = currRowOff + x * 4
                sum += abs(Int(previous.rgba[pIdx]) - Int(current.rgba[cIdx]))
                sum += abs(Int(previous.rgba[pIdx + 1]) - Int(current.rgba[cIdx + 1]))
                sum += abs(Int(previous.rgba[pIdx + 2]) - Int(current.rgba[cIdx + 2]))
                samples += 3
                x += xStep
            }
            dy += yStep
        }
        return samples > 0 ? Double(sum) / Double(samples) : Double.greatestFiniteMagnitude
    }

    private func makeUpdate(
        accepted: Bool,
        deltaY: Int,
        includePreview: Bool,
        warningMessage: String? = nil
    ) -> ScrollStitchUpdate {
        ScrollStitchUpdate(
            accepted: accepted,
            deltaY: deltaY,
            totalPixelHeight: totalPixelHeight,
            pixelWidth: pixelWidth,
            stickyHeaderPixels: stickyHeaderPixels,
            stickyFooterPixels: stickyFooterPixels,
            previewImage: includePreview ? makePreviewThumbnail() : nil,
            warningMessage: warningMessage
        )
    }
}
