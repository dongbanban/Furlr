import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import FurlrCore

@Suite("Clipboard Image Direct Annotation & Pin")
@MainActor
struct ClipboardImageTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.furlr.clipboard.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        red: CGFloat = 0.2,
        green: CGFloat = 0.6,
        blue: CGFloat = 0.9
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

    @Test("DPI to Retina scale factor resolution snaps PNG pHYs rounding and clamps extremes")
    func scaleFactorResolutionFromDPI() {
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: nil) == 1.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 72.0) == 1.0)
        // PNG pHYs integer pixels-per-meter for 144 DPI decodes as ~143.9926 DPI
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 143.9926) == 2.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 144.0) == 2.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 216.0) == 3.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 10.0) == 1.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: 9999.0) == 4.0)
        #expect(ClipboardImageReader.resolvedScaleFactor(fromDPI: .nan) == 1.0)
    }

    @Test("ClipboardWriter -> ClipboardImageReader round-trip preserves Retina scale and dimensions")
    func clipboardRoundTripPreservesRetinaScale() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let source = try makeSolidImage(width: 240, height: 120, red: 0.9, green: 0.2, blue: 0.3)
        let pointSize = CGSize(width: 120, height: 60)
        #expect(ClipboardWriter.writeImage(source, pointSize: pointSize, to: pasteboard))

        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let decoded = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(decoded.pixelWidth == 240)
        #expect(decoded.pixelHeight == 120)
        #expect(decoded.scaleFactor == 2.0)
        #expect(decoded.logicalSize == pointSize)
        #expect(decoded.sourceFilename == nil)
    }

    @Test("Empty and plain-text pasteboards report no image")
    func emptyAndTextPasteboardsRejected() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        #expect(!ClipboardImageReader.hasImage(in: pasteboard))
        #expect(ClipboardImageReader.readImage(from: pasteboard) == nil)

        ClipboardWriter.writeText("Hello Furlr", to: pasteboard)
        #expect(!ClipboardImageReader.hasImage(in: pasteboard))
        #expect(ClipboardImageReader.readImage(from: pasteboard) == nil)
    }

    @Test("ClipboardImageReader decodes direct JPEG and TIFF payloads")
    func directJPEGAndTIFFDecoding() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let source = try makeSolidImage(width: 160, height: 90)
        let jpegData = try #require(
            ClipboardWriter.imageData(for: source, pointSize: CGSize(width: 160, height: 90), format: .jpeg)
        )
        pasteboard.clearContents()
        pasteboard.setData(jpegData, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))

        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let decodedJPEG = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(decodedJPEG.pixelWidth == 160)
        #expect(decodedJPEG.pixelHeight == 90)

        let nsImage = NSImage(cgImage: source, size: CGSize(width: 80, height: 45))
        let tiffData = try #require(nsImage.tiffRepresentation)
        pasteboard.clearContents()
        pasteboard.setData(tiffData, forType: .tiff)

        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let decodedTIFF = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(decodedTIFF.pixelWidth == 160)
        #expect(decodedTIFF.pixelHeight == 90)
        #expect(decodedTIFF.scaleFactor == 2.0)
    }

    @Test("Finder-copied image file URL decodes full image while non-image file URL ignores icon TIFF")
    func finderFileURLHandling() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("furlr-clip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img = try makeSolidImage(width: 180, height: 100)
        let pngData = try #require(ClipboardWriter.pngData(for: img, pointSize: CGSize(width: 90, height: 50)))
        let pngURL = tempDir.appendingPathComponent("design-mockup.png")
        try pngData.write(to: pngURL)

        let txtURL = tempDir.appendingPathComponent("notes.txt")
        try Data("plain text".utf8).write(to: txtURL)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // 1. Copied image file URL -> decodes full image and preserves filename
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([pngURL as NSURL]))
        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let decodedFile = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(decodedFile.pixelWidth == 180)
        #expect(decodedFile.pixelHeight == 100)
        #expect(decodedFile.sourceFilename == "design-mockup.png")

        // 2. Copied non-image file URL + Finder icon TIFF -> rejected (never pins file icon)
        let iconImg = try makeSolidImage(width: 32, height: 32)
        let iconTiff = try #require(NSImage(cgImage: iconImg, size: CGSize(width: 32, height: 32)).tiffRepresentation)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(txtURL.absoluteString, forType: .fileURL)
        item.setData(iconTiff, forType: .tiff)
        #expect(pasteboard.writeObjects([item]))

        #expect(!ClipboardImageReader.hasImage(in: pasteboard))
        #expect(ClipboardImageReader.readImage(from: pasteboard) == nil)
    }

    @Test("WeChat/IM sandboxed container file URL + TIFF decodes in-memory TIFF without failing on container path")
    func weChatSandboxedContainerURLPlusTIFF() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let img = try makeSolidImage(width: 320, height: 200, red: 0.1, green: 0.75, blue: 0.35)
        let tiff = try #require(NSImage(cgImage: img, size: CGSize(width: 160, height: 100)).tiffRepresentation)

        // Simulate macOS WeChat copying an image: sandboxed Container `.pic` / `.jpg` URL + full-res `.tiff`
        let weChatCacheURL = URL(
            fileURLWithPath: "/Users/test/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/Message/MessageTemp/abc/Image/12345.pic"
        )
        #expect(ClipboardImageReader.isSandboxedAppContainerURL(weChatCacheURL))
        #expect(!ClipboardImageReader.isDefinitelyNonImageFileURL(weChatCacheURL))

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(weChatCacheURL.absoluteString, forType: .fileURL)
        item.setData(tiff, forType: .tiff)
        #expect(pasteboard.writeObjects([item]))

        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let decoded = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(decoded.pixelWidth == 320)
        #expect(decoded.pixelHeight == 200)
        #expect(decoded.scaleFactor == 2.0)
    }

    @Test("Extensionless and .pic_hd IM cache files decode via magic-byte sniffing, plus HTML data-URI and RTFD")
    func imCacheSniffingHTMLAndRTFD() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("furlr-im-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img = try makeSolidImage(width: 140, height: 80, red: 0.4, green: 0.2, blue: 0.85)
        let pngData = try #require(ClipboardWriter.pngData(for: img, pointSize: CGSize(width: 70, height: 40)))

        // 1. `.pic_hd` file with real PNG magic bytes
        let picURL = tempDir.appendingPathComponent("wechat_9876.pic_hd")
        try pngData.write(to: picURL)
        #expect(!ClipboardImageReader.isDefinitelyNonImageFileURL(picURL))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([picURL as NSURL]))
        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let fromPic = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(fromPic.pixelWidth == 140)
        #expect(fromPic.pixelHeight == 80)

        // 2. HTML <img src="data:image/png;base64,..."> payload
        let html = #"<meta charset="utf-8"><img src="data:image/png;base64,\#(pngData.base64EncodedString())">"#
        pasteboard.clearContents()
        pasteboard.setString(html, forType: .html)
        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let fromHTML = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(fromHTML.pixelWidth == 140)
        #expect(fromHTML.pixelHeight == 80)

        // 3. RTFD embedded image attachment
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = "chat.png"
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        let rich = NSAttributedString(attachment: attachment)
        let rtfdData = try #require(rich.rtfd(from: NSRange(location: 0, length: rich.length), documentAttributes: [:]))
        pasteboard.clearContents()
        pasteboard.setData(rtfdData, forType: .rtfd)
        #expect(ClipboardImageReader.hasImage(in: pasteboard))
        let fromRTFD = try #require(ClipboardImageReader.readImage(from: pasteboard))
        #expect(fromRTFD.pixelWidth == 140)
        #expect(fromRTFD.pixelHeight == 80)
    }

    @Test("CaptureSessionCoordinator opens clipboard image for annotation and pin, and Pin triggers editor callback")
    func coordinatorClipboardAnnotationAndPinFlow() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registry = FeatureRegistry(defaults: defaults)
        let hotkeyManager = HotkeyManager(spec: registry.hotkeySpec)
        let coordinator = CaptureSessionCoordinator(registry: registry, hotkeyManager: hotkeyManager)
        let pinManager = PinOverlayManager()
        defer {
            coordinator.tearDownAllTransientWindows()
            pinManager.closeAll()
            FeedbackToastHUD.shared.dismissImmediately()
        }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // Empty pasteboard fails gracefully
        #expect(!coordinator.openClipboardImageForAnnotation(from: pasteboard))
        #expect(coordinator.activeImageEditorWindow == nil)
        #expect(!coordinator.pinClipboardImage(from: pasteboard, pinManager: pinManager))
        #expect(pinManager.activePins.isEmpty)

        // Populate image in pasteboard
        let img = try makeSolidImage(width: 200, height: 140)
        #expect(ClipboardWriter.writeImage(img, pointSize: CGSize(width: 100, height: 70), to: pasteboard))

        // Open for annotation
        #expect(coordinator.openClipboardImageForAnnotation(from: pasteboard))
        let editor = try #require(coordinator.activeImageEditorWindow)
        #expect(editor.sourceKind == .clipboardImage(filename: nil))
        #expect(LongImageEditorWindow.disabledActionPlugins(for: .clipboardImage(filename: nil)) == [.livePin])
        #expect(LongImageEditorWindow.disabledActionPlugins(for: .pinnedImage) == [.livePin])
        #expect(LongImageEditorWindow.disabledActionPlugins(for: .longScreenshot) == [.pin, .livePin])

        editor.closeAndRelease()
        #expect(coordinator.activeImageEditorWindow == nil)

        // Pin directly from clipboard and verify Pin -> Editor callback
        var receivedOpenInEditor = false
        pinManager.onOpenInEditor = { image, logicalSize, scale in
            receivedOpenInEditor = true
            _ = coordinator.openImageForAnnotation(
                image,
                logicalSize: logicalSize,
                scaleFactor: scale,
                sourceKind: .pinnedImage
            )
        }

        #expect(coordinator.pinClipboardImage(from: pasteboard, pinManager: pinManager))
        #expect(pinManager.activePins.count == 1)
        pinManager.activePins.first?.openInEditor()
        #expect(receivedOpenInEditor)
        #expect(coordinator.activeImageEditorWindow?.sourceKind == .pinnedImage)
    }

    @Test("FeatureRegistry persists optional clipboard hotkeys and HotkeyManager manages multi-hotkey lifecycle")
    func clipboardHotkeysPersistenceAndLifecycle() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let annotateSpec = HotkeySpec(keyCode: UInt32(kVK_ANSI_E), carbonModifiers: UInt32(controlKey | shiftKey))
        let pinSpec = HotkeySpec(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(controlKey | shiftKey))

        let writer = FeatureRegistry(defaults: defaults)
        #expect(writer.annotateClipboardHotkeySpec == nil)
        #expect(writer.pinClipboardHotkeySpec == nil)

        writer.annotateClipboardHotkeySpec = annotateSpec
        writer.pinClipboardHotkeySpec = pinSpec

        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.annotateClipboardHotkeySpec == annotateSpec)
        #expect(reader.pinClipboardHotkeySpec == pinSpec)

        let manager = HotkeyManager(
            spec: reader.hotkeySpec,
            annotateClipboardSpec: reader.annotateClipboardHotkeySpec,
            pinClipboardSpec: reader.pinClipboardHotkeySpec
        )
        defer { manager.stop() }
        manager.start()

        #expect(manager.isRegistered)
        #expect(manager.isAnnotateClipboardRegistered)
        #expect(manager.isPinClipboardRegistered)

        manager.setSuspended(true, reason: .userPaused)
        #expect(!manager.isRegistered)
        #expect(!manager.isAnnotateClipboardRegistered)
        #expect(!manager.isPinClipboardRegistered)

        manager.setSuspended(false, reason: .userPaused)
        #expect(manager.isRegistered)
        #expect(manager.isAnnotateClipboardRegistered)
        #expect(manager.isPinClipboardRegistered)

        // Clearing optional hotkeys persists nil cleanly
        reader.annotateClipboardHotkeySpec = nil
        reader.pinClipboardHotkeySpec = nil
        manager.updateAnnotateClipboardSpec(nil)
        manager.updatePinClipboardSpec(nil)
        #expect(!manager.isAnnotateClipboardRegistered)
        #expect(!manager.isPinClipboardRegistered)

        let clearedReader = FeatureRegistry(defaults: defaults)
        #expect(clearedReader.annotateClipboardHotkeySpec == nil)
        #expect(clearedReader.pinClipboardHotkeySpec == nil)
    }

    @Test("Workbench pastes clipboard images cleanly via pasteClipboardImage")
    func workbenchPasteClipboardImage() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registry = FeatureRegistry(defaults: defaults)
        let hotkeyManager = HotkeyManager(spec: registry.hotkeySpec)
        let store = WorkbenchStore()
        let controller = WorkbenchWindowController(store: store, registry: registry, hotkeyManager: hotkeyManager)
        defer {
            controller.tearDownAndClear()
            FeedbackToastHUD.shared.dismissImmediately()
        }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        #expect(!controller.pasteClipboardImage(from: pasteboard))
        #expect(store.items.isEmpty)

        let img = try makeSolidImage(width: 220, height: 110)
        #expect(ClipboardWriter.writeImage(img, pointSize: CGSize(width: 110, height: 55), to: pasteboard))

        #expect(controller.pasteClipboardImage(from: pasteboard))
        #expect(store.items.count == 1)
        #expect(store.items[0].pixelWidth == 220)
        #expect(store.items[0].pixelHeight == 110)
        #expect(store.items[0].scaleFactor == 2.0)
        #expect(store.items[0].logicalSize == CGSize(width: 110, height: 55))
    }

    @Test("LongImageEditorWindow geometry metrics guarantee full toolbar visibility and exact horizontal centering")
    func editorWindowGeometryMetricsAndToolbarCentering() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 820)
        let fullToolbar = CGSize(width: 661, height: 38)

        // Small clipboard image with full toolbar still opens roomy enough with ample margins
        let smallMetrics = LongImageEditorWindow.preferredWindowMetrics(
            logicalImageSize: CGSize(width: 180, height: 120),
            toolbarSize: fullToolbar,
            screenVisibleFrame: screen,
            titleBarHeight: 32
        )
        #expect(smallMetrics.minContentSize.width >= fullToolbar.width + 48)
        #expect(smallMetrics.initialContentSize.width >= fullToolbar.width + 80)
        #expect(smallMetrics.initialContentSize.width >= 760)
        #expect(smallMetrics.initialContentSize.height >= 540)
        #expect(smallMetrics.bottomDockHeight >= 64)

        let centeredFrame = LongImageEditorWindow.toolbarFrame(
            for: fullToolbar,
            in: CGRect(origin: .zero, size: smallMetrics.initialContentSize),
            bottomDockHeight: smallMetrics.bottomDockHeight
        )
        #expect(centeredFrame.minX >= 24)
        #expect(centeredFrame.maxX <= smallMetrics.initialContentSize.width - 24)
        #expect(abs(centeredFrame.midX - smallMetrics.initialContentSize.width / 2.0) <= 1.0)
        #expect(centeredFrame.minY >= 12)
        #expect(centeredFrame.maxY <= smallMetrics.bottomDockHeight)

        // Oversized image clamps cleanly within visible screen bounds while respecting minContentSize
        let hugeMetrics = LongImageEditorWindow.preferredWindowMetrics(
            logicalImageSize: CGSize(width: 2400, height: 1800),
            toolbarSize: fullToolbar,
            screenVisibleFrame: screen,
            titleBarHeight: 32
        )
        #expect(hugeMetrics.initialContentSize.width <= screen.width - 24)
        #expect(hugeMetrics.initialContentSize.height <= screen.height - 32 - 24)
        #expect(hugeMetrics.initialContentSize.width >= hugeMetrics.minContentSize.width)
        #expect(hugeMetrics.initialContentSize.height >= hugeMetrics.minContentSize.height)
    }

    @Test("Clipboard annotation window fits full toolbar without clipping and stays horizontally centered across resizes and feature toggles")
    func clipboardEditorWindowFullToolbarSizingResizeAndSync() throws {
        _ = NSApplication.shared
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registry = FeatureRegistry(defaults: defaults)
        registry.enableAllFeatures()
        let hotkeyManager = HotkeyManager(spec: registry.hotkeySpec)

        let smallImage = try makeSolidImage(width: 200, height: 140)
        let editor = LongImageEditorWindow(
            stitchedImage: smallImage,
            scaleFactor: 2.0,
            registry: registry,
            hotkeyManager: hotkeyManager,
            sourceKind: .clipboardImage(filename: "snippet.png"),
            onFinished: {}
        )
        defer {
            editor.closeAndRelease()
            FeedbackToastHUD.shared.dismissImmediately()
        }

        let contentBounds = try #require(editor.contentView?.bounds)
        let initialToolbar = try #require(editor.toolbarFrameInContentView)
        let scrollFrame = editor.scrollViewFrameInContentView

        // Full toolbar (all plugins enabled) switches to compact two-row dock, never clips, and stays centered
        #expect(initialToolbar.width > 340 && initialToolbar.width <= 460)
        #expect(initialToolbar.height >= 64)
        #expect(contentBounds.width >= initialToolbar.width + 48)
        #expect(editor.contentMinSize.width >= initialToolbar.width + 48)
        #expect(initialToolbar.minX >= 24)
        #expect(initialToolbar.maxX <= contentBounds.width - 24)
        #expect(abs(initialToolbar.midX - contentBounds.midX) <= 1.0)
        #expect(initialToolbar.minY >= 12)
        #expect(initialToolbar.maxY <= scrollFrame.minY)

        // Resize window wider: toolbar must re-center strictly in the new bounds
        editor.setContentSize(NSSize(width: max(contentBounds.width + 240, 1020), height: 680))
        editor.layoutIfNeeded()
        let widenedBounds = try #require(editor.contentView?.bounds)
        let widenedToolbar = try #require(editor.toolbarFrameInContentView)
        #expect(abs(widenedToolbar.midX - widenedBounds.midX) <= 1.0)
        #expect(widenedToolbar.minX > initialToolbar.minX)

        // Resize down to contentMinSize: toolbar remains completely visible and centered
        editor.setContentSize(editor.contentMinSize)
        editor.layoutIfNeeded()
        let minBounds = try #require(editor.contentView?.bounds)
        let minToolbar = try #require(editor.toolbarFrameInContentView)
        #expect(minToolbar.minX >= 20)
        #expect(minToolbar.maxX <= minBounds.width - 20)
        #expect(abs(minToolbar.midX - minBounds.midX) <= 1.0)

        // Start in pure selection mode, shrink window to smaller min width, then enable all plugins mid-session:
        // syncWithRegistry() must auto-expand the window so the widened toolbar is neither truncated nor off-center.
        registry.applyPureSelectionPreset()
        editor.syncWithRegistry()
        let pureToolbar = try #require(editor.toolbarFrameInContentView)
        #expect(pureToolbar.width < initialToolbar.width)
        editor.setContentSize(editor.contentMinSize)
        editor.layoutIfNeeded()

        registry.enableAllFeatures()
        editor.syncWithRegistry()
        editor.layoutIfNeeded()
        let expandedBounds = try #require(editor.contentView?.bounds)
        let expandedToolbar = try #require(editor.toolbarFrameInContentView)
        #expect(expandedBounds.width >= expandedToolbar.width + 48)
        #expect(expandedToolbar.minX >= 20)
        #expect(expandedToolbar.maxX <= expandedBounds.width - 20)
        #expect(abs(expandedToolbar.midX - expandedBounds.midX) <= 1.0)
    }
}
