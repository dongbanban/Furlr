import AppKit
import Carbon.HIToolbox
import Observation

/// Manages Carbon global hotkeys without requiring Accessibility permission.
///
/// Automatically unregisters the global hotkey whenever any suspension reason is active
/// (e.g. user paused hotkey, text annotation input focused, Settings Center active, or
/// capture overlay open) so default `⌘A` never interferes with Select All in text editors.
@MainActor
@Observable
public final class HotkeyManager {
    public enum SuspendReason: String, Hashable, Sendable {
        case userPaused
        case textInputActive
        case settingsWindowActive
        case captureSessionActive
        case recordingShortcut
        case editorWindowActive
    }

    public private(set) var currentSpec: HotkeySpec
    public private(set) var suspendReasons: Set<SuspendReason> = []
    public private(set) var isRegistered: Bool = false
    public private(set) var lastRegistrationStatus: OSStatus = noErr

    public var isUserPaused: Bool {
        suspendReasons.contains(.userPaused)
    }

    public var onTrigger: (() -> Void)?

    private final class CarbonHandles: @unchecked Sendable {
        var eventHandlerRef: EventHandlerRef?
        var hotKeyRef: EventHotKeyRef?

        deinit {
            if let ref = hotKeyRef {
                UnregisterEventHotKey(ref)
            }
            if let handler = eventHandlerRef {
                RemoveEventHandler(handler)
            }
        }
    }

    private let handles = CarbonHandles()
    private static let hotKeySignature: OSType = 0x46524C52 // 'FRLR'
    private static let hotKeyID: UInt32 = 1

    public init(spec: HotkeySpec = .defaultCapture) {
        self.currentSpec = spec
    }

    public func start() {
        installEventHandlerIfNeeded()
        reconcileRegistration()
    }

    public func stop() {
        unregisterHotKey()
        if let handler = handles.eventHandlerRef {
            RemoveEventHandler(handler)
            handles.eventHandlerRef = nil
        }
    }

    public func updateSpec(_ spec: HotkeySpec) {
        guard spec.isValid else { return }
        currentSpec = spec
        reconcileRegistration()
    }

    public func setSuspended(_ suspended: Bool, reason: SuspendReason) {
        if suspended {
            suspendReasons.insert(reason)
        } else {
            suspendReasons.remove(reason)
        }
        reconcileRegistration()
    }

    public func toggleUserPause() {
        setSuspended(!isUserPaused, reason: .userPaused)
    }

    /// Clears window-focus-scoped suspension reasons whenever Furlr resigns active so a
    /// missed window delegate callback can never leave the global capture hotkey stuck off.
    public func clearWindowFocusSuspensions() {
        let focusReasons: Set<SuspendReason> = [
            .settingsWindowActive,
            .editorWindowActive,
            .recordingShortcut,
            .textInputActive
        ]
        let next = suspendReasons.subtracting(focusReasons)
        if next != suspendReasons {
            suspendReasons = next
            reconcileRegistration()
        }
    }

    /// Re-installs the Carbon handler & hotkey registration (e.g. after macOS sleep/wake).
    public func reRegisterIfNeeded() {
        reconcileRegistration()
    }

    private func reconcileRegistration() {
        unregisterHotKey()
        guard suspendReasons.isEmpty, currentSpec.isValid else {
            lastRegistrationStatus = noErr
            return
        }
        installEventHandlerIfNeeded()
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
        let status = RegisterEventHotKey(
            currentSpec.keyCode,
            currentSpec.carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &handles.hotKeyRef
        )
        lastRegistrationStatus = status
        isRegistered = (status == noErr && handles.hotKeyRef != nil)
    }

    private func unregisterHotKey() {
        if let ref = handles.hotKeyRef {
            UnregisterEventHotKey(ref)
            handles.hotKeyRef = nil
        }
        isRegistered = false
    }

    private func installEventHandlerIfNeeded() {
        guard handles.eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var pressedID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &pressedID
            )
            guard status == noErr,
                  pressedID.signature == HotkeyManager.hotKeySignature,
                  pressedID.id == HotkeyManager.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated {
                manager.handleHotKeyPressed()
            }
            return noErr
        }

        InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            1,
            &eventSpec,
            userData,
            &handles.eventHandlerRef
        )
    }

    private func handleHotKeyPressed() {
        guard suspendReasons.isEmpty else { return }
        onTrigger?()
    }
}
