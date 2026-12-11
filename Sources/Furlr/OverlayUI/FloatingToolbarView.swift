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

    public static let singleRowItemThreshold: Int = 12

    public var isPureBaseline: Bool {
        annotationTools.isEmpty
            && !showsPalette
            && !showsScrollCapture
            && actionPlugins.isEmpty
            && !showsUndoRedo
    }

    public var hasAnnotationGroup: Bool {
        !annotationTools.isEmpty || showsPalette
    }

    public var hasCaptureIntelligenceGroup: Bool {
        showsScrollCapture || !actionPlugins.isEmpty
    }

    /// Total visible icon controls rendered by the floating toolbar.
    public func totalItemCount(includesSaveButton: Bool) -> Int {
        let pointerCount = (showsPointer && !annotationTools.isEmpty) ? 1 : 0
        let paletteCount = showsPalette ? 1 : 0
        let scrollCount = showsScrollCapture ? 1 : 0
        let historyCount = showsUndoRedo ? 2 : 0
        let saveCount = includesSaveButton ? 1 : 0
        let baselineConfirmCancel = 2
        return pointerCount
            + annotationTools.count
            + paletteCount
            + scrollCount
            + actionPlugins.count
            + historyCount
            + saveCount
            + baselineConfirmCancel
    }

    /// Estimated single-row width in points based on uniform `28pt` icon controls, spacing, and dividers.
    public func estimatedSingleRowWidth(includesSaveButton: Bool) -> CGFloat {
        let count = totalItemCount(includesSaveButton: includesSaveButton)
        let dividerCount = (hasAnnotationGroup && hasCaptureIntelligenceGroup ? 1 : 0)
            + ((hasAnnotationGroup || hasCaptureIntelligenceGroup) ? 1 : 0)
        return CGFloat(count) * (AppIconButtonMetrics.width + 2.0)
            + CGFloat(dividerCount) * 11.0
            + 16.0
    }

    /// Automatically wraps into a compact, balanced two-row dock whenever enabled plugins exceed
    /// the single-row comfort budget or available `maxWidth`, keeping toolbar width restrained.
    public func usesTwoRowLayout(includesSaveButton: Bool, maxWidth: CGFloat? = nil) -> Bool {
        guard hasAnnotationGroup || hasCaptureIntelligenceGroup else {
            return false
        }
        if totalItemCount(includesSaveButton: includesSaveButton) > Self.singleRowItemThreshold {
            return true
        }
        if let maxWidth, estimatedSingleRowWidth(includesSaveButton: includesSaveButton) > maxWidth {
            return true
        }
        return false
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

/// Adaptive native macOS HIG floating toolbar dynamically driven by `FeatureRegistry`.
/// Stays a sleek single-row capsule for lean configurations and automatically transitions to a
/// balanced, flush-aligned two-row compact dock when many plugins are enabled so width stays restrained.
public struct FloatingToolbarView: View {
    public let registry: FeatureRegistry
    public let activeTool: ActiveTool
    public let activeColor: AnnotationColorPreset
    public let activeStrokeWidth: StrokeWidthPreset
    public let activeFontSize: CGFloat
    public let activeTextStyle: TextAnnotationStyle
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
    @State private var isStyleHovered: Bool = false

    public init(
        registry: FeatureRegistry,
        activeTool: ActiveTool = .pointer,
        activeColor: AnnotationColorPreset = .red,
        activeStrokeWidth: StrokeWidthPreset = .medium,
        activeFontSize: CGFloat = 16.0,
        activeTextStyle: TextAnnotationStyle = .plain,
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
        let includesSave = actions.onSaveToFile != nil
        let isTwoRow = layout.usesTwoRowLayout(includesSaveButton: includesSave, maxWidth: maxWidth)

        Group {
            if isTwoRow {
                twoRowToolbarBody(layout: layout)
            } else {
                singleRowToolbarBody(layout: layout)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, isTwoRow ? 6 : 5)
        .furlrFloatingGlass(cornerRadius: 11)
        .shadow(color: Color.black.opacity(0.20), radius: 8, x: 0, y: 3)
        .fixedSize()
        .animation(.easeOut(duration: 0.14), value: layout)
        .furlrThemed(registry: registry)
    }

    @ViewBuilder
    private func singleRowToolbarBody(layout: ToolbarLayoutDescriptor) -> some View {
        let hasAnnotationGroup = layout.hasAnnotationGroup
        let hasCaptureIntelligenceGroup = layout.hasCaptureIntelligenceGroup

        HStack(spacing: 3) {
            if hasAnnotationGroup {
                annotationToolsGroup(layout: layout)
            }

            if hasCaptureIntelligenceGroup {
                if hasAnnotationGroup {
                    toolbarDivider
                }
                captureAndPluginsGroup(layout: layout)
            }

            if hasAnnotationGroup || hasCaptureIntelligenceGroup {
                toolbarDivider
            }

            HStack(spacing: 2) {
                if layout.showsUndoRedo {
                    undoRedoButtons
                }
                outputConfirmButtons
            }
        }
    }

    /// Balanced two-row dock keeping total toolbar width compact (~320–420pt even with all plugins enabled):
    /// - When both annotation & plugin groups exist:
    ///   Top row: Annotation tools + Style (left) | Undo / Redo (right)
    ///   Bottom row: Scroll capture + Action/AI plugins (left) | Save / Cancel / Confirm (right)
    /// - When only one group exists:
    ///   Top row: Active tool/plugin group
    ///   Bottom row: Undo / Redo (left) | Save / Cancel / Confirm (right)
    @ViewBuilder
    private func twoRowToolbarBody(layout: ToolbarLayoutDescriptor) -> some View {
        let hasBothGroups = layout.hasAnnotationGroup && layout.hasCaptureIntelligenceGroup

        VStack(alignment: .leading, spacing: 5) {
            if hasBothGroups {
                // Top Row: Drawing / Annotation tools + Style | Undo / Redo
                HStack(spacing: 3) {
                    annotationToolsGroup(layout: layout)
                    if layout.showsUndoRedo {
                        Spacer(minLength: 10)
                        toolbarDivider
                        HStack(spacing: 2) {
                            undoRedoButtons
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                }

                horizontalRowDivider

                // Bottom Row: Capture / Intelligence plugins | Save / Cancel / Confirm
                HStack(spacing: 3) {
                    captureAndPluginsGroup(layout: layout)
                    Spacer(minLength: 10)
                    toolbarDivider
                    HStack(spacing: 2) {
                        outputConfirmButtons
                    }
                }
            } else {
                // Single large group on Top Row, History + Output cleanly balanced on Bottom Row
                HStack(spacing: 3) {
                    if layout.hasAnnotationGroup {
                        annotationToolsGroup(layout: layout)
                    } else if layout.hasCaptureIntelligenceGroup {
                        captureAndPluginsGroup(layout: layout)
                    }
                    Spacer(minLength: 0)
                }

                horizontalRowDivider

                HStack(spacing: 3) {
                    if layout.showsUndoRedo {
                        HStack(spacing: 2) {
                            undoRedoButtons
                        }
                    }
                    Spacer(minLength: 10)
                    HStack(spacing: 2) {
                        outputConfirmButtons
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func annotationToolsGroup(layout: ToolbarLayoutDescriptor) -> some View {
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

    @ViewBuilder
    private func captureAndPluginsGroup(layout: ToolbarLayoutDescriptor) -> some View {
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

    @ViewBuilder
    private var undoRedoButtons: some View {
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

    @ViewBuilder
    private var outputConfirmButtons: some View {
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

    private var horizontalRowDivider: some View {
        Rectangle()
            .fill(AppTheme.floatingGlassBorder)
            .frame(height: 0.5)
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
                            ? AppTheme.accent.opacity(0.14)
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
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Text(activeColor.hexString)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(AppTheme.textSecondary)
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
                                            isSelected ? AppTheme.accent : Color.primary.opacity(0.22),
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
                        .foregroundStyle(AppTheme.textSecondary)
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
                    .foregroundStyle(AppTheme.textSecondary)
                HStack(spacing: 6) {
                    ForEach(StrokeWidthPreset.allCases) { preset in
                        let selected = activeStrokeWidth == preset
                        Button {
                            actions.onSelectStrokeWidth(preset)
                        } label: {
                            HStack(spacing: 5) {
                                Capsule()
                                    .fill(selected ? AppTheme.accent : AppTheme.textPrimary)
                                    .frame(width: 16, height: preset.lineWidth)
                                Text(preset.title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? AppTheme.accent : AppTheme.textPrimary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? AppTheme.accent.opacity(0.14) : AppTheme.subtleChipFill)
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
                        .foregroundStyle(AppTheme.textSecondary)
                    Spacer()
                    Text("\(Int(clampedFont.rounded())) px")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(AppTheme.textPrimary)
                }

                HStack(spacing: 6) {
                    Text("12")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AppTheme.textSecondary)
                    Slider(
                        value: Binding(
                            get: { clampedFont },
                            set: { actions.onSelectFontSize($0.rounded()) }
                        ),
                        in: 12...32
                    )
                    Text("32")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AppTheme.textSecondary)
                }
            }

            Divider()

            // 5. Text Presentation Style (Plain / Pill Backdrop / Callout Bubble)
            VStack(alignment: .leading, spacing: 6) {
                Text("文字外观")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AppTheme.textSecondary)
                HStack(spacing: 6) {
                    ForEach(TextAnnotationStyle.allCases) { style in
                        let selected = activeTextStyle == style
                        Button {
                            actions.onSelectTextStyle(style)
                        } label: {
                            Text(style.shortTitle)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? AppTheme.accent : AppTheme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? AppTheme.accent.opacity(0.14) : AppTheme.subtleChipFill)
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
                .foregroundStyle(AppTheme.textSecondary)
                .frame(width: 26, alignment: .trailing)
        }
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(AppTheme.floatingGlassBorder)
            .frame(width: 0.5, height: 16)
            .padding(.horizontal, 2)
    }
}
