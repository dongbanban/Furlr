import CoreGraphics
import Testing
@testable import FurlrCore

@Suite("ScrollStitcher & ScrollCaptureHUD Placement")
struct ScrollStitcherTests {
    /// Builds a tall synthetic textured "page" with distinct non-repeating visual stripes
    /// so Vision registration and pixel overlap verification can localize vertical scroll accurately.
    private func makeTallDocument(width: Int, totalHeight: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        ctx.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalHeight))

        // Draw unique horizontal "content cards" every 24px (remember CGContext origin is bottom-left)
        let cardCount = totalHeight / 24
        for idx in 0..<cardCount {
            let topY = idx * 24
            let cgY = totalHeight - topY - 18
            let r = CGFloat((idx * 53 + 29) % 210) / 255.0
            let g = CGFloat((idx * 97 + 71) % 210) / 255.0
            let b = CGFloat((idx * 131 + 19) % 210) / 255.0
            let leftPad = 14 + (idx * 17) % 40
            let barW = max(50, width - 50 - leftPad - ((idx * 11) % 30))

            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
            ctx.fill(CGRect(x: leftPad, y: cgY, width: barW, height: 12))

            // Add a secondary accent block for rich horizontal asymmetry
            ctx.setFillColor(CGColor(red: 1 - r * 0.5, green: g * 0.6, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 10 + ((idx * 23) % 70), y: cgY + 2, width: 14, height: 8))
        }

        return try #require(ctx.makeImage())
    }

    /// Extracts a viewport frame at vertical `scrollOffset` with optional sticky header, sticky footer, and moving scrollbar.
    private func renderViewport(
        from document: CGImage,
        viewportHeight: Int,
        scrollOffset: Int,
        stickyHeader: Int = 0,
        stickyFooter: Int = 0,
        scrollbarThumbRatio: CGFloat = 0
    ) throws -> CGImage {
        let width = document.width
        let bodyHeight = viewportHeight - stickyHeader - stickyFooter
        let bodyCrop = try #require(
            document.cropping(to: CGRect(x: 0, y: scrollOffset, width: width, height: bodyHeight))
        )

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: viewportHeight,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        // Draw scrollable middle body (convert top-left coordinates to bottom-left CGContext)
        ctx.draw(bodyCrop, in: CGRect(x: 0, y: stickyFooter, width: width, height: bodyHeight))

        // Sticky top header
        if stickyHeader > 0 {
            ctx.setFillColor(CGColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 1))
            ctx.fill(CGRect(x: 0, y: viewportHeight - stickyHeader, width: width, height: stickyHeader))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.92, alpha: 1))
            ctx.fill(CGRect(x: 16, y: viewportHeight - stickyHeader + 10, width: 80, height: 10))
        }

        // Sticky bottom footer
        if stickyFooter > 0 {
            ctx.setFillColor(CGColor(red: 0.2, green: 0.22, blue: 0.25, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: stickyFooter))
            ctx.setFillColor(CGColor(red: 0.4, green: 0.75, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: 20, y: 6, width: 60, height: 10))
        }

        // Moving right-edge scrollbar (inside the rightmost 12px track)
        let trackX = width - 10
        let thumbHeight = 36
        let usableTrack = max(1, bodyHeight - thumbHeight)
        let thumbTop = stickyHeader + Int(CGFloat(usableTrack) * scrollbarThumbRatio)
        let thumbCGY = viewportHeight - thumbTop - thumbHeight
        ctx.setFillColor(CGColor(red: 0.55, green: 0.55, blue: 0.58, alpha: 1))
        ctx.fill(CGRect(x: trackX, y: thumbCGY, width: 6, height: thumbHeight))

        return try #require(ctx.makeImage())
    }

    @Test("Downward scroll stitches exact height, ignores stationary frames, and strips moving scrollbar")
    func downwardScrollAndStationaryGate() throws {
        let doc = try makeTallDocument(width: 240, totalHeight: 800)
        let viewportH = 260
        let stitcher = ScrollStitcher(configuration: .init(scrollbarIgnorePoints: 14, scaleFactor: 1.0))

        let f0 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 0, scrollbarThumbRatio: 0.0)
        let f1 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 70, scrollbarThumbRatio: 0.25)
        let f2 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 150, scrollbarThumbRatio: 0.6)

        let u0 = stitcher.appendFrame(f0)
        #expect(u0.accepted)
        #expect(u0.totalPixelHeight == viewportH)

        // Stationary duplicate must be rejected
        let uDup = stitcher.appendFrame(f0)
        #expect(!uDup.accepted)
        #expect(stitcher.totalPixelHeight == viewportH)

        let u1 = stitcher.appendFrame(f1)
        #expect(u1.accepted)
        #expect(abs(u1.deltaY - 70) <= 1)

        let u2 = stitcher.appendFrame(f2)
        #expect(u2.accepted)
        #expect(abs(u2.deltaY - 80) <= 1)

        let stitched = try #require(stitcher.finalize())
        // Expected height = 260 + 150 = 410 (allow ±2px tolerance)
        #expect(stitched.width == 240)
        #expect(abs(stitched.height - 410) <= 2)

        stitcher.reset()
        #expect(stitcher.totalPixelHeight == 0)
        #expect(stitcher.finalize() == nil)
    }

    @Test("Sticky header and sticky footer are detected and deduplicated cleanly")
    func stickyHeaderAndFooterDeduplication() throws {
        let doc = try makeTallDocument(width: 240, totalHeight: 900)
        let viewportH = 280
        let headerH = 32
        let footerH = 24
        let stitcher = ScrollStitcher(configuration: .init(scrollbarIgnorePoints: 14, scaleFactor: 1.0))

        let f0 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 0, stickyHeader: headerH, stickyFooter: footerH, scrollbarThumbRatio: 0.0)
        let f1 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 60, stickyHeader: headerH, stickyFooter: footerH, scrollbarThumbRatio: 0.3)
        let f2 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 120, stickyHeader: headerH, stickyFooter: footerH, scrollbarThumbRatio: 0.7)

        stitcher.appendFrame(f0)
        let u1 = stitcher.appendFrame(f1)
        let u2 = stitcher.appendFrame(f2)

        #expect(u1.accepted)
        #expect(u2.accepted)
        #expect(stitcher.stickyHeaderPixels == headerH)
        #expect(stitcher.stickyFooterPixels == footerH)

        let stitched = try #require(stitcher.finalize())
        // Expected total height = viewportH (header + initial body + footer) + 120px new body = 400px
        #expect(abs(stitched.height - 400) <= 2)
    }

    @Test("Upward scroll jitter does not duplicate strips; resuming downward continues seamlessly")
    func upwardRollbackSuppression() throws {
        let doc = try makeTallDocument(width: 240, totalHeight: 900)
        let viewportH = 260
        let stitcher = ScrollStitcher(configuration: .init(scrollbarIgnorePoints: 14, scaleFactor: 1.0))

        let f0 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 0)
        let f1 = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 80)
        let fBack = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 50) // scrolled back UP 30px
        let fResume = try renderViewport(from: doc, viewportHeight: viewportH, scrollOffset: 110) // +30px past high-water mark 80

        stitcher.appendFrame(f0)
        let u1 = stitcher.appendFrame(f1)
        #expect(u1.accepted)
        let heightBeforeJitter = stitcher.totalPixelHeight

        let uBack = stitcher.appendFrame(fBack)
        #expect(!uBack.accepted)
        #expect(stitcher.totalPixelHeight == heightBeforeJitter)

        let uResume = stitcher.appendFrame(fResume)
        #expect(uResume.accepted)
        // Total height must equal 260 + 110 = 370 (NOT 260 + 80 + 60 = 400!)
        #expect(abs(stitcher.totalPixelHeight - 370) <= 2)
    }

    @Test("ScrollCaptureHUD flips to left edge when right side lacks space")
    @MainActor
    func hudEdgeFlipPlacement() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hudSize = CGSize(width: 236, height: 392)

        // Centered selection -> HUD sits on right
        let midSel = CGRect(x: 300, y: 200, width: 500, height: 400)
        let rightOrigin = ScrollCaptureHUDPanel.computeOrigin(for: midSel, hudSize: hudSize, within: screen)
        #expect(rightOrigin.x > midSel.maxX)

        // Right-edge selection -> HUD flips cleanly to left
        let rightSel = CGRect(x: 900, y: 200, width: 500, height: 400)
        let leftOrigin = ScrollCaptureHUDPanel.computeOrigin(for: rightSel, hudSize: hudSize, within: screen)
        #expect(leftOrigin.x + hudSize.width < rightSel.minX)
    }
}
