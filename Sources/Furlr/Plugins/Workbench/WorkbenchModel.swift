import AppKit
import CoreGraphics
import Foundation
import Observation

/// A single screenshot or stitched Combi result held purely in memory inside the Workbench session.
/// Maintains a lightweight `<= 256×256` thumbnail `CGImage` for smooth grid/Combi rendering while
/// preserving the full-resolution Retina `image` for enlarged viewing, editing, and Combi stitching.
public struct WorkbenchItem: Identifiable, @unchecked Sendable {
    public let id: UUID
    public var image: CGImage {
        didSet {
            thumbnailImage = Self.makeThumbnail(from: image)
        }
    }
    public private(set) var thumbnailImage: CGImage
    public var logicalSize: CGSize
    public var scaleFactor: CGFloat
    public let createdAt: Date
    public var isCombiResult: Bool

    public var pixelWidth: Int { image.width }
    public var pixelHeight: Int { image.height }

    public init(
        id: UUID = UUID(),
        image: CGImage,
        logicalSize: CGSize,
        scaleFactor: CGFloat = 2.0,
        createdAt: Date = Date(),
        isCombiResult: Bool = false
    ) {
        self.id = id
        self.image = image
        self.thumbnailImage = Self.makeThumbnail(from: image)
        let safeScale = max(1.0, scaleFactor)
        self.scaleFactor = safeScale
        if logicalSize.width > 0, logicalSize.height > 0 {
            self.logicalSize = logicalSize
        } else {
            self.logicalSize = CGSize(
                width: CGFloat(image.width) / safeScale,
                height: CGFloat(image.height) / safeScale
            )
        }
        self.createdAt = createdAt
        self.isCombiResult = isCombiResult
    }

    @MainActor
    public func makeNSImage() -> NSImage {
        NSImage(cgImage: image, size: logicalSize)
    }

    @MainActor
    public func makeThumbnailNSImage() -> NSImage {
        NSImage(
            cgImage: thumbnailImage,
            size: NSSize(width: thumbnailImage.width, height: thumbnailImage.height)
        )
    }

    public static func makeThumbnail(from source: CGImage, maxSide: Int = 256) -> CGImage {
        let w = source.width
        let h = source.height
        guard w > 0, h > 0 else { return source }
        if w <= maxSide && h <= maxSide {
            return source
        }
        let scale = min(CGFloat(maxSide) / CGFloat(w), CGFloat(maxSide) / CGFloat(h))
        let outW = max(1, Int((CGFloat(w) * scale).rounded()))
        let outH = max(1, Int((CGFloat(h) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return source
        }
        ctx.interpolationQuality = .medium
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage() ?? source
    }
}

/// Spacing preset (in logical points) between cells in Combi Mode stitched output.
public enum CombiSpacingPreset: Int, CaseIterable, Identifiable, Sendable {
    case none = 0
    case compact = 8
    case wide = 16

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .none: return "无间隙"
        case .compact: return "细"
        case .wide: return "宽"
        }
    }

    public var shortTitle: String {
        switch self {
        case .none: return "无"
        case .compact: return "细"
        case .wide: return "宽"
        }
    }

    public var tooltipDetail: String {
        switch self {
        case .none: return "图片紧贴无缝拼接 (0pt)"
        case .compact: return "图片之间保留 8pt 细腻留白"
        case .wide: return "图片之间保留 16pt 宽幅留白"
        }
    }

    /// Scaled gap in points for live Combi stage preview.
    public var previewGap: CGFloat {
        switch self {
        case .none: return 0
        case .compact: return 5
        case .wide: return 10
        }
    }
}

/// Canvas background fill used for Aspect-Fit padding and spacing gaps in Combi stitched output.
public enum CombiBackgroundPreset: String, CaseIterable, Identifiable, Sendable {
    case white
    case darkGray
    case transparent

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .white: return "白底"
        case .darkGray: return "深灰"
        case .transparent: return "透明"
        }
    }

    public var tooltipDetail: String {
        switch self {
        case .white: return "留白与间隙使用纯白衬底"
        case .darkGray: return "留白与间隙使用深灰衬底"
        case .transparent: return "留白与间隙保留透明通道 (PNG)"
        }
    }

    public var cgColor: CGColor? {
        switch self {
        case .white:
            return CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .darkGray:
            return CGColor(srgbRed: 0.12, green: 0.125, blue: 0.14, alpha: 1.0)
        case .transparent:
            return nil
        }
    }
}

/// Rendering options controlling Combi Mode spacing and background fill.
public struct CombiStitchOptions: Equatable, Sendable {
    public var spacing: CombiSpacingPreset
    public var background: CombiBackgroundPreset

    public static let `default` = CombiStitchOptions(spacing: .none, background: .white)

    public init(spacing: CombiSpacingPreset = .none, background: CombiBackgroundPreset = .white) {
        self.spacing = spacing
        self.background = background
    }
}

/// Interaction style inside Combi Mode.
public enum CombiInteractionStyle: String, CaseIterable, Identifiable, Sendable {
    case freeSnap = "自由吸附"
    case gridTemplate = "网格模板"

    public var id: String { rawValue }
}

/// Grid template dimension presets for Combi Mode (`2×2`, `2×3`, `3×2`, `3×3`).
public enum CombiGridPreset: String, CaseIterable, Identifiable, Sendable {
    case twoByTwo = "2x2"
    case twoByThree = "2x3"
    case threeByTwo = "3x2"
    case threeByThree = "3x3"

    public var id: String { rawValue }

    public var rows: Int {
        switch self {
        case .twoByTwo, .twoByThree: return 2
        case .threeByTwo, .threeByThree: return 3
        }
    }

    public var cols: Int {
        switch self {
        case .twoByTwo, .threeByTwo: return 2
        case .twoByThree, .threeByThree: return 3
        }
    }

    public var title: String {
        switch self {
        case .twoByTwo: return "2×2"
        case .twoByThree: return "2×3"
        case .threeByTwo: return "3×2"
        case .threeByThree: return "3×3"
        }
    }
}

/// Zero-based row/column coordinate in a Combi layout grid.
public struct GridCoord: Hashable, Sendable, Comparable {
    public let row: Int
    public let col: Int

    public init(row: Int, col: Int) {
        self.row = row
        self.col = col
    }

    public static func < (lhs: GridCoord, rhs: GridCoord) -> Bool {
        if lhs.row != rhs.row {
            return lhs.row < rhs.row
        }
        return lhs.col < rhs.col
    }
}

/// Cardinal edge directions for free-snap Combi interaction (row increases downward, col increases rightward).
public enum CombiSnapDirection: CaseIterable, Sendable {
    case top
    case bottom
    case left
    case right

    public var rowDelta: Int {
        switch self {
        case .top: return -1
        case .bottom: return 1
        case .left, .right: return 0
        }
    }

    public var colDelta: Int {
        switch self {
        case .left: return -1
        case .right: return 1
        case .top, .bottom: return 0
        }
    }
}

/// Result of checking whether a Combi placement forms a valid solid rectangle (`>= 2` items, `<= 3×3`).
public enum CombiValidationResult: Equatable, Sendable {
    case valid(rows: Int, cols: Int, count: Int)
    case tooFewItems(count: Int)
    case exceedsMaxGrid(rows: Int, cols: Int)
    case notRectangular(rows: Int, cols: Int, missingSlots: [GridCoord])

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var statusMessage: String {
        switch self {
        case .valid(let rows, let cols, let count):
            return "\(rows)×\(cols) 布局已就绪（\(count) 张），点击保存即可合成"
        case .tooFewItems(let count):
            return count == 0
                ? "至少需要 2 张图片才能拼接"
                : "已放入 1 张，还需至少再拖入 1 张图片"
        case .exceedsMaxGrid(let rows, let cols):
            return "当前跨度 \(rows)×\(cols) 超出最大 3×3 宫格限制"
        case .notRectangular(let rows, let cols, let missing):
            return "当前 \(rows)×\(cols) 布局存在 \(missing.count) 处空缺，请补齐为完整矩形或宫格"
        }
    }
}

/// Pure geometric helper for marquee (drag-box) selection in the Workbench Normal Gallery.
public enum WorkbenchSelectionGeometry {
    /// Returns the normalized positive-size rectangle spanning `start` and `current`.
    public static func marqueeRect(from start: CGPoint, to current: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    /// Returns all item IDs whose layout frame intersects `marqueeRect`.
    public static func intersectingItemIDs(
        marqueeRect: CGRect,
        itemFrames: [UUID: CGRect]
    ) -> Set<UUID> {
        guard marqueeRect.width > 0 || marqueeRect.height > 0 else { return [] }
        var result: Set<UUID> = []
        for (id, frame) in itemFrames where frame.intersects(marqueeRect) {
            result.insert(id)
        }
        return result
    }

    /// Computes the updated selection set given an initial selection before marquee drag,
    /// the items intersecting the current marquee rectangle, and whether additive modifiers
    /// (Shift / Command) are active.
    public static func resolvedSelection(
        initialSelection: Set<UUID>,
        intersectedIDs: Set<UUID>,
        additive: Bool
    ) -> Set<UUID> {
        additive ? initialSelection.union(intersectedIDs) : intersectedIDs
    }
}

/// Observable in-memory session store backing the Workbench window.
@MainActor
@Observable
public final class WorkbenchStore {
    public private(set) var items: [WorkbenchItem] = []

    /// Controlled solely by the Switch inside the Workbench window (never in Settings Center).
    public var isCombiMode: Bool = false {
        didSet {
            if isCombiMode {
                enlargedItemID = nil
                if isBatchSelecting {
                    isBatchSelecting = false
                }
            }
        }
    }

    /// Whether the Normal Mode gallery is currently in batch selection mode.
    public var isBatchSelecting: Bool = false {
        didSet {
            if isBatchSelecting {
                if items.isEmpty {
                    isBatchSelecting = false
                    return
                }
                if enlargedItemID != nil {
                    enlargedItemID = nil
                }
                if isCombiMode {
                    isCombiMode = false
                }
            } else {
                selectedItemIDs.removeAll()
                lastSelectedItemID = nil
                isBatchDeleteConfirmationPresented = false
            }
        }
    }

    /// Item IDs currently checked in batch selection mode.
    public private(set) var selectedItemIDs: Set<UUID> = []

    /// Anchor item ID used for Shift+Click contiguous range selection.
    public private(set) var lastSelectedItemID: UUID?

    /// Controls visibility of the anchored batch-delete confirmation popover.
    public var isBatchDeleteConfirmationPresented: Bool = false {
        didSet {
            if isBatchDeleteConfirmationPresented && (!isBatchSelecting || selectedItemIDs.isEmpty) {
                isBatchDeleteConfirmationPresented = false
            }
        }
    }

    public var combiInteractionStyle: CombiInteractionStyle = .freeSnap
    public var combiGridPreset: CombiGridPreset = .twoByTwo {
        didSet {
            let maxRow = combiGridPreset.rows - 1
            let maxCol = combiGridPreset.cols - 1
            gridTemplateSlots = gridTemplateSlots.filter { coord, _ in
                coord.row >= 0 && coord.col >= 0 && coord.row <= maxRow && coord.col <= maxCol
            }
        }
    }

    public var enlargedItemID: UUID? {
        didSet {
            if enlargedItemID != nil && isBatchSelecting {
                isBatchSelecting = false
            }
        }
    }
    public var freeSnapCluster: CombiCluster = CombiCluster()
    public var gridTemplateSlots: [GridCoord: UUID] = [:]
    public var combiSpacing: CombiSpacingPreset = .none
    public var combiBackground: CombiBackgroundPreset = .white

    public var combiStitchOptions: CombiStitchOptions {
        CombiStitchOptions(spacing: combiSpacing, background: combiBackground)
    }

    public init() {}

    /// Imports an external image file (PNG/JPEG/HEIC/TIFF/WebP) dropped onto the Workbench.
    @discardableResult
    public func importImage(from url: URL) -> WorkbenchItem? {
        if let decoded = ClipboardImageReader.decodeImage(fromFileURL: url) {
            return append(
                image: decoded.image,
                logicalSize: decoded.logicalSize,
                scaleFactor: decoded.scaleFactor,
                isCombiResult: false
            )
        }
        guard let nsImage = NSImage(contentsOf: url),
              let decoded = ClipboardImageReader.decodeImage(from: nsImage, sourceFilename: url.lastPathComponent) else {
            return nil
        }
        return append(
            image: decoded.image,
            logicalSize: decoded.logicalSize,
            scaleFactor: decoded.scaleFactor,
            isCombiResult: false
        )
    }

    /// Imports the current image from `pasteboard` (direct bitmap or Finder image file URL) into the Workbench.
    @discardableResult
    public func importImage(from pasteboard: NSPasteboard = .general) -> WorkbenchItem? {
        guard let decoded = ClipboardImageReader.readImage(from: pasteboard) else {
            return nil
        }
        return append(
            image: decoded.image,
            logicalSize: decoded.logicalSize,
            scaleFactor: decoded.scaleFactor,
            isCombiResult: false
        )
    }

    public var enlargedItem: WorkbenchItem? {
        guard let enlargedItemID else { return nil }
        return items.first { $0.id == enlargedItemID }
    }

    public var itemsByID: [UUID: WorkbenchItem] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    }

    @discardableResult
    public func append(
        image: CGImage,
        logicalSize: CGSize = .zero,
        scaleFactor: CGFloat = 2.0,
        isCombiResult: Bool = false
    ) -> WorkbenchItem {
        let item = WorkbenchItem(
            image: image,
            logicalSize: logicalSize,
            scaleFactor: scaleFactor,
            isCombiResult: isCombiResult
        )
        items.append(item)
        return item
    }

    @discardableResult
    public func updateImage(
        for id: UUID,
        image: CGImage,
        logicalSize: CGSize,
        scaleFactor: CGFloat
    ) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].image = image
        items[idx].scaleFactor = max(1.0, scaleFactor)
        items[idx].logicalSize = logicalSize
        return true
    }

    public var selectedCount: Int {
        selectedItemIDs.count
    }

    public var isAllSelected: Bool {
        !items.isEmpty && selectedItemIDs.count == items.count
    }

    public func isSelected(id: UUID) -> Bool {
        selectedItemIDs.contains(id)
    }

    public func enterBatchSelection(initialSelection id: UUID? = nil) {
        guard !items.isEmpty else { return }
        if !isBatchSelecting {
            isBatchSelecting = true
        }
        if let id, items.contains(where: { $0.id == id }) {
            selectedItemIDs.insert(id)
            lastSelectedItemID = id
        }
    }

    public func exitBatchSelection() {
        isBatchSelecting = false
    }

    public func toggleBatchSelectionMode() {
        if isBatchSelecting {
            exitBatchSelection()
        } else if !items.isEmpty {
            enterBatchSelection()
        }
    }

    public func toggleSelection(id: UUID) {
        guard items.contains(where: { $0.id == id }) else { return }
        if !isBatchSelecting {
            isBatchSelecting = true
        }
        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
            if lastSelectedItemID == id {
                lastSelectedItemID = nil
            }
            if selectedItemIDs.isEmpty {
                isBatchDeleteConfirmationPresented = false
            }
        } else {
            selectedItemIDs.insert(id)
            lastSelectedItemID = id
        }
    }

    public func selectRange(to id: UUID) {
        guard let targetIndex = items.firstIndex(where: { $0.id == id }) else { return }
        if !isBatchSelecting {
            isBatchSelecting = true
        }
        guard let anchorID = lastSelectedItemID,
              let anchorIndex = items.firstIndex(where: { $0.id == anchorID }) else {
            selectedItemIDs.insert(id)
            lastSelectedItemID = id
            return
        }
        let lower = min(anchorIndex, targetIndex)
        let upper = max(anchorIndex, targetIndex)
        for idx in lower...upper {
            selectedItemIDs.insert(items[idx].id)
        }
        lastSelectedItemID = id
    }

    public func selectAll() {
        guard !items.isEmpty else { return }
        if !isBatchSelecting {
            isBatchSelecting = true
        }
        selectedItemIDs = Set(items.map(\.id))
        lastSelectedItemID = items.last?.id
    }

    public func deselectAll() {
        selectedItemIDs.removeAll()
        lastSelectedItemID = nil
        isBatchDeleteConfirmationPresented = false
    }

    public func toggleSelectAll() {
        if isAllSelected {
            deselectAll()
        } else {
            selectAll()
        }
    }

    public func setSelected(ids: Set<UUID>) {
        guard !items.isEmpty else {
            deselectAll()
            return
        }
        let validIDs = Set(items.map(\.id))
        selectedItemIDs = ids.intersection(validIDs)
        if let last = lastSelectedItemID, !selectedItemIDs.contains(last) {
            lastSelectedItemID = nil
        }
        if selectedItemIDs.isEmpty {
            isBatchDeleteConfirmationPresented = false
        }
    }

    @discardableResult
    public func remove(id: UUID) -> Bool {
        remove(ids: [id]) > 0
    }

    /// Removes all items whose IDs are in `ids`, cascading cleanup across enlarged preview,
    /// Combi states, and batch selection state. Returns the number of items actually removed.
    @discardableResult
    public func remove(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let existingToRemove = Set(items.lazy.map(\.id).filter { ids.contains($0) })
        guard !existingToRemove.isEmpty else { return 0 }

        items.removeAll { existingToRemove.contains($0.id) }
        if let enlarged = enlargedItemID, existingToRemove.contains(enlarged) {
            enlargedItemID = nil
        }
        for id in existingToRemove {
            freeSnapCluster.remove(itemID: id)
        }
        gridTemplateSlots = gridTemplateSlots.filter { !existingToRemove.contains($0.value) }
        selectedItemIDs.subtract(existingToRemove)
        if let last = lastSelectedItemID, existingToRemove.contains(last) {
            lastSelectedItemID = nil
        }
        if selectedItemIDs.isEmpty {
            isBatchDeleteConfirmationPresented = false
        }
        if items.isEmpty {
            isBatchSelecting = false
        }
        return existingToRemove.count
    }

    /// Batch-deletes all currently selected items from the Workbench.
    /// Exits batch selection mode afterward by default (or always when the Workbench becomes empty).
    @discardableResult
    public func removeSelected(exitBatchMode: Bool = true) -> Int {
        let targets = selectedItemIDs
        guard !targets.isEmpty else { return 0 }
        let removedCount = remove(ids: targets)
        isBatchDeleteConfirmationPresented = false
        if exitBatchMode || items.isEmpty {
            isBatchSelecting = false
        }
        return removedCount
    }

    public func moveItem(id: UUID, toIndex targetIndex: Int) {
        guard let sourceIndex = items.firstIndex(where: { $0.id == id }) else { return }
        let clampedTarget = min(max(0, targetIndex), items.count - 1)
        guard sourceIndex != clampedTarget else { return }
        let element = items.remove(at: sourceIndex)
        items.insert(element, at: clampedTarget)
    }

    public func moveItem(fromID sourceID: UUID, toID targetID: UUID) {
        guard sourceID != targetID,
              let sourceIndex = items.firstIndex(where: { $0.id == sourceID }),
              let targetIndex = items.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let element = items.remove(at: sourceIndex)
        items.insert(element, at: targetIndex)
    }

    public func setGridSlot(_ coord: GridCoord, itemID: UUID?) {
        guard coord.row >= 0,
              coord.col >= 0,
              coord.row < combiGridPreset.rows,
              coord.col < combiGridPreset.cols else {
            return
        }
        if let itemID {
            // Each item occupies at most one slot in the template; moving an already placed item swaps/moves cleanly.
            if let existingCoord = gridTemplateSlots.first(where: { $0.value == itemID })?.key {
                if existingCoord == coord { return }
                let displaced = gridTemplateSlots[coord]
                gridTemplateSlots[existingCoord] = displaced
            }
            gridTemplateSlots[coord] = itemID
        } else {
            gridTemplateSlots.removeValue(forKey: coord)
        }
    }

    public func resetCombiState() {
        freeSnapCluster.clear()
        gridTemplateSlots.removeAll()
    }

    public func clearAll() {
        items.removeAll()
        enlargedItemID = nil
        isCombiMode = false
        isBatchSelecting = false
        freeSnapCluster.clear()
        gridTemplateSlots.removeAll()
    }
}
