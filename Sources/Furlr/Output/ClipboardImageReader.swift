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

/// Pure in-memory clipboard image reader supporting lossless PNG/TIFF/JPEG/HEIC/WebP/GIF payloads,
/// IM app rich pasteboards (WeChat, WeCom, QQ, Feishu, DingTalk — including sandboxed container
/// URLs + TIFF, `.pic`/extensionless caches, HTML `<img>`, and RTFD attachments), as well as
/// Finder-copied image files (while still ignoring Finder's generic non-image file icons).
public enum ClipboardImageReader {
    /// Lossless-first raster pasteboard types excluding `.tiff` (used when ONLY known non-image
    /// file URLs are present so Finder's document/folder icon TIFF is never misread as an image).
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

    /// Full direct raster pasteboard type priority list (lossless PNG first, TIFF included).
    private static var allDirectImageTypes: [NSPasteboard.PasteboardType] {
        nonIconDirectImageTypes + [.tiff]
    }

    private static var rtfdTypes: [NSPasteboard.PasteboardType] {
        [
            .rtfd,
            NSPasteboard.PasteboardType("com.apple.flat-rtfd")
        ]
    }

    private static var legacyFilenamesType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType("NSFilenamesPboardType")
    }

    /// Fast check indicating whether `pasteboard` currently holds a usable image.
    @MainActor
    public static func hasImage(in pasteboard: NSPasteboard = .general) -> Bool {
        let fileURLs = readLocalFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            let allDefinitelyNonImage = fileURLs.allSatisfy { isDefinitelyNonImageFileURL($0) }
            if allDefinitelyNonImage {
                return pasteboard.availableType(from: nonIconDirectImageTypes) != nil
            }
            if fileURLs.contains(where: { isImageFileURL($0) }) {
                return true
            }
            if pasteboard.availableType(from: allDirectImageTypes) != nil {
                return true
            }
            if pasteboard.availableType(from: rtfdTypes) != nil {
                return decodeImageFromRTFD(in: pasteboard) != nil
            }
            if let html = pasteboard.string(forType: .html), htmlContainsCandidateImage(html) {
                return true
            }
            // Unknown/dynamic extensions (e.g. `.pic_hd`, `.tmp`, extensionless) outside sandbox containers
            return fileURLs.contains { !isSandboxedAppContainerURL($0) && decodeImage(fromFileURL: $0) != nil }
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

        if pasteboard.availableType(from: rtfdTypes) != nil,
           decodeImageFromRTFD(in: pasteboard) != nil {
            return true
        }

        if let html = pasteboard.string(forType: .html), htmlContainsCandidateImage(html) {
            return true
        }

        return false
    }

    /// Reads the best available raster image from `pasteboard` directly into memory.
    /// Returns `nil` when the pasteboard is empty, holds only text, or holds only non-image files.
    @MainActor
    public static func readImage(from pasteboard: NSPasteboard = .general) -> ClipboardImage? {
        let fileURLs = readLocalFileURLs(from: pasteboard)

        if !fileURLs.isEmpty {
            let allDefinitelyNonImage = fileURLs.allSatisfy { isDefinitelyNonImageFileURL($0) }
            if allDefinitelyNonImage {
                // Non-image files copied in Finder (e.g. `.txt`, folder) may also attach a generic
                // `.tiff` file icon; only accept explicit non-icon raster payloads if present.
                return decodeDirectImage(from: pasteboard, types: nonIconDirectImageTypes)
            }

            let hasSandboxedContainerURL = fileURLs.contains(where: { isSandboxedAppContainerURL($0) })
            if hasSandboxedContainerURL {
                // Sandboxed IM apps (e.g. WeChat / QQ / WeCom) put a container file URL alongside
                // full-resolution in-memory image data (`.tiff` / `.png` / RTFD / HTML).
                // Prefer in-memory pasteboard payloads first to avoid macOS TCC App-Data blocks/prompts.
                if let inMemory = decodeInMemoryPasteboardImage(from: pasteboard) {
                    return inMemory
                }
                for url in fileURLs where !isDefinitelyNonImageFileURL(url) {
                    if let decoded = decodeImage(fromFileURL: url) {
                        return decoded
                    }
                }
                return nil
            }

            // Regular local files (e.g. Finder-copied image or IM temp file in /tmp):
            // Try reading the original file first so we preserve exact resolution & filename
            // rather than Finder's thumbnail TIFF; fall back to in-memory pasteboard data if unreadable.
            for url in fileURLs where !isDefinitelyNonImageFileURL(url) {
                if let decoded = decodeImage(fromFileURL: url) {
                    return decoded
                }
            }
            return decodeInMemoryPasteboardImage(from: pasteboard)
        }

        return decodeInMemoryPasteboardImage(from: pasteboard)
    }

    /// Returns `true` when `url` points inside another app's macOS sandbox container
    /// (such as WeChat's `~/Library/Containers/com.tencent.xinWeChat/...`).
    public static func isSandboxedAppContainerURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.path
        return path.contains("/Library/Containers/") || path.contains("/Library/Group Containers/")
    }

    /// Checks whether a local file URL explicitly declares an image format conforming to `UTType.image`.
    public static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension
        if !ext.isEmpty,
           let extType = UTType(filenameExtension: ext),
           extType.conforms(to: .image) {
            return true
        }
        guard !isSandboxedAppContainerURL(url) else { return false }
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           let contentType = values.contentType,
           contentType.conforms(to: .image) {
            return true
        }
        return false
    }

    /// Returns `true` ONLY when `url` is a directory or has a well-known declared non-image type
    /// (such as `.txt`, `.swift`, `.pdf`, `.zip`). Unknown/dynamic extensions (`.pic_hd`, `.tmp`, `.dat`)
    /// or extensionless IM cache files return `false` so magic-byte sniffing and TIFF fallback remain allowed.
    public static func isDefinitelyNonImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.hasDirectoryPath {
            return true
        }

        let ext = url.pathExtension
        if !ext.isEmpty, let extType = UTType(filenameExtension: ext) {
            if extType.conforms(to: .image) {
                return false
            }
            if !extType.isDynamic && extType != .data && extType != .item && extType != .content {
                return true
            }
        }

        // Avoid touching sandboxed container paths on disk (prevents macOS TCC prompts)
        guard !isSandboxedAppContainerURL(url) else { return false }

        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey]) {
            if values.isDirectory == true {
                return true
            }
            if let contentType = values.contentType {
                if contentType.conforms(to: .image) {
                    return false
                }
                if !contentType.isDynamic && contentType != .data && contentType != .item && contentType != .content {
                    return true
                }
            }
        }
        return false
    }

    /// Decodes a local image file URL into a `ClipboardImage` using ImageIO magic-byte sniffing,
    /// supporting standard extensions as well as IM cache files (`.pic`, `.pic_hd`, extensionless).
    public static func decodeImage(fromFileURL url: URL) -> ClipboardImage? {
        guard url.isFileURL,
              !isDefinitelyNonImageFileURL(url),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return decodeImage(from: data, sourceFilename: url.lastPathComponent)
    }

    /// Extracts an embedded image from an HTML pasteboard snippet (`data:image/...;base64,...`
    /// or `<img src="file:///...">`, commonly emitted by QQ, DingTalk, Feishu, and Electron IM apps).
    public static func decodeImage(fromHTML html: String) -> ClipboardImage? {
        let dataURIPattern = #"data:image/[A-Za-z0-9.+-]+(?:;[^;,\s"']+)*;base64,([A-Za-z0-9+/=\s]+)"#
        if let regex = try? NSRegularExpression(pattern: dataURIPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, options: [], range: nsRange) {
                guard match.numberOfRanges >= 2,
                      let payloadRange = Range(match.range(at: 1), in: html) else { continue }
                let cleaned = html[payloadRange].filter { !$0.isWhitespace }
                if let data = Data(base64Encoded: String(cleaned)),
                   let decoded = decodeImage(from: data, sourceFilename: nil) {
                    return decoded
                }
            }
        }

        let fileImgPattern = #"<img\b[^>]*\bsrc\s*=\s*["'](file://[^"']+)["']"#
        if let regex = try? NSRegularExpression(pattern: fileImgPattern, options: [.caseInsensitive]) {
            let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, options: [], range: nsRange) {
                guard match.numberOfRanges >= 2,
                      let urlRange = Range(match.range(at: 1), in: html) else { continue }
                let rawURL = String(html[urlRange]).replacingOccurrences(of: "&amp;", with: "&")
                let resolvedURL: URL?
                if let parsed = URL(string: rawURL), parsed.isFileURL {
                    resolvedURL = parsed
                } else if rawURL.lowercased().hasPrefix("file://") {
                    let rawPath = String(rawURL.dropFirst("file://".count))
                    let decodedPath = rawPath.removingPercentEncoding ?? rawPath
                    resolvedURL = URL(fileURLWithPath: decodedPath)
                } else {
                    resolvedURL = nil
                }
                if let url = resolvedURL,
                   let decoded = decodeImage(fromFileURL: url) {
                    return decoded
                }
            }
        }

        return nil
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
    private static func decodeInMemoryPasteboardImage(from pasteboard: NSPasteboard) -> ClipboardImage? {
        if let direct = decodeDirectImage(from: pasteboard, types: allDirectImageTypes) {
            return direct
        }

        // Check any remaining pasteboard type conforming to `UTType.image`
        if let types = pasteboard.types {
            for type in types where !allDirectImageTypes.contains(type) {
                if let ut = UTType(type.rawValue),
                   ut.conforms(to: .image),
                   let data = readData(forType: type, from: pasteboard),
                   let decoded = decodeImage(from: data, sourceFilename: nil) {
                    return decoded
                }
            }
        }

        // Rich-text image attachment (RTFD / flat-RTFD emitted by some IM chat copies)
        if let fromRTFD = decodeImageFromRTFD(in: pasteboard) {
            return fromRTFD
        }

        // HTML image tag (`data:image/...;base64,...` or local `file://` image path)
        if let html = pasteboard.string(forType: .html),
           let fromHTML = decodeImage(fromHTML: html) {
            return fromHTML
        }

        // Last-resort AppKit NSImage provider fallback (handles lazy/promised TIFF/PICT/image providers)
        if let objects = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let nsImage = objects.first,
           let decoded = decodeImage(from: nsImage, sourceFilename: nil) {
            return decoded
        }

        if let nsImage = NSImage(pasteboard: pasteboard),
           let decoded = decodeImage(from: nsImage, sourceFilename: nil) {
            return decoded
        }

        return nil
    }

    @MainActor
    private static func decodeDirectImage(
        from pasteboard: NSPasteboard,
        types: [NSPasteboard.PasteboardType]
    ) -> ClipboardImage? {
        for type in types {
            if let data = readData(forType: type, from: pasteboard),
               let decoded = decodeImage(from: data, sourceFilename: nil) {
                return decoded
            }
        }
        return nil
    }

    @MainActor
    private static func readData(forType type: NSPasteboard.PasteboardType, from pasteboard: NSPasteboard) -> Data? {
        if let data = pasteboard.data(forType: type), !data.isEmpty {
            return data
        }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let data = item.data(forType: type), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }

    @MainActor
    private static func decodeImageFromRTFD(in pasteboard: NSPasteboard) -> ClipboardImage? {
        for type in rtfdTypes {
            guard let data = readData(forType: type, from: pasteboard),
                  let attributed = NSAttributedString(rtfd: data, documentAttributes: nil) else {
                continue
            }
            var found: ClipboardImage?
            attributed.enumerateAttribute(
                .attachment,
                in: NSRange(location: 0, length: attributed.length),
                options: []
            ) { value, _, stop in
                guard let attachment = value as? NSTextAttachment else { return }
                if let fileData = attachment.fileWrapper?.regularFileContents,
                   let decoded = decodeImage(from: fileData, sourceFilename: attachment.fileWrapper?.preferredFilename) {
                    found = decoded
                    stop.pointee = true
                    return
                }
                if let image = attachment.image,
                   let decoded = decodeImage(from: image, sourceFilename: nil) {
                    found = decoded
                    stop.pointee = true
                }
            }
            if let found {
                return found
            }
        }
        return nil
    }

    private static func htmlContainsCandidateImage(_ html: String) -> Bool {
        let lower = html.lowercased()
        return lower.contains("data:image/") || (lower.contains("<img") && lower.contains("file://"))
    }

    @MainActor
    private static func readLocalFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
           !urls.isEmpty {
            return urls
        }
        if let paths = pasteboard.propertyList(forType: legacyFilenamesType) as? [String],
           !paths.isEmpty {
            return paths.map { URL(fileURLWithPath: $0) }
        }
        var rawURLs: [URL] = []
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let str = item.string(forType: .fileURL),
                   let url = URL(string: str),
                   url.isFileURL {
                    rawURLs.append(url)
                }
            }
        }
        return rawURLs
    }

    private static func applyEXIFOrientationIfNeeded(_ image: CGImage, orientation: Int) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let ciImage = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(ciImage, from: ciImage.extent) ?? image
    }
}
