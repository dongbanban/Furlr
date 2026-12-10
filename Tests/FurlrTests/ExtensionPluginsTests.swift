import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import Testing
@testable import FurlrCore

@Suite("M5 Extension Plugins (OCR/QR, SmartRedact, Inspector, Backdrop, Pin)")
struct ExtensionPluginsTests {
    private func renderTextCard(lines: [String], width: Int = 720, height: Int = 260, fontSize: CGFloat = 34) throws -> CGImage {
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

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let color = CGColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)

        for (index, line) in lines.enumerated() {
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: color
            ]
            let attrStr = try #require(CFAttributedStringCreate(nil, line as CFString, attrs as CFDictionary))
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            let y = CGFloat(height) - 65.0 - CGFloat(index) * (fontSize * 1.6)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 36, y: y)
            CTLineDraw(ctLine, ctx)
        }
        return try #require(ctx.makeImage())
    }

    private func renderQRCodeImage(payload: String) throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        let raw = try #require(filter.outputImage)
        let scaled = raw.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let paddedExtent = scaled.extent.insetBy(dx: -32, dy: -32)
        let whiteBg = CIImage(color: .white).cropped(to: paddedExtent)
        let composited = scaled.composited(over: whiteBg)
        let ciCtx = CIContext()
        return try #require(ciCtx.createCGImage(composited, from: paddedExtent))
    }

    @Test("OCRBarcodePlugin recognizes rendered text offline via Vision")
    func offlineOCRTextRecognition() async throws {
        let card = try renderTextCard(lines: ["FURLR CAPTURE 2026", "NATIVE MACOS TOOL"])
        let result = try await OCRBarcodePlugin.recognize(in: card)

        #expect(!result.lines.isEmpty)
        let combined = result.joinedText.uppercased()
        #expect(combined.contains("FURLR") || combined.contains("CAPTURE"))
        #expect(result.preferredClipboardText != nil)
    }

    @Test("OCRBarcodePlugin decodes QR code payload offline via Vision")
    func offlineQRCodeDecoding() async throws {
        let payload = "https://furlr.app/verify"
        let qr = try renderQRCodeImage(payload: payload)
        let result = try await OCRBarcodePlugin.recognize(in: qr)

        #expect(result.barcodes.contains(payload))
        #expect(result.preferredClipboardText == payload)
    }

    @Test("SmartRedactPlugin detects API keys, emails, phones, and IPv4 addresses")
    func smartRedactPatternDetection() {
        let sample = """
        Token: sk-test1234567890abcdef123456
        Mail: alice.dev@example.com
        Phone: 13812345678
        Host: 192.168.10.42
        GitHub: ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ1234
        """
        let matches = SmartRedactPlugin.detectSensitiveMatches(in: sample)
        let kinds = Set(matches.map(\.kind))
        #expect(kinds.contains(.apiKeyOrSecret))
        #expect(kinds.contains(.email))
        #expect(kinds.contains(.phoneNumber))
        #expect(kinds.contains(.ipv4Address))
        #expect(matches.count >= 5)
    }

    @Test("SmartRedactPlugin end-to-end Vision OCR generates editable mosaic items")
    func smartRedactEndToEndMosaicGeneration() async throws {
        let card = try renderTextCard(lines: ["Contact: dev@example.com", "Server: 10.24.88.12"], width: 760, height: 220, fontSize: 32)
        let selectionRect = CGRect(x: 100, y: 100, width: 380, height: 110)
        let mosaics = try await SmartRedactPlugin.generateMosaicItems(
            in: card,
            selectionRectInView: selectionRect,
            pixelScale: 12
        )

        #expect(!mosaics.isEmpty)
        for item in mosaics {
            #expect(item.isMosaic)
            #expect(selectionRect.contains(item.boundingRect))
        }
    }

    @Test("PixelInspectorEngine samples exact HEX color and measures exact edge distances")
    func pixelInspectorColorAndRuler() throws {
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
        // White background
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        // Exact 100x60 colored box at x: 50..150, CG y: 70..130 (top-left pixel y: 70..130)
        ctx.setFillColor(CGColor(srgbRed: 30.0 / 255.0, green: 100.0 / 255.0, blue: 220.0 / 255.0, alpha: 1))
        ctx.fill(CGRect(x: 50, y: 70, width: 100, height: 60))

        let img = try #require(ctx.makeImage())
        let engine = try #require(PixelInspectorEngine(image: img))

        let color = try #require(engine.colorAt(pixelX: 100, pixelY: 100))
        #expect(abs(Int(color.red) - 30) <= 1)
        #expect(abs(Int(color.green) - 100) <= 1)
        #expect(abs(Int(color.blue) - 220) <= 1)
        #expect(color.hexString.hasPrefix("#"))
        #expect(color.hexString.count == 7)

        let edges = engine.measureEdges(pixelX: 100, pixelY: 100)
        #expect(edges.horizontalSpanPixels == 100)
        #expect(edges.verticalSpanPixels == 60)
    }

    @Test("BackdropPlugin magnetic hit-test and restrained rounded backdrop composition")
    func backdropHitTestAndComposition() throws {
        let winA = SnapWindowCandidate(windowID: 101, rectInDisplayView: CGRect(x: 50, y: 50, width: 400, height: 300), title: "Editor")
        let winB = SnapWindowCandidate(windowID: 102, rectInDisplayView: CGRect(x: 500, y: 100, width: 300, height: 240), title: "Terminal")

        #expect(BackdropPlugin.hitTestWindow(at: CGPoint(x: 120, y: 120), candidates: [winA, winB])?.windowID == 101)
        #expect(BackdropPlugin.hitTestWindow(at: CGPoint(x: 600, y: 200), candidates: [winA, winB])?.windowID == 102)
        #expect(BackdropPlugin.hitTestWindow(at: CGPoint(x: 10, y: 10), candidates: [winA, winB]) == nil)

        let card = try renderTextCard(lines: ["Backdrop"], width: 200, height: 100)
        let framed = try #require(
            BackdropPlugin.composeBackdrop(around: card, preset: .studioMist, paddingPoints: 20, cornerRadiusPoints: 12, scaleFactor: 2.0)
        )
        // 20pt padding at 2x = 40px per side -> +80px width & height
        #expect(framed.width == 280)
        #expect(framed.height == 180)
    }

    @Test("PinOverlayWindow clamps opacity cleanly between 0.15 and 1.0")
    @MainActor
    func pinOverlayOpacityClamping() throws {
        let card = try renderTextCard(lines: ["Pin"], width: 120, height: 80)
        let manager = PinOverlayManager()
        let panel = manager.pin(image: card, atGlobalFrame: CGRect(x: 100, y: 100, width: 60, height: 40))

        #expect(manager.activePins.count == 1)
        panel.setOpacity(0.02)
        #expect(panel.currentOpacity == 0.15)
        panel.setOpacity(2.5)
        #expect(panel.currentOpacity == 1.0)

        manager.closeAll()
        #expect(manager.activePins.isEmpty)
    }
}
