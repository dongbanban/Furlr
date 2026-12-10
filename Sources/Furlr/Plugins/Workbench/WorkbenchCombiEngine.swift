import CoreGraphics
import Foundation

/// Pure normalized grid cluster for free-snap Combi mode (`minRow == 0`, `minCol == 0` when non-empty).
public struct CombiCluster: Equatable, Sendable {
    public static let maxDimension = 3

    public private(set) var cells: [GridCoord: UUID]

    public init(cells: [GridCoord: UUID] = [:]) {
        self.cells = Self.normalized(cells)
    }

    public var isEmpty: Bool {
        cells.isEmpty
    }

    public var rowCount: Int {
        guard let maxRow = cells.keys.map(\.row).max() else { return 0 }
        return maxRow + 1
    }

    public var colCount: Int {
        guard let maxCol = cells.keys.map(\.col).max() else { return 0 }
        return maxCol + 1
    }

    public func contains(itemID: UUID) -> Bool {
        cells.values.contains(itemID)
    }

    public func coord(for itemID: UUID) -> GridCoord? {
        cells.first(where: { $0.value == itemID })?.key
    }

    public var missingSlotsInBoundingBox: [GridCoord] {
        guard rowCount > 0, colCount > 0 else { return [] }
        var missing: [GridCoord] = []
        for r in 0..<rowCount {
            for c in 0..<colCount {
                let coord = GridCoord(row: r, col: c)
                if cells[coord] == nil {
                    missing.append(coord)
                }
            }
        }
        return missing
    }

    public var validation: CombiValidationResult {
        CombiLayoutValidator.validate(slots: cells, maxDimension: Self.maxDimension)
    }

    /// Creates a brand-new 2-tile cluster when a loose tile snaps onto another loose tile.
    @discardableResult
    public mutating func startPair(
        anchorID: UUID,
        draggedID: UUID,
        direction: CombiSnapDirection
    ) -> Bool {
        guard anchorID != draggedID else { return false }
        let anchorCoord = GridCoord(row: 0, col: 0)
        let draggedCoord = GridCoord(row: direction.rowDelta, col: direction.colDelta)
        let candidate = Self.normalized([
            anchorCoord: anchorID,
            draggedCoord: draggedID
        ])
        guard Self.fitsMaxDimension(candidate) else { return false }
        cells = candidate
        return true
    }

    /// Snaps `itemID` onto `direction` edge of `anchorCoord` inside the existing cluster.
    @discardableResult
    public mutating func snap(
        itemID: UUID,
        adjacentTo anchorCoord: GridCoord,
        direction: CombiSnapDirection
    ) -> Bool {
        guard cells[anchorCoord] != nil, cells[anchorCoord] != itemID else { return false }
        let targetCoord = GridCoord(
            row: anchorCoord.row + direction.rowDelta,
            col: anchorCoord.col + direction.colDelta
        )
        var next = cells.filter { $0.value != itemID }
        guard next[targetCoord] == nil else { return false }
        next[targetCoord] = itemID
        let normalizedNext = Self.normalized(next)
        guard Self.fitsMaxDimension(normalizedNext) else { return false }
        cells = normalizedNext
        return true
    }

    /// Places `itemID` directly at `coord` (for dropping into a missing bounding-box slot).
    @discardableResult
    public mutating func place(itemID: UUID, at coord: GridCoord) -> Bool {
        var next = cells.filter { $0.value != itemID }
        guard next[coord] == nil else { return false }
        next[coord] = itemID
        let normalizedNext = Self.normalized(next)
        guard Self.fitsMaxDimension(normalizedNext) else { return false }
        cells = normalizedNext
        return true
    }

    /// Removes `itemID` from the cluster; dissolves to empty if fewer than 2 items remain.
    public mutating func remove(itemID: UUID) {
        let remaining = cells.filter { $0.value != itemID }
        if remaining.count < 2 {
            cells.removeAll()
        } else {
            cells = Self.normalized(remaining)
        }
    }

    public mutating func clear() {
        cells.removeAll()
    }

    private static func normalized(_ raw: [GridCoord: UUID]) -> [GridCoord: UUID] {
        guard let minRow = raw.keys.map(\.row).min(),
              let minCol = raw.keys.map(\.col).min() else {
            return [:]
        }
        var result: [GridCoord: UUID] = [:]
        result.reserveCapacity(raw.count)
        for (coord, id) in raw {
            result[GridCoord(row: coord.row - minRow, col: coord.col - minCol)] = id
        }
        return result
    }

    private static func fitsMaxDimension(_ normalizedCells: [GridCoord: UUID]) -> Bool {
        guard let maxRow = normalizedCells.keys.map(\.row).max(),
              let maxCol = normalizedCells.keys.map(\.col).max() else {
            return true
        }
        return (maxRow + 1) <= maxDimension && (maxCol + 1) <= maxDimension
    }
}

/// Validates whether a set of grid-positioned items forms a valid solid rectangular Combi layout.
public enum CombiLayoutValidator {
    public static func validate(
        slots: [GridCoord: UUID],
        maxDimension: Int = CombiCluster.maxDimension
    ) -> CombiValidationResult {
        validate(slots: slots, maxRows: maxDimension, maxCols: maxDimension)
    }

    public static func validate(
        slots: [GridCoord: UUID],
        maxRows: Int,
        maxCols: Int
    ) -> CombiValidationResult {
        let count = slots.count
        guard count >= 2 else {
            return .tooFewItems(count: count)
        }

        let rows = slots.keys.map(\.row)
        let cols = slots.keys.map(\.col)
        guard let minRow = rows.min(),
              let maxRow = rows.max(),
              let minCol = cols.min(),
              let maxCol = cols.max() else {
            return .tooFewItems(count: 0)
        }

        let spanRows = maxRow - minRow + 1
        let spanCols = maxCol - minCol + 1

        if spanRows > maxRows || spanCols > maxCols {
            return .exceedsMaxGrid(rows: spanRows, cols: spanCols)
        }

        let expectedCount = spanRows * spanCols
        if count != expectedCount {
            var missing: [GridCoord] = []
            for r in minRow...maxRow {
                for c in minCol...maxCol {
                    let coord = GridCoord(row: r, col: c)
                    if slots[coord] == nil {
                        missing.append(coord)
                    }
                }
            }
            return .notRectangular(rows: spanRows, cols: spanCols, missingSlots: missing)
        }

        return .valid(rows: spanRows, cols: spanCols, count: count)
    }
}

/// Generous drop-target resolver for Combi Grid Template mode.
/// Resolves by:
/// 1) Direct pointer hit inside a valid grid cell
/// 2) Maximum overlap area between the dragged thumbnail's rect and any valid grid cell
/// 3) Nearest valid grid cell within an expanded tolerance margin (for gaps and borders)
public enum CombiGridDropResolver {
    public static func resolveDropCell(
        dragPoint: CGPoint,
        draggedPreviewSize: CGSize,
        cellFrames: [GridCoord: CGRect],
        validRows: Int,
        validCols: Int,
        toleranceMargin: CGFloat = 24.0
    ) -> GridCoord? {
        let validCells = cellFrames.filter { coord, rect in
            coord.row >= 0
                && coord.col >= 0
                && coord.row < validRows
                && coord.col < validCols
                && rect.width > 0
                && rect.height > 0
        }
        guard !validCells.isEmpty else { return nil }

        // 1. Direct pointer containment
        if let direct = validCells.first(where: { $0.value.contains(dragPoint) })?.key {
            return direct
        }

        // 2. Overlap between dragged thumbnail rect and cell rects (largest overlap wins)
        let dragRect = CGRect(
            x: dragPoint.x - draggedPreviewSize.width / 2.0,
            y: dragPoint.y - draggedPreviewSize.height / 2.0,
            width: draggedPreviewSize.width,
            height: draggedPreviewSize.height
        )
        var bestOverlap: (coord: GridCoord, area: CGFloat, distance: CGFloat)?
        for (coord, rect) in validCells {
            let intersection = rect.intersection(dragRect)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { continue }
            let area = intersection.width * intersection.height
            let dist = hypot(dragPoint.x - rect.midX, dragPoint.y - rect.midY)
            if let current = bestOverlap {
                if area > current.area + 0.5 || (abs(area - current.area) <= 0.5 && dist < current.distance) {
                    bestOverlap = (coord, area, dist)
                }
            } else {
                bestOverlap = (coord, area, dist)
            }
        }
        if let bestOverlap {
            return bestOverlap.coord
        }

        // 3. Expanded tolerance margin around cell edges/gaps (nearest cell center wins)
        var bestNearby: (coord: GridCoord, distance: CGFloat)?
        for (coord, rect) in validCells {
            let expanded = rect.insetBy(dx: -toleranceMargin, dy: -toleranceMargin)
            guard expanded.contains(dragPoint) else { continue }
            let dist = hypot(dragPoint.x - rect.midX, dragPoint.y - rect.midY)
            if bestNearby == nil || dist < bestNearby!.distance {
                bestNearby = (coord, dist)
            }
        }
        return bestNearby?.coord
    }
}

/// Describes a magnetic snap target preview computed during dragging in Combi Free Snap mode.
public struct CombiSnapCandidate: Equatable, Sendable {
    public let targetCoord: GridCoord
    public let anchorItemID: UUID?
    public let direction: CombiSnapDirection?
    public let previewRect: CGRect

    public init(
        targetCoord: GridCoord,
        anchorItemID: UUID?,
        direction: CombiSnapDirection?,
        previewRect: CGRect
    ) {
        self.targetCoord = targetCoord
        self.anchorItemID = anchorItemID
        self.direction = direction
        self.previewRect = previewRect
    }
}

/// Pure geometry calculator determining magnetic snap targets in SwiftUI top-left Y-down space.
public enum CombiSnapCalculator {
    /// Finds the nearest valid snap target when a Combi cluster already exists.
    public static func findClusterSnapTarget(
        dragPoint: CGPoint,
        draggedItemID: UUID,
        cluster: CombiCluster,
        cellFrames: [GridCoord: CGRect],
        missingSlotFrames: [GridCoord: CGRect],
        snapMargin: CGFloat = 42.0
    ) -> CombiSnapCandidate? {
        var best: (distance: CGFloat, candidate: CombiSnapCandidate)?

        // 1. Direct drop inside any missing slot within the current cluster bounding box
        for (coord, rect) in missingSlotFrames {
            let expanded = rect.insetBy(dx: -snapMargin * 0.5, dy: -snapMargin * 0.5)
            guard expanded.contains(dragPoint) else { continue }
            var testCluster = cluster
            guard testCluster.place(itemID: draggedItemID, at: coord) else { continue }
            let dist = hypot(dragPoint.x - rect.midX, dragPoint.y - rect.midY)
            let candidate = CombiSnapCandidate(
                targetCoord: coord,
                anchorItemID: nil,
                direction: nil,
                previewRect: rect
            )
            if best == nil || dist < best!.distance {
                best = (dist, candidate)
            }
        }

        // 2. Magnetic edge snap along top/bottom/left/right of occupied cluster tiles
        for (anchorCoord, anchorID) in cluster.cells {
            guard anchorID != draggedItemID, let frame = cellFrames[anchorCoord] else { continue }

            for direction in CombiSnapDirection.allCases {
                var testCluster = cluster
                guard testCluster.snap(itemID: draggedItemID, adjacentTo: anchorCoord, direction: direction) else {
                    continue
                }

                let targetCoord = GridCoord(
                    row: anchorCoord.row + direction.rowDelta,
                    col: anchorCoord.col + direction.colDelta
                )
                let previewRect = CGRect(
                    x: frame.minX + CGFloat(direction.colDelta) * frame.width,
                    y: frame.minY + CGFloat(direction.rowDelta) * frame.height,
                    width: frame.width,
                    height: frame.height
                )

                let hotZone = snapHotZone(for: frame, direction: direction, margin: snapMargin)
                guard hotZone.contains(dragPoint) else { continue }
                let dist = hypot(dragPoint.x - previewRect.midX, dragPoint.y - previewRect.midY)
                let candidate = CombiSnapCandidate(
                    targetCoord: targetCoord,
                    anchorItemID: anchorID,
                    direction: direction,
                    previewRect: previewRect
                )
                if best == nil || dist < best!.distance {
                    best = (dist, candidate)
                }
            }
        }

        return best?.candidate
    }

    /// Finds the nearest cardinal snap target when dragging a loose thumbnail near another loose thumbnail.
    public static func findLooseTileSnapTarget(
        dragPoint: CGPoint,
        draggedItemID: UUID,
        looseTileFrames: [UUID: CGRect],
        snapMargin: CGFloat = 42.0
    ) -> CombiSnapCandidate? {
        var best: (distance: CGFloat, candidate: CombiSnapCandidate)?

        for (anchorID, frame) in looseTileFrames where anchorID != draggedItemID {
            let expanded = frame.insetBy(dx: -snapMargin, dy: -snapMargin)
            guard expanded.contains(dragPoint) else { continue }

            let dx = dragPoint.x - frame.midX
            let dy = dragPoint.y - frame.midY

            let direction: CombiSnapDirection
            if abs(dx) >= abs(dy) {
                direction = dx >= 0 ? .right : .left
            } else {
                direction = dy >= 0 ? .bottom : .top
            }

            let previewRect = CGRect(
                x: frame.minX + CGFloat(direction.colDelta) * frame.width,
                y: frame.minY + CGFloat(direction.rowDelta) * frame.height,
                width: frame.width,
                height: frame.height
            )
            let dist = hypot(dx, dy)
            let candidate = CombiSnapCandidate(
                targetCoord: GridCoord(row: direction.rowDelta, col: direction.colDelta),
                anchorItemID: anchorID,
                direction: direction,
                previewRect: previewRect
            )
            if best == nil || dist < best!.distance {
                best = (dist, candidate)
            }
        }

        return best?.candidate
    }

    private static func snapHotZone(for frame: CGRect, direction: CombiSnapDirection, margin: CGFloat) -> CGRect {
        switch direction {
        case .top:
            return CGRect(x: frame.minX - margin * 0.25, y: frame.minY - frame.height - margin * 0.4, width: frame.width + margin * 0.5, height: frame.height + margin * 0.65)
        case .bottom:
            return CGRect(x: frame.minX - margin * 0.25, y: frame.maxY - margin * 0.25, width: frame.width + margin * 0.5, height: frame.height + margin * 0.65)
        case .left:
            return CGRect(x: frame.minX - frame.width - margin * 0.4, y: frame.minY - margin * 0.25, width: frame.width + margin * 0.65, height: frame.height + margin * 0.5)
        case .right:
            return CGRect(x: frame.maxX - margin * 0.25, y: frame.minY - margin * 0.25, width: frame.width + margin * 0.65, height: frame.height + margin * 0.5)
        }
    }
}

/// High-resolution CoreGraphics Aspect-Fit stitcher for Combi Mode layouts.
public enum WorkbenchCombiRenderer {
    public struct StitchResult: @unchecked Sendable {
        public let image: CGImage
        public let logicalSize: CGSize
        public let scaleFactor: CGFloat
    }

    /// Stitches a valid solid-rectangle layout (`>= 2` items, `<= 3×3`) into a new Retina `CGImage`.
    /// - 1×N horizontal strip: equal-height proportional scaling, seamless join.
    /// - N×1 vertical strip: equal-width proportional scaling, seamless join.
    /// - M×N grid (`M >= 2 && N >= 2`): per-column max width × per-row max height, centered Aspect-Fit on white `#FFFFFF`.
    public static func stitch(
        slots: [GridCoord: UUID],
        itemsByID: [UUID: WorkbenchItem],
        options: CombiStitchOptions = .default,
        maxCanvasSide: Int = 8192
    ) -> StitchResult? {
        guard case .valid(let rows, let cols, _) = CombiLayoutValidator.validate(slots: slots) else {
            return nil
        }
        guard let minRow = slots.keys.map(\.row).min(),
              let minCol = slots.keys.map(\.col).min() else {
            return nil
        }

        // Build normalized 2D lookup table
        var grid = Array(repeating: Array<WorkbenchItem?>(repeating: nil, count: cols), count: rows)
        var maxScale: CGFloat = 1.0
        for (coord, itemID) in slots {
            guard let item = itemsByID[itemID] else { return nil }
            grid[coord.row - minRow][coord.col - minCol] = item
            maxScale = max(maxScale, item.scaleFactor)
        }

        let gapPx = (CGFloat(options.spacing.rawValue) * maxScale).rounded()
        let outerPadPx = gapPx

        var cellRects = Array(repeating: Array<CGRect>(repeating: .zero, count: cols), count: rows)
        var rawTotalW: CGFloat = 0
        var rawTotalH: CGFloat = 0

        if rows == 1 {
            // 1×N horizontal strip normalized to tallest image height
            let targetHeight = CGFloat(grid[0].compactMap { $0?.pixelHeight }.max() ?? 1)
            var cursorX: CGFloat = outerPadPx
            for c in 0..<cols {
                guard let item = grid[0][c] else { return nil }
                let scaledW = max(1, (CGFloat(item.pixelWidth) * targetHeight / CGFloat(max(1, item.pixelHeight))).rounded())
                cellRects[0][c] = CGRect(x: cursorX, y: outerPadPx, width: scaledW, height: targetHeight)
                cursorX += scaledW + (c < cols - 1 ? gapPx : 0)
            }
            rawTotalW = cursorX + outerPadPx
            rawTotalH = targetHeight + outerPadPx * 2
        } else if cols == 1 {
            // N×1 vertical strip normalized to widest image width
            let targetWidth = CGFloat(grid.compactMap { $0[0]?.pixelWidth }.max() ?? 1)
            var cursorY: CGFloat = outerPadPx
            for r in 0..<rows {
                guard let item = grid[r][0] else { return nil }
                let scaledH = max(1, (CGFloat(item.pixelHeight) * targetWidth / CGFloat(max(1, item.pixelWidth))).rounded())
                cellRects[r][0] = CGRect(x: outerPadPx, y: cursorY, width: targetWidth, height: scaledH)
                cursorY += scaledH + (r < rows - 1 ? gapPx : 0)
            }
            rawTotalW = targetWidth + outerPadPx * 2
            rawTotalH = cursorY + outerPadPx
        } else {
            // M×N grid (M >= 2, N >= 2)
            var colWidths = [CGFloat](repeating: 0, count: cols)
            var rowHeights = [CGFloat](repeating: 0, count: rows)
            for r in 0..<rows {
                for c in 0..<cols {
                    guard let item = grid[r][c] else { return nil }
                    colWidths[c] = max(colWidths[c], CGFloat(item.pixelWidth))
                    rowHeights[r] = max(rowHeights[r], CGFloat(item.pixelHeight))
                }
            }

            var yCursor: CGFloat = outerPadPx
            for r in 0..<rows {
                var xCursor: CGFloat = outerPadPx
                let rh = rowHeights[r]
                for c in 0..<cols {
                    let cw = colWidths[c]
                    cellRects[r][c] = CGRect(x: xCursor, y: yCursor, width: cw, height: rh)
                    xCursor += cw + (c < cols - 1 ? gapPx : 0)
                }
                rawTotalW = max(rawTotalW, xCursor + outerPadPx)
                yCursor += rh + (r < rows - 1 ? gapPx : 0)
            }
            rawTotalH = yCursor + outerPadPx
        }

        guard rawTotalW >= 1, rawTotalH >= 1 else { return nil }

        // Uniform safety cap to prevent unbounded memory allocations on huge Retina composites
        let maxSideF = CGFloat(max(64, maxCanvasSide))
        let downscale = min(1.0, min(maxSideF / rawTotalW, maxSideF / rawTotalH))
        let outW = max(1, Int((rawTotalW * downscale).rounded()))
        let outH = max(1, Int((rawTotalH * downscale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        if let bgColor = options.background.cgColor {
            ctx.setFillColor(bgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        } else {
            ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        }
        ctx.interpolationQuality = .high

        for r in 0..<rows {
            for c in 0..<cols {
                guard let item = grid[r][c] else { continue }
                let rawCell = cellRects[r][c]
                let scaledCell = CGRect(
                    x: rawCell.minX * downscale,
                    y: CGFloat(outH) - rawCell.maxY * downscale, // Flip top-down row index to CG bottom-left Y
                    width: rawCell.width * downscale,
                    height: rawCell.height * downscale
                )
                let drawRect = aspectFitRect(
                    imageSize: CGSize(width: item.pixelWidth, height: item.pixelHeight),
                    inside: scaledCell
                )
                ctx.draw(item.image, in: drawRect)
            }
        }

        guard let outputImage = ctx.makeImage() else { return nil }
        let logicalSize = CGSize(
            width: CGFloat(outputImage.width) / maxScale,
            height: CGFloat(outputImage.height) / maxScale
        )
        return StitchResult(image: outputImage, logicalSize: logicalSize, scaleFactor: maxScale)
    }

    private static func aspectFitRect(imageSize: CGSize, inside target: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, target.width > 0, target.height > 0 else {
            return target
        }
        let scale = min(target.width / imageSize.width, target.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: target.midX - w / 2.0,
            y: target.midY - h / 2.0,
            width: w,
            height: h
        )
    }
}
