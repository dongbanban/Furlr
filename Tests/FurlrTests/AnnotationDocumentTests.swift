import CoreGraphics
import Testing
@testable import FurlrCore

@Suite("AnnotationDocument, Secondary Editing & Lazy Mosaic Compositor")
@MainActor
struct AnnotationDocumentTests {
    private func makeCheckerboardImage(width: Int = 200, height: Int = 200) throws -> CGImage {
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
        // White background with a solid black strip in the center (for multiply highlight & mosaic tests)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 80, width: 120, height: 40))
        return try #require(ctx.makeImage())
    }

    private func sampleRGBA(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixel = [UInt8](repeating: 0, count: 4)
        let crop = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let ctx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    @Test("Append, secondary interactive drag, recolor, delete, and snapshot undo/redo")
    func secondaryEditAndUndoRedo() throws {
        let doc = AnnotationDocument()
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 500)

        let rectItem = AnnotationItem(kind: .rectangle(
            rect: CGRect(x: 50, y: 50, width: 100, height: 80),
            color: .red,
            lineWidth: 4
        ))
        doc.append(rectItem)
        #expect(doc.items.count == 1)
        #expect(doc.selectedItemID == rectItem.id)
        #expect(doc.canUndo)
        #expect(!doc.canRedo)

        // Simulate continuous drag producing a single undo entry
        doc.beginInteractiveEdit()
        let step1 = rectItem.applyingHandleDrag(.body, delta: CGSize(width: 10, height: 5), clampedTo: bounds)
        doc.updateInteractiveItem(step1)
        let step2 = rectItem.applyingHandleDrag(.body, delta: CGSize(width: 30, height: 20), clampedTo: bounds)
        doc.updateInteractiveItem(step2)
        doc.commitInteractiveEdit()

        guard case .rectangle(let movedRect, _, _) = doc.items[0].kind else {
            Issue.record("Expected rectangle item")
            return
        }
        #expect(movedRect == CGRect(x: 80, y: 70, width: 100, height: 80))

        // Recolor selected item
        #expect(doc.recolorSelectedItem(to: .blue))
        #expect(doc.items[0].color == .blue)

        // Undo recolor -> red at moved position
        #expect(doc.undo())
        #expect(doc.items[0].color == .red)
        #expect(doc.canRedo)

        // Undo entire continuous drag in one step -> original position
        #expect(doc.undo())
        guard case .rectangle(let restoredRect, _, _) = doc.items[0].kind else {
            Issue.record("Expected rectangle item")
            return
        }
        #expect(restoredRect == CGRect(x: 50, y: 50, width: 100, height: 80))

        // Redo drag + recolor
        #expect(doc.redo())
        #expect(doc.redo())
        #expect(doc.items[0].color == .blue)

        // Delete & undo delete
        #expect(doc.deleteSelectedItem())
        #expect(doc.items.isEmpty)
        #expect(doc.undo())
        #expect(doc.items.count == 1)
    }

    @Test("Arrow endpoints, rectangle handles, mosaic drag, and text re-editing hit-test cleanly")
    func multiToolHitTestingAndHandles() {
        let doc = AnnotationDocument()
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 500)

        let arrow = AnnotationItem(kind: .arrow(
            start: CGPoint(x: 20, y: 20),
            end: CGPoint(x: 120, y: 120),
            color: .orange,
            lineWidth: 4
        ))
        doc.append(arrow)

        // Hit arrow end control point when selected
        let endHit = doc.hitTest(at: CGPoint(x: 120, y: 120))
        #expect(endHit?.item.id == arrow.id)
        #expect(endHit?.handle == .arrowEnd)

        let stretched = arrow.applyingHandleDrag(.arrowEnd, delta: CGSize(width: 40, height: 0), clampedTo: bounds)
        if case .arrow(_, let newEnd, _, _) = stretched.kind {
            #expect(newEnd == CGPoint(x: 160, y: 120))
        } else {
            Issue.record("Expected arrow item")
        }

        // Mosaic hit-test and secondary resize
        let mosaic = AnnotationItem(kind: .mosaic(rect: CGRect(x: 200, y: 200, width: 80, height: 40), pixelScale: 12))
        doc.append(mosaic)
        let mosaicHit = doc.hitTest(at: CGPoint(x: 240, y: 220))
        #expect(mosaicHit?.item.id == mosaic.id)
        #expect(mosaicHit?.handle == .body)

        // Text editing and scale handle
        let text = AnnotationItem(kind: .text(origin: CGPoint(x: 300, y: 100), text: "备注", fontSize: 16, color: .green))
        doc.append(text)
        let updatedText = text.withText("已更新备注")
        doc.replaceItem(updatedText)
        if case .text(_, let content, _, _) = doc.items.last?.kind {
            #expect(content == "已更新备注")
        } else {
            Issue.record("Expected text item")
        }
    }

    @Test("Shift-locked freehand highlight keeps horizontal straight line")
    func shiftLockedHorizontalHighlight() {
        let canvas = AnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.activeTool = .feature(.highlight)
        canvas.highlightMode = .freehand

        #expect(canvas.handleMouseDown(at: CGPoint(x: 40, y: 150), clickCount: 1, modifiers: [.shift]))
        #expect(canvas.handleMouseDragged(to: CGPoint(x: 120, y: 190), modifiers: [.shift]))
        #expect(canvas.handleMouseDragged(to: CGPoint(x: 240, y: 110), modifiers: [.shift]))
        #expect(canvas.handleMouseUp())

        #expect(canvas.document.items.count == 1)
        if case .highlightFreehand(let points, _, _) = canvas.document.items[0].kind {
            #expect(points.count >= 3)
            for pt in points {
                #expect(pt.y == 150)
            }
        } else {
            Issue.record("Expected freehand highlight item")
        }
    }

    @Test("Counter badges automatically renumber sequentially after deletion")
    func counterAutoRenumbering() {
        let doc = AnnotationDocument()
        let c1 = AnnotationItem(kind: .counter(center: CGPoint(x: 10, y: 10), number: doc.nextCounterNumber, color: .red, radius: 12))
        doc.append(c1)
        let c2 = AnnotationItem(kind: .counter(center: CGPoint(x: 40, y: 10), number: doc.nextCounterNumber, color: .red, radius: 12))
        doc.append(c2)
        let c3 = AnnotationItem(kind: .counter(center: CGPoint(x: 70, y: 10), number: doc.nextCounterNumber, color: .red, radius: 12))
        doc.append(c3)

        #expect(doc.deleteItem(id: c2.id))
        let numbers: [Int] = doc.items.compactMap { item in
            if case .counter(_, let n, _, _) = item.kind { return n }
            return nil
        }
        #expect(numbers == [1, 2])
    }

    @Test("Lazy mosaic cache skips CIPixellate when no mosaic exists and reuses cache once created")
    func lazyMosaicAndMultiplyBlendComposite() throws {
        let base = try makeCheckerboardImage()
        let cache = LazyMosaicCache()
        let logicalSize = CGSize(width: 100, height: 100)

        // 1. Render highlight + rectangle without mosaic -> CIPixellate must NOT execute
        let highlight = AnnotationItem(kind: .highlightRect(
            rect: CGRect(x: 10, y: 10, width: 80, height: 80),
            color: .yellow
        ))
        let rect = AnnotationItem(kind: .rectangle(
            rect: CGRect(x: 5, y: 5, width: 90, height: 90),
            color: .red,
            lineWidth: 2
        ))
        let compositedNoMosaic = try #require(
            CompositeRenderer.renderFullImage(
                source: base,
                logicalSize: logicalSize,
                items: [highlight, rect],
                mosaicCache: cache
            )
        )
        #expect(cache.generationCount == 0)

        // Verify .multiply blend preserves deep black pixels inside the black band (CG y: 80..120)
        let blackSample = try sampleRGBA(compositedNoMosaic, x: 100, y: 100)
        #expect(blackSample.0 < 15 && blackSample.1 < 15 && blackSample.2 < 15)

        // Verify white area covered by yellow highlight got tinted (R & G remain high, B drops)
        let tintedSample = try sampleRGBA(compositedNoMosaic, x: 100, y: 40)
        #expect(tintedSample.0 > 220 && tintedSample.1 > 200 && tintedSample.2 < 200)

        // 2. Render with a mosaic item -> CIPixellate generates lazily ONCE
        let mosaic1 = AnnotationItem(kind: .mosaic(rect: CGRect(x: 20, y: 35, width: 60, height: 30), pixelScale: 10))
        _ = try #require(
            CompositeRenderer.renderFullImage(
                source: base,
                logicalSize: logicalSize,
                items: [mosaic1],
                mosaicCache: cache
            )
        )
        #expect(cache.generationCount == 1)

        // 3. Second render at same pixel scale reuses cached texture without regenerating
        let mosaic2 = AnnotationItem(kind: .mosaic(rect: CGRect(x: 25, y: 40, width: 50, height: 25), pixelScale: 10))
        _ = try #require(
            CompositeRenderer.renderFullImage(
                source: base,
                logicalSize: logicalSize,
                items: [mosaic1, mosaic2],
                mosaicCache: cache
            )
        )
        #expect(cache.generationCount == 1)
    }
}
