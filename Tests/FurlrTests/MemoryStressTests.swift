import CoreGraphics
import Darwin.Mach
import Foundation
import Testing
@testable import FurlrCore

@Suite("M4 Memory Stress, Zero-Leak Deallocation & Multi-Display Edge Flip")
@MainActor
struct MemoryStressTests {
    private func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private func makeTestRetinaImage(width: Int, height: Int) throws -> CGImage {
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
        ctx.setFillColor(CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 60, y: 80, width: width / 3, height: height / 4))
        return try #require(ctx.makeImage())
    }

    @Test("Core objects deallocate immediately with zero retain cycles")
    func zeroRetainCyclesOnTeardown() {
        weak var weakDoc: AnnotationDocument?
        weak var weakCache: LazyMosaicCache?
        weak var weakStitcher: ScrollStitcher?
        weak var weakCanvas: AnnotationCanvasView?

        autoreleasepool {
            let doc = AnnotationDocument()
            let cache = LazyMosaicCache()
            let stitcher = ScrollStitcher()
            let canvas = AnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), document: doc)
            doc.append(AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 80, height: 40), color: .red, lineWidth: 3)))

            weakDoc = doc
            weakCache = cache
            weakStitcher = stitcher
            weakCanvas = canvas

            canvas.teardown()
            cache.invalidate()
            stitcher.reset()
        }

        #expect(weakCanvas == nil)
        #expect(weakDoc == nil)
        #expect(weakCache == nil)
        #expect(weakStitcher == nil)
    }

    @Test("Repeated high-resolution capture, annotation, mosaic, and scroll stitch cycles return near baseline memory")
    func repeatedHighResMemoryStress() throws {
        // Warm-up cycle so CoreImage Metal/GPU shader caches stabilize before baseline measurement
        try autoreleasepool {
            let warm = try makeTestRetinaImage(width: 1280, height: 800)
            let cache = LazyMosaicCache()
            let items: [AnnotationItem] = [
                AnnotationItem(kind: .rectangle(rect: CGRect(x: 40, y: 40, width: 200, height: 120), color: .red, lineWidth: 4)),
                AnnotationItem(kind: .mosaic(rect: CGRect(x: 80, y: 80, width: 140, height: 60), pixelScale: 12))
            ]
            _ = CompositeRenderer.renderCropped(
                source: warm,
                viewSize: CGSize(width: 640, height: 400),
                selectionRectInView: CGRect(x: 20, y: 20, width: 400, height: 260),
                items: items,
                mosaicCache: cache
            )
            cache.invalidate()
        }

        let baselineMB = currentPhysicalFootprintMB()

        // 30 consecutive 2048x1280 Retina cycles (~1+ GB cumulative allocations across base, mosaic, composite, PNG, stitcher).
        for i in 0..<30 {
            try autoreleasepool {
                let frame = try makeTestRetinaImage(width: 2048, height: 1280)
                let doc = AnnotationDocument()
                let cache = LazyMosaicCache()

                doc.append(AnnotationItem(kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 300, height: 200), color: .blue, lineWidth: 3)))
                doc.append(AnnotationItem(kind: .arrow(start: CGPoint(x: 30, y: 30), end: CGPoint(x: 260, y: 180), color: .red, lineWidth: 4)))
                doc.append(AnnotationItem(kind: .highlightFreehand(points: [CGPoint(x: 40, y: 100), CGPoint(x: 280, y: 100)], color: .yellow, lineWidth: 4)))
                doc.append(AnnotationItem(kind: .text(origin: CGPoint(x: 50, y: 140), text: "压力测试 #\(i)", fontSize: 16, color: .charcoal)))
                doc.append(AnnotationItem(kind: .mosaic(rect: CGRect(x: 100, y: 60, width: 120, height: 50), pixelScale: 10)))

                let composited = try #require(CompositeRenderer.renderCropped(
                    source: frame,
                    viewSize: CGSize(width: 1024, height: 640),
                    selectionRectInView: CGRect(x: 10, y: 10, width: 640, height: 420),
                    items: doc.items,
                    mosaicCache: cache
                ))
                let png = try #require(ClipboardWriter.pngData(for: composited, pointSize: CGSize(width: 640, height: 420)))
                #expect(png.count > 100)

                let stitcher = ScrollStitcher(configuration: .init(scaleFactor: 2.0))
                stitcher.appendFrame(composited)
                _ = stitcher.finalize()
                stitcher.reset()

                cache.invalidate()
                doc.clearAll()
            }
        }

        let afterMB = currentPhysicalFootprintMB()
        let growthMB = max(0, afterMB - baselineMB)
        // 30 cycles allocate > 1,000 MB cumulatively; bounded growth (< 150 MB even alongside parallel Vision model loads) proves buffers are freed each cycle.
        #expect(growthMB < 150.0, "Expected memory growth < 150 MB after 30 Retina cycles (~1 GB allocated), observed \(growthMB) MB")
    }

    @Test("Toolbar and HUD edge-flip cleanly across negative-origin secondary monitors and all 4 screen edges")
    func multiDisplayAndAllEdgeAvoidance() {
        let localBounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let toolbar = CGSize(width: 360, height: 40)

        let edgeSelections = [
            CGRect(x: 0, y: 0, width: 120, height: 80),           // bottom-left corner
            CGRect(x: 1160, y: 0, width: 120, height: 80),        // bottom-right corner
            CGRect(x: 0, y: 640, width: 120, height: 80),         // top-left corner
            CGRect(x: 1160, y: 640, width: 120, height: 80),      // top-right corner
            CGRect(x: 0, y: 0, width: 1280, height: 720)          // full screen
        ]

        for sel in edgeSelections {
            let placed = SelectionGeometry.toolbarFrame(for: sel, toolbarSize: toolbar, in: localBounds)
            #expect(localBounds.contains(placed), "Toolbar \(placed) escaped bounds \(localBounds) for selection \(sel)")
        }

        // Secondary display positioned to the left of primary display (negative X coordinates)
        let secondaryScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let hudSize = CGSize(width: 236, height: 392)
        let rightEdgeSel = CGRect(x: -400, y: 200, width: 380, height: 500)
        let hudOrigin = ScrollCaptureHUDPanel.computeOrigin(for: rightEdgeSel, hudSize: hudSize, within: secondaryScreen)
        let hudFrame = CGRect(origin: hudOrigin, size: hudSize)
        #expect(secondaryScreen.contains(hudFrame))
        #expect(hudFrame.maxX <= rightEdgeSel.minX)
    }
}
