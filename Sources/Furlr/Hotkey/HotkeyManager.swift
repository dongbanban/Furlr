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
    public private(set) var annotateClipboardSpec: HotkeySpec?
    public private(set) var pinClipboardSpec: HotkeySpec?
    public private(set) var delayedCaptureSpec: HotkeySpec?
    public private(set) var suspendReasons: Set<SuspendReason> = []
    public private(set) var isRegistered: Bool = false
    public private(set) var lastRegistrationStatus: OSStatus = noErr
    public private(set) var isAnnotateClipboardRegistered: Bool = false
    public private(set) var lastAnnotateClipboardRegistrationStatus: OSStatus = noErr
    public private(set) var isPinClipboardRegistered: Bool = false
    public private(set) var lastPinClipboardRegistrationStatus: OSStatus = noErr
    public private(set) var isDelayedCaptureRegistered: Bool = false
    public private(set) var lastDelayedCaptureRegistrationStatus: OSStatus = noErr

    public var isUserPaused: Bool {
        suspendReasons.contains(.userPaused)
    }

    public var hasSelectAllConflictSpec: Bool {
        currentSpec == .selectAllConflictSpec
            || annotateClipboardSpec == .selectAllConflictSpec
            || pinClipboardSpec == .selectAllConflictSpec
            || delayedCaptureSpec == .selectAllConflictSpec
    }

    public var onTrigger: (() -> Void)?
    public var onTriggerAnnotateClipboard: (() -> Void)?
    public var onTriggerPinClipboard: (() -> Void)?
    public var onTriggerDelayedCapture: (() -> Void)?

    private final class CarbonHandles: @unchecked Sendable {
        var eventHandlerRef: EventHandlerRef?
        var hotKeyRef: EventHotKeyRef?
        var annotateClipboardHotKeyRef: EventHotKeyRef?
        var pinClipboardHotKeyRef: EventHotKeyRef?
        var delayedCaptureHotKeyRef: EventHotKeyRef?

        deinit {
            if let ref = hotKeyRef {
                UnregisterEventHotKey(ref)
            }
            if let ref = annotateClipboardHotKeyRef {
                UnregisterEventHotKey(ref)
            }
            if let ref = pinClipboardHotKeyRef {
                UnregisterEventHotKey(ref)
            }
            if let ref = delayedCaptureHotKeyRef {
                UnregisterEventHotKey(ref)
            }
            if let handler = eventHandlerRef {
                RemoveEventHandler(handler)
            }
        }
    }

    private let handles = CarbonHandles()
    private static let hotKeySignature: OSType = 0x46524C52 // 'FRLR'
    private static let captureHotKeyID: UInt32 = 1
    private static let annotateClipboardHotKeyID: UInt32 = 2
    private static let pinClipboardHotKeyID: UInt32 = 3
    private static let delayedCaptureHotKeyID: UInt32 = 4

    public init(
        spec: HotkeySpec = .defaultCapture,
        annotateClipboardSpec: HotkeySpec? = nil,
        pinClipboardSpec: HotkeySpec? = nil,
        delayedCaptureSpec: HotkeySpec? = nil
    ) {
        self.currentSpec = spec
        self.annotateClipboardSpec = annotateClipboardSpec
        self.pinClipboardSpec = pinClipboardSpec
        self.delayedCaptureSpec = delayedCaptureSpec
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

    public func updateAnnotateClipboardSpec(_ spec: HotkeySpec?) {
        if let spec, !spec.isValid { return }
        annotateClipboardSpec = spec
        reconcileRegistration()
    }

    public func updatePinClipboardSpec(_ spec: HotkeySpec?) {
        if let spec, !spec.isValid { return }
        pinClipboardSpec = spec
        reconcileRegistration()
    }

    public func updateDelayedCaptureSpec(_ spec: HotkeySpec?) {
        if let spec, !spec.isValid { return }
        delayedCaptureSpec = spec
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
        guard suspendReasons.isEmpty else {
            lastRegistrationStatus = noErr
            lastAnnotateClipboardRegistrationStatus = noErr
            lastPinClipboardRegistrationStatus = noErr
            lastDelayedCaptureRegistrationStatus = noErr
            return
        }

        let needsHandler = currentSpec.isValid
            || (annotateClipboardSpec?.isValid == true)
            || (pinClipboardSpec?.isValid == true)
            || (delayedCaptureSpec?.isValid == true)
        guard needsHandler else {
            lastRegistrationStatus = noErr
            lastAnnotateClipboardRegistrationStatus = noErr
            lastPinClipboardRegistrationStatus = noErr
            lastDelayedCaptureRegistrationStatus = noErr
            return
        }

        installEventHandlerIfNeeded()

        if currentSpec.isValid {
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.captureHotKeyID)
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
        } else {
            lastRegistrationStatus = noErr
        }

        if let spec = annotateClipboardSpec, spec.isValid, spec != currentSpec {
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.annotateClipboardHotKeyID)
            let status = RegisterEventHotKey(
                spec.keyCode,
                spec.carbonModifiers,
                hotKeyID,
                GetEventDispatcherTarget(),
                0,
                &handles.annotateClipboardHotKeyRef
            )
            lastAnnotateClipboardRegistrationStatus = status
            isAnnotateClipboardRegistered = (status == noErr && handles.annotateClipboardHotKeyRef != nil)
        } else {
            lastAnnotateClipboardRegistrationStatus = noErr
        }

        if let spec = pinClipboardSpec, spec.isValid, spec != currentSpec, spec != annotateClipboardSpec {
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.pinClipboardHotKeyID)
            let status = RegisterEventHotKey(
                spec.keyCode,
                spec.carbonModifiers,
                hotKeyID,
                GetEventDispatcherTarget(),
                0,
                &handles.pinClipboardHotKeyRef
            )
            lastPinClipboardRegistrationStatus = status
            isPinClipboardRegistered = (status == noErr && handles.pinClipboardHotKeyRef != nil)
        } else {
            lastPinClipboardRegistrationStatus = noErr
        }

        if let spec = delayedCaptureSpec,
           spec.isValid,
           spec != currentSpec,
           spec != annotateClipboardSpec,
           spec != pinClipboardSpec {
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.delayedCaptureHotKeyID)
            let status = RegisterEventHotKey(
                spec.keyCode,
                spec.carbonModifiers,
                hotKeyID,
                GetEventDispatcherTarget(),
                0,
                &handles.delayedCaptureHotKeyRef
            )
            lastDelayedCaptureRegistrationStatus = status
            isDelayedCaptureRegistered = (status == noErr && handles.delayedCaptureHotKeyRef != nil)
        } else {
            lastDelayedCaptureRegistrationStatus = noErr
        }
    }

    private func unregisterHotKey() {
        if let ref = handles.hotKeyRef {
            UnregisterEventHotKey(ref)
            handles.hotKeyRef = nil
        }
        if let ref = handles.annotateClipboardHotKeyRef {
            UnregisterEventHotKey(ref)
            handles.annotateClipboardHotKeyRef = nil
        }
        if let ref = handles.pinClipboardHotKeyRef {
            UnregisterEventHotKey(ref)
            handles.pinClipboardHotKeyRef = nil
        }
        if let ref = handles.delayedCaptureHotKeyRef {
            UnregisterEventHotKey(ref)
            handles.delayedCaptureHotKeyRef = nil
        }
        isRegistered = false
        isAnnotateClipboardRegistered = false
        isPinClipboardRegistered = false
        isDelayedCaptureRegistered = false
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
                  (pressedID.id == HotkeyManager.captureHotKeyID
                    || pressedID.id == HotkeyManager.annotateClipboardHotKeyID
                    || pressedID.id == HotkeyManager.pinClipboardHotKeyID
                    || pressedID.id == HotkeyManager.delayedCaptureHotKeyID) else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            let triggeredID = pressedID.id
            MainActor.assumeIsolated {
                manager.handleHotKeyPressed(id: triggeredID)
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

    private func handleHotKeyPressed(id: UInt32) {
        guard suspendReasons.isEmpty else { return }
        switch id {
        case Self.captureHotKeyID:
            onTrigger?()
        case Self.annotateClipboardHotKeyID:
            onTriggerAnnotateClipboard?()
        case Self.pinClipboardHotKeyID:
            onTriggerPinClipboard?()
        case Self.delayedCaptureHotKeyID:
            onTriggerDelayedCapture?()
        default:
            break
        }
    }
}
