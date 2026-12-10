import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import FurlrCore

@Suite("M6 Native AI Vision Plugins")
struct AIVisionTranslateTests {
    private func renderSyntheticTableImage() throws -> CGImage {
        let width = 640
        let height = 240
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw crisp 3x3 grid lines
        ctx.setStrokeColor(CGColor(red: 0.2, green: 0.2, blue: 0.22, alpha: 1))
        ctx.setLineWidth(2.0)
        let tableRect = CGRect(x: 24, y: 24, width: 592, height: 192)
        ctx.stroke(tableRect)

        let colW = tableRect.width / 3.0
        let rowH = tableRect.height / 3.0
        for i in 1..<3 {
            let x = tableRect.minX + CGFloat(i) * colW
            ctx.move(to: CGPoint(x: x, y: tableRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: tableRect.maxY))
            let y = tableRect.minY + CGFloat(i) * rowH
            ctx.move(to: CGPoint(x: tableRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: tableRect.maxX, y: y))
        }
        ctx.strokePath()

        let rows = [
            ["Item", "Qty", "Price"],
            ["Apple", "12", "24"],
            ["Orange", "8", "16"]
        ]
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 22, nil)
        let textColor = CGColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)

        for (rIdx, row) in rows.enumerated() {
            // rIdx 0 is top row -> highest CG y
            let rowBottomY = tableRect.maxY - CGFloat(rIdx + 1) * rowH
            for (cIdx, cell) in row.enumerated() {
                let cellX = tableRect.minX + CGFloat(cIdx) * colW + 18
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: textColor
                ]
                let attrStr = try #require(CFAttributedStringCreate(nil, cell as CFString, attrs as CFDictionary))
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: cellX, y: rowBottomY + 22)
                CTLineDraw(line, ctx)
            }
        }

        return try #require(ctx.makeImage())
    }

    @Test("ExtractedTable formats TSV, Markdown (with pipe escaping), and HTML cleanly")
    func tableFormattingOutputs() {
        let table = ExtractedTable(rows: [
            ["Name", "Role | Team", "Score"],
            ["Alice", "Core & UI", "98"],
            ["Bob", "<Vision>", "95"]
        ])

        #expect(table.rowCount == 3)
        #expect(table.columnCount == 3)
        #expect(table.tsv == "Name\tRole | Team\tScore\nAlice\tCore & UI\t98\nBob\t<Vision>\t95")
        #expect(table.markdown.contains("| Name | Role \\| Team | Score |"))
        #expect(table.markdown.contains("| --- | --- | --- |"))
        #expect(table.markdown.contains("| Alice | Core & UI | 98 |"))
        #expect(table.html.contains("<table><tr><th>Name</th>"))
        #expect(table.html.contains("<td>Core &amp; UI</td>"))
        #expect(table.html.contains("<td>&lt;Vision&gt;</td>"))
    }

    @Test("TableExtractPlugin extracts structured rows/columns from synthetic table image via Vision")
    func visionTableExtractionEndToEnd() async throws {
        let tableImage = try renderSyntheticTableImage()
        let extracted = try #require(try await TableExtractPlugin.extractTable(from: tableImage))

        #expect(extracted.rowCount >= 2)
        #expect(extracted.columnCount >= 2)
        let flat = extracted.tsv.uppercased()
        #expect(flat.contains("ITEM") || flat.contains("APPLE") || flat.contains("PRICE"))
    }

    @Test("SubjectLiftPlugin trims transparent outer margins cleanly preserving alpha channel")
    func subjectLiftAlphaTrimming() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: 200,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 200 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Fully transparent canvas with a centered opaque 60x40 subject box
        ctx.clear(CGRect(x: 0, y: 0, width: 200, height: 200))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.25, alpha: 1))
        ctx.fill(CGRect(x: 70, y: 80, width: 60, height: 40))

        let transparentSticker = try #require(ctx.makeImage())
        let trimmed = try #require(SubjectLiftPlugin.trimTransparentEdges(transparentSticker, padding: 2))

        #expect(trimmed.width == 64)
        #expect(trimmed.height == 44)
        #expect(trimmed.alphaInfo != .none && trimmed.alphaInfo != .noneSkipFirst && trimmed.alphaInfo != .noneSkipLast)
    }

    @Test("TableExtractPlugin rejects non-table single-column prose and sparse UI labels cleanly")
    func tableRejectsNonTabularContent() {
        // Plain 3-line single-column paragraph -> must NOT be falsely returned as a table
        let proseLines = [
            RecognizedTextLine(text: "这是一段普通文章段落", normalizedBoundingBox: CGRect(x: 0.08, y: 0.78, width: 0.65, height: 0.05)),
            RecognizedTextLine(text: "第二行普通文字内容", normalizedBoundingBox: CGRect(x: 0.08, y: 0.66, width: 0.62, height: 0.05)),
            RecognizedTextLine(text: "第三行总结文字", normalizedBoundingBox: CGRect(x: 0.08, y: 0.54, width: 0.45, height: 0.05))
        ]
        let proseTable = TableExtractPlugin.clusterLinesIntoTable(proseLines)
        #expect(!proseTable.isValidTable)
        #expect(proseTable.isEmpty)

        // Single row with 2 labels -> not a multi-row table
        let singleRow = [
            RecognizedTextLine(text: "左侧标题", normalizedBoundingBox: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.05)),
            RecognizedTextLine(text: "右侧按钮", normalizedBoundingBox: CGRect(x: 0.7, y: 0.5, width: 0.2, height: 0.05))
        ]
        #expect(!TableExtractPlugin.clusterLinesIntoTable(singleRow).isValidTable)

        // Genuine 2x2 borderless table -> passes cleanly
        let validLines = [
            RecognizedTextLine(text: "Name", normalizedBoundingBox: CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.05)),
            RecognizedTextLine(text: "Score", normalizedBoundingBox: CGRect(x: 0.6, y: 0.7, width: 0.2, height: 0.05)),
            RecognizedTextLine(text: "Alice", normalizedBoundingBox: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.05)),
            RecognizedTextLine(text: "98", normalizedBoundingBox: CGRect(x: 0.6, y: 0.5, width: 0.1, height: 0.05))
        ]
        let validTable = TableExtractPlugin.clusterLinesIntoTable(validLines)
        #expect(validTable.isValidTable)
        #expect(validTable.rowCount == 2)
        #expect(validTable.columnCount == 2)
    }
}
