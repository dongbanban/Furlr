import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// Tracks active shortcut recording monitor so closing Settings mid-recording always cleans up cleanly.
@MainActor
@Observable
public final class HotkeyRecorderSession {
    public private(set) var isRecording: Bool = false
    public private(set) var activeTargetID: String?
    private var monitor: Any?
    private weak var hotkeyManager: HotkeyManager?

    public init() {}

    public func isRecording(targetID: String) -> Bool {
        isRecording && activeTargetID == targetID
    }

    public func start(
        targetID: String = "capture",
        hotkeyManager: HotkeyManager,
        onCaptured: @escaping @MainActor (HotkeySpec) -> Void
    ) {
        stop()
        self.hotkeyManager = hotkeyManager
        self.activeTargetID = targetID
        self.isRecording = true
        hotkeyManager.setSuspended(true, reason: .recordingShortcut)

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Escape cancels recording
                self.stop()
                return nil
            }
            let modifiers = HotkeySpec.carbonModifiers(from: event.modifierFlags)
            guard modifiers != 0 else {
                NSSound.beep()
                return nil
            }
            let captured = HotkeySpec(keyCode: UInt32(event.keyCode), carbonModifiers: modifiers)
            self.stop()
            onCaptured(captured)
            return nil
        }
    }

    public func stop() {
        isRecording = false
        activeTargetID = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        hotkeyManager?.setSuspended(false, reason: .recordingShortcut)
    }
}

/// Window controller presenting the native macOS Settings Center.
/// Automatically suspends the global hotkey while focused so `⌘A` never interferes with editing.
@MainActor
public final class SettingsCenterWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let registry: FeatureRegistry
    private let hotkeyManager: HotkeyManager
    private let recorderSession = HotkeyRecorderSession()

    public init(registry: FeatureRegistry, hotkeyManager: HotkeyManager) {
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        super.init()
    }

    public func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsCenterView(
            registry: registry,
            hotkeyManager: hotkeyManager,
            recorderSession: recorderSession
        )
        let hostingController = NSHostingController(rootView: rootView)
        let panel = NSWindow(contentViewController: hostingController)
        panel.title = "Furlr 设置中心"
        panel.styleMask = [.titled, .closable, .miniaturizable]
        panel.setContentSize(NSSize(width: 660, height: 600))
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        self.window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        // Only suspend global hotkey inside Settings when user explicitly configured `⌘A` (Select All conflict);
        // default `⌃Z` and other shortcuts remain immediately triggerable even with Settings open.
        if hotkeyManager.hasSelectAllConflictSpec {
            hotkeyManager.setSuspended(true, reason: .settingsWindowActive)
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        recorderSession.stop()
        hotkeyManager.setSuspended(false, reason: .settingsWindowActive)
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        recorderSession.stop()
        hotkeyManager.setSuspended(false, reason: .settingsWindowActive)
    }

    public func windowWillClose(_ notification: Notification) {
        recorderSession.stop()
        hotkeyManager.setSuspended(false, reason: .settingsWindowActive)
    }
}

/// Top-level native tabbed Settings Center view following restrained macOS HIG.
public struct SettingsCenterView: View {
    @Bindable public var registry: FeatureRegistry
    public let hotkeyManager: HotkeyManager
    public let recorderSession: HotkeyRecorderSession

    private enum Tab: String, CaseIterable, Identifiable {
        case features = "功能模块"
        case general = "通用与热键"
        case defaults = "外观与样式"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .features: return "puzzlepiece.extension"
            case .general: return "keyboard"
            case .defaults: return "paintpalette"
            }
        }
    }

    @State private var selectedTab: Tab = .features

    public init(
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        recorderSession: HotkeyRecorderSession = HotkeyRecorderSession()
    ) {
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.recorderSession = recorderSession
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.symbol).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .onChange(of: selectedTab) { _, _ in
                recorderSession.stop()
            }

            Divider()

            Group {
                switch selectedTab {
                case .features:
                    FeaturesSettingsTab(registry: registry)
                case .general:
                    GeneralHotkeySettingsTab(
                        registry: registry,
                        hotkeyManager: hotkeyManager,
                        recorderSession: recorderSession
                    )
                case .defaults:
                    DefaultStylesSettingsTab(registry: registry)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 560)
        .furlrThemed(registry: registry)
    }
}

// MARK: - Tab 1: Pluggable Features + Live Toolbar Preview

private struct FeaturesSettingsTab: View {
    @Bindable var registry: FeatureRegistry

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(alignment: .center, spacing: 12) {
                        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                           let appIcon = NSImage(contentsOf: iconURL) {
                            Image(nsImage: appIcon)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 40, height: 40)
                        } else {
                            Image(systemName: "viewfinder")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("核心底座（常驻启用）")
                                .font(.headline)
                            Text("全局热键多屏定格框选、选区内悬停 1 秒拖拽重定位、8 控制点微调（标注后自动锁定防偏移）、⌘Z / ⇧⌘Z 撤销重做以及纯内存无痕剪贴板输出始终可用。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 8) {
                        Button("核心全功能") {
                            registry.applyCoreFullPreset()
                        }
                        Button("全部模块开启") {
                            registry.enableAllFeatures()
                        }
                        Button("纯净框选模式（一键全关）") {
                            registry.applyPureSelectionPreset()
                        }
                        Spacer()
                        Text("已启用 \(registry.enabledFeatures.count) / \(PluggableFeature.allCases.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(FeatureGroup.allCases) { group in
                    Section {
                        ForEach(PluggableFeature.features(in: group)) { feature in
                            Toggle(isOn: binding(for: feature)) {
                                HStack(spacing: 10) {
                                    Image(systemName: feature.symbolName)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(feature.title)
                                                .font(.body)
                                            if let key = feature.shortcutKey {
                                                Text(key.uppercased())
                                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                            .fill(Color.primary.opacity(0.07))
                                                    )
                                            }
                                        }
                                        Text(feature.detailDescription)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.switch)
                        }
                    } header: {
                        Text(group.title)
                    } footer: {
                        Text(group.subtitle)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            // Live Toolbar Preview reflecting real-time plugin toggles
            VStack(spacing: 8) {
                HStack {
                    Text("悬浮工具栏实时预览")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if registry.isPureSelectionMode {
                        Text("极致纯净框选态")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    FloatingToolbarView(
                        registry: registry,
                        activeTool: .pointer,
                        activeColor: registry.defaultColor,
                        activeStrokeWidth: registry.defaultStrokeWidth,
                        activeFontSize: registry.defaultFontSize,
                        activeTextStyle: registry.defaultTextStyle,
                        canUndo: true,
                        canRedo: false,
                        isPreviewMode: true
                    )
                    .padding(.vertical, 6)
                    .padding(.horizontal, 20)
                }
            }
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    private func binding(for feature: PluggableFeature) -> Binding<Bool> {
        Binding(
            get: { registry.isEnabled(feature) },
            set: { registry.setEnabled(feature, $0) }
        )
    }
}

// MARK: - Tab 2: General, Hotkey Recorder, Launch at Login, Screen Permission

private struct GeneralHotkeySettingsTab: View {
    @Bindable var registry: FeatureRegistry
    let hotkeyManager: HotkeyManager
    let recorderSession: HotkeyRecorderSession

    @State private var launchAtLogin: Bool = LaunchAtLoginService.isEnabled
    @State private var launchStatus: LaunchAtLoginService.Status = LaunchAtLoginService.currentStatus()
    @State private var hasScreenPermission: Bool = ScreenSnapshotService.hasScreenRecordingPermission()
    @State private var launchAtLoginError: String?

    var body: some View {
        Form {
            Section("全局截屏热键") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("唤起截屏快捷键")
                        Text("点击右侧按钮录制任意自定义组合键（在文字标注输入框内会自动临时解绑）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HotkeyRecorderControl(
                        spec: $registry.hotkeySpec,
                        hotkeyManager: hotkeyManager,
                        session: recorderSession
                    )
                    Button("恢复 ⌃Z") {
                        recorderSession.stop()
                        registry.hotkeySpec = .defaultCapture
                    }
                    .disabled(registry.hotkeySpec == .defaultCapture)
                }

                HStack(spacing: 8) {
                    if hotkeyManager.isUserPaused {
                        Image(systemName: "pause.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("全局热键已手动挂起")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !hotkeyManager.isRegistered && hotkeyManager.suspendReasons.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("热键 \(registry.hotkeySpec.displayString) 注册失败（错误码 \(hotkeyManager.lastRegistrationStatus)），可能与其他应用冲突，请更换组合键")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("全局热键 \(registry.hotkeySpec.displayString) 已注册并就绪")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新注册") {
                        hotkeyManager.clearWindowFocusSuspensions()
                        hotkeyManager.reRegisterIfNeeded()
                    }
                    .controlSize(.small)
                }

                Toggle(
                    "临时挂起全局热键",
                    isOn: Binding(
                        get: { hotkeyManager.isUserPaused },
                        set: { hotkeyManager.setSuspended($0, reason: .userPaused) }
                    )
                )
            }

            Section("延时截屏") {
                Picker("默认倒计时", selection: $registry.delayedCaptureSeconds) {
                    Text("3 秒").tag(3)
                    Text("5 秒").tag(5)
                    Text("10 秒").tag(10)
                }
                .pickerStyle(.segmented)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("延时截屏快捷键")
                        Text("适合截取悬停菜单、Tooltip 或下拉弹窗；归零前瞬时隐去倒计时胶囊")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    OptionalHotkeyRecorderControl(
                        targetID: "delayedCapture",
                        spec: $registry.delayedCaptureHotkeySpec,
                        conflictingSpecs: [
                            registry.hotkeySpec,
                            registry.annotateClipboardHotkeySpec,
                            registry.pinClipboardHotkeySpec
                        ].compactMap { $0 },
                        hotkeyManager: hotkeyManager,
                        session: recorderSession
                    )
                    Button("清除") {
                        recorderSession.stop()
                        registry.delayedCaptureHotkeySpec = nil
                    }
                    .disabled(registry.delayedCaptureHotkeySpec == nil)
                }

                if let spec = registry.delayedCaptureHotkeySpec,
                   !hotkeyManager.isUserPaused,
                   !hotkeyManager.isDelayedCaptureRegistered,
                   hotkeyManager.suspendReasons.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastDelayedCaptureRegistrationStatus)），可能与其他应用冲突")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("剪贴板图片快捷入口") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("标注剪贴板图片")
                        Text("直接将剪贴板中的图片或 Finder 复制的图片文件送入独立标注窗口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    OptionalHotkeyRecorderControl(
                        targetID: "annotateClipboard",
                        spec: $registry.annotateClipboardHotkeySpec,
                        conflictingSpecs: [
                            registry.hotkeySpec,
                            registry.pinClipboardHotkeySpec,
                            registry.delayedCaptureHotkeySpec
                        ].compactMap { $0 },
                        hotkeyManager: hotkeyManager,
                        session: recorderSession
                    )
                    Button("清除") {
                        recorderSession.stop()
                        registry.annotateClipboardHotkeySpec = nil
                    }
                    .disabled(registry.annotateClipboardHotkeySpec == nil)
                }

                if let spec = registry.annotateClipboardHotkeySpec,
                   !hotkeyManager.isUserPaused,
                   !hotkeyManager.isAnnotateClipboardRegistered,
                   hotkeyManager.suspendReasons.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastAnnotateClipboardRegistrationStatus)），可能与其他应用冲突")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("悬浮贴图剪贴板图片")
                        Text("直接将剪贴板中的图片置顶悬浮于桌面，支持透明度对比与 ⌘E 进入标注")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    OptionalHotkeyRecorderControl(
                        targetID: "pinClipboard",
                        spec: $registry.pinClipboardHotkeySpec,
                        conflictingSpecs: [
                            registry.hotkeySpec,
                            registry.annotateClipboardHotkeySpec,
                            registry.delayedCaptureHotkeySpec
                        ].compactMap { $0 },
                        hotkeyManager: hotkeyManager,
                        session: recorderSession
                    )
                    Button("清除") {
                        recorderSession.stop()
                        registry.pinClipboardHotkeySpec = nil
                    }
                    .disabled(registry.pinClipboardHotkeySpec == nil)
                }

                if let spec = registry.pinClipboardHotkeySpec,
                   !hotkeyManager.isUserPaused,
                   !hotkeyManager.isPinClipboardRegistered,
                   hotkeyManager.suspendReasons.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastPinClipboardRegistrationStatus)），可能与其他应用冲突")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("工作台行为") {
                Toggle(
                    "截屏时自动临时隐藏工作台窗口",
                    isOn: $registry.autoHideWorkbenchOnCapture
                )
                Text("避免打开的工作台遮挡屏幕目标内容，截屏结束后自动恢复显示")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("系统集成") {
                Toggle(
                    "登录 macOS 时自动启动 Furlr",
                    isOn: Binding(
                        get: { launchAtLogin },
                        set: { newValue in
                            updateLaunchAtLogin(newValue)
                        }
                    )
                )

                HStack {
                    Text(launchStatus.descriptionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if launchStatus == .requiresApproval {
                        Button("打开登录项设置") {
                            LaunchAtLoginService.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                    }
                }

                if let error = launchAtLoginError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("权限状态（最小权限模型）") {
                HStack {
                    Image(systemName: hasScreenPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(hasScreenPermission ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("录屏与系统音频录音")
                        Text(hasScreenPermission ? "已授权，可直接零延迟定格屏幕" : "未授权，截屏前需在系统设置中开启权限")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("刷新状态") {
                        hasScreenPermission = ScreenSnapshotService.hasScreenRecordingPermission()
                    }
                    if !hasScreenPermission {
                        Button("前往授权") {
                            ScreenSnapshotService.requestScreenRecordingPermission()
                            ScreenSnapshotService.openScreenRecordingSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hasScreenPermission = ScreenSnapshotService.hasScreenRecordingPermission()
            launchStatus = LaunchAtLoginService.currentStatus()
            launchAtLogin = (launchStatus == .enabled)
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            try LaunchAtLoginService.setEnabled(enabled)
        } catch {
            launchAtLoginError = "更新开机自启失败：\(error.localizedDescription)"
        }
        launchStatus = LaunchAtLoginService.currentStatus()
        launchAtLogin = (launchStatus == .enabled)
    }
}

/// Click-to-record keyboard shortcut control backed by `HotkeyRecorderSession`.
private struct HotkeyRecorderControl: View {
    @Binding var spec: HotkeySpec
    let hotkeyManager: HotkeyManager
    let session: HotkeyRecorderSession

    private static let targetID = "capture"

    var body: some View {
        let recordingThis = session.isRecording(targetID: Self.targetID)
        Button {
            if recordingThis {
                session.stop()
            } else {
                session.start(targetID: Self.targetID, hotkeyManager: hotkeyManager) { captured in
                    spec = captured
                    if !hotkeyManager.hasSelectAllConflictSpec {
                        hotkeyManager.setSuspended(false, reason: .settingsWindowActive)
                    }
                }
            }
        } label: {
            Text(recordingThis ? "请按下组合键…" : spec.displayString)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .frame(minWidth: 92)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(recordingThis ? AppTheme.accent.opacity(0.16) : Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(recordingThis ? AppTheme.accent : Color.primary.opacity(0.15), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .onDisappear {
            session.stop()
        }
    }
}

/// Optional click-to-record shortcut control for secondary actions (such as clipboard annotate/pin).
private struct OptionalHotkeyRecorderControl: View {
    let targetID: String
    @Binding var spec: HotkeySpec?
    let conflictingSpecs: [HotkeySpec]
    let hotkeyManager: HotkeyManager
    let session: HotkeyRecorderSession

    var body: some View {
        let recordingThis = session.isRecording(targetID: targetID)
        Button {
            if recordingThis {
                session.stop()
            } else {
                session.start(targetID: targetID, hotkeyManager: hotkeyManager) { captured in
                    if conflictingSpecs.contains(captured) {
                        NSSound.beep()
                        FeedbackToastHUD.shared.show(
                            message: "快捷键 \(captured.displayString) 与已有热键冲突",
                            symbol: "exclamationmark.triangle",
                            duration: 1.8
                        )
                        return
                    }
                    spec = captured
                    if !hotkeyManager.hasSelectAllConflictSpec {
                        hotkeyManager.setSuspended(false, reason: .settingsWindowActive)
                    }
                }
            }
        } label: {
            Text(recordingThis ? "请按下组合键…" : (spec?.displayString ?? "未设置"))
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle((spec == nil && !recordingThis) ? Color.secondary : Color.primary)
                .frame(minWidth: 92)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(recordingThis ? AppTheme.accent.opacity(0.16) : Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(recordingThis ? AppTheme.accent : Color.primary.opacity(0.15), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .onDisappear {
            session.stop()
        }
    }
}

// MARK: - Tab 3: Appearance, Noble Theme & Default Annotation Styles

private struct DefaultStylesSettingsTab: View {
    @Bindable var registry: FeatureRegistry
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                Picker("外观模式", selection: $registry.appearanceMode) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbolName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("应用主题色系")
                        Spacer()
                        Text("\(registry.themePalette.title) · \(registry.themePalette.englishName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        ForEach(AppThemePalette.allCases) { palette in
                            ThemePaletteCard(
                                palette: palette,
                                isSelected: registry.themePalette == palette,
                                isDark: colorScheme == .dark
                            ) {
                                registry.themePalette = palette
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局消息提示预览")
                        Text("屏幕顶部居中灵动胶囊，自适应浅色与深色模式")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("成功提示") {
                        FeedbackToastHUD.shared.show(
                            message: "已复制到剪贴板并存入工作台",
                            tone: .success
                        )
                    }
                    .controlSize(.small)
                    Button("带操作按钮") {
                        FeedbackToastHUD.shared.show(
                            message: "已识别 128 字并复制",
                            symbol: "doc.text.viewfinder",
                            tone: .success,
                            actionTitle: "查看全文",
                            onAction: {}
                        )
                    }
                    .controlSize(.small)
                    Button("主题信息") {
                        FeedbackToastHUD.shared.show(
                            message: "正在扫描选区内的敏感信息…",
                            symbol: PluggableFeature.smartRedact.symbolName,
                            tone: .info
                        )
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("外观与主题色")
            } footer: {
                Text("每套典雅主题色均针对浅色与深色模式独立校准对比度，实时应用于工具栏、选区控件、工作台与全局消息提示。")
            }

            Section("默认标注外观") {
                HStack {
                    Text("默认标注颜色")
                    Spacer()
                    HStack(spacing: 6) {
                        ForEach(AnnotationColorPreset.standardPalette) { preset in
                            let isSelected = registry.defaultColor.hexString == preset.hexString
                            Button {
                                registry.defaultColor = preset
                            } label: {
                                Circle()
                                    .fill(preset.swiftUIColor)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(
                                                isSelected ? AppTheme.accent : Color.primary.opacity(0.22),
                                                lineWidth: isSelected ? 2 : 0.75
                                            )
                                    )
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .overlay(
                                AlwaysActiveHoverDetector(tooltipTitle: "默认颜色：\(preset.name) (\(preset.hexString))") { _ in }
                            )
                        }

                        Rectangle()
                            .fill(Color.primary.opacity(0.14))
                            .frame(width: 0.5, height: 16)
                            .padding(.horizontal, 2)

                        ColorPicker(
                            "",
                            selection: Binding(
                                get: { registry.defaultColor.swiftUIColor },
                                set: { newColor in
                                    registry.defaultColor = AnnotationColorPreset.from(nsColor: NSColor(newColor))
                                }
                            ),
                            supportsOpacity: false
                        )
                        .labelsHidden()
                        .overlay(
                            AlwaysActiveHoverDetector(
                                tooltipTitle: "RGB 自由取色",
                                tooltipDetail: "点击打开系统调色盘选择任意颜色"
                            ) { _ in }
                        )

                        Text(registry.defaultColor.hexString)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 60, alignment: .trailing)
                    }
                }

                Picker("默认线条粗细", selection: $registry.defaultStrokeWidth) {
                    ForEach(StrokeWidthPreset.allCases) { preset in
                        Text("\(preset.title) (\(Int(preset.lineWidth))pt)").tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("默认文字字号")
                    Spacer()
                    Slider(
                        value: Binding(
                            get: { min(max(12.0, registry.defaultFontSize), 32.0) },
                            set: { registry.defaultFontSize = $0.rounded() }
                        ),
                        in: 12...32
                    )
                    .frame(width: 180)
                    Text("\(Int(min(max(12.0, registry.defaultFontSize), 32.0).rounded())) px")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

                Picker("默认文字外观", selection: $registry.defaultTextStyle) {
                    ForEach(TextAnnotationStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("高亮、脱敏、长图与衬底行为") {
                Picker("高亮工具形态", selection: $registry.highlightMode) {
                    ForEach(HighlightMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                Picker("马赛克打码风格", selection: $registry.mosaicStyle) {
                    ForEach(MosaicStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text(registry.mosaicStyle == .blur ? "高斯模糊强度" : "马赛克像素颗粒大小")
                    Spacer()
                    Slider(
                        value: Binding(
                            get: { registry.mosaicPixelScale },
                            set: { registry.mosaicPixelScale = $0.rounded() }
                        ),
                        in: 6...28
                    )
                    .frame(width: 180)
                    Text("\(Int(registry.mosaicPixelScale.rounded())) px")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

                Toggle("智能脱敏同时自动打码人脸与头像", isOn: $registry.smartRedactIncludeFaces)
                Text("在马赛克工具下单点任意文字行，亦可自动贴合整行文字打码")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("长图折叠撕裂线样式", selection: $registry.foldTearEdgeStyle) {
                    ForEach(TearEdgeStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Picker("窗口衬底风格", selection: $registry.backdropPreset) {
                    ForEach(BackdropPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
            }

            Section("克制水印与时间戳") {
                TextField("水印文字（可留空仅保留时间戳）", text: $registry.watermarkText)
                    .textFieldStyle(.roundedBorder)

                Toggle("附带当前时间戳（yyyy-MM-dd HH:mm）", isOn: $registry.watermarkIncludeTimestamp)

                Picker("水印位置", selection: $registry.watermarkPosition) {
                    ForEach(WatermarkPosition.allCases) { position in
                        Text(position.title).tag(position)
                    }
                }

                HStack {
                    Text("水印不透明度")
                    Spacer()
                    Slider(
                        value: Binding(
                            get: { min(max(0.15, registry.watermarkOpacity), 0.85) },
                            set: { registry.watermarkOpacity = ($0 * 100.0).rounded() / 100.0 }
                        ),
                        in: 0.15...0.85
                    )
                    .frame(width: 180)
                    Text("\(Int((min(max(0.15, registry.watermarkOpacity), 0.85) * 100.0).rounded()))%")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

                let previewText = registry.watermarkConfig.resolvedLabel()
                HStack(spacing: 6) {
                    Image(systemName: PluggableFeature.watermark.symbolName)
                        .foregroundStyle(.secondary)
                    Text(previewText.isEmpty ? "当前文字与时间戳均为空，输出时不会叠加水印" : "预览：\(previewText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ThemePaletteCard: View {
    let palette: AppThemePalette
    let isSelected: Bool
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    private var tones: AppThemePalette.ToneSet {
        palette.tones(isDark: isDark)
    }

    var body: some View {
        let accent = tones.accent.swiftUIColor
        let fill = tones.accentFill.swiftUIColor
        let secondary = tones.accentSecondary.swiftUIColor

        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [secondary, fill],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 24, height: 24)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(isDark ? 0.32 : 0.55), lineWidth: 0.75)
                            )
                            .shadow(color: fill.opacity(isDark ? 0.45 : 0.28), radius: 5, x: 0, y: 2)

                        // Light/Dark dual-tone sheen dot
                        Circle()
                            .fill(Color.white.opacity(0.35))
                            .frame(width: 7, height: 7)
                            .offset(x: -4.5, y: -4.5)
                    }

                    Spacer()

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(palette.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? accent : Color.primary)
                        .lineLimit(1)

                    Text(palette.subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isSelected
                            ? accent.opacity(isDark ? 0.16 : 0.10)
                            : (isHovered ? Color.primary.opacity(0.06) : Color.primary.opacity(0.03))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? accent.opacity(isDark ? 0.75 : 0.65)
                            : Color.primary.opacity(isHovered ? 0.20 : 0.10),
                        lineWidth: isSelected ? 1.5 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: "\(palette.title) (\(palette.englishName))",
                tooltipDetail: palette.subtitle
            ) { hovering in
                isHovered = hovering
            }
        )
    }
}
