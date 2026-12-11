import AppKit
import SwiftUI

/// Descriptor of visible floating-toolbar sections computed deterministically from `FeatureRegistry`.
public struct ToolbarLayoutDescriptor: Equatable, Sendable {
    public let showsPointer: Bool
    public let annotationTools: [PluggableFeature]
    public let showsPalette: Bool
    public let showsScrollCapture: Bool
    public let actionPlugins: [PluggableFeature]
    public let showsUndoRedo: Bool

    public init(
        showsPointer: Bool = false,
        annotationTools: [PluggableFeature],
        showsPalette: Bool,
        showsScrollCapture: Bool,
        actionPlugins: [PluggableFeature],
        showsUndoRedo: Bool
    ) {
        self.showsPointer = showsPointer
        self.annotationTools = annotationTools
        self.showsPalette = showsPalette
        self.showsScrollCapture = showsScrollCapture
        self.actionPlugins = actionPlugins
        self.showsUndoRedo = showsUndoRedo
    }

    public var isPureBaseline: Bool {
        annotationTools.isEmpty
            && !showsPalette
            && !showsScrollCapture
            && actionPlugins.isEmpty
            && !showsUndoRedo
    }

    @MainActor
    public static func from(
        registry: FeatureRegistry,
        hidePointerTool: Bool = true,
        hideScrollCaptureButton: Bool = false,
        hideActionPlugins: Bool = false,
        disabledActionPlugins: Set<PluggableFeature> = []
    ) -> ToolbarLayoutDescriptor {
        let filteredActionPlugins = hideActionPlugins
            ? []
            : registry.visibleActionPlugins.filter { !disabledActionPlugins.contains($0) }
        return ToolbarLayoutDescriptor(
            showsPointer: !hidePointerTool,
            annotationTools: registry.visibleAnnotationTools,
            showsPalette: registry.isPaletteVisible,
            showsScrollCapture: registry.isScrollCaptureEnabled && !hideScrollCaptureButton,
            actionPlugins: filteredActionPlugins,
            showsUndoRedo: registry.isUndoButtonVisible
        )
    }
}

/// Callbacks wired from the floating toolbar to the active capture or editor session.
public struct FloatingToolbarActions {
    public var onSelectTool: (ActiveTool) -> Void
    public var onSelectColor: (AnnotationColorPreset) -> Void
    public var onSelectStrokeWidth: (StrokeWidthPreset) -> Void
    public var onSelectFontSize: (CGFloat) -> Void
    public var onSelectTextStyle: (TextAnnotationStyle) -> Void
    public var onSelectBackdropPreset: (BackdropPreset) -> Void
    public var onTriggerScrollCapture: () -> Void
    public var onTriggerActionPlugin: (PluggableFeature) -> Void
    public var onSaveToFile: ((ImageExportFormat) -> Void)?
    public var onUndo: () -> Void
    public var onRedo: () -> Void
    public var onCancel: () -> Void
    public var onConfirm: () -> Void
    public var onHoverTooltipChanged: ((HoveredToolbarTooltip?) -> Void)?

    public init(
        onSelectTool: @escaping (ActiveTool) -> Void = { _ in },
        onSelectColor: @escaping (AnnotationColorPreset) -> Void = { _ in },
        onSelectStrokeWidth: @escaping (StrokeWidthPreset) -> Void = { _ in },
        onSelectFontSize: @escaping (CGFloat) -> Void = { _ in },
        onSelectTextStyle: @escaping (TextAnnotationStyle) -> Void = { _ in },
        onSelectBackdropPreset: @escaping (BackdropPreset) -> Void = { _ in },
        onTriggerScrollCapture: @escaping () -> Void = {},
        onTriggerActionPlugin: @escaping (PluggableFeature) -> Void = { _ in },
        onSaveToFile: ((ImageExportFormat) -> Void)? = nil,
        onUndo: @escaping () -> Void = {},
        onRedo: @escaping () -> Void = {},
        onCancel: @escaping () -> Void = {},
        onConfirm: @escaping () -> Void = {},
        onHoverTooltipChanged: ((HoveredToolbarTooltip?) -> Void)? = nil
    ) {
        self.onSelectTool = onSelectTool
        self.onSelectColor = onSelectColor
        self.onSelectStrokeWidth = onSelectStrokeWidth
        self.onSelectFontSize = onSelectFontSize
        self.onSelectTextStyle = onSelectTextStyle
        self.onSelectBackdropPreset = onSelectBackdropPreset
        self.onTriggerScrollCapture = onTriggerScrollCapture
        self.onTriggerActionPlugin = onTriggerActionPlugin
        self.onSaveToFile = onSaveToFile
        self.onUndo = onUndo
        self.onRedo = onRedo
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self.onHoverTooltipChanged = onHoverTooltipChanged
    }
}

/// Single-row native macOS HIG floating toolbar dynamically driven by `FeatureRegistry`.
/// Organizes all enabled actions into three balanced groups on a single frosted capsule
/// with uniform `28×28pt` icon-only buttons and instant floating hover tooltips.
public struct FloatingToolbarView: View {
    public let registry: FeatureRegistry
    public let activeTool: ActiveTool
    public let activeColor: AnnotationColorPreset
    public let activeStrokeWidth: StrokeWidthPreset
    public let activeFontSize: CGFloat
    public let activeTextStyle: TextAnnotationStyle
    public let activeBackdropPreset: BackdropPreset
    public let canUndo: Bool
    public let canRedo: Bool
    public let activePluginFeatures: Set<PluggableFeature>
    public let isPreviewMode: Bool
    public let hidePointerTool: Bool
    public let hideScrollCaptureButton: Bool
    public let hideActionPlugins: Bool
    public let disabledActionPlugins: Set<PluggableFeature>
    public let maxWidth: CGFloat?
    public let confirmTooltip: String
    public let cancelTooltip: String
    public let actions: FloatingToolbarActions

    @State private var showStylePopover: Bool = false
    @State private var showBackdropPopover: Bool = false
    @State private var isStyleHovered: Bool = false
    @State private var isBackdropHovered: Bool = false

    public init(
        registry: FeatureRegistry,
        activeTool: ActiveTool = .pointer,
        activeColor: AnnotationColorPreset = .red,
        activeStrokeWidth: StrokeWidthPreset = .medium,
        activeFontSize: CGFloat = 16.0,
        activeTextStyle: TextAnnotationStyle = .plain,
        activeBackdropPreset: BackdropPreset = .studioMist,
        canUndo: Bool = false,
        canRedo: Bool = false,
        activePluginFeatures: Set<PluggableFeature> = [],
        isPreviewMode: Bool = false,
        hidePointerTool: Bool = true,
        hideScrollCaptureButton: Bool = false,
        hideActionPlugins: Bool = false,
        disabledActionPlugins: Set<PluggableFeature> = [],
        maxWidth: CGFloat? = nil,
        confirmTooltip: String = "确定并复制到剪贴板 (Return)",
        cancelTooltip: String = "取消 (Esc)",
        actions: FloatingToolbarActions = FloatingToolbarActions()
    ) {
        self.registry = registry
        self.activeTool = activeTool
        self.activeColor = activeColor
        self.activeStrokeWidth = activeStrokeWidth
        self.activeFontSize = activeFontSize
        self.activeTextStyle = activeTextStyle
        self.activeBackdropPreset = activeBackdropPreset
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.activePluginFeatures = activePluginFeatures
        self.isPreviewMode = isPreviewMode
        self.hidePointerTool = hidePointerTool
        self.hideScrollCaptureButton = hideScrollCaptureButton
        self.hideActionPlugins = hideActionPlugins
        self.disabledActionPlugins = disabledActionPlugins
        self.maxWidth = maxWidth
        self.confirmTooltip = confirmTooltip
        self.cancelTooltip = cancelTooltip
        self.actions = actions
    }

    public var body: some View {
        let layout = ToolbarLayoutDescriptor.from(
            registry: registry,
            hidePointerTool: hidePointerTool,
            hideScrollCaptureButton: hideScrollCaptureButton,
            hideActionPlugins: hideActionPlugins,
            disabledActionPlugins: disabledActionPlugins
        )
        let hasAnnotationGroup = !layout.annotationTools.isEmpty || layout.showsPalette
        let hasCaptureIntelligenceGroup = layout.showsScrollCapture || !layout.actionPlugins.isEmpty

        HStack(spacing: 3) {
            // Group 1: Annotation tools + unified Color/RGB/Stroke/Font Style trigger
            if hasAnnotationGroup {
                HStack(spacing: 2) {
                    if layout.showsPointer, !layout.annotationTools.isEmpty {
                        UniformIconButton(
                            symbol: "cursorarrow",
                            tooltipTitle: "指针选择",
                            isSelected: activeTool == .pointer
                        ) {
                            actions.onSelectTool(.pointer)
                        }
                    }

                    ForEach(layout.annotationTools) { feature in
                        let shortcutHint = feature.shortcutKey.map { " (\($0.uppercased()))" } ?? ""
                        UniformIconButton(
                            symbol: feature.symbolName,
                            tooltipTitle: "\(feature.title)\(shortcutHint)",
                            tooltipDetail: activeTool == .feature(feature) ? "再次点击退出当前标注工具" : nil,
                            isSelected: activeTool == .feature(feature)
                        ) {
                            let next: ActiveTool = (activeTool == .feature(feature)) ? .pointer : .feature(feature)
                            actions.onSelectTool(next)
                        }
                    }

                    if layout.showsPalette {
                        unifiedStyleTriggerButton
                    }
                }
            }

            // Group 2: Scroll capture + Action & AI plugins
            if hasCaptureIntelligenceGroup {
                if hasAnnotationGroup {
                    toolbarDivider
                }
                HStack(spacing: 2) {
                    if layout.showsScrollCapture {
                        UniformIconButton(
                            symbol: PluggableFeature.scrollCapture.symbolName,
                            tooltipTitle: "手动纵向长截屏 (S)",
                            isSelected: activePluginFeatures.contains(.scrollCapture)
                        ) {
                            actions.onTriggerScrollCapture()
                        }
                    }

                    ForEach(layout.actionPlugins) { plugin in
                        if plugin == .backdrop {
                            backdropPluginButton
                        } else {
                            let shortcutHint = plugin.shortcutKey.map { " (\($0.uppercased()))" } ?? ""
                            UniformIconButton(
                                symbol: plugin.symbolName,
                                tooltipTitle: "\(plugin.title)\(shortcutHint)",
                                isSelected: activePluginFeatures.contains(plugin)
                            ) {
                                actions.onTriggerActionPlugin(plugin)
                            }
                        }
                    }
                }
            }

            // Group 3: Undo / Redo / Multi-format Export / Cancel / Confirm
            if hasAnnotationGroup || hasCaptureIntelligenceGroup {
                toolbarDivider
            }
            HStack(spacing: 2) {
                if layout.showsUndoRedo {
                    UniformIconButton(
                        symbol: "arrow.uturn.backward",
                        tooltipTitle: "撤销 (⌘Z)",
                        isDisabled: !isPreviewMode && !canUndo
                    ) {
                        actions.onUndo()
                    }

                    UniformIconButton(
                        symbol: "arrow.uturn.forward",
                        tooltipTitle: "重做 (⇧⌘Z)",
                        isDisabled: !isPreviewMode && !canRedo
                    ) {
                        actions.onRedo()
                    }
                }

                if let onSaveToFile = actions.onSaveToFile {
                    HoverSaveFormatButton(
                        isPreviewMode: isPreviewMode,
                        onSelectFormat: { format in
                            onSaveToFile(format)
                        }
                    )
                }

                UniformIconButton(
                    symbol: "xmark",
                    tooltipTitle: cancelTooltip,
                    tone: .destructive
                ) {
                    actions.onCancel()
                }

                UniformIconButton(
                    symbol: "checkmark",
                    tooltipTitle: confirmTooltip,
                    tone: .accentProminent
                ) {
                    actions.onConfirm()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
        .fixedSize()
        .animation(.easeOut(duration: 0.14), value: layout)
        .furlrThemed(registry: registry)
    }

    // MARK: - Unified Color (Presets + Free RGB), Stroke Width & Live 12–32px Font Size Popover

    private var unifiedStyleTriggerButton: some View {
        Button {
            if !isPreviewMode {
                FloatingHoverTooltipManager.shared.hide()
                HoverSaveFormatMenuManager.shared.dismissImmediately()
                showStylePopover.toggle()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(activeColor.swiftUIColor)
                    .frame(width: 14, height: 14)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.28), lineWidth: 1.0)
                    )
            }
            .frame(width: AppIconButtonMetrics.width, height: AppIconButtonMetrics.height)
            .background(
                RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                    .fill(
                        showStylePopover
                            ? registry.themePalette.accentColor.opacity(0.16)
                            : (isStyleHovered ? Color.primary.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: "颜色与样式",
                tooltipDetail: "\(activeColor.hexString) · \(activeStrokeWidth.title)线 · \(Int(activeFontSize.rounded()))px · \(activeTextStyle.shortTitle)"
            ) { hovering in
                isStyleHovered = hovering
            }
        )
        .popover(isPresented: $showStylePopover, arrowEdge: .bottom) {
            stylePopoverContent
                .furlrThemed(registry: registry)
        }
    }

    private var stylePopoverContent: some View {
        let rgb = activeColor.rgbComponents
        let clampedFont = min(max(12.0, activeFontSize), 32.0)

        return VStack(alignment: .leading, spacing: 11) {
            // 1. Curated preset swatches (with instant hover tooltip on every dot)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("标注颜色")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(activeColor.hexString)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 4) {
                    ForEach(AnnotationColorPreset.standardPalette) { preset in
                        let isSelected = activeColor.hexString == preset.hexString
                        Button {
                            actions.onSelectColor(preset)
                        } label: {
                            Circle()
                                .fill(preset.swiftUIColor)
                                .frame(width: 17, height: 17)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            isSelected ? registry.themePalette.accentColor : Color.primary.opacity(0.22),
                                            lineWidth: isSelected ? 2.0 : 0.75
                                        )
                                )
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(
                            AlwaysActiveHoverDetector(tooltipTitle: "颜色：\(preset.name) (\(preset.hexString))") { _ in }
                        )
                    }
                }
            }

            Divider()

            // 2. Free RGB Color Module (Native macOS ColorPicker + Continuous Tickless R/G/B Sliders)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("RGB 自由取色")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { activeColor.swiftUIColor },
                            set: { newColor in
                                let nsColor = NSColor(newColor)
                                actions.onSelectColor(AnnotationColorPreset.from(nsColor: nsColor))
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                    .overlay(
                        AlwaysActiveHoverDetector(tooltipTitle: "打开系统色轮 / 滴管自由取色") { _ in }
                    )
                }

                rgbChannelSlider(label: "R", value: rgb.r, tint: .red) { newR in
                    actions.onSelectColor(.custom(red: newR, green: activeColor.green, blue: activeColor.blue))
                }
                rgbChannelSlider(label: "G", value: rgb.g, tint: .green) { newG in
                    actions.onSelectColor(.custom(red: activeColor.red, green: newG, blue: activeColor.blue))
                }
                rgbChannelSlider(label: "B", value: rgb.b, tint: .blue) { newB in
                    actions.onSelectColor(.custom(red: activeColor.red, green: activeColor.green, blue: newB))
                }
            }

            Divider()

            // 3. Stroke width
            VStack(alignment: .leading, spacing: 6) {
                Text("线条粗细")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(StrokeWidthPreset.allCases) { preset in
                        let selected = activeStrokeWidth == preset
                        Button {
                            actions.onSelectStrokeWidth(preset)
                        } label: {
                            HStack(spacing: 5) {
                                Capsule()
                                    .fill(selected ? registry.themePalette.accentColor : Color.primary)
                                    .frame(width: 16, height: preset.lineWidth)
                                Text(preset.title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? registry.themePalette.accentColor : Color.primary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? registry.themePalette.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            )
                        }
                        .buttonStyle(.plain)
                        .overlay(
                            AlwaysActiveHoverDetector(tooltipTitle: "线条粗细：\(preset.title) (\(Int(preset.lineWidth))pt)") { _ in }
                        )
                    }
                }
            }

            Divider()

            // 4. Live Font Size Continuous Slider (12px–32px, tickless)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("文字字号")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(clampedFont.rounded())) px")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                }

                HStack(spacing: 6) {
                    Text("12")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { clampedFont },
                            set: { actions.onSelectFontSize($0.rounded()) }
                        ),
                        in: 12...32
                    )
                    Text("32")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            // 5. Text Presentation Style (Plain / Pill Backdrop / Callout Bubble)
            VStack(alignment: .leading, spacing: 6) {
                Text("文字外观")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(TextAnnotationStyle.allCases) { style in
                        let selected = activeTextStyle == style
                        Button {
                            actions.onSelectTextStyle(style)
                        } label: {
                            Text(style.shortTitle)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? registry.themePalette.accentColor : Color.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? registry.themePalette.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                                )
                        }
                        .buttonStyle(.plain)
                        .overlay(
                            AlwaysActiveHoverDetector(
                                tooltipTitle: "文字外观：\(style.title)",
                                tooltipDetail: style == .callout ? "气泡支持拖动尖角手柄精确指向目标" : nil
                            ) { _ in }
                        )
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 248)
    }

    private func rgbChannelSlider(
        label: String,
        value: Int,
        tint: Color,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .frame(width: 12, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { onChange($0.rounded() / 255.0) }
                ),
                in: 0...255
            )
            .tint(tint)
            Text("\(value)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
        }
    }

    // MARK: - Backdrop Preset Popover Button

    private var backdropPluginButton: some View {
        let isActive = activePluginFeatures.contains(.backdrop)
        return Button {
            if !isPreviewMode {
                FloatingHoverTooltipManager.shared.hide()
                HoverSaveFormatMenuManager.shared.dismissImmediately()
                showBackdropPopover.toggle()
            }
        } label: {
            Image(systemName: PluggableFeature.backdrop.symbolName)
                .font(.system(size: AppIconButtonMetrics.symbolSize, weight: .medium))
                .foregroundStyle(isActive ? registry.themePalette.accentColor : Color.primary)
                .frame(width: AppIconButtonMetrics.width, height: AppIconButtonMetrics.height)
                .background(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .fill(
                            isActive
                                ? registry.themePalette.accentColor.opacity(0.16)
                                : (isBackdropHovered ? Color.primary.opacity(0.08) : Color.clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: "窗口磁吸与渐变衬底 (B)",
                tooltipDetail: isActive ? "已启用「\(activeBackdropPreset.title)」· 点击切换风格" : "点击选择圆角渐变衬底风格"
            ) { hovering in
                isBackdropHovered = hovering
            }
        )
        .popover(isPresented: $showBackdropPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("渐变圆角衬底")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { activePluginFeatures.contains(.backdrop) },
                        set: { desired in
                            if desired != activePluginFeatures.contains(.backdrop) {
                                actions.onTriggerActionPlugin(.backdrop)
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.mini)
                }

                HStack(spacing: 8) {
                    ForEach(BackdropPreset.allCases) { preset in
                        let selected = activeBackdropPreset == preset
                        let colors = preset.gradientColors
                        Button {
                            actions.onSelectBackdropPreset(preset)
                            if !activePluginFeatures.contains(.backdrop) {
                                actions.onTriggerActionPlugin(.backdrop)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [Color(cgColor: colors.top), Color(cgColor: colors.bottom)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .frame(width: 44, height: 28)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(selected ? registry.themePalette.accentColor : Color.primary.opacity(0.18), lineWidth: selected ? 2 : 0.5)
                                    )
                                Text(preset.title)
                                    .font(.system(size: 10))
                                    .foregroundStyle(selected ? registry.themePalette.accentColor : Color.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .overlay(
                            AlwaysActiveHoverDetector(tooltipTitle: "衬底风格：\(preset.title)") { _ in }
                        )
                    }
                }
            }
            .padding(12)
            .furlrThemed(registry: registry)
        }
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 0.5, height: 16)
            .padding(.horizontal, 2)
    }
}
