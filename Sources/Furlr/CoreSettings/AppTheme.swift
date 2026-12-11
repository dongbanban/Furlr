import AppKit
import SwiftUI

/// Explicit Light / Dark / System appearance preference persisted across sessions.
public enum AppAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.stars.fill"
        }
    }

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system:
            return nil
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        }
    }

    public var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Curated noble & elegant theme palettes calibrated independently for macOS Light and Dark Mode.
public enum AppThemePalette: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Default noble palette: deep imperial iris-amethyst in Light, luminous crystal amethyst in Dark.
    case royalAmethyst
    /// Quiet-luxury burnished bronze in Light, warm luminous champagne gold in Dark.
    case champagneGold
    /// Aristocratic deep jade emerald in Light, luminous fine emerald in Dark.
    case imperialEmerald
    /// Haute-couture deep claret burgundy in Light, velvet rose garnet in Dark.
    case velvetBurgundy

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .royalAmethyst: return "皇家紫晶"
        case .champagneGold: return "香槟鎏金"
        case .imperialEmerald: return "帝王祖母绿"
        case .velvetBurgundy: return "勃艮第酒红"
        }
    }

    public var englishName: String {
        switch self {
        case .royalAmethyst: return "Royal Amethyst"
        case .champagneGold: return "Champagne Gold"
        case .imperialEmerald: return "Imperial Emerald"
        case .velvetBurgundy: return "Velvet Burgundy"
        }
    }

    public var subtitle: String {
        switch self {
        case .royalAmethyst: return "深鸢尾紫晶 · 典雅从容"
        case .champagneGold: return "古铜香槟金 · 静奢温润"
        case .imperialEmerald: return "孔雀翡翠绿 · 沉静克制"
        case .velvetBurgundy: return "丝绒绛酒红 · 优雅深邃"
        }
    }

    /// sRGB color triple (0.0...1.0) for deterministic AppKit/CoreGraphics/SwiftUI rendering.
    public struct RGB: Equatable, Sendable {
        public let r: Double
        public let g: Double
        public let b: Double

        public init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        public var swiftUIColor: Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        }

        public func nsColor(alpha: CGFloat = 1.0) -> NSColor {
            NSColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: alpha)
        }

        public func cgColor(alpha: CGFloat = 1.0) -> CGColor {
            CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: alpha)
        }
    }

    /// Calibrated set of accent tones for a single appearance mode (Light or Dark).
    public struct ToneSet: Equatable, Sendable {
        /// Primary foreground accent (icons, labels, outlines, selection borders).
        public let accent: RGB
        /// Solid accent background carrying crisp `.white` icons/text (prominent buttons, switches, badges).
        public let accentFill: RGB
        /// Luminous gradient partner & metallic specular highlight.
        public let accentSecondary: RGB
        /// Ambient aura glow for hover shadows and HUD illumination.
        public let accentGlow: RGB
        /// Soft tinted surface fill for active pills and focus badges.
        public let accentSoft: RGB
    }

    public var lightTones: ToneSet {
        switch self {
        case .royalAmethyst:
            return ToneSet(
                accent: RGB(0.365, 0.247, 0.659),          // #5D3FA8
                accentFill: RGB(0.412, 0.282, 0.733),      // #6948BB
                accentSecondary: RGB(0.545, 0.420, 0.835), // #8B6BD5
                accentGlow: RGB(0.486, 0.361, 0.878),      // #7C5CE0
                accentSoft: RGB(0.929, 0.902, 0.988)       // #EDE6FC
            )
        case .champagneGold:
            return ToneSet(
                accent: RGB(0.545, 0.384, 0.118),          // #8B621E
                accentFill: RGB(0.608, 0.435, 0.145),      // #9B6F25
                accentSecondary: RGB(0.753, 0.580, 0.263), // #C09443
                accentGlow: RGB(0.761, 0.576, 0.251),      // #C29340
                accentSoft: RGB(0.969, 0.937, 0.878)       // #F7EFE0
            )
        case .imperialEmerald:
            return ToneSet(
                accent: RGB(0.071, 0.412, 0.345),          // #126958
                accentFill: RGB(0.094, 0.486, 0.408),      // #187C68
                accentSecondary: RGB(0.184, 0.631, 0.533), // #2FA188
                accentGlow: RGB(0.145, 0.620, 0.522),      // #259E85
                accentSoft: RGB(0.882, 0.957, 0.937)       // #E1F4EF
            )
        case .velvetBurgundy:
            return ToneSet(
                accent: RGB(0.541, 0.157, 0.290),          // #8A284A
                accentFill: RGB(0.616, 0.192, 0.337),      // #9D3156
                accentSecondary: RGB(0.753, 0.322, 0.467), // #C05277
                accentGlow: RGB(0.769, 0.282, 0.447),      // #C44872
                accentSoft: RGB(0.973, 0.898, 0.925)       // #F8E5EC
            )
        }
    }

    public var darkTones: ToneSet {
        switch self {
        case .royalAmethyst:
            return ToneSet(
                accent: RGB(0.725, 0.612, 1.000),          // #B99CFF
                accentFill: RGB(0.506, 0.376, 0.886),      // #8160E2
                accentSecondary: RGB(0.835, 0.749, 1.000), // #D5BFFF
                accentGlow: RGB(0.675, 0.537, 1.000),      // #AC89FF
                accentSoft: RGB(0.180, 0.137, 0.294)       // #2E234B
            )
        case .champagneGold:
            return ToneSet(
                accent: RGB(0.886, 0.761, 0.490),          // #E2C27D
                accentFill: RGB(0.678, 0.498, 0.184),      // #AD7F2F
                accentSecondary: RGB(0.953, 0.871, 0.682), // #F3DEAE
                accentGlow: RGB(0.886, 0.761, 0.490),      // #E2C27D
                accentSoft: RGB(0.220, 0.176, 0.102)       // #382D1A
            )
        case .imperialEmerald:
            return ToneSet(
                accent: RGB(0.306, 0.847, 0.698),          // #4ED8B2
                accentFill: RGB(0.114, 0.553, 0.455),      // #1D8D74
                accentSecondary: RGB(0.533, 0.914, 0.808), // #88E9CE
                accentGlow: RGB(0.306, 0.847, 0.698),      // #4ED8B2
                accentSoft: RGB(0.086, 0.212, 0.184)       // #16362F
            )
        case .velvetBurgundy:
            return ToneSet(
                accent: RGB(0.925, 0.494, 0.639),          // #EC7EA3
                accentFill: RGB(0.718, 0.235, 0.400),      // #B73C66
                accentSecondary: RGB(0.965, 0.671, 0.769), // #F6ABC4
                accentGlow: RGB(0.925, 0.494, 0.639),      // #EC7EA3
                accentSoft: RGB(0.243, 0.110, 0.161)       // #3E1C29
            )
        }
    }

    public func tones(isDark: Bool) -> ToneSet {
        isDark ? darkTones : lightTones
    }

    public func tokens(for colorScheme: ColorScheme) -> FurlrThemeTokens {
        FurlrThemeTokens(palette: self, isDark: colorScheme == .dark)
    }

    // MARK: - Dynamic Light/Dark Adaptive Colors

    public var accentNSColor: NSColor {
        dynamicNSColor(light: lightTones.accent, dark: darkTones.accent)
    }

    public var accentFillNSColor: NSColor {
        dynamicNSColor(light: lightTones.accentFill, dark: darkTones.accentFill)
    }

    public var accentSecondaryNSColor: NSColor {
        dynamicNSColor(light: lightTones.accentSecondary, dark: darkTones.accentSecondary)
    }

    public var accentGlowNSColor: NSColor {
        dynamicNSColor(light: lightTones.accentGlow, dark: darkTones.accentGlow)
    }

    public var accentSoftNSColor: NSColor {
        dynamicNSColor(light: lightTones.accentSoft, dark: darkTones.accentSoft)
    }

    public var accentColor: Color { Color(nsColor: accentNSColor) }
    public var accentFillColor: Color { Color(nsColor: accentFillNSColor) }
    public var accentSecondaryColor: Color { Color(nsColor: accentSecondaryNSColor) }
    public var accentGlowColor: Color { Color(nsColor: accentGlowNSColor) }
    public var accentSoftColor: Color { Color(nsColor: accentSoftNSColor) }

    public func resolvedAccentCGColor(isDark: Bool, alpha: CGFloat = 1.0) -> CGColor {
        tones(isDark: isDark).accent.cgColor(alpha: alpha)
    }

    public func resolvedAccentFillCGColor(isDark: Bool, alpha: CGFloat = 1.0) -> CGColor {
        tones(isDark: isDark).accentFill.cgColor(alpha: alpha)
    }

    private func dynamicNSColor(light: RGB, dark: RGB) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return (isDark ? dark : light).nsColor()
        }
    }
}

/// Resolved SwiftUI color token bundle for a specific palette and Light/Dark scheme.
public struct FurlrThemeTokens: Sendable {
    public let palette: AppThemePalette
    public let isDark: Bool

    public init(palette: AppThemePalette, isDark: Bool) {
        self.palette = palette
        self.isDark = isDark
    }

    private var toneSet: AppThemePalette.ToneSet {
        palette.tones(isDark: isDark)
    }

    public var accent: Color { toneSet.accent.swiftUIColor }
    public var accentFill: Color { toneSet.accentFill.swiftUIColor }
    public var accentSecondary: Color { toneSet.accentSecondary.swiftUIColor }
    public var accentGlow: Color { toneSet.accentGlow.swiftUIColor }
    public var accentSoft: Color { toneSet.accentSoft.swiftUIColor }
}

/// Global live theme accessor reading from `FeatureRegistry.shared` (SwiftUI `@Observable`-tracked).
@MainActor
public enum AppTheme {
    public static var palette: AppThemePalette {
        FeatureRegistry.shared.themePalette
    }

    public static var appearanceMode: AppAppearanceMode {
        FeatureRegistry.shared.appearanceMode
    }

    /// Adaptive foreground accent color (auto-adjusts between Light and Dark Mode).
    public static var accent: Color {
        palette.accentColor
    }

    /// Adaptive solid fill color designed to carry crisp `.white` icons/text.
    public static var accentFill: Color {
        palette.accentFillColor
    }

    /// Adaptive gradient/highlight companion accent.
    public static var accentSecondary: Color {
        palette.accentSecondaryColor
    }

    /// Adaptive ambient halo glow color.
    public static var accentGlow: Color {
        palette.accentGlowColor
    }

    /// Adaptive soft tinted surface color.
    public static var accentSoft: Color {
        palette.accentSoftColor
    }

    public static var accentNSColor: NSColor {
        palette.accentNSColor
    }

    public static var accentFillNSColor: NSColor {
        palette.accentFillNSColor
    }

    public static func isDarkAppearance(_ appearance: NSAppearance? = nil) -> Bool {
        switch appearanceMode {
        case .light:
            return false
        case .dark:
            return true
        case .system:
            let resolved = appearance ?? NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
            return resolved.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    public static func resolvedAccentCGColor(
        for appearance: NSAppearance? = nil,
        alpha: CGFloat = 1.0
    ) -> CGColor {
        palette.resolvedAccentCGColor(isDark: isDarkAppearance(appearance), alpha: alpha)
    }

    public static func resolvedAccentFillCGColor(
        for appearance: NSAppearance? = nil,
        alpha: CGFloat = 1.0
    ) -> CGColor {
        palette.resolvedAccentFillCGColor(isDark: isDarkAppearance(appearance), alpha: alpha)
    }

    /// Applies the requested Light / Dark / System appearance across the entire macOS application.
    public static func applyAppearance(_ mode: AppAppearanceMode) {
        if let app = NSApp {
            app.appearance = mode.nsAppearance
        }
        NotificationCenter.default.post(name: .furlrThemeDidChange, object: nil)
    }

    /// Broadcasts palette mutation so AppKit canvases, cursor caches, and panels refresh live.
    public static func notifyPaletteChanged() {
        ToolCursorFactory.invalidateThemeCaches()
        NotificationCenter.default.post(name: .furlrThemeDidChange, object: nil)
    }
}

public extension Notification.Name {
    static let furlrThemeDidChange = Notification.Name("com.furlr.themeDidChange")
}

/// Applies Furlr's active noble theme tint and Light/Dark/System appearance to any SwiftUI root view.
public struct FurlrThemeModifier: ViewModifier {
    public let registry: FeatureRegistry

    public init(registry: FeatureRegistry = .shared) {
        self.registry = registry
    }

    public func body(content: Content) -> some View {
        content
            .tint(registry.themePalette.accentFillColor)
            .preferredColorScheme(registry.appearanceMode.swiftUIColorScheme)
    }
}

public extension View {
    func furlrThemed(registry: FeatureRegistry = .shared) -> some View {
        modifier(FurlrThemeModifier(registry: registry))
    }
}
