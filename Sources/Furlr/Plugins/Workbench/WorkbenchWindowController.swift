import AppKit
import SwiftUI

/// Independent resizable/draggable/minimizable/maximizable window hosting the Workbench UI.
/// Forwards key equivalents cleanly to the enlarged image editor when active.
@MainActor
public final class WorkbenchWindow: NSWindow {
    weak var enlargedBridge: WorkbenchEnlargedEditorBridge?
    var isEnlargedEditorActive: (() -> Bool)?
    var onDismissReadOnlyPreview: (() -> Bool)?

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEnlargedEditorActive?() == true,
           enlargedBridge?.handleKeyEquivalent(event) == true {
            return true
        }
        if event.keyCode == 53, onDismissReadOnlyPreview?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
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

        self.window = panel
        panel.makeKeyAndOrderFront(nil)
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    /// Temporarily hides the Workbench window during a capture session without discarding state,
    /// so it never obscures the desktop region being captured.
    public func temporarilyHideForCapture() {
        guard registry.autoHideWorkbenchOnCapture, let window, window.isVisible else {
            wasVisibleBeforeCapture = false
            return
        }
        wasVisibleBeforeCapture = true
        window.orderOut(nil)
    }

    /// Restores the Workbench window if it was temporarily hidden for capture.
    public func restoreAfterCaptureIfNeeded() {
        guard wasVisibleBeforeCapture else { return }
        wasVisibleBeforeCapture = false
        guard registry.isEnabled(.workbench) else { return }
        window?.orderFront(nil)
    }

    /// Hides the Workbench window without discarding in-memory screenshots.
    public func hide() {
        wasVisibleBeforeCapture = false
        enlargedBridge.teardown()
        store.enlargedItemID = nil
        hotkeyManager.setSuspended(false, reason: .textInputActive)
        window?.orderOut(nil)
    }

    public func syncWithRegistry() {
        enlargedBridge.syncWithRegistry()
    }

    /// Fully tears down the window and clears all in-memory Workbench images/caches.
    public func tearDownAndClear() {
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
