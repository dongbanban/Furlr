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
    private var annotateClipboardMenuItem: NSMenuItem?
    private var pinClipboardMenuItem: NSMenuItem?
    private var workbenchMenuItem: NSMenuItem?
    private var unlockPinClickThroughMenuItem: NSMenuItem?
    private var closeAllPinsMenuItem: NSMenuItem?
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
            pinClipboardSpec: registry.pinClipboardHotkeySpec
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
        PinOverlayManager.shared.closeAll()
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
        unlockPinClickThroughMenuItem?.isHidden = !PinOverlayManager.shared.hasClickThroughPins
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

        if registry.isEnabled(.workbench) {
            PinOverlayManager.shared.onSendToWorkbench = sendToWorkbench
        } else {
            PinOverlayManager.shared.onSendToWorkbench = nil
        }
        PinOverlayManager.shared.onOpenInEditor = { [weak self] image, logicalSize, scaleFactor in
            self?.coordinator.openImageForAnnotation(
                image,
                logicalSize: logicalSize,
                scaleFactor: scaleFactor,
                sourceKind: .pinnedImage
            )
        }
        PinOverlayManager.shared.onPinsChanged = { [weak self] in
            self?.refreshMenuLabels()
        }

        featureObserverToken = registry.addFeaturesObserver { [weak self] in
            guard let self else { return }
            let enabled = self.registry.isEnabled(.workbench)
            if enabled {
                PinOverlayManager.shared.onSendToWorkbench = sendToWorkbench
            } else {
                PinOverlayManager.shared.onSendToWorkbench = nil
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
        hotkeyManager.onTrigger = { [weak self] in
            self?.coordinator.beginCaptureSession()
        }
        hotkeyManager.onTriggerAnnotateClipboard = { [weak self] in
            self?.coordinator.openClipboardImageForAnnotation()
        }
        hotkeyManager.onTriggerPinClipboard = { [weak self] in
            self?.coordinator.pinClipboardImage()
        }
    }

    @objc private func handleStartCapture() {
        coordinator.beginCaptureSession()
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
    }

    @objc private func handleCloseAllPins() {
        PinOverlayManager.shared.closeAll()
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
