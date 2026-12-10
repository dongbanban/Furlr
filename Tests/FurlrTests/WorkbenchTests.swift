import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import FurlrCore

@Suite("Workbench Plugin & Combi Mode")
@MainActor
struct WorkbenchTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.furlr.workbench.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func sampleRGBA(of image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixel: [UInt8] = [0, 0, 0, 0]
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CGContext origin is bottom-left; image coordinates (x, y) here are top-left.
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    @Test("Workbench plugin defaults on, persists toggle state, and stays out of capture toolbar")
    func workbenchFeatureRegistrationAndPersistence() {
        let defaults = makeIsolatedDefaults()
        let registry = FeatureRegistry(defaults: defaults)

        #expect(registry.isEnabled(.workbench))
        #expect(registry.isWorkbenchEnabled)
        #expect(PluggableFeature.workbench.shortcutKey == nil)
        #expect(!PluggableFeature.workbench.isAnnotationTool)
        #expect(!PluggableFeature.workbench.isToolbarActionPlugin)

        let layout = ToolbarLayoutDescriptor.from(registry: registry)
        #expect(!layout.showsPointer)
        #expect(!layout.actionPlugins.contains(.workbench))
        #expect(!layout.annotationTools.contains(.workbench))

        registry.setEnabled(.workbench, false)
        #expect(!registry.isWorkbenchEnabled)

        let reloaded = FeatureRegistry(defaults: defaults)
        #expect(!reloaded.isWorkbenchEnabled)
    }

    @Test("ClipboardWriter exports valid PNG, JPG, and JPEG binary payloads")
    func multiFormatImageExportEncoding() {
        let img = makeSolidImage(width: 80, height: 60, red: 0.25, green: 0.55, blue: 0.85)
        let size = CGSize(width: 40, height: 30)

        let pngData = ClipboardWriter.imageData(for: img, pointSize: size, format: .png)
        #expect(pngData != nil)
        #expect(pngData!.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(ImageExportFormat.png.fileExtension == "png")

        let jpgData = ClipboardWriter.imageData(for: img, pointSize: size, format: .jpg)
        #expect(jpgData != nil)
        #expect(jpgData!.prefix(2) == Data([0xFF, 0xD8]))
        #expect(ImageExportFormat.jpg.fileExtension == "jpg")

        let jpegData = ClipboardWriter.imageData(for: img, pointSize: size, format: .jpeg)
        #expect(jpegData != nil)
        #expect(jpegData!.prefix(2) == Data([0xFF, 0xD8]))
        #expect(ImageExportFormat.jpeg.fileExtension == "jpeg")
    }

    @Test("Multi-observer FeatureRegistry notifies both coordinator and Workbench observers")
    func multiObserverRegistryNotifications() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        var legacyCount = 0
        var observerCount = 0
        registry.onFeaturesChanged = { legacyCount += 1 }
        let token = registry.addFeaturesObserver { observerCount += 1 }

        registry.setEnabled(.workbench, false)
        #expect(legacyCount == 1)
        #expect(observerCount == 1)

        registry.removeFeaturesObserver(token)
        registry.setEnabled(.workbench, true)
        #expect(legacyCount == 2)
        #expect(observerCount == 1)
    }

    @Test("WorkbenchStore preserves capture order, supports drag reorder, in-place overwrite, and cascading removal")
    func workbenchStoreLifecycle() {
        let store = WorkbenchStore()
        let first = store.append(image: makeSolidImage(width: 100, height: 80, red: 1, green: 0, blue: 0), logicalSize: CGSize(width: 50, height: 40), scaleFactor: 2)
        let second = store.append(image: makeSolidImage(width: 120, height: 90, red: 0, green: 1, blue: 0), logicalSize: CGSize(width: 60, height: 45), scaleFactor: 2)
        let third = store.append(image: makeSolidImage(width: 140, height: 100, red: 0, green: 0, blue: 1), logicalSize: CGSize(width: 70, height: 50), scaleFactor: 2)

        #expect(store.items.map(\.id) == [first.id, second.id, third.id])

        // Reorder first to end
        store.moveItem(fromID: first.id, toID: third.id)
        #expect(store.items.map(\.id) == [second.id, third.id, first.id])

        // In-place overwrite after enlarged editing
        let edited = makeSolidImage(width: 200, height: 160, red: 1, green: 1, blue: 0)
        #expect(store.updateImage(for: second.id, image: edited, logicalSize: CGSize(width: 100, height: 80), scaleFactor: 2))
        #expect(store.items[0].pixelWidth == 200)

        // Populate enlarged ID, free-snap cluster, and grid template slots, then verify cascading cleanup on remove
        store.enlargedItemID = second.id
        store.freeSnapCluster.startPair(anchorID: second.id, draggedID: third.id, direction: .right)
        store.freeSnapCluster.snap(itemID: first.id, adjacentTo: GridCoord(row: 0, col: 1), direction: .bottom)
        store.setGridSlot(GridCoord(row: 0, col: 0), itemID: second.id)
        store.setGridSlot(GridCoord(row: 0, col: 1), itemID: third.id)

        store.remove(id: second.id)
        #expect(store.enlargedItemID == nil)
        #expect(!store.freeSnapCluster.contains(itemID: second.id))
        #expect(store.freeSnapCluster.cells.count == 2) // third + first remain
        #expect(store.gridTemplateSlots[GridCoord(row: 0, col: 0)] == nil)
        #expect(store.gridTemplateSlots[GridCoord(row: 0, col: 1)] == third.id)

        // Removing another tile dissolves cluster (< 2 items remain)
        store.remove(id: third.id)
        #expect(store.freeSnapCluster.isEmpty)

        store.clearAll()
        #expect(store.items.isEmpty)
        #expect(!store.isCombiMode)
    }

    @Test("CombiLayoutValidator accepts solid rectangles (1x2..3x3) and rejects L-shapes, singletons, and >3x3 spans")
    func combiLayoutValidationRules() {
        let ids = (0..<9).map { _ in UUID() }

        // 0 or 1 item
        #expect(CombiLayoutValidator.validate(slots: [:]) == .tooFewItems(count: 0))
        #expect(CombiLayoutValidator.validate(slots: [GridCoord(row: 0, col: 0): ids[0]]) == .tooFewItems(count: 1))

        // Valid 1x2 horizontal & 2x1 vertical
        #expect(
            CombiLayoutValidator.validate(slots: [
                GridCoord(row: 0, col: 0): ids[0],
                GridCoord(row: 0, col: 1): ids[1]
            ]) == .valid(rows: 1, cols: 2, count: 2)
        )
        #expect(
            CombiLayoutValidator.validate(slots: [
                GridCoord(row: 0, col: 0): ids[0],
                GridCoord(row: 1, col: 0): ids[1]
            ]) == .valid(rows: 2, cols: 1, count: 2)
        )

        // Valid 2x3 & 3x3
        var grid2x3: [GridCoord: UUID] = [:]
        var idx = 0
        for r in 0..<2 {
            for c in 0..<3 {
                grid2x3[GridCoord(row: r, col: c)] = ids[idx]
                idx += 1
            }
        }
        #expect(CombiLayoutValidator.validate(slots: grid2x3) == .valid(rows: 2, cols: 3, count: 6))

        var grid3x3: [GridCoord: UUID] = [:]
        idx = 0
        for r in 0..<3 {
            for c in 0..<3 {
                grid3x3[GridCoord(row: r, col: c)] = ids[idx]
                idx += 1
            }
        }
        #expect(CombiLayoutValidator.validate(slots: grid3x3) == .valid(rows: 3, cols: 3, count: 9))

        // L-shape (3 items inside 2x2) reports missing slot (1, 1)
        let lShape: [GridCoord: UUID] = [
            GridCoord(row: 0, col: 0): ids[0],
            GridCoord(row: 0, col: 1): ids[1],
            GridCoord(row: 1, col: 0): ids[2]
        ]
        #expect(
            CombiLayoutValidator.validate(slots: lShape)
                == .notRectangular(rows: 2, cols: 2, missingSlots: [GridCoord(row: 1, col: 1)])
        )

        // Disconnected 2 items (row 0 col 0 and row 1 col 1) reports missing (0,1) and (1,0)
        let diagonal: [GridCoord: UUID] = [
            GridCoord(row: 0, col: 0): ids[0],
            GridCoord(row: 1, col: 1): ids[1]
        ]
        #expect(
            CombiLayoutValidator.validate(slots: diagonal)
                == .notRectangular(
                    rows: 2,
                    cols: 2,
                    missingSlots: [GridCoord(row: 0, col: 1), GridCoord(row: 1, col: 0)]
                )
        )

        // Exceeds 3x3 max (1x4)
        let row4: [GridCoord: UUID] = [
            GridCoord(row: 0, col: 0): ids[0],
            GridCoord(row: 0, col: 1): ids[1],
            GridCoord(row: 0, col: 2): ids[2],
            GridCoord(row: 0, col: 3): ids[3]
        ]
        #expect(CombiLayoutValidator.validate(slots: row4) == .exceedsMaxGrid(rows: 1, cols: 4))
    }

    @Test("CombiSnapCalculator detects all 4 cardinal snap edges and enforces 3x3 cap")
    func combiSnapCalculatorDirectionsAndBounds() {
        let anchorID = UUID()
        let draggedID = UUID()
        let anchorFrame = CGRect(x: 100, y: 100, width: 100, height: 100)
        let looseFrames = [anchorID: anchorFrame]

        #expect(CombiSnapCalculator.findLooseTileSnapTarget(dragPoint: CGPoint(x: 190, y: 150), draggedItemID: draggedID, looseTileFrames: looseFrames)?.direction == .right)
        #expect(CombiSnapCalculator.findLooseTileSnapTarget(dragPoint: CGPoint(x: 110, y: 150), draggedItemID: draggedID, looseTileFrames: looseFrames)?.direction == .left)
        #expect(CombiSnapCalculator.findLooseTileSnapTarget(dragPoint: CGPoint(x: 150, y: 110), draggedItemID: draggedID, looseTileFrames: looseFrames)?.direction == .top)
        #expect(CombiSnapCalculator.findLooseTileSnapTarget(dragPoint: CGPoint(x: 150, y: 190), draggedItemID: draggedID, looseTileFrames: looseFrames)?.direction == .bottom)

        // Cluster already 3 columns wide rejects snapping a 4th item on the right
        var cluster = CombiCluster()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let started = cluster.startPair(anchorID: a, draggedID: b, direction: .right)
        #expect(started)
        let snappedC = cluster.snap(itemID: c, adjacentTo: GridCoord(row: 0, col: 1), direction: .right)
        #expect(snappedC)
        let snappedDOverflow = cluster.snap(itemID: d, adjacentTo: GridCoord(row: 0, col: 2), direction: .right)
        #expect(!snappedDOverflow)
        #expect(cluster.colCount == 3)

        // Snapping top/left normalizes coordinates cleanly back to (0, 0)
        let snappedDTop = cluster.snap(itemID: d, adjacentTo: GridCoord(row: 0, col: 0), direction: .top)
        #expect(snappedDTop)
        #expect(cluster.rowCount == 2)
        #expect(cluster.colCount == 3)
        #expect(cluster.coord(for: d) == GridCoord(row: 0, col: 0))
    }

    @Test("WorkbenchCombiRenderer stitches 1x2, 2x1, 2x2, and multi-round Combi images accurately with Aspect-Fit")
    func combiRendererStitchingAndMultiRound() {
        let store = WorkbenchStore()
        // Red 100x50, Green 100x100, Blue 200x100, Yellow 100x100
        let red = store.append(image: makeSolidImage(width: 100, height: 50, red: 1, green: 0, blue: 0), logicalSize: CGSize(width: 50, height: 25), scaleFactor: 2)
        let green = store.append(image: makeSolidImage(width: 100, height: 100, red: 0, green: 1, blue: 0), logicalSize: CGSize(width: 50, height: 50), scaleFactor: 2)
        let blue = store.append(image: makeSolidImage(width: 200, height: 100, red: 0, green: 0, blue: 1), logicalSize: CGSize(width: 100, height: 50), scaleFactor: 2)
        let yellow = store.append(image: makeSolidImage(width: 100, height: 100, red: 1, green: 1, blue: 0), logicalSize: CGSize(width: 50, height: 50), scaleFactor: 2)

        // 1x2 horizontal strip: red (100x50 -> scaled to 200x100) + green (100x100) = 300x100
        let horiz = WorkbenchCombiRenderer.stitch(
            slots: [GridCoord(row: 0, col: 0): red.id, GridCoord(row: 0, col: 1): green.id],
            itemsByID: store.itemsByID
        )
        #expect(horiz != nil)
        #expect(horiz?.image.width == 300)
        #expect(horiz?.image.height == 100)
        if let img = horiz?.image {
            let leftSample = sampleRGBA(of: img, x: 50, y: 50)
            let rightSample = sampleRGBA(of: img, x: 250, y: 50)
            #expect(leftSample.r > 200 && leftSample.g < 40)
            #expect(rightSample.g > 200 && rightSample.r < 40)
        }

        // 2x1 vertical strip: red (100x50 -> scaled to 200x100) above blue (200x100) = 200x200
        let vert = WorkbenchCombiRenderer.stitch(
            slots: [GridCoord(row: 0, col: 0): red.id, GridCoord(row: 1, col: 0): blue.id],
            itemsByID: store.itemsByID
        )
        #expect(vert?.image.width == 200)
        #expect(vert?.image.height == 200)
        if let img = vert?.image {
            let topSample = sampleRGBA(of: img, x: 100, y: 40)
            let bottomSample = sampleRGBA(of: img, x: 100, y: 150)
            #expect(topSample.r > 200 && topSample.b < 40)
            #expect(bottomSample.b > 200 && bottomSample.r < 40)
        }

        // 2x2 grid: col0 maxW=200 (blue), col1 maxW=100; row0 maxH=100, row1 maxH=100 => 300x200
        let grid2x2 = WorkbenchCombiRenderer.stitch(
            slots: [
                GridCoord(row: 0, col: 0): red.id,
                GridCoord(row: 0, col: 1): green.id,
                GridCoord(row: 1, col: 0): blue.id,
                GridCoord(row: 1, col: 1): yellow.id
            ],
            itemsByID: store.itemsByID
        )
        #expect(grid2x2?.image.width == 300)
        #expect(grid2x2?.image.height == 200)

        // Append stitched 2x2 result back into WorkbenchStore and use it in a second Combi round
        let round1 = store.append(
            image: grid2x2!.image,
            logicalSize: grid2x2!.logicalSize,
            scaleFactor: grid2x2!.scaleFactor,
            isCombiResult: true
        )
        let round2 = WorkbenchCombiRenderer.stitch(
            slots: [GridCoord(row: 0, col: 0): round1.id, GridCoord(row: 1, col: 0): yellow.id],
            itemsByID: store.itemsByID
        )
        #expect(round2 != nil)
        #expect(round2?.image.width == 300)
        #expect(round2?.image.height == 500) // 300x200 + yellow scaled 300x300
    }

    @Test("AnnotationCanvasView with allowsSecondaryManipulation=false blocks pointer drag while preserving creation & undo")
    func enlargedCanvasLocksSecondaryManipulation() {
        let canvas = AnnotationCanvasView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        canvas.allowsSecondaryManipulation = false
        canvas.activeTool = .feature(.rectangle)

        #expect(canvas.handleMouseDown(at: CGPoint(x: 20, y: 20), clickCount: 1, modifiers: []))
        #expect(canvas.handleMouseDragged(to: CGPoint(x: 120, y: 100), modifiers: []))
        #expect(canvas.handleMouseUp())
        #expect(canvas.document.items.count == 1)
        #expect(canvas.document.selectedItemID == nil)

        // Switching to pointer tool cannot hit or select existing rectangle
        canvas.activeTool = .pointer
        #expect(!canvas.handleMouseDown(at: CGPoint(x: 20, y: 60), clickCount: 1, modifiers: []))
        #expect(canvas.document.selectedItemID == nil)

        // Counter placement does not enter drag state or select
        canvas.activeTool = .feature(.counter)
        #expect(canvas.handleMouseDown(at: CGPoint(x: 200, y: 150), clickCount: 1, modifiers: []))
        #expect(!canvas.isDraggingCounter)
        #expect(canvas.document.items.count == 2)
        #expect(canvas.document.selectedItemID == nil)

        // Undo / Redo still work
        #expect(canvas.document.undo())
        #expect(canvas.document.items.count == 1)
        #expect(canvas.document.redo())
        #expect(canvas.document.items.count == 2)
    }

    @Test("Enlarged toolbar hides pointer, scroll capture, pin, and backdrop while keeping OCR/Inspector/AI tools")
    func enlargedToolbarDescriptorFiltering() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        registry.enableAllFeatures()

        let layout = ToolbarLayoutDescriptor.from(
            registry: registry,
            hidePointerTool: true,
            hideScrollCaptureButton: true,
            hideActionPlugins: false,
            disabledActionPlugins: [.pin, .backdrop]
        )

        #expect(!layout.showsPointer)
        #expect(!layout.showsScrollCapture)
        #expect(!layout.actionPlugins.contains(.pin))
        #expect(!layout.actionPlugins.contains(.backdrop))
        #expect(layout.actionPlugins.contains(.ocr))
        #expect(layout.actionPlugins.contains(.smartRedact))
        #expect(layout.actionPlugins.contains(.inspector))
        #expect(layout.actionPlugins.contains(.tableExtract))
        #expect(layout.actionPlugins.contains(.subjectLift))
        #expect(layout.annotationTools.contains(.rectangle))
        #expect(layout.showsPalette)
        #expect(layout.showsUndoRedo)
    }

    @Test("CombiGridPreset supports 2x2, 2x3, 3x2, and 3x3 and prunes out-of-bounds slots cleanly")
    func combiGridPresetsAndPruning() {
        #expect(CombiGridPreset.twoByTwo.rows == 2 && CombiGridPreset.twoByTwo.cols == 2)
        #expect(CombiGridPreset.twoByThree.rows == 2 && CombiGridPreset.twoByThree.cols == 3)
        #expect(CombiGridPreset.threeByTwo.rows == 3 && CombiGridPreset.threeByTwo.cols == 2)
        #expect(CombiGridPreset.threeByThree.rows == 3 && CombiGridPreset.threeByThree.cols == 3)

        let store = WorkbenchStore()
        var ids: [UUID] = []
        for _ in 0..<6 {
            let item = store.append(image: makeSolidImage(width: 80, height: 80, red: 0.2, green: 0.5, blue: 0.8))
            ids.append(item.id)
        }

        // Fill all 6 cells of 2×3
        store.combiGridPreset = .twoByThree
        for r in 0..<2 {
            for c in 0..<3 {
                store.setGridSlot(GridCoord(row: r, col: c), itemID: ids[r * 3 + c])
            }
        }
        #expect(store.gridTemplateSlots.count == 6)
        #expect(
            CombiLayoutValidator.validate(slots: store.gridTemplateSlots, maxRows: 2, maxCols: 3)
                == .valid(rows: 2, cols: 3, count: 6)
        )

        // Switching 2×3 -> 3×2 prunes col=2 slots while retaining (0,0)..(1,1)
        store.combiGridPreset = .threeByTwo
        #expect(store.gridTemplateSlots.count == 4)
        #expect(store.gridTemplateSlots[GridCoord(row: 0, col: 2)] == nil)
        #expect(store.gridTemplateSlots[GridCoord(row: 1, col: 2)] == nil)

        // Adding row=2 slots completes a valid 3×2 layout
        store.setGridSlot(GridCoord(row: 2, col: 0), itemID: ids[2])
        store.setGridSlot(GridCoord(row: 2, col: 1), itemID: ids[5])
        #expect(store.gridTemplateSlots.count == 6)
        #expect(
            CombiLayoutValidator.validate(slots: store.gridTemplateSlots, maxRows: 3, maxCols: 2)
                == .valid(rows: 3, cols: 2, count: 6)
        )
    }

    @Test("CombiGridDropResolver resolves direct hits, partial preview overlaps, gap proximity, and ignores stale out-of-bounds cells")
    func combiGridDropResolverRelaxedHitTesting() {
        // 2×2 cells + stale 3×3 cells overlapping (1,1)
        let frames: [GridCoord: CGRect] = [
            GridCoord(row: 0, col: 0): CGRect(x: 100, y: 100, width: 124, height: 124),
            GridCoord(row: 0, col: 1): CGRect(x: 230, y: 100, width: 124, height: 124),
            GridCoord(row: 1, col: 0): CGRect(x: 100, y: 230, width: 124, height: 124),
            GridCoord(row: 1, col: 1): CGRect(x: 230, y: 230, width: 124, height: 124),
            // Stale out-of-bounds 3×3 cell overlapping (1,1) must be ignored when preset is 2×2
            GridCoord(row: 2, col: 2): CGRect(x: 220, y: 220, width: 120, height: 120)
        ]
        let previewSize = CGSize(width: 78, height: 78)

        // 1. Direct center hit inside (1,1) ignores stale (2,2)
        let direct = CombiGridDropResolver.resolveDropCell(
            dragPoint: CGPoint(x: 292, y: 292),
            draggedPreviewSize: previewSize,
            cellFrames: frames,
            validRows: 2,
            validCols: 2
        )
        #expect(direct == GridCoord(row: 1, col: 1))

        // 2. Cursor is slightly outside right edge of (1,1) (x = 375), but 78x78 dragged thumbnail overlaps into (1,1) (375 - 39 = 336 < 354)
        let partialOverlap = CombiGridDropResolver.resolveDropCell(
            dragPoint: CGPoint(x: 375, y: 292),
            draggedPreviewSize: previewSize,
            cellFrames: frames,
            validRows: 2,
            validCols: 2
        )
        #expect(partialOverlap == GridCoord(row: 1, col: 1))

        // 3. Cursor dropped right in the 6pt gap between (0,0) and (0,1), slightly closer to (0,1)
        let gapHit = CombiGridDropResolver.resolveDropCell(
            dragPoint: CGPoint(x: 228, y: 160),
            draggedPreviewSize: previewSize,
            cellFrames: frames,
            validRows: 2,
            validCols: 2
        )
        #expect(gapHit == GridCoord(row: 0, col: 1))

        // 4. Far outside grid returns nil
        let miss = CombiGridDropResolver.resolveDropCell(
            dragPoint: CGPoint(x: 10, y: 10),
            draggedPreviewSize: previewSize,
            cellFrames: frames,
            validRows: 2,
            validCols: 2
        )
        #expect(miss == nil)
    }

    @Test("Combi Mode allows enlarging any thumbnail for read-only preview while preserving Combi state")
    func combiModeAllowsEnlargedPreviewPreservingLayout() {
        let store = WorkbenchStore()
        let first = store.append(image: makeSolidImage(width: 120, height: 90, red: 1, green: 0, blue: 0))
        let second = store.append(image: makeSolidImage(width: 120, height: 90, red: 0, green: 1, blue: 0))

        store.isCombiMode = true
        store.setGridSlot(GridCoord(row: 0, col: 0), itemID: first.id)
        store.setGridSlot(GridCoord(row: 0, col: 1), itemID: second.id)

        // Single-clicking thumbnail in Combi Mode opens enlarged preview without disturbing Combi slots
        store.enlargedItemID = first.id
        #expect(store.isCombiMode)
        #expect(store.enlargedItem?.id == first.id)
        #expect(store.gridTemplateSlots.count == 2)

        // Closing preview returns cleanly to Combi Mode with slots intact
        store.enlargedItemID = nil
        #expect(store.isCombiMode)
        #expect(store.gridTemplateSlots.count == 2)
    }

    @Test("WorkbenchItem caches lightweight <=256px thumbnails and CombiStitchOptions supports spacing & transparent/dark backgrounds")
    func workbenchThumbnailCacheAndCombiOptions() {
        let largeImg = makeSolidImage(width: 1024, height: 512, red: 0.9, green: 0.2, blue: 0.2)
        let item1 = WorkbenchItem(image: largeImg, logicalSize: CGSize(width: 512, height: 256), scaleFactor: 2)
        #expect(item1.thumbnailImage.width == 256)
        #expect(item1.thumbnailImage.height == 128)
        #expect(item1.pixelWidth == 1024)

        let item2 = WorkbenchItem(image: makeSolidImage(width: 200, height: 200, red: 0.2, green: 0.8, blue: 0.2), logicalSize: CGSize(width: 100, height: 100), scaleFactor: 2)
        let itemsMap = [item1.id: item1, item2.id: item2]

        // 1x2 with compact spacing (8pt @2x = 16px) and transparent background
        let result = WorkbenchCombiRenderer.stitch(
            slots: [GridCoord(row: 0, col: 0): item1.id, GridCoord(row: 0, col: 1): item2.id],
            itemsByID: itemsMap,
            options: CombiStitchOptions(spacing: .compact, background: .transparent)
        )
        #expect(result != nil)
        // Outer pad = 16px each side, gap = 16px between cells, row height = 512px -> height = 512 + 32 = 544
        #expect(result?.image.height == 544)
        if let img = result?.image {
            let corner = sampleRGBA(of: img, x: 4, y: 4)
            #expect(corner.a == 0) // Transparent corner padding
        }

        // Dark gray background check
        let darkResult = WorkbenchCombiRenderer.stitch(
            slots: [GridCoord(row: 0, col: 0): item1.id, GridCoord(row: 0, col: 1): item2.id],
            itemsByID: itemsMap,
            options: CombiStitchOptions(spacing: .compact, background: .darkGray)
        )
        if let img = darkResult?.image {
            let corner = sampleRGBA(of: img, x: 4, y: 4)
            #expect(corner.a == 255)
            #expect(corner.r < 50 && corner.g < 50 && corner.b < 60)
        }
    }

    @Test("Global audit upgrades: ellipse, freehand, blur mosaic, SmartRedact expanded rules, OCR URL, and Pin zoom")
    func globalAuditUpgradesVerification() {
        // 1. Ellipse, freehand, and text resize
        let doc = AnnotationDocument()
        let ellipse = AnnotationItem(kind: .ellipse(rect: CGRect(x: 10, y: 10, width: 100, height: 60), color: .blue, lineWidth: 3))
        let freehand = AnnotationItem(kind: .freehand(points: [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 40)], color: .green, lineWidth: 3))
        let text = AnnotationItem(kind: .text(origin: CGPoint(x: 20, y: 20), text: "Hello", fontSize: 16, color: .red))
        doc.append(ellipse)
        doc.append(freehand)
        doc.append(text)
        #expect(ellipse.hitTestBody(at: CGPoint(x: 60, y: 10)))
        #expect(!ellipse.hitTestBody(at: CGPoint(x: 60, y: 40)))
        #expect(freehand.hitTestBody(at: CGPoint(x: 20, y: 20)))
        #expect(doc.resizeSelectedText(to: 28))
        if case .text(_, _, let updatedSize, _) = doc.selectedItem?.kind {
            #expect(updatedSize == 28)
        } else {
            Issue.record("Expected selected item to be text")
        }

        // 2. Blur mosaic style renders cleanly via LazyMosaicCache
        let base = makeSolidImage(width: 80, height: 80, red: 0.4, green: 0.6, blue: 0.8)
        let cache = LazyMosaicCache()
        let blurRendered = CompositeRenderer.renderFullImage(
            source: base,
            logicalSize: CGSize(width: 40, height: 40),
            items: [AnnotationItem(kind: .mosaic(rect: CGRect(x: 5, y: 5, width: 20, height: 20), pixelScale: 10))],
            mosaicCache: cache,
            mosaicStyle: .blur
        )
        #expect(blurRendered != nil)
        #expect(cache.generationCount == 1)

        // 3. SmartRedact expanded rules (ID card, bank card, IPv6, Bearer token, password assignment)
        let sample = """
        ID: 11010519900101123X
        Card: 6222 0212 3456 7890 123
        IPv6: 2001:0db8:85a3:0000:0000:8a2e:0370:7334
        Header: Bearer eyJhbGciOiJIUzI1NiJ9_secretTokenValue
        Config: password=SuperSecret123!
        """
        let matches = SmartRedactPlugin.detectSensitiveMatches(in: sample)
        let kinds = Set(matches.map(\.kind))
        #expect(kinds.contains(.idCard))
        #expect(kinds.contains(.bankCard))
        #expect(kinds.contains(.ipv6Address))
        #expect(kinds.contains(.secretAssignment))

        // 4. OCRBarcodeResult.detectedURL
        let qrResult = OCRBarcodeResult(lines: [], barcodes: ["https://example.com/furlr"])
        #expect(qrResult.detectedURL?.absoluteString == "https://example.com/furlr")

        // 5. PinOverlayWindow zoom clamping
        let pin = PinOverlayWindow(
            image: base,
            logicalImageSize: CGSize(width: 200, height: 150),
            panelFrame: CGRect(x: 100, y: 100, width: 200, height: 176)
        ) { _ in }
        pin.setZoomScale(5.0)
        #expect(pin.currentScale == 3.0)
        pin.setZoomScale(0.1)
        #expect(pin.currentScale == 0.35)
        pin.dismissAndRelease()

        // 6. FeatureRegistry persists mosaicStyle & autoHideWorkbenchOnCapture
        let defaults = makeIsolatedDefaults()
        let writer = FeatureRegistry(defaults: defaults)
        writer.mosaicStyle = .blur
        writer.autoHideWorkbenchOnCapture = false
        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.mosaicStyle == .blur)
        #expect(reader.autoHideWorkbenchOnCapture == false)
    }

    @Test("WorkbenchStore batch selection supports toggle, Shift-range, select-all, cascading batch delete, and mode isolation")
    func workbenchBatchSelectionAndDeletion() {
        let store = WorkbenchStore()

        // Empty store refuses to enter batch selection
        store.enterBatchSelection()
        #expect(!store.isBatchSelecting)
        store.selectAll()
        #expect(!store.isBatchSelecting)

        let items = (0..<5).map { idx in
            store.append(
                image: makeSolidImage(width: 80, height: 80, red: CGFloat(idx) * 0.2, green: 0.4, blue: 0.8),
                logicalSize: CGSize(width: 40, height: 40),
                scaleFactor: 2
            )
        }

        // Enter batch mode with initial selection
        store.enterBatchSelection(initialSelection: items[1].id)
        #expect(store.isBatchSelecting)
        #expect(store.selectedItemIDs == [items[1].id])
        #expect(store.selectedCount == 1)
        #expect(!store.isAllSelected)

        // Shift-range select forward (1 -> 3 selects 1, 2, 3)
        store.selectRange(to: items[3].id)
        #expect(store.selectedItemIDs == Set([items[1].id, items[2].id, items[3].id]))

        // Toggle off item 2 and ignore unknown UUID
        store.toggleSelection(id: items[2].id)
        store.toggleSelection(id: UUID())
        #expect(store.selectedItemIDs == Set([items[1].id, items[3].id]))

        // Select All / Toggle Select All
        store.toggleSelectAll()
        #expect(store.isAllSelected)
        #expect(store.selectedCount == 5)
        store.toggleSelectAll()
        #expect(store.selectedCount == 0)
        #expect(!store.isAllSelected)

        // Seed Combi cluster & grid template slots, then batch-delete items 0 and 2
        store.freeSnapCluster.startPair(anchorID: items[0].id, draggedID: items[1].id, direction: .right)
        store.freeSnapCluster.snap(itemID: items[2].id, adjacentTo: GridCoord(row: 0, col: 1), direction: .right)
        store.setGridSlot(GridCoord(row: 0, col: 0), itemID: items[0].id)
        store.setGridSlot(GridCoord(row: 0, col: 1), itemID: items[1].id)
        store.setGridSlot(GridCoord(row: 1, col: 0), itemID: items[2].id)

        store.toggleSelection(id: items[0].id)
        store.toggleSelection(id: items[2].id)
        let removed = store.removeSelected()
        #expect(removed == 2)
        #expect(!store.isBatchSelecting)
        #expect(store.selectedItemIDs.isEmpty)
        #expect(store.items.map(\.id) == [items[1].id, items[3].id, items[4].id])
        // Cluster had 3 items and lost 2 -> dissolved (< 2 left)
        #expect(store.freeSnapCluster.isEmpty)
        // Grid slot for remaining item[1] preserved while deleted items cleared
        #expect(store.gridTemplateSlots[GridCoord(row: 0, col: 0)] == nil)
        #expect(store.gridTemplateSlots[GridCoord(row: 1, col: 0)] == nil)
        #expect(store.gridTemplateSlots[GridCoord(row: 0, col: 1)] == items[1].id)

        // Switching to Combi Mode or enlarging automatically exits batch selection
        store.enterBatchSelection(initialSelection: items[1].id)
        #expect(store.isBatchSelecting)
        store.isCombiMode = true
        #expect(!store.isBatchSelecting)
        #expect(store.selectedItemIDs.isEmpty)

        store.isCombiMode = false
        store.enterBatchSelection(initialSelection: items[3].id)
        store.enlargedItemID = items[4].id
        #expect(!store.isBatchSelecting)
        #expect(store.selectedItemIDs.isEmpty)

        // Deleting all remaining items always exits batch selection even if exitBatchMode == false
        store.enlargedItemID = nil
        store.selectAll()
        #expect(store.removeSelected(exitBatchMode: false) == 3)
        #expect(store.items.isEmpty)
        #expect(!store.isBatchSelecting)
    }

    @Test("WorkbenchSelectionGeometry computes normalized marquee rectangles and additive hit-testing")
    func workbenchMarqueeSelectionGeometry() {
        let id0 = UUID(), id1 = UUID(), id2 = UUID(), id3 = UUID()
        let frames: [UUID: CGRect] = [
            id0: CGRect(x: 18, y: 18, width: 128, height: 128),
            id1: CGRect(x: 160, y: 18, width: 128, height: 128),
            id2: CGRect(x: 18, y: 160, width: 128, height: 128),
            id3: CGRect(x: 160, y: 160, width: 128, height: 128)
        ]

        // Dragging bottom-right to top-left normalizes cleanly and hits id1 + id3
        let rect = WorkbenchSelectionGeometry.marqueeRect(
            from: CGPoint(x: 240, y: 200),
            to: CGPoint(x: 170, y: 100)
        )
        #expect(rect == CGRect(x: 170, y: 100, width: 70, height: 100))

        let intersected = WorkbenchSelectionGeometry.intersectingItemIDs(marqueeRect: rect, itemFrames: frames)
        #expect(intersected == Set([id1, id3]))

        // Replace vs additive (Shift / Command) resolution
        let replaced = WorkbenchSelectionGeometry.resolvedSelection(
            initialSelection: [id0],
            intersectedIDs: intersected,
            additive: false
        )
        #expect(replaced == Set([id1, id3]))

        let unioned = WorkbenchSelectionGeometry.resolvedSelection(
            initialSelection: [id0],
            intersectedIDs: intersected,
            additive: true
        )
        #expect(unioned == Set([id0, id1, id3]))
    }

    @Test("WorkbenchWindowController handles ⌘A, ⌫/⌘⌫, Esc, and Return batch selection shortcuts safely")
    func workbenchBatchSelectionKeyboardShortcuts() {
        let store = WorkbenchStore()
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        let hotkeyManager = HotkeyManager()
        let controller = WorkbenchWindowController(
            store: store,
            registry: registry,
            hotkeyManager: hotkeyManager
        )

        // Ignored when empty
        #expect(!controller.handleGalleryKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: .command, isKeyEquivalent: true))

        let a = store.append(image: makeSolidImage(width: 64, height: 64, red: 1, green: 0, blue: 0))
        let b = store.append(image: makeSolidImage(width: 64, height: 64, red: 0, green: 1, blue: 0))
        let c = store.append(image: makeSolidImage(width: 64, height: 64, red: 0, green: 0, blue: 1))

        // ⌘A enters batch mode and selects all
        #expect(controller.handleGalleryKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: .command, isKeyEquivalent: true))
        #expect(store.isBatchSelecting)
        #expect(store.selectedItemIDs == Set([a.id, b.id, c.id]))

        // Deselect b so only a & c remain selected
        store.toggleSelection(id: b.id)

        // Backspace opens batch-delete confirmation popover
        #expect(controller.handleGalleryKeyEvent(keyCode: 51, charactersIgnoringModifiers: nil, modifiers: [], isKeyEquivalent: false))
        #expect(store.isBatchDeleteConfirmationPresented)

        // First Esc dismisses popover without losing selection
        #expect(controller.handleGalleryKeyEvent(keyCode: 53, charactersIgnoringModifiers: nil, modifiers: [], isKeyEquivalent: true))
        #expect(!store.isBatchDeleteConfirmationPresented)
        #expect(store.isBatchSelecting)
        #expect(store.selectedItemIDs == Set([a.id, c.id]))

        // ⌘⌫ opens confirmation again, Return confirms deletion
        #expect(controller.handleGalleryKeyEvent(keyCode: 51, charactersIgnoringModifiers: nil, modifiers: .command, isKeyEquivalent: true))
        #expect(store.isBatchDeleteConfirmationPresented)
        #expect(controller.handleGalleryKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [], isKeyEquivalent: true))
        #expect(store.items.map(\.id) == [b.id])
        #expect(!store.isBatchSelecting)
        #expect(!store.isBatchDeleteConfirmationPresented)

        // Re-enter batch mode -> Esc exits; hide() also exits cleanly
        store.enterBatchSelection(initialSelection: b.id)
        #expect(controller.handleGalleryKeyEvent(keyCode: 53, charactersIgnoringModifiers: nil, modifiers: [], isKeyEquivalent: true))
        #expect(!store.isBatchSelecting)

        store.enterBatchSelection(initialSelection: b.id)
        controller.hide()
        #expect(!store.isBatchSelecting)

        // Shortcuts ignored during Combi Mode or Enlarged editing
        store.isCombiMode = true
        #expect(!controller.handleGalleryKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: .command, isKeyEquivalent: true))
        #expect(!store.isBatchSelecting)

        store.isCombiMode = false
        store.enlargedItemID = b.id
        #expect(!controller.handleGalleryKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: .command, isKeyEquivalent: true))
        #expect(!store.isBatchSelecting)
    }

    @Test("WorkbenchWindowController hides immediately without animation for capture, exports excluded window IDs, and restores cleanly")
    func workbenchInstantAutoHideForCapture() {
        _ = NSApplication.shared
        let store = WorkbenchStore()
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        let hotkeyManager = HotkeyManager()
        let controller = WorkbenchWindowController(
            store: store,
            registry: registry,
            hotkeyManager: hotkeyManager
        )

        registry.autoHideWorkbenchOnCapture = true
        controller.show()
        #expect(controller.isWindowVisible)

        let excluded = controller.temporarilyHideForCapture()
        #expect(!controller.isWindowVisible)
        #expect(!excluded.isEmpty)
        #expect(controller.hiddenWindowIDsForActiveCapture == excluded)

        controller.restoreAfterCaptureIfNeeded()
        #expect(controller.isWindowVisible)
        #expect(controller.hiddenWindowIDsForActiveCapture.isEmpty)

        // When auto-hide is disabled, Workbench stays visible and exports no excluded window IDs
        registry.autoHideWorkbenchOnCapture = false
        let keptExcluded = controller.temporarilyHideForCapture()
        #expect(controller.isWindowVisible)
        #expect(keptExcluded.isEmpty)
        #expect(controller.hiddenWindowIDsForActiveCapture.isEmpty)

        controller.tearDownAndClear()
        #expect(!controller.isWindowVisible)
    }
}
