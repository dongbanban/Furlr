import CoreGraphics
import Foundation
import Vision

/// Recognized text line with its Vision normalized bounding box (origin bottom-left, 0...1).
public struct RecognizedTextLine: Equatable, Sendable {
    public let text: String
    public let normalizedBoundingBox: CGRect

    public init(text: String, normalizedBoundingBox: CGRect) {
        self.text = text
        self.normalizedBoundingBox = normalizedBoundingBox
    }
}

/// Output of offline OCR + QR/barcode recognition via native macOS Vision.
public struct OCRBarcodeResult: Equatable, Sendable {
    public let lines: [RecognizedTextLine]
    public let barcodes: [String]

    public var joinedText: String {
        lines.map(\.text).joined(separator: "\n")
    }

    public var preferredClipboardText: String? {
        if !barcodes.isEmpty && lines.isEmpty {
            return barcodes.joined(separator: "\n")
        }
        if !barcodes.isEmpty {
            // If a QR code is explicitly scanned inside a small crop, prioritize QR payload if text is trivial
            if joinedText.count <= 12 {
                return barcodes.joined(separator: "\n")
            }
            return (barcodes + [joinedText]).joined(separator: "\n")
        }
        let trimmed = joinedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var toastSummary: String {
        if !barcodes.isEmpty && lines.isEmpty {
            return "已识别二维码并复制"
        }
        if !barcodes.isEmpty {
            return "已识别二维码与 \(lines.count) 行文字并复制"
        }
        if !lines.isEmpty {
            return "已识别 \(lines.count) 行文字并复制"
        }
        return "未检测到文字或二维码"
    }
    public var toastSymbolName: String {
        if !barcodes.isEmpty && lines.isEmpty {
            return "qrcode.viewfinder"
        }
        return PluggableFeature.ocr.symbolName
    }

    /// Returns the first valid `http`/`https` URL discovered in QR/barcode payloads or recognized text.
    public var detectedURL: URL? {
        for payload in barcodes {
            if let url = Self.extractWebURL(from: payload) {
                return url
            }
        }
        for line in lines {
            if let url = Self.extractWebURL(from: line.text) {
                return url
            }
        }
        return nil
    }

    private static func extractWebURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = URL(string: trimmed),
           let scheme = direct.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           direct.host != nil {
            return direct
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            for match in detector.matches(in: trimmed, options: [], range: range) {
                if let url = match.url,
                   let scheme = url.scheme?.lowercased(),
                   (scheme == "http" || scheme == "https") {
                    return url
                }
            }
        }
        return nil
    }
}

/// Pluggable offline OCR & QR/barcode reader (`plugin.ocr`).
/// Strictly stateless & lazy — Vision requests are allocated only when invoked.
public enum OCRBarcodePlugin {
    public static func recognize(in image: CGImage) async throws -> OCRBarcodeResult {
        try await Task.detached(priority: .userInitiated) {
            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = .accurate
            textRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            textRequest.usesLanguageCorrection = true

            let barcodeRequest = VNDetectBarcodesRequest()

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([textRequest, barcodeRequest])

            // Strict weak ordering: sort strictly by midY descending, group into rows, then sort each row by minX ascending.
            let rawLines: [RecognizedTextLine] = (textRequest.results ?? []).compactMap { obs in
                guard let candidate = obs.topCandidates(1).first else { return nil }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return RecognizedTextLine(text: text, normalizedBoundingBox: obs.boundingBox)
            }
            let lines = orderLinesInReadingOrder(rawLines)

            var seenBarcodes = Set<String>()
            var barcodes: [String] = []
            for obs in barcodeRequest.results ?? [] {
                if let payload = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !payload.isEmpty,
                   seenBarcodes.insert(payload).inserted {
                    barcodes.append(payload)
                }
            }

            return OCRBarcodeResult(lines: lines, barcodes: barcodes)
        }.value
    }

    /// Deterministically orders recognized text lines top-to-bottom, left-to-right using strict weak ordering
    /// (row clustering followed by per-row X sort — immune to non-transitive comparator traps).
    public static func orderLinesInReadingOrder(_ lines: [RecognizedTextLine], rowTolerance: CGFloat = 0.025) -> [RecognizedTextLine] {
        guard lines.count > 1 else { return lines }
        let sortedByY = lines.sorted { lhs, rhs in
            if lhs.normalizedBoundingBox.midY != rhs.normalizedBoundingBox.midY {
                return lhs.normalizedBoundingBox.midY > rhs.normalizedBoundingBox.midY
            }
            return lhs.normalizedBoundingBox.minX < rhs.normalizedBoundingBox.minX
        }

        var rows: [[RecognizedTextLine]] = []
        for item in sortedByY {
            if var lastRow = rows.last,
               let anchor = lastRow.first,
               abs(item.normalizedBoundingBox.midY - anchor.normalizedBoundingBox.midY) <= rowTolerance {
                lastRow.append(item)
                rows[rows.count - 1] = lastRow
            } else {
                rows.append([item])
            }
        }

        return rows.flatMap { row in
            row.sorted { $0.normalizedBoundingBox.minX < $1.normalizedBoundingBox.minX }
        }
    }
}
