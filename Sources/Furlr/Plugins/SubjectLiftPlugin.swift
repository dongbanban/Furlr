import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import Vision

public enum SubjectLiftError: LocalizedError, Sendable {
    case noForegroundSubjectFound
    case maskGenerationFailed

    public var errorDescription: String? {
        switch self {
        case .noForegroundSubjectFound:
            return "未在选区内检测到可分离的前景主体。"
        case .maskGenerationFailed:
            return "生成透明主体贴纸失败。"
        }
    }
}

/// Pluggable one-click foreground subject sticker lifter (`plugin.subjectLift`).
/// Uses ANE-accelerated `VNGenerateForegroundInstanceMaskRequest` + `CIFilter.blendWithMask()`
/// to output crisp Alpha-channel transparent PNG straight to the clipboard.
public enum SubjectLiftPlugin {
    /// Extracts the foreground subject(s) onto a transparent background with tight alpha-trimmed bounds.
    public static func liftSubject(from image: CGImage, trimTransparentMargin: Bool = true) async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])

            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else {
                throw SubjectLiftError.noForegroundSubjectFound
            }

            let maskPixelBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )

            let foregroundCI = CIImage(cgImage: image)
            let maskCI = CIImage(cvPixelBuffer: maskPixelBuffer)
            let clearBg = CIImage.clear.cropped(to: foregroundCI.extent)

            let blend = CIFilter.blendWithMask()
            blend.inputImage = foregroundCI
            blend.backgroundImage = clearBg
            blend.maskImage = maskCI

            guard let outputCI = blend.outputImage?.cropped(to: foregroundCI.extent) else {
                throw SubjectLiftError.maskGenerationFailed
            }

            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            defer { ciContext.clearCaches() }

            guard let lifted = ciContext.createCGImage(
                outputCI,
                from: foregroundCI.extent,
                format: .RGBA8,
                colorSpace: image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            ) else {
                throw SubjectLiftError.maskGenerationFailed
            }

            if trimTransparentMargin, let trimmed = trimTransparentEdges(lifted, padding: 2) {
                return trimmed
            }
            return lifted
        }.value
    }

    /// Crops away fully transparent outer margins while preserving `padding` pixels around the alpha matte.
    public static func trimTransparentEdges(_ image: CGImage, padding: Int = 2, alphaThreshold: UInt8 = 8) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let bpr = w * 4
        var rgba = [UInt8](repeating: 0, count: bpr * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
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

        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1

        for y in 0..<h {
            let rowOff = y * bpr
            for x in 0..<w {
                if rgba[rowOff + x * 4 + 3] > alphaThreshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }

        let cropMinX = max(0, minX - padding)
        let cropMinY = max(0, minY - padding)
        let cropMaxX = min(w - 1, maxX + padding)
        let cropMaxY = min(h - 1, maxY + padding)

        let cropRect = CGRect(
            x: cropMinX,
            y: cropMinY,
            width: cropMaxX - cropMinX + 1,
            height: cropMaxY - cropMinY + 1
        )
        return image.cropping(to: cropRect)
    }
}
