import AppKit

/// Menu-bar-only LSUIElement application delegate owning the system status item,
/// global hotkey lifecycle, capture session coordinator, and Settings Center.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    public let registry: FeatureRegistry
    public let hotkeyManager: HotkeyManager
    public let coordinator: CaptureSessionCoordinator
    public let settingsController: SettingsCenterWindowController
    public let workbenchStore = WorkbenchStore()
    public let workbenchController: WorkbenchWindowController

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()
    private var captureMenuItem: NSMenuItem?
    private var delayedCaptureMenuItem: NSMenuItem?
    private var delayedCaptureSubmenuItems: [Int: NSMenuItem] = [:]
    private var cancelDelayedCaptureSeparator: NSMenuItem?
    private var cancelDelayedCaptureMenuItem: NSMenuItem?
    private var annotateClipboardMenuItem: NSMenuItem?
    private var pinClipboardMenuItem: NSMenuItem?
    private var workbenchMenuItem: NSMenuItem?
    private var unlockPinClickThroughMenuItem: NSMenuItem?
    private var closeAllPinsMenuItem: NSMenuItem?
    private var closeAllLivePinsMenuItem: NSMenuItem?
    private var pauseHotkeyMenuItem: NSMenuItem?
    private var resignActiveObserver: NSObjectProtocol?
    private var systemWakeObserver: NSObjectProtocol?
    private var featureObserverToken: UUID?
    private var lastWorkbenchEnabled: Bool

    public override init() {
        let registry = FeatureRegistry.shared
        let hotkeyManager = HotkeyManager(
            spec: registry.hotkeySpec,
            annotateClipboardSpec: registry.annotateClipboardHotkeySpec,
            pinClipboardSpec: registry.pinClipboardHotkeySpec,
            delayedCaptureSpec: registry.delayedCaptureHotkeySpec
        )
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.coordinator = CaptureSessionCoordinator(registry: registry, hotkeyManager: hotkeyManager)
        self.settingsController = SettingsCenterWindowController(registry: registry, hotkeyManager: hotkeyManager)
        self.workbenchController = WorkbenchWindowController(
            store: workbenchStore,
            registry: registry,
            hotkeyManager: hotkeyManager
        )
        self.lastWorkbenchEnabled = registry.isEnabled(.workbench)
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        AppTheme.applyAppearance(registry.appearanceMode)
        ProcessInfo.processInfo.disableAutomaticTermination("Furlr menu bar screenshot service")
        ProcessInfo.processInfo.disableSuddenTermination()

        setupStatusBar()
        setupHotkeyBindings()
        setupWorkbenchBindings()
        setupLifecycleObservers()
        hotkeyManager.start()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        if let systemWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(systemWakeObserver)
            self.systemWakeObserver = nil
        }
        if let featureObserverToken {
            registry.removeFeaturesObserver(featureObserverToken)
            self.featureObserverToken = nil
        }
        coordinator.tearDownAllTransientWindows()
        workbenchController.tearDownAndClear()
        PinOverlayManager.shared.onOpenInEditor = nil
        PinOverlayManager.shared.onSendToWorkbench = nil
        PinOverlayManager.shared.closeAll()
        LivePinManager.shared.onOpenInEditor = nil
        LivePinManager.shared.onSendToWorkbench = nil
        LivePinManager.shared.closeAll()
        DelayedCaptureCountdownHUD.shared.dismissImmediately()
        OCRTextPreviewWindowController.shared.close()
        FeedbackToastHUD.shared.dismissImmediately()
        FloatingHoverTooltipManager.shared.tearDown()
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        HoverHitTestCoordinator.shared.tearDown()
        hotkeyManager.stop()
    }

    private func setupLifecycleObservers() {
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hotkeyManager.clearWindowFocusSuspensions()
            }
        }

        systemWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hotkeyManager.reRegisterIfNeeded()
            }
        }
    }

    // MARK: - Status Bar

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "Furlr")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Furlr 轻量截屏"
        }

        statusMenu.delegate = self

        let captureItem = NSMenuItem(title: "区域截屏", action: #selector(handleStartCapture), keyEquivalent: "")
        captureItem.target = self
        statusMenu.addItem(captureItem)
        self.captureMenuItem = captureItem

        let delayedItem = NSMenuItem(title: "延时截屏", action: nil, keyEquivalent: "")
        let timerImg = NSImage(systemSymbolName: "timer", accessibilityDescription: "延时截屏")
        timerImg?.isTemplate = true
        delayedItem.image = timerImg
        let delayedSubmenu = NSMenu(title: "延时截屏")
        for seconds in [3, 5, 10] {
            let sub = NSMenuItem(
                title: "\(seconds) 秒后截屏",
                action: #selector(handleStartDelayedCapture(_:)),
                keyEquivalent: ""
            )
            sub.target = self
            sub.tag = seconds
            delayedSubmenu.addItem(sub)
            delayedCaptureSubmenuItems[seconds] = sub
        }
        let cancelSep = NSMenuItem.separator()
        cancelSep.isHidden = true
        self.cancelDelayedCaptureSeparator = cancelSep
        let cancelDelayedItem = NSMenuItem(
            title: "取消当前倒计时",
            action: #selector(handleCancelDelayedCapture),
            keyEquivalent: ""
        )
        cancelDelayedItem.target = self
        cancelDelayedItem.isHidden = true
        delayedSubmenu.addItem(cancelSep)
        delayedSubmenu.addItem(cancelDelayedItem)
        self.cancelDelayedCaptureMenuItem = cancelDelayedItem
        delayedItem.submenu = delayedSubmenu
        statusMenu.addItem(delayedItem)
        self.delayedCaptureMenuItem = delayedItem

        let annotateClipItem = NSMenuItem(
            title: "标注剪贴板图片",
            action: #selector(handleAnnotateClipboardImage),
            keyEquivalent: ""
        )
        annotateClipItem.target = self
        let annotateClipImg = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "标注剪贴板图片")
        annotateClipImg?.isTemplate = true
        annotateClipItem.image = annotateClipImg
        statusMenu.addItem(annotateClipItem)
        self.annotateClipboardMenuItem = annotateClipItem

        let pinClipItem = NSMenuItem(
            title: "悬浮贴图剪贴板图片",
            action: #selector(handlePinClipboardImage),
            keyEquivalent: ""
        )
        pinClipItem.target = self
        let pinClipImg = NSImage(systemSymbolName: "pin", accessibilityDescription: "悬浮贴图剪贴板图片")
        pinClipImg?.isTemplate = true
        pinClipItem.image = pinClipImg
        statusMenu.addItem(pinClipItem)
        self.pinClipboardMenuItem = pinClipItem

        let workbenchItem = NSMenuItem(title: "打开工作台", action: #selector(handleOpenWorkbench), keyEquivalent: "w")
        workbenchItem.keyEquivalentModifierMask = [.command, .shift]
        workbenchItem.target = self
        let workbenchImg = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "工作台")
        workbenchImg?.isTemplate = true
        workbenchItem.image = workbenchImg
        statusMenu.addItem(workbenchItem)
        self.workbenchMenuItem = workbenchItem

        let unlockPinItem = NSMenuItem(title: "解除贴图鼠标穿透", action: #selector(handleUnlockPinClickThrough), keyEquivalent: "")
        unlockPinItem.target = self
        let unlockImg = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "解除贴图穿透")
        unlockImg?.isTemplate = true
        unlockPinItem.image = unlockImg
        statusMenu.addItem(unlockPinItem)
        self.unlockPinClickThroughMenuItem = unlockPinItem

        let closePinsItem = NSMenuItem(title: "关闭全部悬浮贴图", action: #selector(handleCloseAllPins), keyEquivalent: "")
        closePinsItem.target = self
        let pinSlashImg = NSImage(systemSymbolName: "pin.slash", accessibilityDescription: "关闭全部悬浮贴图")
        pinSlashImg?.isTemplate = true
        closePinsItem.image = pinSlashImg
        statusMenu.addItem(closePinsItem)
        self.closeAllPinsMenuItem = closePinsItem

        let closeLivePinsItem = NSMenuItem(title: "关闭全部实时悬浮窗", action: #selector(handleCloseAllLivePins), keyEquivalent: "")
        closeLivePinsItem.target = self
        let liveExitImg = NSImage(systemSymbolName: "pip.exit", accessibilityDescription: "关闭全部实时悬浮窗")
        liveExitImg?.isTemplate = true
        closeLivePinsItem.image = liveExitImg
        statusMenu.addItem(closeLivePinsItem)
        self.closeAllLivePinsMenuItem = closeLivePinsItem

        let pauseItem = NSMenuItem(title: "临时挂起全局热键", action: #selector(handleTogglePauseHotkey), keyEquivalent: "")
        pauseItem.target = self
        statusMenu.addItem(pauseItem)
        self.pauseHotkeyMenuItem = pauseItem

        statusMenu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "设置中心…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        let gearImg = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置中心")
        gearImg?.isTemplate = true
        settingsItem.image = gearImg
        statusMenu.addItem(settingsItem)

        let aboutItem = NSMenuItem(title: "关于 Furlr", action: #selector(handleOpenAbout), keyEquivalent: "")
        aboutItem.target = self
        let infoImg = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "关于 Furlr")
        infoImg?.isTemplate = true
        aboutItem.image = infoImg
        statusMenu.addItem(aboutItem)

        statusMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Furlr", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        statusMenu.addItem(quitItem)

        item.menu = statusMenu
        self.statusItem = item
        refreshMenuLabels()
    }

    public func menuWillOpen(_ menu: NSMenu) {
        refreshMenuLabels()
    }

    private func refreshMenuLabels() {
        let shortcut = registry.hotkeySpec.displayString
        if hotkeyManager.isUserPaused {
            captureMenuItem?.title = "区域截屏（热键已挂起）"
        } else if !hotkeyManager.isRegistered && hotkeyManager.suspendReasons.isEmpty {
            captureMenuItem?.title = "区域截屏（热键 \(shortcut) 注册失败，请更换）"
        } else {
            captureMenuItem?.title = "区域截屏（\(shortcut)）"
        }

        if let remaining = coordinator.pendingDelayedCaptureSecondsRemaining {
            delayedCaptureMenuItem?.title = "延时截屏（倒计时 \(remaining) 秒…）"
            cancelDelayedCaptureSeparator?.isHidden = false
            cancelDelayedCaptureMenuItem?.isHidden = false
            cancelDelayedCaptureMenuItem?.title = "取消当前倒计时（剩余 \(remaining) 秒）"
        } else if let delayedSpec = registry.delayedCaptureHotkeySpec {
            delayedCaptureMenuItem?.title = "延时截屏（\(delayedSpec.displayString)）"
            cancelDelayedCaptureSeparator?.isHidden = true
            cancelDelayedCaptureMenuItem?.isHidden = true
        } else {
            delayedCaptureMenuItem?.title = "延时截屏"
            cancelDelayedCaptureSeparator?.isHidden = true
            cancelDelayedCaptureMenuItem?.isHidden = true
        }
        for (seconds, subItem) in delayedCaptureSubmenuItems {
            subItem.state = (seconds == registry.delayedCaptureSeconds) ? .on : .off
        }

        if let annotateSpec = registry.annotateClipboardHotkeySpec {
            annotateClipboardMenuItem?.title = "标注剪贴板图片（\(annotateSpec.displayString)）"
        } else {
            annotateClipboardMenuItem?.title = "标注剪贴板图片"
        }

        if let pinSpec = registry.pinClipboardHotkeySpec {
            pinClipboardMenuItem?.title = "悬浮贴图剪贴板图片（\(pinSpec.displayString)）"
        } else {
            pinClipboardMenuItem?.title = "悬浮贴图剪贴板图片"
        }

        pauseHotkeyMenuItem?.title = hotkeyManager.isUserPaused ? "恢复全局热键（\(shortcut)）" : "临时挂起全局热键（\(shortcut)）"
        pauseHotkeyMenuItem?.state = hotkeyManager.isUserPaused ? .on : .off

        let workbenchEnabled = registry.isEnabled(.workbench)
        workbenchMenuItem?.isHidden = !workbenchEnabled
        let count = workbenchStore.items.count
        workbenchMenuItem?.title = count > 0 ? "打开工作台（\(count) 张）" : "打开工作台"

        let pinCount = PinOverlayManager.shared.activePins.count
        closeAllPinsMenuItem?.isHidden = (pinCount == 0)
        closeAllPinsMenuItem?.title = "关闭全部悬浮贴图（\(pinCount) 张）"

        let livePinCount = LivePinManager.shared.activeWindows.count
        closeAllLivePinsMenuItem?.isHidden = (livePinCount == 0)
        closeAllLivePinsMenuItem?.title = "关闭全部实时悬浮窗（\(livePinCount) 个）"

        let hasAnyClickThrough = PinOverlayManager.shared.hasClickThroughPins || LivePinManager.shared.hasClickThroughWindows
        unlockPinClickThroughMenuItem?.isHidden = !hasAnyClickThrough
    }

    private func setupWorkbenchBindings() {
        let sendToWorkbench: (CGImage, CGSize, CGFloat) -> Void = { [weak self] image, logicalSize, scaleFactor in
            guard let self, self.registry.isEnabled(.workbench) else { return }
            self.workbenchStore.append(
                image: image,
                logicalSize: logicalSize,
                scaleFactor: scaleFactor
            )
            self.refreshMenuLabels()
        }

        coordinator.onBeforeCaptureSession = { [weak self] in
            self?.workbenchController.temporarilyHideForCapture()
        }
        coordinator.onCollectExcludedWindowIDs = { [weak self] in
            self?.workbenchController.hiddenWindowIDsForActiveCapture ?? []
        }
        coordinator.onAfterCaptureSession = { [weak self] in
            self?.workbenchController.restoreAfterCaptureIfNeeded()
        }
        coordinator.onAreaCaptureSucceeded = sendToWorkbench
        coordinator.onSendToWorkbench = sendToWorkbench

        let openPinnedInEditor: (CGImage, CGSize, CGFloat) -> Void = { [weak self] image, logicalSize, scaleFactor in
            self?.coordinator.openImageForAnnotation(
                image,
                logicalSize: logicalSize,
                scaleFactor: scaleFactor,
                sourceKind: .pinnedImage
            )
        }

        if registry.isEnabled(.workbench) {
            PinOverlayManager.shared.onSendToWorkbench = sendToWorkbench
            LivePinManager.shared.onSendToWorkbench = sendToWorkbench
        } else {
            PinOverlayManager.shared.onSendToWorkbench = nil
            LivePinManager.shared.onSendToWorkbench = nil
        }
        PinOverlayManager.shared.onOpenInEditor = openPinnedInEditor
        PinOverlayManager.shared.onPinsChanged = { [weak self] in
            self?.refreshMenuLabels()
        }
        LivePinManager.shared.onOpenInEditor = openPinnedInEditor
        LivePinManager.shared.onWindowsChanged = { [weak self] in
            self?.refreshMenuLabels()
        }

        featureObserverToken = registry.addFeaturesObserver { [weak self] in
            guard let self else { return }
            let enabled = self.registry.isEnabled(.workbench)
            if enabled {
                PinOverlayManager.shared.onSendToWorkbench = sendToWorkbench
                LivePinManager.shared.onSendToWorkbench = sendToWorkbench
            } else {
                PinOverlayManager.shared.onSendToWorkbench = nil
                LivePinManager.shared.onSendToWorkbench = nil
            }
            if enabled != self.lastWorkbenchEnabled {
                self.lastWorkbenchEnabled = enabled
                if enabled {
                    if NSApp != nil {
                        self.workbenchController.show()
                    }
                } else {
                    self.workbenchController.tearDownAndClear()
                }
            } else if enabled {
                self.workbenchController.syncWithRegistry()
            }
            self.refreshMenuLabels()
        }
    }

    private func setupHotkeyBindings() {
        registry.onHotkeyChanged = { [weak self] newSpec in
            self?.hotkeyManager.updateSpec(newSpec)
            self?.refreshMenuLabels()
        }
        registry.onAnnotateClipboardHotkeyChanged = { [weak self] newSpec in
            self?.hotkeyManager.updateAnnotateClipboardSpec(newSpec)
            self?.refreshMenuLabels()
        }
        registry.onPinClipboardHotkeyChanged = { [weak self] newSpec in
            self?.hotkeyManager.updatePinClipboardSpec(newSpec)
            self?.refreshMenuLabels()
        }
        registry.onDelayedCaptureHotkeyChanged = { [weak self] newSpec in
            self?.hotkeyManager.updateDelayedCaptureSpec(newSpec)
            self?.refreshMenuLabels()
        }
        hotkeyManager.onTrigger = { [weak self] in
            self?.coordinator.beginCaptureSession()
        }
        hotkeyManager.onTriggerAnnotateClipboard = { [weak self] in
            self?.coordinator.openClipboardImageForAnnotation()
        }
        hotkeyManager.onTriggerPinClipboard = { [weak self] in
            self?.coordinator.pinClipboardImage()
        }
        hotkeyManager.onTriggerDelayedCapture = { [weak self] in
            self?.coordinator.beginDelayedCaptureSession()
        }
    }

    @objc private func handleStartCapture() {
        coordinator.beginCaptureSession()
    }

    @objc private func handleStartDelayedCapture(_ sender: NSMenuItem) {
        let seconds = sender.tag > 0 ? sender.tag : registry.delayedCaptureSeconds
        coordinator.beginDelayedCaptureSession(delaySeconds: seconds)
        refreshMenuLabels()
    }

    @objc private func handleCancelDelayedCapture() {
        coordinator.cancelDelayedCapture()
        refreshMenuLabels()
    }

    @objc private func handleAnnotateClipboardImage() {
        coordinator.openClipboardImageForAnnotation()
    }

    @objc private func handlePinClipboardImage() {
        coordinator.pinClipboardImage()
    }

    @objc private func handleOpenWorkbench() {
        workbenchController.show()
    }

    @objc private func handleUnlockPinClickThrough() {
        PinOverlayManager.shared.disableAllClickThrough()
        LivePinManager.shared.disableAllClickThrough()
        refreshMenuLabels()
    }

    @objc private func handleCloseAllPins() {
        PinOverlayManager.shared.closeAll()
    }

    @objc private func handleCloseAllLivePins() {
        LivePinManager.shared.closeAll()
    }

    @objc private func handleTogglePauseHotkey() {
        hotkeyManager.toggleUserPause()
        refreshMenuLabels()
    }

    @objc private func handleOpenSettings() {
        settingsController.show()
    }

    @objc private func handleOpenAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
