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
            existing.appearance = AppTheme.appearanceMode.nsAppearance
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
        panel.title = "Furlr 设置"
        panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        panel.setContentSize(NSSize(width: 720, height: 600))
        panel.contentMinSize = NSSize(width: 680, height: 520)
        panel.appearance = AppTheme.appearanceMode.nsAppearance
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        self.window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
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

/// Top-level native tabbed Settings Center view using quiet, compact macOS System Settings styling.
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
            case .features: return "square.grid.2x2"
            case .general: return "keyboard"
            case .defaults: return "slider.horizontal.3"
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
            .padding(.horizontal, 18)
            .padding(.top, 11)
            .padding(.bottom, 9)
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
        .frame(minWidth: 680, minHeight: 520)
        .furlrThemed(registry: registry)
    }
}

// MARK: - Quiet Native macOS Grouped Section Container

private struct SettingsSectionBox<Content: View>: View {
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    @ViewBuilder let content: () -> Content

    init(
        horizontalPadding: CGFloat = 12,
        verticalPadding: CGFloat = 9,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AppTheme.cardSurfaceFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AppTheme.cardBorder, lineWidth: 0.5)
        )
    }
}

private struct SettingsSectionLabel: View {
    let title: String
    var detail: String? = nil
    var trailingText: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AppTheme.textPrimary)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if let trailingText, !trailingText.isEmpty {
                Text(trailingText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
    }
}

// MARK: - Tab 1: Compact 2-Column Grouped Feature List + Live Toolbar Preview

private struct FeaturesSettingsTab: View {
    @Bindable var registry: FeatureRegistry

    private struct CompactFeatureSection: Identifiable {
        let id: String
        let title: String
        let detail: String
        let features: [PluggableFeature]
    }

    private var compactSections: [CompactFeatureSection] {
        [
            CompactFeatureSection(
                id: "annotation",
                title: FeatureGroup.annotation.title,
                detail: "关闭后从工具栏隐藏",
                features: PluggableFeature.features(in: .annotation)
            ),
            CompactFeatureSection(
                id: "styleAndCapture",
                title: "样式与长图采集",
                detail: "颜色字号弹窗与滚动长截屏",
                features: PluggableFeature.features(in: .style) + PluggableFeature.features(in: .capture)
            ),
            CompactFeatureSection(
                id: "extended",
                title: FeatureGroup.extended.title,
                detail: "按需开启，关闭时不占资源",
                features: PluggableFeature.features(in: .extended)
            ),
            CompactFeatureSection(
                id: "recognition",
                title: FeatureGroup.aiExtended.title,
                detail: "离线识别，无需联网",
                features: PluggableFeature.features(in: .aiExtended)
            )
        ]
    }

    var body: some View {
        let previewLayout = ToolbarLayoutDescriptor.from(registry: registry)
        let previewIsTwoRow = previewLayout.usesTwoRowLayout(includesSaveButton: true)

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Quiet Core Baseline Header & Presets
                    SettingsSectionBox(horizontalPadding: 12, verticalPadding: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                               let appIcon = NSImage(contentsOf: iconURL) {
                                Image(nsImage: appIcon)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: 26, height: 26)
                            } else {
                                Image(systemName: "viewfinder")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(AppTheme.textPrimary)
                                    .frame(width: 26, height: 26)
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                Text("基础截屏能力（始终启用）")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AppTheme.textPrimary)
                                Text("多屏定格框选 · 1 秒悬停拖拽与 8 点微调 · ⌘Z 撤销重做 · 剪贴板输出")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(AppTheme.textSecondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 6)

                            Text("\(registry.enabledFeatures.count) / \(PluggableFeature.allCases.count)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(AppTheme.textSecondary)
                        }

                        Divider().opacity(0.5)

                        HStack(spacing: 6) {
                            Button("默认配置") {
                                registry.applyCoreFullPreset()
                            }
                            .controlSize(.small)

                            Button("全部开启") {
                                registry.enableAllFeatures()
                            }
                            .controlSize(.small)

                            Button("仅保留框选") {
                                registry.applyPureSelectionPreset()
                            }
                            .controlSize(.small)

                            Spacer()

                            Text("鼠标悬停可查看功能说明")
                                .font(.system(size: 10.5))
                                .foregroundStyle(AppTheme.textTertiary)
                        }
                    }

                    // Native Grouped 2-Column Compact Tables
                    ForEach(compactSections) { section in
                        let enabledCount = section.features.filter { registry.isEnabled($0) }.count
                        let rowPairs = stride(from: 0, to: section.features.count, by: 2).map { index in
                            (
                                left: section.features[index],
                                right: (index + 1 < section.features.count) ? section.features[index + 1] : nil
                            )
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            SettingsSectionLabel(
                                title: section.title,
                                detail: section.detail,
                                trailingText: "\(enabledCount)/\(section.features.count)"
                            )
                            .padding(.horizontal, 2)

                            SettingsSectionBox(horizontalPadding: 6, verticalPadding: 4) {
                                VStack(spacing: 0) {
                                    ForEach(Array(rowPairs.enumerated()), id: \.offset) { rowIdx, pair in
                                        HStack(spacing: 0) {
                                            FeatureCompactRow(
                                                feature: pair.left,
                                                isEnabled: binding(for: pair.left)
                                            )
                                            .frame(maxWidth: .infinity)

                                            Rectangle()
                                                .fill(AppTheme.cardBorder)
                                                .frame(width: 0.5)
                                                .padding(.vertical, 5)

                                            if let right = pair.right {
                                                FeatureCompactRow(
                                                    feature: right,
                                                    isEnabled: binding(for: right)
                                                )
                                                .frame(maxWidth: .infinity)
                                            } else {
                                                Color.clear
                                                    .frame(maxWidth: .infinity)
                                            }
                                        }

                                        if rowIdx < rowPairs.count - 1 {
                                            Divider().opacity(0.45)
                                                .padding(.horizontal, 6)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            Divider()

            // Live Adaptive Toolbar Preview Footer
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text("工具栏预览")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Text(
                        registry.isPureSelectionMode
                            ? "纯净框选"
                            : (previewIsTwoRow ? "双排布局" : "单排布局")
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(AppTheme.textTertiary)
                }
                .padding(.horizontal, 18)

                FloatingToolbarView(
                    registry: registry,
                    activeTool: .pointer,
                    activeColor: registry.defaultColor,
                    activeStrokeWidth: registry.defaultStrokeWidth,
                    activeFontSize: registry.defaultFontSize,
                    activeTextStyle: registry.defaultTextStyle,
                    canUndo: true,
                    canRedo: false,
                    isPreviewMode: true,
                    actions: FloatingToolbarActions(onSaveToFile: { _ in })
                )
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.vertical, 7)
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

/// Quiet native macOS compact row cell (`~34pt` tall) inside a grouped 2-column table.
private struct FeatureCompactRow: View {
    let feature: PluggableFeature
    @Binding var isEnabled: Bool

    @State private var isHovered: Bool = false

    var body: some View {
        let shortcutHint = feature.shortcutKey.map { " (\($0.uppercased()))" } ?? ""

        HStack(spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: feature.symbolName)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(isEnabled ? AppTheme.textPrimary : AppTheme.textTertiary)
                    .frame(width: 18, alignment: .center)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(feature.title)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(isEnabled ? AppTheme.textPrimary : AppTheme.textSecondary)
                            .lineLimit(1)

                        if let key = feature.shortcutKey {
                            Text(key.uppercased())
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(AppTheme.textTertiary)
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .fill(AppTheme.subtleChipFill)
                                )
                        }
                    }

                    Text(feature.detailDescription)
                        .font(.system(size: 10))
                        .foregroundStyle(AppTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                isEnabled.toggle()
            }

            Toggle("", isOn: $isEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.045) : Color.clear)
        )
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: "\(feature.title)\(shortcutHint)",
                tooltipDetail: feature.detailDescription
            ) { hovering in
                isHovered = hovering
            }
        )
    }
}

// MARK: - Tab 2: Compact General, Hotkeys, System & Permissions

private struct GeneralHotkeySettingsTab: View {
    @Bindable var registry: FeatureRegistry
    let hotkeyManager: HotkeyManager
    let recorderSession: HotkeyRecorderSession

    @State private var launchAtLogin: Bool = LaunchAtLoginService.isEnabled
    @State private var launchStatus: LaunchAtLoginService.Status = LaunchAtLoginService.currentStatus()
    @State private var hasScreenPermission: Bool = ScreenSnapshotService.hasScreenRecordingPermission()
    @State private var launchAtLoginError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Card 1: Global Shortcuts
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    HStack(spacing: 8) {
                        Text("快捷键")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)

                        hotkeyStatusLabel

                        Spacer(minLength: 6)

                        Button("重新注册") {
                            hotkeyManager.clearWindowFocusSuspensions()
                            hotkeyManager.reRegisterIfNeeded()
                        }
                        .controlSize(.mini)

                        HStack(spacing: 5) {
                            Text("挂起")
                                .font(.system(size: 11))
                                .foregroundStyle(AppTheme.textSecondary)
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { hotkeyManager.isUserPaused },
                                    set: { hotkeyManager.setSuspended($0, reason: .userPaused) }
                                )
                            )
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.mini)
                        }
                    }

                    Divider().opacity(0.5)

                    compactShortcutRow(
                        symbol: "viewfinder",
                        title: "区域截屏",
                        subtitle: "文字输入时自动临时解绑"
                    ) {
                        HotkeyRecorderControl(
                            spec: $registry.hotkeySpec,
                            hotkeyManager: hotkeyManager,
                            session: recorderSession
                        )
                        Button("恢复 ⌃Z") {
                            recorderSession.stop()
                            registry.hotkeySpec = .defaultCapture
                        }
                        .controlSize(.small)
                        .disabled(registry.hotkeySpec == .defaultCapture)
                    }

                    Divider().opacity(0.45)

                    compactShortcutRow(
                        symbol: "timer",
                        title: "延时截屏",
                        subtitle: "归零前隐藏倒计时胶囊，适合截取悬停菜单"
                    ) {
                        Picker("", selection: $registry.delayedCaptureSeconds) {
                            Text("3s").tag(3)
                            Text("5s").tag(5)
                            Text("10s").tag(10)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 108)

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
                        .controlSize(.small)
                        .disabled(registry.delayedCaptureHotkeySpec == nil)
                    }

                    Divider().opacity(0.45)

                    compactShortcutRow(
                        symbol: "square.and.pencil",
                        title: "标注剪贴板图片",
                        subtitle: "读取剪贴板图片或访达图片文件进入标注"
                    ) {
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
                        .controlSize(.small)
                        .disabled(registry.annotateClipboardHotkeySpec == nil)
                    }

                    Divider().opacity(0.45)

                    compactShortcutRow(
                        symbol: "pin",
                        title: "悬浮贴图剪贴板图片",
                        subtitle: "直接置顶悬浮于桌面，支持 ⌘E 转标注"
                    ) {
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
                        .controlSize(.small)
                        .disabled(registry.pinClipboardHotkeySpec == nil)
                    }

                    if let warning = firstShortcutConflictWarning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Text(warning)
                                .font(.system(size: 11))
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .padding(.top, 2)
                    }
                }

                // Card 2: General Behavior & Launch at Login
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 8) {
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 12.5))
                                .foregroundStyle(AppTheme.textSecondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("截屏时自动隐藏工作台")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppTheme.textPrimary)
                                Text("结束后自动恢复显示")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(AppTheme.textSecondary)
                            }
                            Spacer(minLength: 4)
                            Toggle("", isOn: $registry.autoHideWorkbenchOnCapture)
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .controlSize(.mini)
                        }
                        .frame(maxWidth: .infinity)

                        Rectangle()
                            .fill(AppTheme.cardBorder)
                            .frame(width: 0.5, height: 28)

                        HStack(spacing: 8) {
                            Image(systemName: "power")
                                .font(.system(size: 12.5))
                                .foregroundStyle(AppTheme.textSecondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("登录时自动启动")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppTheme.textPrimary)
                                Text(launchAtLoginError ?? launchStatus.descriptionText)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(launchAtLoginError != nil ? Color.orange : AppTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if launchStatus == .requiresApproval {
                                Button("去批准") {
                                    LaunchAtLoginService.openLoginItemsSettings()
                                }
                                .controlSize(.mini)
                            }
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { launchAtLogin },
                                    set: { updateLaunchAtLogin($0) }
                                )
                            )
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.mini)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }

                // Card 3: Screen Recording Permission
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    HStack(spacing: 10) {
                        Image(systemName: hasScreenPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(hasScreenPermission ? Color(nsColor: .systemGreen) : Color.orange)

                        VStack(alignment: .leading, spacing: 1) {
                            Text("录屏权限")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AppTheme.textPrimary)
                            Text(hasScreenPermission ? "已授权，无需辅助功能权限" : "未授权，截屏前需在系统设置中开启录屏权限")
                                .font(.system(size: 10.5))
                                .foregroundStyle(AppTheme.textSecondary)
                        }

                        Spacer()

                        Button("刷新状态") {
                            hasScreenPermission = ScreenSnapshotService.hasScreenRecordingPermission()
                        }
                        .controlSize(.small)

                        if !hasScreenPermission {
                            Button("前往授权") {
                                ScreenSnapshotService.requestScreenRecordingPermission()
                                ScreenSnapshotService.openScreenRecordingSettings()
                            }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .onAppear {
            hasScreenPermission = ScreenSnapshotService.hasScreenRecordingPermission()
            launchStatus = LaunchAtLoginService.currentStatus()
            launchAtLogin = (launchStatus == .enabled)
        }
    }

    @ViewBuilder
    private var hotkeyStatusLabel: some View {
        if hotkeyManager.isUserPaused {
            Text("已挂起")
                .font(.system(size: 11))
                .foregroundStyle(AppTheme.textSecondary)
        } else if !hotkeyManager.isRegistered && hotkeyManager.suspendReasons.isEmpty {
            Text("注册冲突")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
        } else {
            Text("\(registry.hotkeySpec.displayString) 已就绪")
                .font(.system(size: 11))
                .foregroundStyle(Color(nsColor: .systemGreen))
        }
    }

    private var firstShortcutConflictWarning: String? {
        guard !hotkeyManager.isUserPaused, hotkeyManager.suspendReasons.isEmpty else { return nil }
        if !hotkeyManager.isRegistered {
            return "区域截屏热键 \(registry.hotkeySpec.displayString) 注册失败（错误码 \(hotkeyManager.lastRegistrationStatus)），可能与其他应用冲突"
        }
        if let spec = registry.delayedCaptureHotkeySpec, !hotkeyManager.isDelayedCaptureRegistered {
            return "延时截屏快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastDelayedCaptureRegistrationStatus)）"
        }
        if let spec = registry.annotateClipboardHotkeySpec, !hotkeyManager.isAnnotateClipboardRegistered {
            return "标注剪贴板快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastAnnotateClipboardRegistrationStatus)）"
        }
        if let spec = registry.pinClipboardHotkeySpec, !hotkeyManager.isPinClipboardRegistered {
            return "悬浮贴图快捷键 \(spec.displayString) 未注册（错误码 \(hotkeyManager.lastPinClipboardRegistrationStatus)）"
        }
        return nil
    }

    @ViewBuilder
    private func compactShortcutRow<Trailing: View>(
        symbol: String,
        title: String,
        subtitle: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12.5))
                .foregroundStyle(AppTheme.textSecondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(AppTheme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                trailing()
            }
        }
        .padding(.vertical, 1)
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            try LaunchAtLoginService.setEnabled(enabled)
        } catch {
            launchAtLoginError = "更新失败：\(error.localizedDescription)"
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
            Text(recordingThis ? "请按组合键…" : spec.displayString)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(AppTheme.textPrimary)
                .frame(minWidth: 82)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(recordingThis ? AppTheme.accent.opacity(0.14) : AppTheme.subtleChipFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(recordingThis ? AppTheme.accent : AppTheme.cardBorder, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .onDisappear {
            session.stop()
        }
    }
}

/// Optional click-to-record shortcut control for secondary actions.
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
            Text(recordingThis ? "请按组合键…" : (spec?.displayString ?? "未设置"))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle((spec == nil && !recordingThis) ? AppTheme.textSecondary : AppTheme.textPrimary)
                .frame(minWidth: 82)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(recordingThis ? AppTheme.accent.opacity(0.14) : AppTheme.subtleChipFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(recordingThis ? AppTheme.accent : AppTheme.cardBorder, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .onDisappear {
            session.stop()
        }
    }
}

// MARK: - Tab 3: Quiet Compact Appearance & Default Annotation Styles (Fits in One Screen)

private struct DefaultStylesSettingsTab: View {
    @Bindable var registry: FeatureRegistry

    private static let twoColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Card 1: Clean Light / Dark / System Appearance Only (Single Theme Accent)
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    HStack(spacing: 12) {
                        Text("外观模式")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)

                        Spacer()

                        Picker("", selection: $registry.appearanceMode) {
                            ForEach(AppAppearanceMode.allCases) { mode in
                                Label(mode.title, systemImage: mode.symbolName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 240)
                    }
                }

                // Card 2: Default Annotation Styles
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    HStack(spacing: 8) {
                        Text("默认标注外观")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer()
                        HStack(spacing: 5) {
                            ForEach(AnnotationColorPreset.standardPalette) { preset in
                                let isSelected = registry.defaultColor.hexString == preset.hexString
                                Button {
                                    registry.defaultColor = preset
                                } label: {
                                    Circle()
                                        .fill(preset.swiftUIColor)
                                        .frame(width: 16, height: 16)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    isSelected ? AppTheme.accent : Color.primary.opacity(0.24),
                                                    lineWidth: isSelected ? 2 : 0.75
                                                )
                                        )
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .overlay(
                                    AlwaysActiveHoverDetector(tooltipTitle: "默认颜色：\(preset.name) (\(preset.hexString))") { _ in }
                                )
                            }

                            Rectangle()
                                .fill(AppTheme.cardBorder)
                                .frame(width: 0.5, height: 14)
                                .padding(.horizontal, 1)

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
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(AppTheme.textSecondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }

                    Divider().opacity(0.45)

                    LazyVGrid(columns: Self.twoColumns, alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("线条粗细")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.defaultStrokeWidth) {
                                ForEach(StrokeWidthPreset.allCases) { preset in
                                    Text("\(preset.title) \(Int(preset.lineWidth))pt").tag(preset)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Text("文字外观")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.defaultTextStyle) {
                                ForEach(TextAnnotationStyle.allCases) { style in
                                    Text(style.shortTitle).tag(style)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                        }
                    }

                    HStack(spacing: 10) {
                        Text("默认字号")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AppTheme.textSecondary)
                        Slider(
                            value: Binding(
                                get: { min(max(12.0, registry.defaultFontSize), 32.0) },
                                set: { registry.defaultFontSize = $0.rounded() }
                            ),
                            in: 12...32
                        )
                        .controlSize(.small)
                        Text("\(Int(min(max(12.0, registry.defaultFontSize), 32.0).rounded())) px")
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(AppTheme.textPrimary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                // Card 3: Highlight, Redaction & Long Image Tear Seam
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    Text("高亮、打码与长图")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)

                    LazyVGrid(columns: Self.twoColumns, alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("高亮形态")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.highlightMode) {
                                Text("荧光笔涂抹").tag(HighlightMode.freehand)
                                Text("矩形色块").tag(HighlightMode.rectangle)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .overlay(
                                AlwaysActiveHoverDetector(
                                    tooltipTitle: "高亮工具形态",
                                    tooltipDetail: registry.highlightMode.title
                                ) { _ in }
                            )
                        }

                        HStack(spacing: 8) {
                            Text("打码风格")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.mosaicStyle) {
                                ForEach(MosaicStyle.allCases) { style in
                                    Text(style.title).tag(style)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Text(registry.mosaicStyle == .blur ? "模糊强度" : "马赛克颗粒")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Slider(
                                value: Binding(
                                    get: { registry.mosaicPixelScale },
                                    set: { registry.mosaicPixelScale = $0.rounded() }
                                ),
                                in: 6...28
                            )
                            .controlSize(.small)
                            Text("\(Int(registry.mosaicPixelScale.rounded()))px")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(AppTheme.textPrimary)
                                .frame(width: 34, alignment: .trailing)
                        }

                        HStack(spacing: 8) {
                            Text("长图撕裂线")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.foldTearEdgeStyle) {
                                Text("锯齿").tag(TearEdgeStyle.zigzag)
                                Text("波浪").tag(TearEdgeStyle.wave)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            TearEdgePreviewBadge(style: registry.foldTearEdgeStyle)
                        }
                    }

                    Divider().opacity(0.45)

                    HStack(spacing: 8) {
                        Text("自动打码人脸与头像")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AppTheme.textPrimary)
                        Text("· 马赛克工具下单点文字行可整行打码")
                            .font(.system(size: 10.5))
                            .foregroundStyle(AppTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                        Toggle("", isOn: $registry.smartRedactIncludeFaces)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.mini)
                    }
                }

                // Card 4: Watermark & Timestamp
                SettingsSectionBox(horizontalPadding: 12, verticalPadding: 9) {
                    let previewText = registry.watermarkConfig.resolvedLabel()

                    HStack(spacing: 8) {
                        Text("水印与时间戳")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                        Spacer()
                        Text(previewText.isEmpty ? "当前为空（不叠加）" : "预览：\(previewText)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(AppTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    HStack(spacing: 10) {
                        TextField("水印文字（可留空仅保留时间戳）", text: $registry.watermarkText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        HStack(spacing: 5) {
                            Text("附带时间戳")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Toggle("", isOn: $registry.watermarkIncludeTimestamp)
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .controlSize(.mini)
                        }
                        .fixedSize()
                    }

                    LazyVGrid(columns: Self.twoColumns, alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("水印位置")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Picker("", selection: $registry.watermarkPosition) {
                                ForEach(WatermarkPosition.allCases) { position in
                                    Text(position.title).tag(position)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Text("不透明度")
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.textSecondary)
                            Slider(
                                value: Binding(
                                    get: { min(max(0.15, registry.watermarkOpacity), 0.85) },
                                    set: { registry.watermarkOpacity = ($0 * 100.0).rounded() / 100.0 }
                                ),
                                in: 0.15...0.85
                            )
                            .controlSize(.small)
                            Text("\(Int((min(max(0.15, registry.watermarkOpacity), 0.85) * 100.0).rounded()))%")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(AppTheme.textPrimary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}

/// Inline vector preview badge rendering the active long-image fold tear seam (zigzag vs wave).
private struct TearEdgePreviewBadge: View {
    let style: TearEdgeStyle

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2.0
            let amp: CGFloat = 2.6
            var topPath = Path()
            var bottomPath = Path()
            let steps = 28
            for i in 0...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let x = 4 + t * (size.width - 8)
                let wave: CGFloat
                switch style {
                case .zigzag:
                    let phase = (t * 6.0).truncatingRemainder(dividingBy: 1.0)
                    wave = phase < 0.5 ? (-amp + phase * 4.0 * amp) : (amp - (phase - 0.5) * 4.0 * amp)
                case .wave:
                    wave = sin(t * .pi * 8.0) * amp
                }
                let pTop = CGPoint(x: x, y: midY - 2.2 + wave)
                let pBot = CGPoint(x: x, y: midY + 2.2 + wave)
                if i == 0 {
                    topPath.move(to: pTop)
                    bottomPath.move(to: pBot)
                } else {
                    topPath.addLine(to: pTop)
                    bottomPath.addLine(to: pBot)
                }
            }
            context.stroke(topPath, with: .color(AppTheme.accent), lineWidth: 1.1)
            context.stroke(bottomPath, with: .color(AppTheme.textSecondary), lineWidth: 1.0)
        }
        .frame(width: 44, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(AppTheme.subtleChipFill)
        )
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: "当前样式：\(style.title)",
                tooltipDetail: "长截屏后点击「进入长图标注编辑」→ 左下角剪刀图标拖选折叠即可查看实效"
            ) { _ in }
        )
    }
}
