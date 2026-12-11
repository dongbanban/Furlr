import CoreGraphics
import Foundation
import Observation

/// Core baseline non-destructive annotation state store with selection, secondary editing,
/// snapshot-based `Undo / Redo`, and automatic counter step renumbering.
@MainActor
@Observable
public final class AnnotationDocument {
    public private(set) var items: [AnnotationItem] = []
    public var selectedItemID: UUID?

    private var undoStack: [[AnnotationItem]] = []
    private var redoStack: [[AnnotationItem]] = []
    private var pendingGestureBaseline: [AnnotationItem]?

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var hasMosaicItems: Bool {
        items.contains(where: \.isMosaic)
    }

    public var selectedItem: AnnotationItem? {
        guard let id = selectedItemID else { return nil }
        return items.first { $0.id == id }
    }

    public var nextCounterNumber: Int {
        items.filter(\.isCounter).count + 1
    }

    public init(items: [AnnotationItem] = []) {
        self.items = items
    }

    // MARK: - Snapshot Mutation API

    /// Appends a single annotation item and records an undo snapshot.
    public func append(_ item: AnnotationItem, select: Bool = true) {
        pushUndoSnapshot(items)
        items.append(item)
        if select {
            selectedItemID = item.id
        }
    }

    /// Appends a batch of items atomically (e.g. Smart Redact auto-generated mosaic boxes).
    public func appendBatch(_ newItems: [AnnotationItem]) {
        guard !newItems.isEmpty else { return }
        pushUndoSnapshot(items)
        items.append(contentsOf: newItems)
        selectedItemID = newItems.last?.id
    }

    /// Captures a baseline snapshot at the start of a continuous drag/resize gesture.
    public func beginInteractiveEdit() {
        if pendingGestureBaseline == nil {
            pendingGestureBaseline = items
        }
    }

    /// Live-updates an item during an interactive drag/resize without spamming the undo stack.
    public func updateInteractiveItem(_ updated: AnnotationItem) {
        guard let index = items.firstIndex(where: { $0.id == updated.id }) else { return }
        items[index] = updated
    }

    /// Commits a continuous interactive gesture as a single undo entry if anything changed.
    public func commitInteractiveEdit() {
        defer { pendingGestureBaseline = nil }
        guard let baseline = pendingGestureBaseline, baseline != items else { return }
        pushUndoSnapshot(baseline)
    }

    /// Cancels an in-progress interactive gesture and restores its baseline.
    public func cancelInteractiveEdit() {
        defer { pendingGestureBaseline = nil }
        if let baseline = pendingGestureBaseline {
            items = baseline
        }
    }

    /// Replaces an item atomically with an undo snapshot (e.g. text re-edit commit).
    public func replaceItem(_ updated: AnnotationItem) {
        guard let index = items.firstIndex(where: { $0.id == updated.id }) else { return }
        guard items[index] != updated else { return }
        pushUndoSnapshot(items)
        items[index] = updated
    }

    /// Recolors the currently selected item if it supports color styling.
    @discardableResult
    public func recolorSelectedItem(to color: AnnotationColorPreset) -> Bool {
        guard let id = selectedItemID,
              let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let updated = items[index].withColor(color)
        guard updated != items[index] else { return false }
        pushUndoSnapshot(items)
        items[index] = updated
        return true
    }

    /// Updates font size on the currently selected text item, if any.
    @discardableResult
    public func resizeSelectedText(to fontSize: CGFloat) -> Bool {
        guard let id = selectedItemID,
              let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let updated = items[index].withFontSize(fontSize)
        guard updated != items[index] else { return false }
        pushUndoSnapshot(items)
        items[index] = updated
        return true
    }

    /// Updates presentation style (plain / pill / callout) on the currently selected text item, if any.
    @discardableResult
    public func restyleSelectedText(to style: TextAnnotationStyle, clampedTo bounds: CGRect? = nil) -> Bool {
        guard let id = selectedItemID,
              let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let updated = items[index].withTextStyle(style, clampedTo: bounds)
        guard updated != items[index] else { return false }
        pushUndoSnapshot(items)
        items[index] = updated
        return true
    }

    /// Replaces the entire items array without pushing an annotation undo snapshot
    /// and resets per-image annotation undo/redo stacks (used when syncing with fold-cut image snapshots).
    public func replaceAllItemsWithoutUndo(_ newItems: [AnnotationItem]) {
        items = newItems
        undoStack.removeAll()
        redoStack.removeAll()
        pendingGestureBaseline = nil
        reconcileSelection()
    }

    /// Deletes the currently selected item (automatically renumbering remaining counter badges).
    @discardableResult
    public func deleteSelectedItem() -> Bool {
        guard let id = selectedItemID else { return false }
        return deleteItem(id: id)
    }

    /// Deletes a specific item by ID and renumbers counter badges sequentially (`1, 2, 3...`).
    @discardableResult
    public func deleteItem(id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        pushUndoSnapshot(items)
        let wasCounter = items[index].isCounter
        items.remove(at: index)
        if selectedItemID == id {
            selectedItemID = nil
        }
        if wasCounter {
            renumberCountersInPlace()
        }
        return true
    }

    // MARK: - Undo / Redo

    @discardableResult
    public func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        redoStack.append(items)
        items = previous
        reconcileSelection()
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(items)
        items = next
        reconcileSelection()
        return true
    }

    public func clearAll() {
        items.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        pendingGestureBaseline = nil
        selectedItemID = nil
    }

    // MARK: - Hit Testing

    /// Hit-tests selected item handles first, then item bodies from top-most to bottom-most.
    public func hitTest(at point: CGPoint) -> (item: AnnotationItem, handle: AnnotationHandle)? {
        if let selected = selectedItem, let handle = selected.hitTestHandle(at: point) {
            return (selected, handle)
        }
        for item in items.reversed() {
            if item.hitTestBody(at: point) {
                return (item, .body)
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func pushUndoSnapshot(_ snapshot: [AnnotationItem]) {
        undoStack.append(snapshot)
        redoStack.removeAll()
    }

    private func reconcileSelection() {
        if let id = selectedItemID, !items.contains(where: { $0.id == id }) {
            selectedItemID = nil
        }
    }

    private func renumberCountersInPlace() {
        var nextNumber = 1
        for index in items.indices {
            if case .counter(let center, _, let color, let radius) = items[index].kind {
                items[index].kind = .counter(center: center, number: nextNumber, color: color, radius: radius)
                nextNumber += 1
            }
        }
    }
}
