import Foundation
import Observation

/// Central pluggable-kernel registry persisting feature toggles and default annotation styles.
///
/// Disabled modules are hidden from the toolbar, do not intercept shortcuts, and their lazy
/// resources (e.g. `CIPixellate` cache, `SCStream` pipeline, `Vision` requests)
/// are never allocated.
@MainActor
@Observable
public final class FeatureRegistry {
    public static let shared = FeatureRegistry()

    private enum StorageKey {
        static let enabledFeatures = "furlr.enabledFeatures.v1"
        static let hotkeySpec = "furlr.hotkeySpec.v1"
        static let annotateClipboardHotkeySpec = "furlr.annotateClipboardHotkeySpec.v1"
        static let pinClipboardHotkeySpec = "furlr.pinClipboardHotkeySpec.v1"
        static let delayedCaptureHotkeySpec = "furlr.delayedCaptureHotkeySpec.v1"
        static let delayedCaptureSeconds = "furlr.delayedCaptureSeconds.v1"
        static let defaultColor = "furlr.defaultColor.v1"
        static let defaultStrokeWidth = "furlr.defaultStrokeWidth.v1"
        static let defaultFontSize = "furlr.defaultFontSize.v1"
        static let defaultTextStyle = "furlr.defaultTextStyle.v1"
        static let highlightMode = "furlr.highlightMode.v1"
        static let mosaicPixelScale = "furlr.mosaicPixelScale.v1"
        static let mosaicStyle = "furlr.mosaicStyle.v1"
        static let backdropPreset = "furlr.backdropPreset.v1"
        static let smartRedactIncludeFaces = "furlr.smartRedactIncludeFaces.v1"
        static let watermarkText = "furlr.watermarkText.v1"
        static let watermarkIncludeTimestamp = "furlr.watermarkIncludeTimestamp.v1"
        static let watermarkPosition = "furlr.watermarkPosition.v1"
        static let watermarkOpacity = "furlr.watermarkOpacity.v1"
        static let foldTearEdgeStyle = "furlr.foldTearEdgeStyle.v1"
        static let autoHideWorkbenchOnCapture = "furlr.autoHideWorkbenchOnCapture.v1"
        static let themePalette = "furlr.themePalette.v1"
        static let appearanceMode = "furlr.appearanceMode.v1"
    }

    private let defaults: UserDefaults

    /// Invoked whenever `enabledFeatures` or default style preferences mutate so active sessions self-heal.
    public var onFeaturesChanged: (() -> Void)?

    private var featureObservers: [UUID: () -> Void] = [:]

    /// Invoked whenever `hotkeySpec` changes so `HotkeyManager` re-registers immediately.
    public var onHotkeyChanged: ((HotkeySpec) -> Void)?

    /// Invoked whenever optional clipboard annotation hotkey changes.
    public var onAnnotateClipboardHotkeyChanged: ((HotkeySpec?) -> Void)?

    /// Invoked whenever optional clipboard pin hotkey changes.
    public var onPinClipboardHotkeyChanged: ((HotkeySpec?) -> Void)?

    /// Invoked whenever optional delayed capture hotkey changes.
    public var onDelayedCaptureHotkeyChanged: ((HotkeySpec?) -> Void)?

    public var enabledFeatures: Set<PluggableFeature> {
        didSet {
            guard enabledFeatures != oldValue else { return }
            persistEnabledFeatures()
            notifyFeaturesChanged()
        }
    }

    public var hotkeySpec: HotkeySpec {
        didSet {
            guard hotkeySpec != oldValue else { return }
            persistCodable(hotkeySpec, forKey: StorageKey.hotkeySpec)
            onHotkeyChanged?(hotkeySpec)
        }
    }

    public var annotateClipboardHotkeySpec: HotkeySpec? {
        didSet {
            guard annotateClipboardHotkeySpec != oldValue else { return }
            persistOptionalCodable(annotateClipboardHotkeySpec, forKey: StorageKey.annotateClipboardHotkeySpec)
            onAnnotateClipboardHotkeyChanged?(annotateClipboardHotkeySpec)
        }
    }

    public var pinClipboardHotkeySpec: HotkeySpec? {
        didSet {
            guard pinClipboardHotkeySpec != oldValue else { return }
            persistOptionalCodable(pinClipboardHotkeySpec, forKey: StorageKey.pinClipboardHotkeySpec)
            onPinClipboardHotkeyChanged?(pinClipboardHotkeySpec)
        }
    }

    public var delayedCaptureHotkeySpec: HotkeySpec? {
        didSet {
            guard delayedCaptureHotkeySpec != oldValue else { return }
            persistOptionalCodable(delayedCaptureHotkeySpec, forKey: StorageKey.delayedCaptureHotkeySpec)
            onDelayedCaptureHotkeyChanged?(delayedCaptureHotkeySpec)
        }
    }

    public var delayedCaptureSeconds: Int {
        didSet {
            let clamped = min(max(delayedCaptureSeconds, 1), 15)
            if clamped != delayedCaptureSeconds {
                delayedCaptureSeconds = clamped
                return
            }
            defaults.set(delayedCaptureSeconds, forKey: StorageKey.delayedCaptureSeconds)
            notifyFeaturesChanged()
        }
    }

    public var defaultColor: AnnotationColorPreset {
        didSet {
            guard defaultColor != oldValue else { return }
            persistCodable(defaultColor, forKey: StorageKey.defaultColor)
            notifyFeaturesChanged()
        }
    }

    public var defaultStrokeWidth: StrokeWidthPreset {
        didSet {
            guard defaultStrokeWidth != oldValue else { return }
            defaults.set(defaultStrokeWidth.rawValue, forKey: StorageKey.defaultStrokeWidth)
            notifyFeaturesChanged()
        }
    }

    public var defaultFontSize: CGFloat {
        didSet {
            let clamped = min(max(defaultFontSize, 10), 64)
            if clamped != defaultFontSize {
                defaultFontSize = clamped
                return
            }
            defaults.set(Double(defaultFontSize), forKey: StorageKey.defaultFontSize)
            notifyFeaturesChanged()
        }
    }

    public var defaultTextStyle: TextAnnotationStyle {
        didSet {
            guard defaultTextStyle != oldValue else { return }
            defaults.set(defaultTextStyle.rawValue, forKey: StorageKey.defaultTextStyle)
            notifyFeaturesChanged()
        }
    }

    public var highlightMode: HighlightMode {
        didSet {
            guard highlightMode != oldValue else { return }
            defaults.set(highlightMode.rawValue, forKey: StorageKey.highlightMode)
            notifyFeaturesChanged()
        }
    }

    public var mosaicPixelScale: CGFloat {
        didSet {
            let clamped = min(max(mosaicPixelScale, 6), 32)
            if clamped != mosaicPixelScale {
                mosaicPixelScale = clamped
                return
            }
            defaults.set(Double(mosaicPixelScale), forKey: StorageKey.mosaicPixelScale)
            notifyFeaturesChanged()
        }
    }

    public var mosaicStyle: MosaicStyle {
        didSet {
            guard mosaicStyle != oldValue else { return }
            defaults.set(mosaicStyle.rawValue, forKey: StorageKey.mosaicStyle)
            notifyFeaturesChanged()
        }
    }

    public var backdropPreset: BackdropPreset {
        didSet {
            guard backdropPreset != oldValue else { return }
            defaults.set(backdropPreset.rawValue, forKey: StorageKey.backdropPreset)
            notifyFeaturesChanged()
        }
    }

    public var smartRedactIncludeFaces: Bool {
        didSet {
            guard smartRedactIncludeFaces != oldValue else { return }
            defaults.set(smartRedactIncludeFaces, forKey: StorageKey.smartRedactIncludeFaces)
            notifyFeaturesChanged()
        }
    }

    public var watermarkText: String {
        didSet {
            guard watermarkText != oldValue else { return }
            defaults.set(watermarkText, forKey: StorageKey.watermarkText)
            notifyFeaturesChanged()
        }
    }

    public var watermarkIncludeTimestamp: Bool {
        didSet {
            guard watermarkIncludeTimestamp != oldValue else { return }
            defaults.set(watermarkIncludeTimestamp, forKey: StorageKey.watermarkIncludeTimestamp)
            notifyFeaturesChanged()
        }
    }

    public var watermarkPosition: WatermarkPosition {
        didSet {
            guard watermarkPosition != oldValue else { return }
            defaults.set(watermarkPosition.rawValue, forKey: StorageKey.watermarkPosition)
            notifyFeaturesChanged()
        }
    }

    public var watermarkOpacity: CGFloat {
        didSet {
            let clamped = min(max(watermarkOpacity, 0.15), 0.85)
            if clamped != watermarkOpacity {
                watermarkOpacity = clamped
                return
            }
            defaults.set(Double(watermarkOpacity), forKey: StorageKey.watermarkOpacity)
            notifyFeaturesChanged()
        }
    }

    public var foldTearEdgeStyle: TearEdgeStyle {
        didSet {
            guard foldTearEdgeStyle != oldValue else { return }
            defaults.set(foldTearEdgeStyle.rawValue, forKey: StorageKey.foldTearEdgeStyle)
            notifyFeaturesChanged()
        }
    }

    public var autoHideWorkbenchOnCapture: Bool {
        didSet {
            guard autoHideWorkbenchOnCapture != oldValue else { return }
            defaults.set(autoHideWorkbenchOnCapture, forKey: StorageKey.autoHideWorkbenchOnCapture)
            notifyFeaturesChanged()
        }
    }

    public var themePalette: AppThemePalette {
        didSet {
            guard themePalette != oldValue else { return }
            defaults.set(themePalette.rawValue, forKey: StorageKey.themePalette)
            if self === FeatureRegistry.shared {
                AppTheme.notifyPaletteChanged()
            }
            notifyFeaturesChanged()
        }
    }

    public var appearanceMode: AppAppearanceMode {
        didSet {
            guard appearanceMode != oldValue else { return }
            defaults.set(appearanceMode.rawValue, forKey: StorageKey.appearanceMode)
            if self === FeatureRegistry.shared {
                AppTheme.applyAppearance(appearanceMode)
            }
            notifyFeaturesChanged()
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawList = defaults.stringArray(forKey: StorageKey.enabledFeatures) {
            self.enabledFeatures = Set(rawList.compactMap(PluggableFeature.init(rawValue:)))
        } else {
            self.enabledFeatures = PluggableFeature.defaultEnabledSet
        }

        if let data = defaults.data(forKey: StorageKey.hotkeySpec),
           let decoded = try? JSONDecoder().decode(HotkeySpec.self, from: data) {
            self.hotkeySpec = decoded
        } else {
            self.hotkeySpec = .defaultCapture
        }

        if let data = defaults.data(forKey: StorageKey.annotateClipboardHotkeySpec),
           let decoded = try? JSONDecoder().decode(HotkeySpec.self, from: data),
           decoded.isValid {
            self.annotateClipboardHotkeySpec = decoded
        } else {
            self.annotateClipboardHotkeySpec = nil
        }

        if let data = defaults.data(forKey: StorageKey.pinClipboardHotkeySpec),
           let decoded = try? JSONDecoder().decode(HotkeySpec.self, from: data),
           decoded.isValid {
            self.pinClipboardHotkeySpec = decoded
        } else {
            self.pinClipboardHotkeySpec = nil
        }

        if let data = defaults.data(forKey: StorageKey.delayedCaptureHotkeySpec),
           let decoded = try? JSONDecoder().decode(HotkeySpec.self, from: data),
           decoded.isValid {
            self.delayedCaptureHotkeySpec = decoded
        } else {
            self.delayedCaptureHotkeySpec = nil
        }

        let storedDelay = defaults.integer(forKey: StorageKey.delayedCaptureSeconds)
        self.delayedCaptureSeconds = storedDelay > 0 ? min(max(storedDelay, 1), 15) : 3

        if let data = defaults.data(forKey: StorageKey.defaultColor),
           let decoded = try? JSONDecoder().decode(AnnotationColorPreset.self, from: data) {
            self.defaultColor = decoded
        } else {
            self.defaultColor = .red
        }

        if let rawWidth = defaults.string(forKey: StorageKey.defaultStrokeWidth),
           let width = StrokeWidthPreset(rawValue: rawWidth) {
            self.defaultStrokeWidth = width
        } else {
            self.defaultStrokeWidth = .medium
        }

        let storedFontSize = defaults.double(forKey: StorageKey.defaultFontSize)
        self.defaultFontSize = storedFontSize > 0 ? CGFloat(storedFontSize) : 16.0

        if let rawTextStyle = defaults.string(forKey: StorageKey.defaultTextStyle),
           let textStyle = TextAnnotationStyle(rawValue: rawTextStyle) {
            self.defaultTextStyle = textStyle
        } else {
            self.defaultTextStyle = .plain
        }

        if let rawMode = defaults.string(forKey: StorageKey.highlightMode),
           let mode = HighlightMode(rawValue: rawMode) {
            self.highlightMode = mode
        } else {
            self.highlightMode = .freehand
        }

        let storedMosaic = defaults.double(forKey: StorageKey.mosaicPixelScale)
        self.mosaicPixelScale = storedMosaic > 0 ? CGFloat(storedMosaic) : 12.0

        if let rawStyle = defaults.string(forKey: StorageKey.mosaicStyle),
           let style = MosaicStyle(rawValue: rawStyle) {
            self.mosaicStyle = style
        } else {
            self.mosaicStyle = .pixellate
        }

        if let rawBackdrop = defaults.string(forKey: StorageKey.backdropPreset),
           let preset = BackdropPreset(rawValue: rawBackdrop) {
            self.backdropPreset = preset
        } else {
            self.backdropPreset = .studioMist
        }

        if defaults.object(forKey: StorageKey.smartRedactIncludeFaces) != nil {
            self.smartRedactIncludeFaces = defaults.bool(forKey: StorageKey.smartRedactIncludeFaces)
        } else {
            self.smartRedactIncludeFaces = true
        }

        if let storedWatermarkText = defaults.string(forKey: StorageKey.watermarkText) {
            self.watermarkText = storedWatermarkText
        } else {
            self.watermarkText = "内部资料 · 仅限参考"
        }

        if defaults.object(forKey: StorageKey.watermarkIncludeTimestamp) != nil {
            self.watermarkIncludeTimestamp = defaults.bool(forKey: StorageKey.watermarkIncludeTimestamp)
        } else {
            self.watermarkIncludeTimestamp = true
        }

        if let rawPos = defaults.string(forKey: StorageKey.watermarkPosition),
           let pos = WatermarkPosition(rawValue: rawPos) {
            self.watermarkPosition = pos
        } else {
            self.watermarkPosition = .bottomRight
        }

        let storedWatermarkOpacity = defaults.double(forKey: StorageKey.watermarkOpacity)
        self.watermarkOpacity = storedWatermarkOpacity > 0 ? min(max(CGFloat(storedWatermarkOpacity), 0.15), 0.85) : 0.42

        if let rawTear = defaults.string(forKey: StorageKey.foldTearEdgeStyle),
           let tear = TearEdgeStyle(rawValue: rawTear) {
            self.foldTearEdgeStyle = tear
        } else {
            self.foldTearEdgeStyle = .zigzag
        }

        if defaults.object(forKey: StorageKey.autoHideWorkbenchOnCapture) != nil {
            self.autoHideWorkbenchOnCapture = defaults.bool(forKey: StorageKey.autoHideWorkbenchOnCapture)
        } else {
            self.autoHideWorkbenchOnCapture = true
        }

        if let rawTheme = defaults.string(forKey: StorageKey.themePalette),
           let palette = AppThemePalette(rawValue: rawTheme) {
            self.themePalette = palette
        } else {
            self.themePalette = .royalAmethyst
        }

        if let rawAppearance = defaults.string(forKey: StorageKey.appearanceMode),
           let mode = AppAppearanceMode(rawValue: rawAppearance) {
            self.appearanceMode = mode
        } else {
            self.appearanceMode = .system
        }
    }

    // MARK: - Query API

    public func isEnabled(_ feature: PluggableFeature) -> Bool {
        enabledFeatures.contains(feature)
    }

    public func setEnabled(_ feature: PluggableFeature, _ enabled: Bool) {
        if enabled {
            enabledFeatures.insert(feature)
        } else {
            enabledFeatures.remove(feature)
        }
    }

    public func toggle(_ feature: PluggableFeature) {
        setEnabled(feature, !isEnabled(feature))
    }

    /// Annotation tools currently visible in the floating toolbar (in canonical order).
    public var visibleAnnotationTools: [PluggableFeature] {
        PluggableFeature.allCases.filter { $0.isAnnotationTool && isEnabled($0) }
    }

    /// Action/workflow/AI plugins currently visible in the floating toolbar (in canonical order).
    public var visibleActionPlugins: [PluggableFeature] {
        PluggableFeature.allCases.filter { $0.isToolbarActionPlugin && isEnabled($0) }
    }

    /// Whether at least one enabled annotation tool consumes color styling.
    public var hasColorableAnnotationTools: Bool {
        PluggableFeature.allCases.contains { $0.usesColorStyle && isEnabled($0) }
    }

    /// Palette is shown ONLY when `ui.palette` itself is enabled AND at least one colorable tool is enabled.
    public var isPaletteVisible: Bool {
        isEnabled(.palette) && hasColorableAnnotationTools
    }

    /// Whether manual vertical scroll capture module is enabled.
    public var isScrollCaptureEnabled: Bool {
        isEnabled(.scrollCapture)
    }

    /// Whether the Workbench plugin is enabled.
    public var isWorkbenchEnabled: Bool {
        isEnabled(.workbench)
    }

    @discardableResult
    public func addFeaturesObserver(_ observer: @escaping () -> Void) -> UUID {
        let token = UUID()
        featureObservers[token] = observer
        return token
    }

    public func removeFeaturesObserver(_ token: UUID) {
        featureObservers.removeValue(forKey: token)
    }

    private func notifyFeaturesChanged() {
        onFeaturesChanged?()
        for observer in featureObservers.values {
            observer()
        }
    }

    /// Undo/redo button automatically hides when all annotation-producing modules are disabled.
    public var isUndoButtonVisible: Bool {
        !visibleAnnotationTools.isEmpty || isEnabled(.smartRedact)
    }

    /// True when every pluggable module is disabled (pure selection + clipboard mode).
    public var isPureSelectionMode: Bool {
        enabledFeatures.isEmpty
    }

    // MARK: - Presets

    /// Enables the default core pluggable set (5 annotations + palette + scroll capture).
    public func applyCoreFullPreset() {
        enabledFeatures = PluggableFeature.defaultEnabledSet
    }

    /// Enables every pluggable module including all extended & AI plugins.
    public func enableAllFeatures() {
        enabledFeatures = Set(PluggableFeature.allCases)
    }

    /// Disables all pluggable modules for pure selection + clipboard mode.
    public func applyPureSelectionPreset() {
        enabledFeatures = []
    }

    // MARK: - Shortcut Dispatch & Self-Healing

    /// Returns the enabled feature mapped to a single-key shortcut, or `nil` if unbound/disabled.
    public func feature(forShortcut key: String) -> PluggableFeature? {
        let normalized = key.lowercased()
        return PluggableFeature.allCases.first { feature in
            isEnabled(feature) && feature.shortcutKey == normalized
        }
    }

    /// Reconciles an active tool against current enabled modules.
    /// If the active tool was disabled mid-session, smoothly falls back to core `.pointer`.
    public func reconciledTool(for current: ActiveTool) -> ActiveTool {
        switch current {
        case .pointer:
            return .pointer
        case .feature(let feature):
            return isEnabled(feature) ? current : .pointer
        }
    }

    /// Builds an immutable `WatermarkConfig` snapshot from current persisted settings.
    public var watermarkConfig: WatermarkConfig {
        WatermarkConfig(
            text: watermarkText,
            includeTimestamp: watermarkIncludeTimestamp,
            position: watermarkPosition,
            opacity: watermarkOpacity
        )
    }

    // MARK: - Persistence Helpers

    private func persistEnabledFeatures() {
        let sorted = enabledFeatures.map(\.rawValue).sorted()
        defaults.set(sorted, forKey: StorageKey.enabledFeatures)
    }

    private func persistCodable<T: Encodable>(_ value: T, forKey key: String) {
        if let encoded = try? JSONEncoder().encode(value) {
            defaults.set(encoded, forKey: key)
        }
    }

    private func persistOptionalCodable<T: Encodable>(_ value: T?, forKey key: String) {
        if let value {
            persistCodable(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
