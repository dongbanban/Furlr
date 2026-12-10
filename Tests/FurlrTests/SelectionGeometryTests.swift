import CoreGraphics
import Testing
@testable import FurlrCore

@Suite("SelectionGeometry & ClipboardWriter")
struct SelectionGeometryAndClipboardTests {
    @Test("8 resize handles and body hit-testing work accurately")
    func handleHitTesting() {
        let rect = CGRect(x: 100, y: 200, width: 300, height: 150)

        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 100, y: 350), in: rect) == .topLeft)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 250, y: 350), in: rect) == .top)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 400, y: 350), in: rect) == .topRight)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 400, y: 275), in: rect) == .right)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 400, y: 200), in: rect) == .bottomRight)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 250, y: 200), in: rect) == .bottom)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 100, y: 200), in: rect) == .bottomLeft)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 100, y: 275), in: rect) == .left)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 220, y: 260), in: rect) == .body)
        #expect(SelectionGeometry.hitTest(point: CGPoint(x: 20, y: 20), in: rect) == nil)
    }

    @Test("Body translation clamps cleanly within screen bounds")
    func bodyTranslationClamping() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let initial = CGRect(x: 850, y: 700, width: 100, height: 80)

        let moved = SelectionGeometry.updatedRect(
            from: initial,
            dragging: .body,
            delta: CGSize(width: 200, height: 200),
            clampedTo: bounds
        )
        #expect(moved == CGRect(x: 900, y: 720, width: 100, height: 80))
    }

    @Test("Toolbar flips above selection near bottom edge and docks inside on full-height selection")
    func toolbarEdgeFlip() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let toolbarSize = CGSize(width: 320, height: 40)

        // Centered selection -> below selection
        let midSel = CGRect(x: 400, y: 300, width: 400, height: 200)
        let belowFrame = SelectionGeometry.toolbarFrame(for: midSel, toolbarSize: toolbarSize, in: bounds)
        #expect(belowFrame.maxY < midSel.minY)

        // Bottom-touching selection -> flips above selection
        let bottomSel = CGRect(x: 400, y: 5, width: 400, height: 200)
        let aboveFrame = SelectionGeometry.toolbarFrame(for: bottomSel, toolbarSize: toolbarSize, in: bounds)
        #expect(aboveFrame.minY > bottomSel.maxY)

        // Full-height selection -> docks inside bottom edge
        let fullSel = CGRect(x: 100, y: 0, width: 600, height: 900)
        let insideFrame = SelectionGeometry.toolbarFrame(for: fullSel, toolbarSize: toolbarSize, in: bounds)
        #expect(bounds.contains(insideFrame))
    }

    @Test("Retina crop flips AppKit Y-axis accurately and produces valid PNG")
    func retinaCoordinateCropAndPNG() throws {
        // Create 200x100 Retina image (representing a 100x50 point view at 2x).
        // Top half (CGImage y: 0..49) = RED; bottom half (CGImage y: 50..99) = BLUE.
        let width = 200
        let height = 100
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("Failed to allocate test CGContext")
            return
        }

        // In CGContext (origin bottom-left): y 0..50 is bottom (blue), y 50..100 is top (red).
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 50))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 50, width: 200, height: 50))

        let source = try #require(ctx.makeImage())

        // In AppKit view (100x50 points, origin bottom-left), top half is y: 25..50 -> should crop RED pixels.
        let topSelection = CGRect(x: 10, y: 25, width: 40, height: 25)
        let cropped = try #require(
            ClipboardWriter.cropImage(source, selectionRectInView: topSelection, viewSize: CGSize(width: 100, height: 50))
        )
        #expect(cropped.width == 80)
        #expect(cropped.height == 50)

        // Verify center pixel is red (R > 240, B < 15)
        var pixel = [UInt8](repeating: 0, count: 4)
        let probeCtx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        probeCtx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] > 240)
        #expect(pixel[2] < 15)

        let png = try #require(ClipboardWriter.pngData(for: cropped, pointSize: topSelection.size))
        #expect(png.count > 16)
        // PNG magic signature
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }
}
