import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import FurlrCore

@Suite("Code Audit Regression Tests (P0/P1/P2 Fixes)")
struct AuditRegressionTests {
    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(CompositeRenderer.makeBitmapContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpaceCreateDeviceRGB()
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.92, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test("Tiny highlightRect (< 6pt) clamps corner radius safely without CoreGraphics trap")
    @MainActor
    func tinyHighlightRectNoCrash() throws {
        let base = try makeSolidImage(width: 100, height: 100)
        let tinyHighlight = AnnotationItem(kind: .highlightRect(
            rect: CGRect(x: 10, y: 10, width: 2, height: 3),
            color: .yellow
        ))
        let rendered = CompositeRenderer.renderFullImage(
            source: base,
            logicalSize: CGSize(width: 50, height: 50),
            items: [tinyHighlight]
        )
        #expect(rendered != nil)
    }

    @Test("OCRBarcodePlugin reading-order sort obeys strict weak ordering on dense overlapping rows")
    func ocrStrictWeakOrdering() {
        // Adversarial triplet that violated transitivity under a naive comparator: A(y=0.50, x=0.80), B(y=0.48, x=0.50), C(y=0.46, x=0.10)
        let input = [
            RecognizedTextLine(text: "A", normalizedBoundingBox: CGRect(x: 0.80, y: 0.49, width: 0.1, height: 0.02)),
            RecognizedTextLine(text: "B", normalizedBoundingBox: CGRect(x: 0.50, y: 0.47, width: 0.1, height: 0.02)),
            RecognizedTextLine(text: "C", normalizedBoundingBox: CGRect(x: 0.10, y: 0.45, width: 0.1, height: 0.02)),
            RecognizedTextLine(text: "TopLeft", normalizedBoundingBox: CGRect(x: 0.05, y: 0.80, width: 0.2, height: 0.03)),
            RecognizedTextLine(text: "TopRight", normalizedBoundingBox: CGRect(x: 0.65, y: 0.81, width: 0.2, height: 0.03))
        ]
        let ordered = OCRBarcodePlugin.orderLinesInReadingOrder(input)
        #expect(ordered.count == 5)
        #expect(ordered[0].text == "TopLeft")
        #expect(ordered[1].text == "TopRight")
    }

    @Test("ScrollStitcher rejects ultra-narrow frames (< 8px) safely without out-of-bounds access")
    func scrollStitcherNarrowGuard() throws {
        let narrow = try makeSolidImage(width: 4, height: 40)
        let stitcher = ScrollStitcher()
        let update = stitcher.appendFrame(narrow)
        #expect(!update.accepted)
        #expect(stitcher.totalPixelHeight == 0)
    }

    @Test("PixelInspectorEngine records accurate patchOrigin near display corner edges")
    func pixelInspectorEdgePatchOrigin() throws {
        let img = try makeSolidImage(width: 60, height: 60)
        let engine = try #require(PixelInspectorEngine(image: img))
        // Inspect very top-left pixel (viewPoint x=0, y=viewHeight)
        let snap = try #require(engine.inspect(
            viewPoint: CGPoint(x: 0, y: 30),
            viewSize: CGSize(width: 30, height: 30),
            scaleFactor: 2.0,
            loupeRadius: 6
        ))
        #expect(snap.pixelX == 0)
        #expect(snap.pixelY == 0)
        #expect(snap.patchOriginX == 0)
        #expect(snap.patchOriginY == 0)
    }

    @Test("LazyMosaicCache caches independently per pixelScale without losing laziness")
    @MainActor
    func lazyMosaicCachePerScale() throws {
        let base = try makeSolidImage(width: 120, height: 120)
        let cache = LazyMosaicCache()
        let m1 = AnnotationItem(kind: .mosaic(rect: CGRect(x: 5, y: 5, width: 20, height: 20), pixelScale: 8))
        let m2 = AnnotationItem(kind: .mosaic(rect: CGRect(x: 30, y: 30, width: 20, height: 20), pixelScale: 16))

        _ = try #require(CompositeRenderer.renderFullImage(
            source: base,
            logicalSize: CGSize(width: 60, height: 60),
            items: [m1, m2],
            mosaicCache: cache
        ))
        #expect(cache.generationCount == 2)

        // Repeating same scales hits cache with 0 new generations
        _ = try #require(CompositeRenderer.renderFullImage(
            source: base,
            logicalSize: CGSize(width: 60, height: 60),
            items: [m1, m2],
            mosaicCache: cache
        ))
        #expect(cache.generationCount == 2)
    }

    @Test("HotkeyManager registers via EventDispatcherTarget and clears window-focus suspensions safely")
    @MainActor
    func hotkeyManagerRegistrationAndFocusRecovery() {
        let ctrlZ = HotkeySpec(keyCode: 6, carbonModifiers: 4096) // ⌃Z (kVK_ANSI_Z + controlKey)
        let optA = HotkeySpec(keyCode: 0, carbonModifiers: 2048) // ⌥A
        #expect(optA.isOptionOnly)
        #expect(HotkeySpec.defaultCapture == ctrlZ)
        #expect(HotkeySpec.defaultCapture.displayString == "⌃Z")
        #expect(!HotkeySpec.defaultCapture.isOptionOnly)
        #expect(!HotkeySpec.selectAllConflictSpec.isOptionOnly)

        let manager = HotkeyManager(spec: ctrlZ)
        defer { manager.stop() }
        manager.start()
        #expect(manager.isRegistered)
        #expect(manager.lastRegistrationStatus == 0)

        // Focus-scoped suspensions (settings/editor/recording/textInput) clear automatically on resign active
        manager.setSuspended(true, reason: .settingsWindowActive)
        manager.setSuspended(true, reason: .recordingShortcut)
        #expect(!manager.isRegistered)

        manager.clearWindowFocusSuspensions()
        #expect(manager.suspendReasons.isEmpty)
        #expect(manager.isRegistered)

        // Explicit user pause is preserved across focus changes
        manager.setSuspended(true, reason: .userPaused)
        manager.setSuspended(true, reason: .editorWindowActive)
        manager.clearWindowFocusSuspensions()
        #expect(manager.isUserPaused)
        #expect(!manager.suspendReasons.contains(.editorWindowActive))
        #expect(!manager.isRegistered)

        manager.setSuspended(false, reason: .userPaused)
        #expect(manager.isRegistered)
    }

    @Test("FeatureRegistry persists backdropPreset cleanly")
    @MainActor
    func backdropPresetPersistence() {
        let suiteName = "com.furlr.backdrop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = FeatureRegistry(defaults: defaults)
        writer.backdropPreset = .slateGraphite

        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.backdropPreset == .slateGraphite)
    }

    @Test("SelectionView exits creating mode before firing onSelectionCommitted so toolbar appears immediately")
    @MainActor
    func toolbarVisibleImmediatelyOnSelectionCommit() throws {
        let view = SelectionView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        var committedRect: CGRect?
        var wasCreatingDuringCommit = true

        view.onSelectionCommitted = { rect in
            committedRect = rect
            wasCreatingDuringCommit = view.isCreatingSelection
        }

        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: CGPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let dragEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: CGPoint(x: 340, y: 280),
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: CGPoint(x: 340, y: 280),
            modifierFlags: [],
            timestamp: 0.1,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))

        view.mouseDown(with: downEvent)
        #expect(view.isCreatingSelection)
        view.mouseDragged(with: dragEvent)
        #expect(view.isCreatingSelection)
        view.mouseUp(with: upEvent)

        #expect(!view.isCreatingSelection)
        #expect(committedRect == CGRect(x: 100, y: 100, width: 240, height: 180))
        #expect(!wasCreatingDuringCommit)
    }

    @Test("ToolbarTooltipGeometry centers above toolbar, flips below near top edge, and clamps horizontally")
    func toolbarTooltipPlacement() {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let tipSize = CGSize(width: 140, height: 26)

        // Normal mid-screen toolbar -> tooltip sits above toolbar centered on button anchor
        let midToolbar = CGRect(x: 400, y: 300, width: 320, height: 38)
        let above = ToolbarTooltipGeometry.tooltipFrame(
            anchorMidXInToolbar: 160,
            toolbarFrame: midToolbar,
            tooltipSize: tipSize,
            in: bounds
        )
        #expect(above.minY > midToolbar.maxY)
        #expect(abs(above.midX - (midToolbar.minX + 160)) <= 1)

        // Near top edge -> flips below toolbar
        let topToolbar = CGRect(x: 400, y: 752, width: 320, height: 38)
        let below = ToolbarTooltipGeometry.tooltipFrame(
            anchorMidXInToolbar: 160,
            toolbarFrame: topToolbar,
            tooltipSize: tipSize,
            in: bounds
        )
        #expect(below.maxY < topToolbar.minY)

        // Left-edge button -> clamps inside bounds
        let leftToolbar = CGRect(x: 12, y: 300, width: 320, height: 38)
        let clamped = ToolbarTooltipGeometry.tooltipFrame(
            anchorMidXInToolbar: 16,
            toolbarFrame: leftToolbar,
            tooltipSize: tipSize,
            in: bounds
        )
        #expect(bounds.contains(clamped))
    }

    @Test("ToolCursorFactory produces dedicated mosaic and counter cursors")
    @MainActor
    func customToolCursors() {
        _ = NSApplication.shared
        let mosaic = ToolCursorFactory.cursor(for: .feature(.mosaic))
        let counter = ToolCursorFactory.cursor(for: .feature(.counter))
        let text = ToolCursorFactory.cursor(for: .feature(.text))

        let mosaicNotArrow = (mosaic !== NSCursor.arrow)
        let mosaicNotCrosshair = (mosaic !== NSCursor.crosshair)
        let counterNotArrow = (counter !== NSCursor.arrow)
        #expect(mosaicNotArrow)
        #expect(mosaicNotCrosshair)
        #expect(counterNotArrow)
        #expect(text == NSCursor.iBeam)
    }

    @Test("Counter mode supports direct dragging of existing badges and undo/delete auto-renumbering")
    @MainActor
    func counterDirectDragAndUndo() {
        let canvas = AnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        canvas.clipRect = CGRect(x: 20, y: 20, width: 460, height: 360)
        canvas.activeTool = .feature(.counter)

        // Place badge #1 at (100, 100)
        #expect(canvas.handleMouseDown(at: CGPoint(x: 100, y: 100), clickCount: 1, modifiers: []))
        #expect(canvas.handleMouseUp())
        #expect(canvas.document.items.count == 1)

        // Click on existing badge #1 while STILL in counter mode -> drags instead of creating #2!
        #expect(canvas.handleMouseDown(at: CGPoint(x: 102, y: 101), clickCount: 1, modifiers: []))
        #expect(canvas.handleMouseDragged(to: CGPoint(x: 220, y: 180), modifiers: []))
        #expect(canvas.handleMouseUp())

        #expect(canvas.document.items.count == 1)
        if case .counter(let movedCenter, let number, _, _) = canvas.document.items[0].kind {
            #expect(number == 1)
            #expect(abs(movedCenter.x - 218) <= 2)
            #expect(abs(movedCenter.y - 179) <= 2)
        } else {
            Issue.record("Expected dragged counter badge")
        }

        // Undo drag restores original position; second undo removes badge #1
        #expect(canvas.document.undo())
        if case .counter(let restoredCenter, _, _, _) = canvas.document.items[0].kind {
            #expect(abs(restoredCenter.x - 100) <= 1)
        }
        #expect(canvas.document.undo())
        #expect(canvas.document.items.isEmpty)
    }

    @Test("PinOverlayWindow defaultTopRightFrame docks to top-right and cascades multiple pins")
    @MainActor
    func pinDefaultTopRightPlacement() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let first = PinOverlayWindow.defaultTopRightFrame(
            for: CGSize(width: 300, height: 200),
            within: visible,
            existingPinCount: 0
        )
        #expect(visible.contains(first))
        #expect(first.maxX == visible.maxX - 18)
        #expect(first.maxY == visible.maxY - 18)
        #expect(first.height == 200 + PinOverlayWindow.headerHeight)

        let second = PinOverlayWindow.defaultTopRightFrame(
            for: CGSize(width: 300, height: 200),
            within: visible,
            existingPinCount: 1
        )
        #expect(second.minX < first.minX)
        #expect(second.minY < first.minY)
    }

    @Test("Text tool auto-spawns draggable editor inside selection and removeActiveTextEditor deletes cleanly")
    @MainActor
    func textAutoSpawnAndRemoval() {
        let canvas = AnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        canvas.clipRect = CGRect(x: 50, y: 50, width: 400, height: 260)
        canvas.activeTool = .feature(.text)

        // Auto-spawn on selecting Text tool -> placeholder shows while empty, vanishes immediately on input
        canvas.spawnDefaultTextEditorInSelection()
        #expect(canvas.isEditingText)
        #expect(canvas.activeTextEditorShowsPlaceholder)

        canvas.activeTextEditorString = "测试标注"
        #expect(!canvas.activeTextEditorShowsPlaceholder)

        canvas.activeTextEditorString = ""
        #expect(canvas.activeTextEditorShowsPlaceholder)

        // Removing unsaved editor clears editing state without leaving orphan items
        canvas.removeActiveTextEditor()
        #expect(!canvas.isEditingText)
        #expect(canvas.document.items.isEmpty)

        // Re-editing an existing committed text item and clicking remove deletes it from document (with Undo)
        let existing = AnnotationItem(kind: .text(origin: CGPoint(x: 120, y: 120), text: "测试描述", fontSize: 16, color: .red))
        canvas.document.append(existing)
        #expect(canvas.handleMouseDown(at: CGPoint(x: 140, y: 130), clickCount: 1, modifiers: []))
        #expect(canvas.isEditingText)
        canvas.removeActiveTextEditor()
        #expect(!canvas.isEditingText)
        #expect(canvas.document.items.isEmpty)

        // Undo restores the removed text annotation
        #expect(canvas.document.undo())
        #expect(canvas.document.items.count == 1)
    }

    @Test("PinOverlayWindow clampedFrame allows at most half width/height truncation on all 4 screen edges")
    @MainActor
    func pinHalfEdgeTruncationClamp() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 300, height: 200)

        // Attempt to drag completely off left, right, bottom, top edges
        let offLeft = PinOverlayWindow.clampedFrame(CGRect(origin: CGPoint(x: -500, y: 300), size: size), within: [primary])
        #expect(offLeft.minX == -150) // max 50% of 300pt clipped
        #expect(offLeft.minY == 300)

        let offRight = PinOverlayWindow.clampedFrame(CGRect(origin: CGPoint(x: 2000, y: 300), size: size), within: [primary])
        #expect(offRight.minX == 1290.0) // 1440 - 150 -> right half clipped at 1440

        let offBottom = PinOverlayWindow.clampedFrame(CGRect(origin: CGPoint(x: 400, y: -400), size: size), within: [primary])
        #expect(offBottom.minY == -100.0) // max 50% of 200pt clipped

        let offTop = PinOverlayWindow.clampedFrame(CGRect(origin: CGPoint(x: 400, y: 1200), size: size), within: [primary])
        #expect(offTop.minY == 800.0) // 900 - 100 -> top half clipped at 900

        // Multi-display union extends allowable range across secondary screen
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let acrossRight = PinOverlayWindow.clampedFrame(
            CGRect(origin: CGPoint(x: 4000, y: 500), size: size),
            within: [primary, secondary]
        )
        #expect(acrossRight.minX == 3210.0) // (1440 + 1920) - 150
    }

    @Test("FeedbackToastHUD computeOrigin centers inside selection anchorRect and docks prominently at top-center")
    @MainActor
    func feedbackToastSelectionAnchorPlacement() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let toastSize = CGSize(width: 240, height: 48)
        let selection = CGRect(x: 100, y: 400, width: 400, height: 300) // mid = (300, 550)

        let anchored = FeedbackToastHUD.computeOrigin(toastSize: toastSize, in: screen, anchorRect: selection)
        #expect(abs((anchored.x + toastSize.width / 2) - selection.midX) <= 1)
        #expect(abs((anchored.y + toastSize.height / 2) - selection.midY) <= 1)

        // Tiny selection right at left edge clamps cleanly inside screen bounds
        let edgeSel = CGRect(x: 0, y: 10, width: 40, height: 30)
        let edgeAnchored = FeedbackToastHUD.computeOrigin(toastSize: toastSize, in: screen, anchorRect: edgeSel)
        #expect(edgeAnchored.x >= screen.minX + 12)
        #expect(edgeAnchored.y >= screen.minY + 12)

        // Fallback when anchorRect is nil docks prominently at top-center below menu bar
        let fallback = FeedbackToastHUD.computeOrigin(toastSize: toastSize, in: screen, anchorRect: nil)
        #expect(abs((fallback.x + toastSize.width / 2) - screen.midX) <= 1)
        #expect(fallback.y == screen.maxY - FeedbackToastHUD.topScreenInset - toastSize.height)
    }

    @Test("FeedbackToastTone infers success, info, warning, and error cleanly from symbol and message")
    func feedbackToastToneInference() {
        #expect(FeedbackToastTone.infer(symbol: "checkmark.circle.fill", message: "已复制到剪贴板") == .success)
        #expect(FeedbackToastTone.infer(symbol: "checkmark.circle.fill", message: "已保存 PNG 文件") == .success)
        #expect(FeedbackToastTone.infer(symbol: "tablecells", message: "已提取 3×4 表格并复制") == .success)
        #expect(FeedbackToastTone.infer(symbol: "eye.slash", message: "正在扫描选区内的敏感信息…") == .info)
        #expect(FeedbackToastTone.infer(symbol: "info.circle.fill", message: "未在选区内识别到敏感信息") == .info)
        #expect(FeedbackToastTone.infer(symbol: "doc.on.clipboard", message: "剪贴板中没有可用图片") == .info)
        #expect(FeedbackToastTone.infer(symbol: "exclamationmark.triangle", message: "快捷键 ⌃Z 与已有热键冲突") == .warning)
        #expect(FeedbackToastTone.infer(symbol: "exclamationmark.circle", message: "未识别到主体") == .warning)
        #expect(FeedbackToastTone.infer(symbol: "exclamationmark.triangle", message: "识别失败：超时") == .error)
    }

    @Test("FeedbackToastHUD sizes tightly for short messages, caps long messages, and cleans up on dismiss")
    @MainActor
    func feedbackToastLayoutAndSizing() throws {
        _ = NSApplication.shared
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hud = FeedbackToastHUD()
        defer { hud.dismissImmediately() }

        hud.show(message: "已复制到剪贴板", onScreen: screen)
        let shortFrame = try #require(hud.activePanelFrame)
        // Compact capsule (~170-260pt) + 56pt horizontal shadow inset -> well below 400pt
        #expect(shortFrame.width >= 200 && shortFrame.width <= 380)
        #expect(shortFrame.height >= 90 && shortFrame.height <= 130)

        hud.show(
            message: "已识别 128 字并复制",
            symbol: "doc.text.viewfinder",
            onScreen: screen,
            actionTitle: "查看全文",
            onAction: {}
        )
        let actionFrame = try #require(hud.activePanelFrame)
        #expect(actionFrame.width > shortFrame.width)

        hud.show(
            message: "这是一条非常长的错误提示信息用于验证顶部灵动悬浮胶囊在超长文本下会自动换行并严格限制最大宽度不会撑破屏幕边界",
            symbol: "exclamationmark.triangle",
            onScreen: screen
        )
        let longFrame = try #require(hud.activePanelFrame)
        // 520pt max capsule width + 56pt horizontal shadow inset = 576pt upper bound
        #expect(longFrame.width <= 584)

        hud.dismissImmediately()
        #expect(hud.activePanelFrame == nil)
    }

    @Test("Counter hover shows openHand/pointingHand cursors, clicking top-right close deletes & renumbers, and Undo restores")
    @MainActor
    func counterHoverCursorAndCloseButtonRenumbering() throws {
        _ = NSApplication.shared
        let selectionView = SelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let canvas = AnnotationCanvasView(frame: selectionView.bounds)
        selectionView.annotationCanvas = canvas
        selectionView.selectionRect = CGRect(x: 40, y: 40, width: 500, height: 320)
        selectionView.toolbarFrameProvider = { CGRect(x: 100, y: 4, width: 260, height: 32) }

        // Mosaic tool inside selection uses checkerboard cursor; over toolbar uses arrow
        selectionView.activeTool = .feature(.mosaic)
        let mosaicCursor = try #require(selectionView.desiredCursor(at: CGPoint(x: 200, y: 200)))
        let isMosaicIdentity = (mosaicCursor === ToolCursorFactory.mosaicCursor())
        #expect(isMosaicIdentity)
        let toolbarCursor = try #require(selectionView.desiredCursor(at: CGPoint(x: 150, y: 16)))
        #expect(toolbarCursor == NSCursor.arrow)

        // Place 3 counters at (100, 200), (200, 200), (300, 200)
        selectionView.activeTool = .feature(.counter)
        for x in [100.0, 200.0, 300.0] {
            #expect(canvas.handleMouseDown(at: CGPoint(x: x, y: 200), clickCount: 1, modifiers: []))
            #expect(canvas.handleMouseUp())
        }
        #expect(canvas.document.items.count == 3)

        // Hover over counter #2 center AND upper-right inner quadrant -> stays openHand without overlapping close button
        let secondID = canvas.document.items[1].id
        canvas.handleMouseMoved(to: CGPoint(x: 200, y: 200))
        #expect(canvas.hoveredCounterID == secondID)
        #expect(!canvas.isHoveringCounterCloseButton)
        let bodyCursor = try #require(selectionView.desiredCursor(at: CGPoint(x: 200, y: 200)))
        #expect(bodyCursor == NSCursor.openHand)

        let upperRightInner = CGPoint(x: 208, y: 208)
        canvas.handleMouseMoved(to: upperRightInner)
        #expect(canvas.hoveredCounterID == secondID)
        #expect(!canvas.isHoveringCounterCloseButton)
        let innerCursor = try #require(selectionView.desiredCursor(at: upperRightInner))
        #expect(innerCursor == NSCursor.openHand)

        // Move to counter #2 separated top-right close (`×`) button -> cleanly switches to pointingHand cursor
        let closeCenter = AnnotationItem.counterCloseButtonCenter(
            for: CGPoint(x: 200, y: 200),
            radius: AnnotationItem.defaultCounterRadius
        )
        canvas.handleMouseMoved(to: closeCenter)
        #expect(canvas.hoveredCounterID == secondID)
        #expect(canvas.isHoveringCounterCloseButton)
        let closeCursor = try #require(selectionView.desiredCursor(at: closeCenter))
        #expect(closeCursor == NSCursor.pointingHand)

        // Click top-right close button -> deletes #2 and renumbers remaining counters to [1, 2]
        #expect(canvas.handleMouseDown(at: closeCenter, clickCount: 1, modifiers: []))
        #expect(canvas.document.items.count == 2)
        let remainingNumbers: [Int] = canvas.document.items.compactMap {
            if case .counter(_, let n, _, _) = $0.kind { return n }
            return nil
        }
        #expect(remainingNumbers == [1, 2])

        // Hotkey Undo (`⌘Z`) restores all 3 counters cleanly
        #expect(canvas.document.undo())
        #expect(canvas.document.items.count == 3)
    }

    @Test("SelectionOverlayWindow unhandled keyDown never recurses or crashes")
    @MainActor
    func selectionOverlayUnhandledKeyNoRecursionCrash() throws {
        _ = NSApplication.shared
        let image = try makeSolidImage(width: 400, height: 300)
        let display = CapturedDisplay(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 200, height: 150),
            scaleFactor: 2.0,
            image: image
        )
        let overlay = SelectionOverlayWindow(display: display)
        defer { overlay.teardown() }

        let unhandledKey = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: overlay.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))

        // Case 1: SelectionView is first responder
        overlay.makeFirstResponder(overlay.selectionView)
        overlay.selectionView.keyDown(with: unhandledKey)
        overlay.keyDown(with: unhandledKey)

        // Case 2: Window itself is first responder (forwarding path)
        overlay.makeFirstResponder(overlay)
        overlay.keyDown(with: unhandledKey)

        #expect(overlay.selectionView.handleKeyDown(unhandledKey) == false)
    }

    @Test("Selection box requires 1s hover unlock to drag, allows resize handles before annotations, and locks completely once annotated")
    @MainActor
    func selectionHoverDragAndPostAnnotationLock() throws {
        _ = NSApplication.shared
        let view = SelectionView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let canvas = AnnotationCanvasView(frame: view.bounds)
        view.annotationCanvas = canvas
        let initialRect = CGRect(x: 100, y: 100, width: 240, height: 180)
        view.selectionRect = initialRect
        view.activeTool = .pointer

        func makeMouse(_ type: NSEvent.EventType, at pt: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type,
                location: pt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
        }

        // 1. Before 1-second hover unlock: dragging inside selection interior does NOT move or wipe selection
        #expect(!view.isSelectionDragUnlocked)
        #expect(view.desiredCursor(at: CGPoint(x: 200, y: 180)) == NSCursor.arrow)
        view.mouseDown(with: try makeMouse(.leftMouseDown, at: CGPoint(x: 200, y: 180)))
        view.mouseDragged(with: try makeMouse(.leftMouseDragged, at: CGPoint(x: 260, y: 220)))
        view.mouseUp(with: try makeMouse(.leftMouseUp, at: CGPoint(x: 260, y: 220)))
        #expect(view.selectionRect == initialRect)

        // 2. Before annotations: 8 edge resize handles still work immediately
        view.mouseDown(with: try makeMouse(.leftMouseDown, at: CGPoint(x: initialRect.maxX, y: initialRect.midY)))
        view.mouseDragged(with: try makeMouse(.leftMouseDragged, at: CGPoint(x: initialRect.maxX + 40, y: initialRect.midY)))
        view.mouseUp(with: try makeMouse(.leftMouseUp, at: CGPoint(x: initialRect.maxX + 40, y: initialRect.midY)))
        let resizedRect = CGRect(x: 100, y: 100, width: 280, height: 180)
        #expect(view.selectionRect == resizedRect)

        // 3. After 1-second hover unlock: dragging selection interior moves the selection box
        view.unlockSelectionDragForTesting()
        #expect(view.isSelectionDragUnlocked)
        #expect(view.desiredCursor(at: CGPoint(x: 220, y: 180)) == NSCursor.openHand)
        view.mouseDown(with: try makeMouse(.leftMouseDown, at: CGPoint(x: 220, y: 180)))
        view.mouseDragged(with: try makeMouse(.leftMouseDragged, at: CGPoint(x: 270, y: 210)))
        view.mouseUp(with: try makeMouse(.leftMouseUp, at: CGPoint(x: 270, y: 210)))
        let movedRect = CGRect(x: 150, y: 130, width: 280, height: 180)
        #expect(view.selectionRect == movedRect)

        // 4. Once any annotation exists inside selection: moving, resizing, and arrow-nudging selection are disabled
        let rectItem = AnnotationItem(kind: .rectangle(
            rect: CGRect(x: 180, y: 160, width: 80, height: 60),
            color: .red,
            lineWidth: 3
        ))
        canvas.document.append(rectItem)
        view.invalidateSelectionDragHover()
        #expect(view.hasAnnotations)

        // Attempt to unlock drag while annotated -> refused
        view.unlockSelectionDragForTesting()
        #expect(!view.isSelectionDragUnlocked)

        // Attempt to drag right edge resize handle -> ignored, selection stays locked
        view.mouseDown(with: try makeMouse(.leftMouseDown, at: CGPoint(x: movedRect.maxX, y: movedRect.midY)))
        view.mouseDragged(with: try makeMouse(.leftMouseDragged, at: CGPoint(x: movedRect.maxX + 50, y: movedRect.midY)))
        view.mouseUp(with: try makeMouse(.leftMouseUp, at: CGPoint(x: movedRect.maxX + 50, y: movedRect.midY)))
        #expect(view.selectionRect == movedRect)

        // Attempt arrow-key nudge -> ignored while annotated
        let rightArrow = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 124
        ))
        #expect(view.handleKeyDown(rightArrow) == false)
        #expect(view.selectionRect == movedRect)

        // Clicking an existing annotation stroke still selects it for secondary editing
        view.mouseDown(with: try makeMouse(.leftMouseDown, at: CGPoint(x: 180, y: 190)))
        view.mouseUp(with: try makeMouse(.leftMouseUp, at: CGPoint(x: 180, y: 190)))
        #expect(canvas.document.selectedItemID == rectItem.id)
    }

    @Test("Toolbar Cancel/Confirm and Scroll HUD action buttons respond deterministically to HoverHitTestCoordinator")
    @MainActor
    func toolbarAndScrollHUDHoverTrackingBounds() throws {
        _ = NSApplication.shared
        HoverHitTestCoordinator.shared.tearDown()
        FloatingHoverTooltipManager.shared.tearDown()
        defer {
            FloatingHoverTooltipManager.shared.tearDown()
            HoverSaveFormatMenuManager.shared.dismissImmediately()
            HoverHitTestCoordinator.shared.tearDown()
        }

        let image = try makeSolidImage(width: 1440, height: 900)
        let display = CapturedDisplay(
            displayID: 1,
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 1.0,
            image: image
        )
        let overlay = SelectionOverlayWindow(display: display)
        defer { overlay.teardown() }
        overlay.orderFrontRegardless()
        overlay.selectionView.selectionRect = CGRect(x: 100, y: 200, width: 500, height: 300)
        let reg = FeatureRegistry(defaults: UserDefaults(suiteName: "tmp.hover.\(UUID().uuidString)")!)
        overlay.updateToolbar(
            registry: reg,
            activeTool: .pointer,
            activeColor: .red,
            activeStrokeWidth: .medium,
            activeFontSize: 16,
            activeBackdropPreset: .studioMist,
            canUndo: true,
            canRedo: true,
            activePluginFeatures: [],
            actions: FloatingToolbarActions(onSaveToFile: { _ in })
        )

        func collect(_ v: NSView) -> [HoverTrackingNSView] {
            var res: [HoverTrackingNSView] = []
            if let h = v as? HoverTrackingNSView { res.append(h) }
            for sub in v.subviews { res.append(contentsOf: collect(sub)) }
            return res
        }

        #expect(HoverHitTestCoordinator.shared.hasActiveMonitors)

        let toolbarTrackers = collect(overlay.selectionView)
        #expect(toolbarTrackers.count == 12)
        let saveTracker = try #require(toolbarTrackers.first { $0.tooltipTitle == nil && $0.onScreenRectHoverChanged != nil })
        let cancelTracker = try #require(toolbarTrackers.first { $0.tooltipTitle == "取消 (Esc)" })
        let confirmTracker = try #require(toolbarTrackers.first { ($0.tooltipTitle ?? "").contains("确定并复制") })

        for tracker in [cancelTracker, confirmTracker] {
            #expect(tracker.clipsToBounds)
            #expect(tracker.bounds == CGRect(x: 0, y: 0, width: 28, height: 28))
            #expect(tracker.visibleRect == tracker.bounds)
            #expect(tracker.trackingAreas.count == 1)
            #expect(tracker.trackingAreas[0].rect == tracker.bounds)
            #expect(!tracker.trackingAreas[0].options.contains(.inVisibleRect))
        }

        // Hover Save -> opens save format menu; immediately hover Cancel -> dismisses menu & shows Cancel tooltip
        let saveRect = try #require(saveTracker.visibleScreenRect())
        HoverHitTestCoordinator.shared.evaluate(at: CGPoint(x: saveRect.midX, y: saveRect.midY), overrideTopWindowNumber: overlay.windowNumber)
        #expect(saveTracker.isCurrentlyHovered)
        #expect(HoverSaveFormatMenuManager.shared.isMenuVisible)

        let cancelRect = try #require(cancelTracker.visibleScreenRect())
        HoverHitTestCoordinator.shared.evaluate(at: CGPoint(x: cancelRect.midX, y: cancelRect.midY), overrideTopWindowNumber: overlay.windowNumber)
        #expect(!saveTracker.isCurrentlyHovered)
        #expect(cancelTracker.isCurrentlyHovered)
        #expect(!HoverSaveFormatMenuManager.shared.isMenuVisible)
        #expect(FloatingHoverTooltipManager.shared.activeTitle == "取消 (Esc)")

        // Move to Confirm -> clears Cancel & activates Confirm hover + tooltip
        let confirmRect = try #require(confirmTracker.visibleScreenRect())
        HoverHitTestCoordinator.shared.evaluate(at: CGPoint(x: confirmRect.midX, y: confirmRect.midY), overrideTopWindowNumber: overlay.windowNumber)
        #expect(!cancelTracker.isCurrentlyHovered)
        #expect(confirmTracker.isCurrentlyHovered)
        #expect((FloatingHoverTooltipManager.shared.activeTitle ?? "").contains("确定并复制"))

        // Scroll Capture HUD: test all 3 action buttons deterministically
        let hud = ScrollCaptureHUDPanel(
            selectionGlobalFrame: CGRect(x: 100, y: 200, width: 400, height: 400),
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            includesWorkbenchSave: true,
            onCancel: {},
            onEdit: {},
            onConfirmCopy: {}
        )
        defer { hud.teardown() }
        hud.orderFrontRegardless()
        let hudTrackers = hud.contentView.map(collect) ?? []
        #expect(hudTrackers.count == 3)
        let expectedTitles = ["取消长截屏 (Esc)", "进入长图标注编辑", "确定并复制 (Return)"]
        for expected in expectedTitles {
            let tracker = try #require(hudTrackers.first { $0.tooltipTitle == expected })
            let rect = try #require(tracker.visibleScreenRect())
            HoverHitTestCoordinator.shared.evaluate(at: CGPoint(x: rect.midX, y: rect.midY), overrideTopWindowNumber: hud.windowNumber)
            #expect(tracker.isCurrentlyHovered)
            #expect(FloatingHoverTooltipManager.shared.activeTitle == expected)
        }

        // Moving away clears hover & hides tooltip
        HoverHitTestCoordinator.shared.evaluate(at: CGPoint(x: 1, y: 1), overrideTopWindowNumber: hud.windowNumber)
        #expect(hudTrackers.allSatisfy { !$0.isCurrentlyHovered })
        #expect(FloatingHoverTooltipManager.shared.activeTitle == nil)
    }
}
