import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import FurlrCore

@Suite("Nine Practical Features Regression Suite")
@MainActor
struct AdvancedFeaturesTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.furlr.advanced.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        red: CGFloat = 1.0,
        green: CGFloat = 1.0,
        blue: CGFloat = 1.0
    ) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    /// Reads an RGBA pixel `(0...255)` at AppKit bottom-left pixel coordinates `(x, y)` from a CGImage.
    private func samplePixel(in image: CGImage, x: Int, yFromBottom: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = try #require(CGContext(
            data: &buffer,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // CGContext memory row 0 corresponds to top of image (yFromBottom = image.height - 1)
        let rowFromTop = max(0, min(image.height - 1, image.height - 1 - yFromBottom))
        let col = max(0, min(image.width - 1, x))
        let offset = (rowFromTop * image.width + col) * 4
        return (buffer[offset], buffer[offset + 1], buffer[offset + 2], buffer[offset + 3])
    }

    // MARK: - Feature Catalog Invariants

    @Test("All PluggableFeature shortcut keys are unique and new features stay default-OFF")
    func pluggableFeatureCatalogInvariants() {
        let keys = PluggableFeature.allCases.compactMap(\.shortcutKey)
        #expect(keys.count == Set(keys).count)

        #expect(!PluggableFeature.spotlight.isDefaultEnabled)
        #expect(!PluggableFeature.loupe.isDefaultEnabled)
        #expect(!PluggableFeature.livePin.isDefaultEnabled)
        #expect(!PluggableFeature.watermark.isDefaultEnabled)

        #expect(PluggableFeature.spotlight.isAnnotationTool)
        #expect(PluggableFeature.loupe.isAnnotationTool)
        #expect(PluggableFeature.loupe.usesColorStyle)
        #expect(!PluggableFeature.spotlight.usesColorStyle)
        #expect(PluggableFeature.livePin.isToolbarActionPlugin)
        #expect(PluggableFeature.watermark.isToolbarActionPlugin)
    }

    // MARK: - 1. Delayed Capture

    @Test("Delayed capture settings persist, countdown HUD clamps cleanly, and coordinator cancels countdown")
    func delayedCaptureSettingsAndLifecycle() {
        _ = NSApplication.shared
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let registry = FeatureRegistry(defaults: defaults)
        #expect(registry.delayedCaptureSeconds == 3)
        #expect(registry.delayedCaptureHotkeySpec == nil)

        registry.delayedCaptureSeconds = 5
        let spec = HotkeySpec(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey))
        registry.delayedCaptureHotkeySpec = spec

        let reloaded = FeatureRegistry(defaults: defaults)
        #expect(reloaded.delayedCaptureSeconds == 5)
        #expect(reloaded.delayedCaptureHotkeySpec == spec)

        // Clamping extremes
        reloaded.delayedCaptureSeconds = 99
        #expect(reloaded.delayedCaptureSeconds == 15)
        reloaded.delayedCaptureSeconds = 0
        #expect(reloaded.delayedCaptureSeconds == 1)

        // HUD origin top-center placement
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = DelayedCaptureCountdownHUD.computeOrigin(size: CGSize(width: 220, height: 48), in: screen)
        #expect(origin.x == 610)
        #expect(origin.y == 828)

        // Coordinator countdown start & cancel
        let hotkeys = HotkeyManager(spec: .defaultCapture, delayedCaptureSpec: spec)
        let coordinator = CaptureSessionCoordinator(registry: reloaded, hotkeyManager: hotkeys)
        coordinator.beginDelayedCaptureSession(delaySeconds: 10)
        #expect(coordinator.pendingDelayedCaptureSecondsRemaining == 10)
        #expect(DelayedCaptureCountdownHUD.shared.isVisible)

        coordinator.cancelDelayedCapture()
        #expect(coordinator.pendingDelayedCaptureSecondsRemaining == nil)
        #expect(!DelayedCaptureCountdownHUD.shared.isVisible)
        hotkeys.stop()
    }

    @Test("HotkeyManager tracks delayedCaptureSpec including ⌘A select-all conflict detection")
    func hotkeyManagerDelayedCaptureSpec() {
        let selectAll = HotkeySpec(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey))
        let manager = HotkeyManager(spec: .defaultCapture, delayedCaptureSpec: nil)
        #expect(!manager.hasSelectAllConflictSpec)

        manager.updateDelayedCaptureSpec(selectAll)
        #expect(manager.delayedCaptureSpec == selectAll)
        #expect(manager.hasSelectAllConflictSpec)

        manager.updateDelayedCaptureSpec(nil)
        #expect(!manager.hasSelectAllConflictSpec)
        manager.stop()
    }

    // MARK: - 2. Live Pin Floating Overlay

    @Test("LivePinManager creates, pauses, adjusts opacity/zoom/click-through, and closes windows cleanly")
    func livePinWindowLifecycle() throws {
        _ = NSApplication.shared
        let manager = LivePinManager()
        let img = try makeSolidImage(width: 320, height: 200, red: 0.2, green: 0.5, blue: 0.8)
        let display = CapturedDisplay(
            displayID: CGMainDisplayID(),
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 2.0,
            image: img
        )

        var workbenchReceived = false
        var editorReceived = false
        manager.onSendToWorkbench = { _, _, _ in workbenchReceived = true }
        manager.onOpenInEditor = { _, _, _ in editorReceived = true }

        let window = manager.pinLive(
            initialImage: img,
            display: display,
            selectionRectInView: CGRect(x: 20, y: 20, width: 160, height: 100),
            withinScreenVisibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            startStream: false
        )
        #expect(manager.activeWindows.count == 1)
        #expect(!window.isPaused)

        window.togglePause()
        #expect(window.isPaused)

        window.setOpacity(0.55)
        #expect(abs(window.currentOpacity - 0.55) < 0.001)
        window.setOpacity(0.01)
        #expect(abs(window.currentOpacity - 0.15) < 0.001)

        window.setZoomScale(1.5)
        #expect(abs(window.currentScale - 1.5) < 0.001)

        window.setClickThrough(true)
        #expect(manager.hasClickThroughWindows)
        manager.disableAllClickThrough()
        #expect(!manager.hasClickThroughWindows)

        window.sendCurrentFrameToWorkbench()
        window.openCurrentFrameInEditor()
        #expect(workbenchReceived)
        #expect(editorReceived)

        manager.closeAll()
        #expect(manager.activeWindows.isEmpty)
        FeedbackToastHUD.shared.dismissImmediately()
    }

    // MARK: - 3. Spotlight Dimming Annotation

    @Test("Spotlight renders unified even-odd scrim keeping multiple focal holes bright without double-dimming")
    func spotlightUnifiedEvenOddCompositing() throws {
        let whiteSource = try makeSolidImage(width: 200, height: 200, red: 1.0, green: 1.0, blue: 1.0)
        let spot1 = AnnotationItem(kind: .spotlight(rect: CGRect(x: 20, y: 20, width: 60, height: 60), dimOpacity: 0.6))
        let spot2 = AnnotationItem(kind: .spotlight(rect: CGRect(x: 120, y: 120, width: 60, height: 60), dimOpacity: 0.6))

        let composited = try #require(CompositeRenderer.renderFullImage(
            source: whiteSource,
            logicalSize: CGSize(width: 200, height: 200),
            items: [spot1, spot2]
        ))

        // Inside hole 1 -> bright white preserved
        let inHole1 = try samplePixel(in: composited, x: 50, yFromBottom: 50)
        #expect(inHole1.r >= 245 && inHole1.g >= 245 && inHole1.b >= 245)

        // Inside hole 2 -> bright white preserved
        let inHole2 = try samplePixel(in: composited, x: 150, yFromBottom: 150)
        #expect(inHole2.r >= 245 && inHole2.g >= 245 && inHole2.b >= 245)

        // Outside both holes -> dimmed once (~40% brightness ≈ 102)
        let outside = try samplePixel(in: composited, x: 100, yFromBottom: 100)
        #expect(outside.r > 70 && outside.r < 140)
    }

    // MARK: - 4. Callout Loupe Annotation

    @Test("Callout loupe detaches on body drag, moves source independently, clamps radius, and renders magnified patch")
    func calloutLoupeGeometryAndCompositing() throws {
        let canvasBounds = CGRect(x: 0, y: 0, width: 200, height: 200)
        let initial = AnnotationItem(kind: .loupe(
            sourceCenter: CGPoint(x: 40, y: 100),
            loupeCenter: CGPoint(x: 40, y: 100),
            radius: 36,
            magnification: 2.0,
            color: .blue
        ))

        // Dragging .body detaches loupeCenter while keeping sourceCenter anchored!
        let detached = initial.applyingHandleDrag(.body, delta: CGSize(width: 100, height: 20), clampedTo: canvasBounds)
        guard case .loupe(let s1, let l1, let r1, _, _) = detached.kind else {
            Issue.record("Expected loupe item after body drag")
            return
        }
        #expect(s1 == CGPoint(x: 40, y: 100))
        #expect(l1 == CGPoint(x: 140, y: 120))
        #expect(r1 == 36)

        // Dragging .loupeSource moves sourceCenter without moving loupeCenter
        let retargeted = detached.applyingHandleDrag(.loupeSource, delta: CGSize(width: 10, height: -15), clampedTo: canvasBounds)
        guard case .loupe(let s2, let l2, _, _, _) = retargeted.kind else {
            Issue.record("Expected loupe item after source drag")
            return
        }
        #expect(s2 == CGPoint(x: 50, y: 85))
        #expect(l2 == CGPoint(x: 140, y: 120))

        // Dragging .loupeRadius clamps radius cleanly
        let enlarged = retargeted.applyingHandleDrag(.loupeRadius, delta: CGSize(width: 500, height: 0), clampedTo: canvasBounds)
        guard case .loupe(_, _, let rMax, _, _) = enlarged.kind else {
            Issue.record("Expected loupe item after radius drag")
            return
        }
        #expect(rMax == AnnotationItem.maxLoupeRadius)

        // Visual verification: left half red, right half blue; loupe samples red side and displays over blue side
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8,
            bytesPerRow: 200 * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 200))
        let splitImage = try #require(ctx.makeImage())

        let rendered = try #require(CompositeRenderer.renderFullImage(
            source: splitImage,
            logicalSize: CGSize(width: 200, height: 200),
            items: [detached]
        ))
        // At detached loupe center (140, 120) over the blue half, pixels must now show red from source (40, 100)
        let lensCenterPixel = try samplePixel(in: rendered, x: 140, yFromBottom: 120)
        #expect(lensCenterPixel.r > 200 && lensCenterPixel.b < 60)
    }

    // MARK: - 5. Long Image Fold / Tear-Out Cut

    @Test("LongImageFoldEngine removes middle vertical band with zigzag/wave seams and adjusts annotations")
    func longImageFoldCutAndAnnotationAdjustment() throws {
        // 200×600 px @2x -> 100×300 pt logical height
        // Bottom [0..100pt] blue, Middle [100..200pt] red (to be removed), Top [200..300pt] green
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: 200, height: 600, bitsPerComponent: 8,
            bytesPerRow: 200 * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 200, width: 200, height: 200))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.85, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 400, width: 200, height: 200))
        let tallImage = try #require(ctx.makeImage())

        let cutRange: ClosedRange<CGFloat> = 100...200
        let zigzagResult = try #require(LongImageFoldEngine.foldCut(
            source: tallImage,
            scaleFactor: 2.0,
            cutRangeInView: cutRange,
            tearStyle: .zigzag
        ))
        // Expected height: 100pt bottom + 10pt seam + 100pt top = 210pt -> 420px
        #expect(zigzagResult.image.width == 200)
        #expect(zigzagResult.image.height == 420)
        #expect(abs(zigzagResult.removedPoints - 100) < 0.5)

        // Bottom stays blue, top stays green
        let bottomPx = try samplePixel(in: zigzagResult.image, x: 100, yFromBottom: 40)
        let topPx = try samplePixel(in: zigzagResult.image, x: 100, yFromBottom: 380)
        #expect(bottomPx.b > 180 && bottomPx.r < 60)
        #expect(topPx.g > 180 && topPx.r < 60)

        // Wave style also succeeds cleanly
        let waveResult = try #require(LongImageFoldEngine.foldCut(
            source: tallImage,
            scaleFactor: 2.0,
            cutRangeInView: cutRange,
            tearStyle: .wave
        ))
        #expect(waveResult.image.height == 420)

        // Annotation adjustment: below stationary, middle pruned, top shifted down by (100 - 10) = 90pt
        let below = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 20, width: 40, height: 20), color: .red, lineWidth: 2))
        let inside = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 130, width: 40, height: 20), color: .red, lineWidth: 2))
        let above = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 240, width: 40, height: 20), color: .red, lineWidth: 2))

        let adjusted = LongImageFoldEngine.adjustAnnotations(
            [below, inside, above],
            afterRemovingBand: cutRange,
            seamGapPoints: zigzagResult.seamGapPoints
        )
        #expect(adjusted.count == 2)
        #expect(adjusted[0].boundingRect == below.boundingRect)
        #expect(abs(adjusted[1].boundingRect.minY - 150.0) < 0.5)
    }

    // MARK: - 6. Smart Redact Enhanced

    @Test("SmartRedactPlugin hit-tests tightest text line box and formats face + text toast summaries")
    func smartRedactHitTestAndSummary() {
        let outer = SmartRedactPlugin.DetectedTextLineBox(text: "outer", rectInView: CGRect(x: 10, y: 10, width: 200, height: 40))
        let inner = SmartRedactPlugin.DetectedTextLineBox(text: "inner", rectInView: CGRect(x: 20, y: 15, width: 80, height: 18))

        let hit = SmartRedactPlugin.hitTestTextLineBox(at: CGPoint(x: 50, y: 24), in: [outer, inner])
        #expect(hit?.text == "inner")
        #expect(SmartRedactPlugin.hitTestTextLineBox(at: CGPoint(x: 500, y: 500), in: [outer, inner]) == nil)

        let dummyMosaic = AnnotationItem(kind: .mosaic(rect: CGRect(x: 0, y: 0, width: 20, height: 10), pixelScale: 12))
        let textOnly = SmartRedactPlugin.SmartRedactResult(textItems: [dummyMosaic], faceItems: [])
        let faceOnly = SmartRedactPlugin.SmartRedactResult(textItems: [], faceItems: [dummyMosaic, dummyMosaic])
        let combined = SmartRedactPlugin.SmartRedactResult(textItems: [dummyMosaic], faceItems: [dummyMosaic])

        #expect(textOnly.toastSummary.contains("1 处敏感信息"))
        #expect(faceOnly.toastSummary.contains("2 处人脸头像"))
        #expect(combined.toastSummary.contains("1 处敏感信息与 1 处人脸头像"))
    }

    // MARK: - 7. Text Annotation Pill & Callout Styles

    @Test("Text annotations support pill and callout styles with draggable tail handle and undoable restyle")
    func textAnnotationStylesAndCalloutTail() throws {
        let doc = AnnotationDocument()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let plainText = AnnotationItem(kind: .text(
            origin: CGPoint(x: 120, y: 120),
            text: "重点标注",
            fontSize: 16,
            color: .red
        ))
        doc.append(plainText)
        #expect(doc.selectedItem?.textStyle == .plain)
        #expect(doc.selectedItem?.calloutTailPoint == nil)

        // Restyle to callout via AnnotationDocument
        #expect(doc.restyleSelectedText(to: .callout, clampedTo: bounds))
        let callout = try #require(doc.selectedItem)
        #expect(callout.textStyle == .callout)
        let tail = try #require(callout.calloutTailPoint)
        #expect(callout.controlHandles.contains { $0.handle == .calloutTail })

        // Drag callout tail independently
        let draggedTail = callout.applyingHandleDrag(.calloutTail, delta: CGSize(width: -30, height: -20), clampedTo: bounds)
        #expect(draggedTail.calloutTailPoint == CGPoint(x: max(bounds.minX, tail.x - 30), y: max(bounds.minY, tail.y - 20)))

        // Undo restores plain style
        #expect(doc.undo())
        #expect(doc.selectedItem?.textStyle == .plain)
        #expect(doc.selectedItem?.calloutTailPoint == nil)

        // Render callout & pill without crashing onto white canvas
        let whiteSource = try makeSolidImage(width: 400, height: 300, red: 1.0, green: 1.0, blue: 1.0)
        let pillItem = plainText.withTextStyle(.pill)
        let rendered = try #require(CompositeRenderer.renderFullImage(
            source: whiteSource,
            logicalSize: CGSize(width: 400, height: 300),
            items: [pillItem, draggedTail]
        ))
        #expect(rendered.width == 400 && rendered.height == 300)
    }

    // MARK: - 8. Restrained Watermark & Timestamp

    @Test("WatermarkPlugin composes labels cleanly and stamps both corner pill and tiled diagonal modes")
    func watermarkLabelAndCompositing() throws {
        var components = DateComponents()
        components.year = 2026
        components.month = 6
        components.day = 15
        components.hour = 14
        components.minute = 30
        let fixedDate = try #require(Calendar(identifier: .gregorian).date(from: components))

        let fullCfg = WatermarkConfig(text: "机密文档", includeTimestamp: true, position: .bottomRight, opacity: 0.5)
        #expect(fullCfg.resolvedLabel(at: fixedDate) == "机密文档 · 2026-06-15 14:30")

        let textOnly = WatermarkConfig(text: "仅限内测", includeTimestamp: false)
        #expect(textOnly.resolvedLabel(at: fixedDate) == "仅限内测")

        let timeOnly = WatermarkConfig(text: "   ", includeTimestamp: true)
        #expect(timeOnly.resolvedLabel(at: fixedDate) == "2026-06-15 14:30")

        let emptyCfg = WatermarkConfig(text: "", includeTimestamp: false)
        #expect(emptyCfg.resolvedLabel(at: fixedDate).isEmpty)

        // Verify corner pill modifies pixels in bottom-right region of a solid white image
        let source = try makeSolidImage(width: 600, height: 400, red: 1.0, green: 1.0, blue: 1.0)
        let stampedCorner = try #require(WatermarkPlugin.applyWatermark(
            to: source,
            scaleFactor: 2.0,
            config: fullCfg,
            date: fixedDate
        ))
        #expect(stampedCorner.width == 600 && stampedCorner.height == 400)
        // Bottom-right corner pill sits around logical (300 - margin, margin) -> physical x ≈ 520, y ≈ 36
        let cornerPx = try samplePixel(in: stampedCorner, x: 520, yFromBottom: 36)
        #expect(cornerPx.r < 245)

        // Verify tiled diagonal mode renders without altering dimensions
        let tiledCfg = WatermarkConfig(text: "Furlr", includeTimestamp: false, position: .tiledDiagonal, opacity: 0.5)
        let stampedTiled = try #require(WatermarkPlugin.applyWatermark(
            to: source,
            scaleFactor: 2.0,
            config: tiledCfg,
            date: fixedDate
        ))
        #expect(stampedTiled.width == 600 && stampedTiled.height == 400)
    }

    // MARK: - 9. Workbench Multi-Image PDF Export

    @Test("WorkbenchPDFExporter merges multiple items into fitImage and A4 Portrait PDFDocuments")
    func workbenchPDFExportModes() throws {
        #expect(WorkbenchPDFExporter.buildPDFDocument(from: []) == nil)

        let img1 = try makeSolidImage(width: 400, height: 240, red: 0.9, green: 0.2, blue: 0.2)
        let img2 = try makeSolidImage(width: 200, height: 500, red: 0.2, green: 0.8, blue: 0.3)
        let img3 = try makeSolidImage(width: 300, height: 300, red: 0.2, green: 0.4, blue: 0.95)
        let items = [
            WorkbenchItem(image: img1, logicalSize: CGSize(width: 200, height: 120), scaleFactor: 2.0),
            WorkbenchItem(image: img2, logicalSize: CGSize(width: 100, height: 250), scaleFactor: 2.0),
            WorkbenchItem(image: img3, logicalSize: CGSize(width: 150, height: 150), scaleFactor: 2.0)
        ]

        // 1. Fit-to-image mode preserves per-page logical aspect dimensions
        let fitPDF = try #require(WorkbenchPDFExporter.buildPDFDocument(from: items, sizingMode: .fitImage))
        #expect(fitPDF.pageCount == 3)
        let p0 = try #require(fitPDF.page(at: 0)?.bounds(for: .mediaBox))
        let p1 = try #require(fitPDF.page(at: 1)?.bounds(for: .mediaBox))
        let p2 = try #require(fitPDF.page(at: 2)?.bounds(for: .mediaBox))
        #expect(abs(p0.width - 200) < 1 && abs(p0.height - 120) < 1)
        #expect(abs(p1.width - 100) < 1 && abs(p1.height - 250) < 1)
        #expect(abs(p2.width - 150) < 1 && abs(p2.height - 150) < 1)

        // 2. A4 portrait mode normalizes all pages to ISO A4 (595 × 842 pt)
        let a4PDF = try #require(WorkbenchPDFExporter.buildPDFDocument(from: items, sizingMode: .a4Portrait))
        #expect(a4PDF.pageCount == 3)
        for idx in 0..<3 {
            let box = try #require(a4PDF.page(at: idx)?.bounds(for: .mediaBox))
            #expect(abs(box.width - WorkbenchPDFExporter.a4PortraitSize.width) < 1)
            #expect(abs(box.height - WorkbenchPDFExporter.a4PortraitSize.height) < 1)
        }

        // Aspect-fit centering geometry check
        let drawRect = WorkbenchPDFExporter.imageDrawRect(
            logicalSize: CGSize(width: 1000, height: 500),
            inPageSize: WorkbenchPDFExporter.a4PortraitSize,
            sizingMode: .a4Portrait,
            a4Margin: 28
        )
        #expect(abs(drawRect.width - 539) <= 1)
        #expect(abs(drawRect.width / drawRect.height - 2.0) < 0.02)
        #expect(drawRect.minX >= 27 && drawRect.minY >= 27)
    }
}
