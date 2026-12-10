import AppKit
import CoreGraphics
import UniformTypeIdentifiers

/// Supported explicit file export image formats (`⌘S` / hover format menu).
public enum ImageExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png
    case jpg
    case jpeg

    public var id: String { rawValue }

    public var displayTitle: String {
        rawValue.uppercased()
    }

    public var fileExtension: String {
        rawValue
    }

    public var utType: UTType {
        switch self {
        case .png: return .png
        case .jpg, .jpeg: return .jpeg
        }
    }
}

/// Core baseline clipboard output: pure in-memory Retina crop, PNG/JPEG encoding, and NSPasteboard write.
/// Never writes temporary files or retains capture history.
public enum ClipboardWriter {
    /// Crops a region defined in AppKit view coordinates (origin bottom-left, points)
    /// from a Retina `CGImage` (origin top-left, physical pixels).
    public static func cropImage(
        _ source: CGImage,
        selectionRectInView: CGRect,
        viewSize: CGSize
    ) -> CGImage? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let normalized = selectionRectInView.standardized
        guard normalized.width >= 1, normalized.height >= 1 else { return nil }

        let scaleX = CGFloat(source.width) / viewSize.width
        let scaleY = CGFloat(source.height) / viewSize.height

        let pixelX = (normalized.minX * scaleX).rounded(.down)
        let flippedY = ((viewSize.height - normalized.maxY) * scaleY).rounded(.down)
        let pixelWidth = max(1, (normalized.width * scaleX).rounded())
        let pixelHeight = max(1, (normalized.height * scaleY).rounded())

        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(source.width), height: CGFloat(source.height))
        let cropRect = CGRect(x: pixelX, y: flippedY, width: pixelWidth, height: pixelHeight)
            .intersection(imageBounds)
        guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1 else { return nil }
        return source.cropping(to: cropRect)
    }

    /// Encodes a `CGImage` into PNG data with proper Retina logical point dimensions.
    public static func pngData(for image: CGImage, pointSize: CGSize) -> Data? {
        imageData(for: image, pointSize: pointSize, format: .png)
    }

    /// Encodes a `CGImage` into PNG, JPG, or JPEG data (flattening alpha onto clean white for JPEG formats).
    public static func imageData(
        for image: CGImage,
        pointSize: CGSize,
        format: ImageExportFormat
    ) -> Data? {
        let sourceForEncoding: CGImage
        switch format {
        case .png:
            sourceForEncoding = image
        case .jpg, .jpeg:
            sourceForEncoding = flattenAlphaOntoWhite(image) ?? image
        }

        let rep = NSBitmapImageRep(cgImage: sourceForEncoding)
        if pointSize.width > 0, pointSize.height > 0 {
            rep.size = pointSize
        }

        switch format {
        case .png:
            return rep.representation(using: .png, properties: [:])
        case .jpg, .jpeg:
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])
        }
    }

    private static func flattenAlphaOntoWhite(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Writes both PNG payload and point-sized NSImage to the target pasteboard (default `.general`).
    @MainActor
    @discardableResult
    public static func writeImage(
        _ image: CGImage,
        pointSize: CGSize,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let data = pngData(for: image, pointSize: pointSize) else {
            return false
        }
        let logicalSize = (pointSize.width > 0 && pointSize.height > 0)
            ? pointSize
            : CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        let nsImage = NSImage(cgImage: image, size: logicalSize)

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = nsImage.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        return pasteboard.writeObjects([item])
    }

    /// Writes plain UTF-8 text to the pasteboard.
    @MainActor
    @discardableResult
    public static func writeText(
        _ text: String,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    /// Writes structured table output (HTML `<table>` for Excel/Numbers/Notion, TSV for `.tabularText`,
    /// and Markdown/TSV plain text fallback).
    @MainActor
    @discardableResult
    public static func writeTable(
        tsv: String,
        markdown: String,
        html: String? = nil,
        preferMarkdownAsPlainText: Bool = true,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(tsv, forType: .tabularText)
        if let html {
            item.setString(html, forType: .html)
        }
        item.setString(preferMarkdownAsPlainText ? markdown : tsv, forType: .string)
        return pasteboard.writeObjects([item])
    }

    /// Explicitly exports a `CGImage` as PNG, JPG, or JPEG via native macOS `NSSavePanel`.
    /// Only writes to disk when explicitly initiated and confirmed by the user.
    @MainActor
    @discardableResult
    public static func saveImageWithPanel(
        _ image: CGImage,
        pointSize: CGSize,
        format: ImageExportFormat = .png,
        defaultFilename: String? = nil
    ) -> Bool {
        guard let data = imageData(for: image, pointSize: pointSize, format: format) else {
            return false
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suggested = defaultFilename ?? "Furlr-\(formatter.string(from: Date())).\(format.fileExtension)"

        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggested
        panel.title = "另存为 \(format.displayTitle) 图像"

        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
        guard panel.runModal() == .OK, var url = panel.url else {
            return false
        }
        // Preserve explicit `.jpg` vs `.jpeg` extension choice cleanly
        if url.pathExtension.lowercased() != format.fileExtension {
            url = url.deletingPathExtension().appendingPathExtension(format.fileExtension)
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
