import AppKit
import CoreGraphics
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Page layout mode for Workbench multi-image PDF export.
public enum PDFPageSizingMode: String, CaseIterable, Identifiable, Sendable {
    case fitImage
    case a4Portrait

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fitImage: return "自适应每图尺寸"
        case .a4Portrait: return "统一 A4 竖版"
        }
    }

    public var detail: String {
        switch self {
        case .fitImage: return "每页尺寸精准贴合对应截图比例，无多余留白"
        case .a4Portrait: return "所有截图等比居中排版至标准 A4 纸张（适合打印归档）"
        }
    }
}

/// Native multi-image PDF merger & exporter for the Furlr Workbench (powered by CoreGraphics PDF + PDFKit).
public enum WorkbenchPDFExporter {
    /// Standard ISO A4 portrait size in PDF points (72 DPI: 595.28 × 841.89 pt).
    public static let a4PortraitSize = CGSize(width: 595.0, height: 842.0)

    /// Renders `items` sequentially into lossless in-memory PDF bytes preserving Retina pixel clarity.
    public static func pdfData(
        from items: [WorkbenchItem],
        sizingMode: PDFPageSizingMode = .fitImage,
        a4MarginPoints: CGFloat = 28.0
    ) -> Data? {
        guard !items.isEmpty else { return nil }
        let mutableData = NSMutableData()
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData) else {
            return nil
        }

        var initialBox = CGRect(origin: .zero, size: pageSize(for: items[0], sizingMode: sizingMode))
        guard let pdfContext = CGContext(consumer: consumer, mediaBox: &initialBox, nil) else {
            return nil
        }

        for item in items {
            let pageSize = pageSize(for: item, sizingMode: sizingMode)
            var mediaBox = CGRect(origin: .zero, size: pageSize)
            let mediaBoxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size) as CFData
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: mediaBoxData
            ]
            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.interpolationQuality = .high

            // Crisp white PDF page backing so transparent PNGs print cleanly
            pdfContext.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            pdfContext.fill(mediaBox)

            let drawRect = imageDrawRect(
                logicalSize: item.logicalSize,
                inPageSize: pageSize,
                sizingMode: sizingMode,
                a4Margin: a4MarginPoints
            )
            pdfContext.draw(item.image, in: drawRect)
            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
        let result = mutableData as Data
        return result.isEmpty ? nil : result
    }

    /// Builds a validated native `PDFDocument` from `items` in Workbench order.
    public static func buildPDFDocument(
        from items: [WorkbenchItem],
        sizingMode: PDFPageSizingMode = .fitImage
    ) -> PDFDocument? {
        guard let data = pdfData(from: items, sizingMode: sizingMode) else { return nil }
        return PDFDocument(data: data)
    }

    /// Computes deterministic PDF page size (in points) for a single `WorkbenchItem`.
    public static func pageSize(for item: WorkbenchItem, sizingMode: PDFPageSizingMode) -> CGSize {
        switch sizingMode {
        case .fitImage:
            let w = max(32.0, item.logicalSize.width.rounded())
            let h = max(32.0, item.logicalSize.height.rounded())
            return CGSize(width: w, height: h)
        case .a4Portrait:
            return a4PortraitSize
        }
    }

    /// Computes aspect-fit image draw rect inside a PDF page.
    public static func imageDrawRect(
        logicalSize: CGSize,
        inPageSize pageSize: CGSize,
        sizingMode: PDFPageSizingMode,
        a4Margin: CGFloat = 28.0
    ) -> CGRect {
        let safeW = max(1.0, logicalSize.width)
        let safeH = max(1.0, logicalSize.height)
        switch sizingMode {
        case .fitImage:
            return CGRect(origin: .zero, size: pageSize)
        case .a4Portrait:
            let availW = max(1.0, pageSize.width - a4Margin * 2.0)
            let availH = max(1.0, pageSize.height - a4Margin * 2.0)
            let scale = min(availW / safeW, availH / safeH)
            let drawW = safeW * scale
            let drawH = safeH * scale
            return CGRect(
                x: ((pageSize.width - drawW) / 2.0).rounded(),
                y: ((pageSize.height - drawH) / 2.0).rounded(),
                width: drawW.rounded(),
                height: drawH.rounded()
            )
        }
    }

    /// Exports `items` as a multi-page `.pdf` file via native `NSSavePanel` (only writes on explicit user confirmation).
    @MainActor
    @discardableResult
    public static func exportPDFWithPanel(
        items: [WorkbenchItem],
        sizingMode: PDFPageSizingMode = .fitImage,
        defaultFilename: String? = nil
    ) -> Bool {
        guard let data = pdfData(from: items, sizingMode: sizingMode) else { return false }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suggested = defaultFilename ?? "Furlr-\(formatter.string(from: Date())).pdf"

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggested
        panel.title = "合并导出 \(items.count) 张图片为 PDF"

        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
        guard panel.runModal() == .OK, var url = panel.url else {
            return false
        }
        if url.pathExtension.lowercased() != "pdf" {
            url = url.deletingPathExtension().appendingPathExtension("pdf")
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
