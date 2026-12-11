import AppKit
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Decoded in-memory image read from `NSPasteboard` or an external image file URL.
public struct ClipboardImage: @unchecked Sendable {
    public let image: CGImage
    public let logicalSize: CGSize
    public let scaleFactor: CGFloat
    public let sourceFilename: String?

    public var pixelWidth: Int { image.width }
    public var pixelHeight: Int { image.height }

    public init(
        image: CGImage,
        logicalSize: CGSize,
        scaleFactor: CGFloat = 1.0,
        sourceFilename: String? = nil
    ) {
        self.image = image
        let safeScale = max(1.0, scaleFactor)
        self.scaleFactor = safeScale
        if logicalSize.width > 0, logicalSize.height > 0 {
            self.logicalSize = logicalSize
        } else {
            self.logicalSize = CGSize(
                width: max(1.0, CGFloat(image.width) / safeScale),
                height: max(1.0, CGFloat(image.height) / safeScale)
            )
        }
        self.sourceFilename = sourceFilename
    }
}

/// Pure in-memory clipboard image reader supporting lossless PNG/TIFF/JPEG/HEIC/WebP/GIF payloads
/// as well as image file URLs copied in Finder (while ignoring Finder's generic file-icon TIFFs).
public enum ClipboardImageReader {
    /// Lossless-first raster pasteboard types excluding `.tiff` (used when non-image file URLs are present
    /// so Finder's document/folder preview icon TIFF is never misread as a user-copied image).
    private static var nonIconDirectImageTypes: [NSPasteboard.PasteboardType] {
        [
            .png,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            NSPasteboard.PasteboardType(UTType.bmp.identifier)
        ]
    }

    /// Full direct raster pasteboard type priority list (lossless PNG first, TIFF fallback).
    private static var allDirectImageTypes: [NSPasteboard.PasteboardType] {
        nonIconDirectImageTypes + [.tiff]
    }

    /// Fast, zero-decode check indicating whether `pasteboard` currently holds a usable image.
    @MainActor
    public static func hasImage(in pasteboard: NSPasteboard = .general) -> Bool {
        let fileURLs = readLocalFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            if fileURLs.contains(where: { isImageFileURL($0) }) {
                return true
            }
            return pasteboard.availableType(from: nonIconDirectImageTypes) != nil
        }

        if pasteboard.availableType(from: allDirectImageTypes) != nil {
            return true
        }

        if let types = pasteboard.types {
            for type in types {
                if let ut = UTType(type.rawValue), ut.conforms(to: .image) {
                    return true
                }
            }
        }
        return false
    }

    /// Reads the best available raster image from `pasteboard` directly into memory.
    /// Returns `nil` when the pasteboard is empty, holds only text, or holds only non-image files.
    @MainActor
    public static func readImage(from pasteboard: NSPasteboard = .general) -> ClipboardImage? {
        let fileURLs = readLocalFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            for url in fileURLs where isImageFileURL(url) {
                if let decoded = decodeImage(fromFileURL: url) {
                    return decoded
                }
            }
            // Non-image files copied in Finder also attach a generic `.tiff` file icon;
            // only accept explicit non-icon image payloads if present.
            for type in nonIconDirectImageTypes {
                if let data = pasteboard.data(forType: type),
                   let decoded = decodeImage(from: data, sourceFilename: nil) {
                    return decoded
                }
            }
            return nil
        }

        for type in allDirectImageTypes {
            if let data = pasteboard.data(forType: type),
               let decoded = decodeImage(from: data, sourceFilename: nil) {
                return decoded
            }
        }

        // Check any remaining UTType conforming to `.image`
        if let types = pasteboard.types {
            for type in types where !allDirectImageTypes.contains(type) {
                if let ut = UTType(type.rawValue),
                   ut.conforms(to: .image),
                   let data = pasteboard.data(forType: type),
                   let decoded = decodeImage(from: data, sourceFilename: nil) {
                    return decoded
                }
            }
        }

        // Last-resort AppKit NSImage fallback (e.g. legacy PICT/clipboard providers)
        if let objects = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let nsImage = objects.first {
            return decodeImage(from: nsImage, sourceFilename: nil)
        }

        return nil
    }

    /// Checks whether a local file URL refers to an image format conforming to `UTType.image`.
    public static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension
        if !ext.isEmpty,
           let extType = UTType(filenameExtension: ext),
           extType.conforms(to: .image) {
            return true
        }
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           let contentType = values.contentType,
           contentType.conforms(to: .image) {
            return true
        }
        return false
    }

    /// Decodes a local image file URL into a `ClipboardImage` with EXIF orientation and Retina DPI preserved.
    public static func decodeImage(fromFileURL url: URL) -> ClipboardImage? {
        guard isImageFileURL(url),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return decodeImage(from: data, sourceFilename: url.lastPathComponent)
    }

    /// Decodes encoded raster image bytes (PNG, JPEG, TIFF, HEIC, WebP, GIF, BMP) into a `ClipboardImage`.
    /// Preserves exact pixel data & color space for standard orientation images and normalizes EXIF rotation when needed.
    public static func decodeImage(from data: Data, sourceFilename: String? = nil) -> ClipboardImage? {
        guard !data.isEmpty else { return nil }

        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let rawCGImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
           rawCGImage.width > 0, rawCGImage.height > 0 {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
            let orientation = (properties?[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
            let orientedImage = applyEXIFOrientationIfNeeded(rawCGImage, orientation: orientation)

            let dpiWidth = (properties?[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue
            let scaleFactor: CGFloat
            if let dpiWidth, dpiWidth > 0 {
                scaleFactor = resolvedScaleFactor(fromDPI: dpiWidth)
            } else if let rep = NSBitmapImageRep(data: data),
                      rep.size.width > 0, rep.pixelsWide > 0 {
                scaleFactor = normalizedScaleFactor(CGFloat(rep.pixelsWide) / rep.size.width)
            } else {
                scaleFactor = 1.0
            }

            let logicalSize = CGSize(
                width: max(1.0, CGFloat(orientedImage.width) / scaleFactor),
                height: max(1.0, CGFloat(orientedImage.height) / scaleFactor)
            )
            return ClipboardImage(
                image: orientedImage,
                logicalSize: logicalSize,
                scaleFactor: scaleFactor,
                sourceFilename: sourceFilename
            )
        }

        if let nsImage = NSImage(data: data) {
            return decodeImage(from: nsImage, sourceFilename: sourceFilename)
        }
        return nil
    }

    /// Converts an `NSImage` into a `ClipboardImage`, computing logical size and Retina scale factor.
    public static func decodeImage(from nsImage: NSImage, sourceFilename: String? = nil) -> ClipboardImage? {
        var proposedRect = CGRect(origin: .zero, size: nsImage.size)
        guard let cgImage = nsImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else {
            return nil
        }
        let scaleFactor: CGFloat
        if nsImage.size.width > 0 {
            scaleFactor = normalizedScaleFactor(CGFloat(cgImage.width) / nsImage.size.width)
        } else {
            scaleFactor = 1.0
        }
        let logicalSize = CGSize(
            width: max(1.0, CGFloat(cgImage.width) / scaleFactor),
            height: max(1.0, CGFloat(cgImage.height) / scaleFactor)
        )
        return ClipboardImage(
            image: cgImage,
            logicalSize: logicalSize,
            scaleFactor: scaleFactor,
            sourceFilename: sourceFilename
        )
    }

    /// Converts a DPI metadata value (e.g. 72, 144, 216, or PNG `pHYs` 143.9926) into a clean backing scale factor.
    public static func resolvedScaleFactor(fromDPI dpi: Double?) -> CGFloat {
        guard let dpi, dpi.isFinite, dpi > 0 else { return 1.0 }
        return normalizedScaleFactor(CGFloat(dpi / 72.0))
    }

    /// Normalizes a raw scale factor into `1.0...4.0`, snapping values within `0.08` of an integer
    /// (compensating for PNG `pHYs` pixels-per-meter integer rounding such as `1.9999 -> 2.0`).
    public static func normalizedScaleFactor(_ rawScale: CGFloat) -> CGFloat {
        guard rawScale.isFinite, rawScale > 0 else { return 1.0 }
        let rounded = rawScale.rounded()
        let snapped = abs(rawScale - rounded) < 0.08 ? rounded : rawScale
        return min(max(1.0, snapped), 4.0)
    }

    // MARK: - Private Helpers

    @MainActor
    private static func readLocalFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls
    }

    private static func applyEXIFOrientationIfNeeded(_ image: CGImage, orientation: Int) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let ciImage = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(ciImage, from: ciImage.extent) ?? image
    }
}
