import AppKit
import QuartzCore
import SwiftUI

/// Independent resizable/draggable/minimizable/maximizable window hosting the Workbench UI.
/// Forwards key equivalents cleanly to the enlarged image editor when active, and supports
/// Normal Gallery batch selection shortcuts (`⌘A`, `⌫`/`⌘⌫`, `Esc`, `Return`).
@MainActor
public final class WorkbenchWindow: NSWindow {
    weak var enlargedBridge: WorkbenchEnlargedEditorBridge?
    var isEnlargedEditorActive: (() -> Bool)?
    var onDismissReadOnlyPreview: (() -> Bool)?
    var onGalleryKeyEvent: ((NSEvent, Bool) -> Bool)?

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEnlargedEditorActive?() == true,
           enlargedBridge?.handleKeyEquivalent(event) == true {
            return true
        }
        if event.keyCode == 53, onDismissReadOnlyPreview?() == true {
            return true
        }
        if isEnlargedEditorActive?() != true,
           onGalleryKeyEvent?(event, true) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if isEnlargedEditorActive?() != true,
           onGalleryKeyEvent?(event, false) == true {
            return
        }
        super.keyDown(with: event)
    }
}

/// Manages the lifecycle of the standalone Workbench window.
/// - Closing the window only hides it (preserving all in-memory items for re-opening from the menu bar).
/// - Disabling `plugin.workbench` in Settings or terminating Furlr destroys the window and clears memory.
@MainActor
public final class WorkbenchWindowController: NSObject, NSWindowDelegate {
    public let store: WorkbenchStore
    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager
    private let enlargedBridge = WorkbenchEnlargedEditorBridge()
    private var window: WorkbenchWindow?
    private var wasVisibleBeforeCapture: Bool = false
    /// Window IDs (Workbench + any attached popovers/child windows) temporarily hidden for an
    /// active capture session so `ScreenSnapshotService` can also hardware-exclude them.
    public private(set) var hiddenWindowIDsForActiveCapture: Set<CGWindowID> = []

    public var isWindowVisible: Bool {
        window?.isVisible == true
    }

    public init(store: WorkbenchStore, registry: FeatureRegistry, hotkeyManager: HotkeyManager) {
        self.store = store
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        super.init()
    }

    public func show() {
        guard registry.isEnabled(.workbench) else { return }

        if let existing = window {
            hiddenWindowIDsForActiveCapture.removeAll()
            existing.animationBehavior = .none
            existing.alphaValue = 1
            existing.makeKeyAndOrderFront(nil)
            if let app = NSApp {
                app.activate(ignoringOtherApps: true)
            }
            return
        }

        let rootView = WorkbenchView(
            store: store,
            registry: registry,
            hotkeyManager: hotkeyManager,
            enlargedBridge: enlargedBridge,
            targetScreenFrame: { [weak self] in
                self?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        let panel = WorkbenchWindow(contentViewController: hostingController)
        panel.title = "Furlr 工作台"
        panel.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        panel.setContentSize(NSSize(width: 780, height: 580))
        panel.minSize = NSSize(width: 560, height: 460)
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.delegate = self
        panel.enlargedBridge = enlargedBridge
        panel.isEnlargedEditorActive = { [weak self] in
            guard let self else { return false }
            return !self.store.isCombiMode && self.store.enlargedItem != nil
        }
        panel.onDismissReadOnlyPreview = { [weak self] in
            guard let self, self.store.isCombiMode, self.store.enlargedItemID != nil else { return false }
            self.store.enlargedItemID = nil
            return true
        }
        panel.onGalleryKeyEvent = { [weak self] event, isKeyEquivalent in
            guard let self else { return false }
            return self.handleGalleryKeyEvent(
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifiers: event.modifierFlags,
                isKeyEquivalent: isKeyEquivalent
            )
        }

        self.window = panel
        panel.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    /// Temporarily hides the Workbench window (and any attached child popovers) with zero fade
    /// animation during a capture session without discarding state, and returns their `CGWindowID`s
    /// so ScreenCaptureKit also hardware-excludes them from the frozen frame with 0ms delay.
    @discardableResult
    public func temporarilyHideForCapture() -> Set<CGWindowID> {
        guard registry.autoHideWorkbenchOnCapture, let window, window.isVisible else {
            wasVisibleBeforeCapture = false
            hiddenWindowIDsForActiveCapture.removeAll()
            return []
        }
        wasVisibleBeforeCapture = true
        store.isBatchDeleteConfirmationPresented = false
        var excluded: Set<CGWindowID> = []
        if window.windowNumber > 0 {
            excluded.insert(CGWindowID(window.windowNumber))
        }
        if let children = window.childWindows {
            for child in children {
                if child.windowNumber > 0 {
                    excluded.insert(CGWindowID(child.windowNumber))
                }
                child.animationBehavior = .none
                child.alphaValue = 0
                child.orderOut(nil)
            }
        }
        window.animationBehavior = .none
        window.alphaValue = 0
        window.orderOut(nil)
        CATransaction.flush()
        hiddenWindowIDsForActiveCapture = excluded
        return excluded
    }

    /// Restores the Workbench window if it was temporarily hidden for capture.
    public func restoreAfterCaptureIfNeeded() {
        hiddenWindowIDsForActiveCapture.removeAll()
        guard wasVisibleBeforeCapture else { return }
        wasVisibleBeforeCapture = false
        guard registry.isEnabled(.workbench), let window else { return }
        window.animationBehavior = .none
        window.alphaValue = 1
        window.orderFront(nil)
    }

    /// Handles Normal Gallery keyboard shortcuts for batch selection and deletion:
    /// - `⌘A`: select all screenshots (entering batch selection mode if needed)
    /// - `⌫` / `⌦` / `⌘⌫`: open batch-delete confirmation when items are selected
    /// - `Return`: confirm batch deletion when the confirmation popover is open
    /// - `Esc`: dismiss delete confirmation first, or exit batch selection mode
    @discardableResult
    public func handleGalleryKeyEvent(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifiers: NSEvent.ModifierFlags,
        isKeyEquivalent: Bool
    ) -> Bool {
        guard !store.isCombiMode, store.enlargedItem == nil else { return false }
        let flags = modifiers.intersection([.command, .control, .option, .shift])

        // Esc: dismiss batch-delete popover first, otherwise exit batch selection
        if keyCode == 53 && flags.isEmpty {
            if store.isBatchDeleteConfirmationPresented {
                store.isBatchDeleteConfirmationPresented = false
                return true
            }
            if store.isBatchSelecting {
                store.exitBatchSelection()
                return true
            }
            return false
        }

        // Return / Keypad Enter: confirm pending batch-delete popover
        if (keyCode == 36 || keyCode == 76) && flags.isEmpty && store.isBatchDeleteConfirmationPresented {
            let removedCount = store.removeSelected(exitBatchMode: true)
            if removedCount > 0, NSApp != nil {
                let screenFrame = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
                FeedbackToastHUD.shared.show(
                    message: "已删除 \(removedCount) 张截图",
                    symbol: "trash",
                    onScreen: screenFrame
                )
            }
            return true
        }

        // ⌘A: Select All in Normal Gallery
        if isKeyEquivalent,
           flags == .command,
           charactersIgnoringModifiers?.lowercased() == "a",
           !store.items.isEmpty {
            store.selectAll()
            return true
        }

        // ⌘V: Paste image from system clipboard into Workbench
        if isKeyEquivalent,
           flags == .command,
           charactersIgnoringModifiers?.lowercased() == "v" {
            _ = pasteClipboardImage(from: .general)
            return true
        }

        // ⌫ / ⌦ (keyDown) or ⌘⌫ / ⌘⌦ (keyEquivalent): trigger batch-delete confirmation
        if (keyCode == 51 || keyCode == 117),
           store.isBatchSelecting,
           store.selectedCount > 0,
           !store.isBatchDeleteConfirmationPresented {
            let matchesExpectedModifiers = isKeyEquivalent ? (flags == .command) : flags.isEmpty
            if matchesExpectedModifiers {
                store.isBatchDeleteConfirmationPresented = true
                return true
            }
        }

        return false
    }

    /// Imports an image from `pasteboard` directly into the Workbench store and shows feedback HUD.
    @discardableResult
    public func pasteClipboardImage(from pasteboard: NSPasteboard = .general) -> Bool {
        let screenFrame = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        if store.importImage(from: pasteboard) != nil {
            if NSApp != nil {
                FeedbackToastHUD.shared.show(
                    message: "已从剪贴板导入图片到工作台",
                    symbol: "doc.on.clipboard",
                    onScreen: screenFrame
                )
            }
            return true
        }
        if NSApp != nil {
            FeedbackToastHUD.shared.show(
                message: "剪贴板中没有可用图片",
                symbol: "doc.on.clipboard",
                onScreen: screenFrame,
                duration: 1.5
            )
        }
        return false
    }

    /// Hides the Workbench window without discarding in-memory screenshots.
    public func hide() {
        wasVisibleBeforeCapture = false
        hiddenWindowIDsForActiveCapture.removeAll()
        enlargedBridge.teardown()
        store.enlargedItemID = nil
        store.exitBatchSelection()
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        window?.animationBehavior = .none
        window?.orderOut(nil)
    }

    public func syncWithRegistry() {
        enlargedBridge.syncWithRegistry()
    }

    /// Fully tears down the window and clears all in-memory Workbench images/caches.
    public func tearDownAndClear() {
        wasVisibleBeforeCapture = false
        hiddenWindowIDsForActiveCapture.removeAll()
        enlargedBridge.teardown()
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        if let window {
            window.delegate = nil
            window.orderOut(nil)
            window.close()
            self.window = nil
        }
        store.clearAll()
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }
}
