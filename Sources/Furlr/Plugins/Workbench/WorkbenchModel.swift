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

    public var enlargedItemID: UUID?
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
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        var rect = CGRect(origin: .zero, size: nsImage.size)
        guard let cgImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else {
            return nil
        }
        let scale: CGFloat = (nsImage.size.width > 0)
            ? max(1.0, (CGFloat(cgImage.width) / nsImage.size.width).rounded())
            : 2.0
        let logical = CGSize(
            width: CGFloat(cgImage.width) / scale,
            height: CGFloat(cgImage.height) / scale
        )
        return append(image: cgImage, logicalSize: logical, scaleFactor: scale, isCombiResult: false)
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

    @discardableResult
    public func remove(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: idx)
        if enlargedItemID == id {
            enlargedItemID = nil
        }
        freeSnapCluster.remove(itemID: id)
        gridTemplateSlots = gridTemplateSlots.filter { $0.value != id }
        return true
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
        freeSnapCluster.clear()
        gridTemplateSlots.removeAll()
    }
}
