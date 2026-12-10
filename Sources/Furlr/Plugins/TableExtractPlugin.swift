import CoreGraphics
import Foundation
import Vision

/// Structured table extraction payload supporting TSV (Excel/Numbers), HTML table (Notion/Sheets), and Markdown.
public struct ExtractedTable: Equatable, Sendable {
    public let rows: [[String]]

    public init(rows: [[String]]) {
        self.rows = rows
    }

    public var rowCount: Int { rows.count }
    public var columnCount: Int { rows.map(\.count).max() ?? 0 }
    public var isEmpty: Bool { rows.isEmpty || columnCount == 0 }

    /// A genuine extractable table requires at least 2 rows and 2 columns (excluding single-line or single-column prose).
    public var isValidTable: Bool { rowCount >= 2 && columnCount >= 2 }

    /// Tab-separated values compatible with Excel, Numbers, and Google Sheets.
    public var tsv: String {
        let colCount = columnCount
        guard colCount > 0 else { return "" }
        return rows.map { row in
            (0..<colCount).map { idx in
                let raw = idx < row.count ? row[idx] : ""
                return raw
                    .replacingOccurrences(of: "\t", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// GitHub / Notion Flavored Markdown table.
    public var markdown: String {
        let colCount = columnCount
        guard colCount > 0, let header = rows.first else { return "" }

        func sanitize(_ cell: String) -> String {
            cell
                .replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func formatRow(_ cells: [String]) -> String {
            let padded = (0..<colCount).map { idx in
                idx < cells.count ? sanitize(cells[idx]) : ""
            }
            return "| " + padded.joined(separator: " | ") + " |"
        }

        var lines: [String] = []
        lines.append(formatRow(header))
        lines.append("| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |")
        for row in rows.dropFirst() {
            lines.append(formatRow(row))
        }
        return lines.joined(separator: "\n")
    }

    /// Clean HTML `<table>` representation parsed natively by Excel, Numbers, Google Sheets, and Notion.
    public var html: String {
        let colCount = columnCount
        guard colCount > 0 else { return "" }

        func escapeHTML(_ text: String) -> String {
            text
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }

        var parts: [String] = ["<table>"]
        for (rowIdx, row) in rows.enumerated() {
            let tag = (rowIdx == 0) ? "th" : "td"
            let cells = (0..<colCount).map { colIdx -> String in
                let val = colIdx < row.count ? row[colIdx] : ""
                return "<\(tag)>\(escapeHTML(val))</\(tag)>"
            }.joined()
            parts.append("<tr>\(cells)</tr>")
        }
        parts.append("</table>")
        return parts.joined()
    }
}

/// Pluggable table extractor (`plugin.tableExtract`) powered by macOS 26+ Vision `RecognizeDocumentsRequest`
/// with a spatial row/column clustering fallback for borderless tables.
public enum TableExtractPlugin {
    public static func extractTable(from image: CGImage) async throws -> ExtractedTable? {
        try await Task.detached(priority: .userInitiated) {
            // 1. Primary path: macOS 26+ native Vision structured document & table recognition
            var request = RecognizeDocumentsRequest()
            request.textRecognitionOptions.useLanguageCorrection = true
            request.textRecognitionOptions.automaticallyDetectLanguage = true

            if let observations = try? await request.perform(on: image) {
                for obs in observations {
                    if let firstTable = obs.document.tables.first {
                        let grid = gridFromDocumentTable(firstTable)
                        if grid.isValidTable {
                            return grid
                        }
                    }
                }
            }

            // 2. Spatial clustering fallback for borderless tabular screenshots
            let ocr = try await OCRBarcodePlugin.recognize(in: image)
            guard ocr.lines.count >= 4 else { return nil }
            let clustered = clusterLinesIntoTable(ocr.lines)
            return clustered.isValidTable ? clustered : nil
        }.value
    }

    /// Converts a Vision `DocumentObservation.Container.Table` into a normalized rectangular grid.
    private static func gridFromDocumentTable(_ table: DocumentObservation.Container.Table) -> ExtractedTable {
        let matrix: [[String]] = table.rows.map { rowCells in
            rowCells.map { cell in
                cell.content.text.transcript
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let nonEmptyRows = matrix.filter { row in
            row.contains { !$0.isEmpty }
        }
        return ExtractedTable(rows: nonEmptyRows)
    }

    /// Pure deterministic clustering of recognized text boxes into table rows and columns.
    public static func clusterLinesIntoTable(_ lines: [RecognizedTextLine]) -> ExtractedTable {
        guard !lines.isEmpty else { return ExtractedTable(rows: []) }

        // Group lines into horizontal rows by midY proximity
        let avgHeight = lines.map { $0.normalizedBoundingBox.height }.reduce(0, +) / CGFloat(lines.count)
        let rowTolerance = max(0.02, avgHeight * 0.65)

        let sortedByY = lines.sorted { $0.normalizedBoundingBox.midY > $1.normalizedBoundingBox.midY }
        var rowBuckets: [[RecognizedTextLine]] = []

        for line in sortedByY {
            if var lastRow = rowBuckets.last,
               let anchor = lastRow.first,
               abs(line.normalizedBoundingBox.midY - anchor.normalizedBoundingBox.midY) <= rowTolerance {
                lastRow.append(line)
                rowBuckets[rowBuckets.count - 1] = lastRow
            } else {
                rowBuckets.append([line])
            }
        }

        // Discover column anchor X positions across all rows
        var columnAnchors: [CGFloat] = []
        let allSortedX = lines.sorted { $0.normalizedBoundingBox.minX < $1.normalizedBoundingBox.minX }
        let colTolerance: CGFloat = 0.08
        for item in allSortedX {
            if let last = columnAnchors.last, abs(item.normalizedBoundingBox.minX - last) <= colTolerance {
                continue
            }
            columnAnchors.append(item.normalizedBoundingBox.minX)
        }

        guard rowBuckets.count >= 2, columnAnchors.count >= 2 else {
            return ExtractedTable(rows: [])
        }

        let grid: [[String]] = rowBuckets.map { bucket in
            var rowCells = Array(repeating: "", count: columnAnchors.count)
            for item in bucket.sorted(by: { $0.normalizedBoundingBox.minX < $1.normalizedBoundingBox.minX }) {
                var bestCol = 0
                var bestDist = CGFloat.greatestFiniteMagnitude
                for (idx, anchorX) in columnAnchors.enumerated() {
                    let dist = abs(item.normalizedBoundingBox.minX - anchorX)
                    if dist < bestDist {
                        bestDist = dist
                        bestCol = idx
                    }
                }
                if rowCells[bestCol].isEmpty {
                    rowCells[bestCol] = item.text
                } else {
                    rowCells[bestCol] += " " + item.text
                }
            }
            return rowCells
        }

        // Strict tabular qualification: at least 2 rows must populate >= 2 distinct columns
        // and grid fill ratio must be >= 45% (rejecting plain paragraphs, lists, or scattered UI chrome).
        let multiColumnRowCount = grid.filter { row in
            row.filter { !$0.isEmpty }.count >= 2
        }.count
        let nonEmptyCells = grid.reduce(0) { acc, row in
            acc + row.filter { !$0.isEmpty }.count
        }
        let totalCells = grid.count * columnAnchors.count
        let fillRatio = totalCells > 0 ? Double(nonEmptyCells) / Double(totalCells) : 0.0

        guard multiColumnRowCount >= 2, nonEmptyCells >= 4, fillRatio >= 0.45 else {
            return ExtractedTable(rows: [])
        }

        return ExtractedTable(rows: grid)
    }
}
