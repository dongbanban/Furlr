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

/// Single restrained native macOS design tokens calibrated independently for Light and Dark Mode.
/// Uses Apple-style calm system blue and neutral grays—zero multi-theme gimmicks, purple fog, or neon glows.
@MainActor
public enum AppTheme {
    public static var appearanceMode: AppAppearanceMode {
        FeatureRegistry.shared.appearanceMode
    }

    // MARK: - Unified Single Native Accent (macOS Calm Blue)

    /// Primary foreground accent (selected icons, focus rings, outlines, links).
    public nonisolated static var accentNSColor: NSColor {
        adaptiveNSColor(
            light: (0.000, 0.431, 0.902, 1.0), // #006EE6
            dark: (0.310, 0.643, 1.000, 1.0)   // #4FA4FF
        )
    }

    /// Solid accent background carrying crisp `.white` icons/text (confirm buttons, active pills).
    public nonisolated static var accentFillNSColor: NSColor {
        adaptiveNSColor(
            light: (0.000, 0.478, 1.000, 1.0), // #007AFF
            dark: (0.039, 0.518, 1.000, 1.0)   // #0A84FF
        )
    }

    /// Subtle tinted surface fill for active selection backgrounds.
    public nonisolated static var accentSoftNSColor: NSColor {
        adaptiveNSColor(
            light: (0.910, 0.949, 1.000, 1.0), // #E8F2FF
            dark: (0.094, 0.165, 0.255, 1.0)   // #182A41
        )
    }

    public nonisolated static var accent: Color { Color(nsColor: accentNSColor) }
    public nonisolated static var accentFill: Color { Color(nsColor: accentFillNSColor) }
    public nonisolated static var accentSoft: Color { Color(nsColor: accentSoftNSColor) }

    // MARK: - Calibrated Global Typography & Surface Tokens (Light & Dark Mode)

    /// High-contrast primary foreground text/icon color calibrated for Light and Dark Mode.
    public nonisolated static var textPrimaryNSColor: NSColor {
        adaptiveNSColor(
            light: (0.090, 0.090, 0.100, 0.96),
            dark: (0.960, 0.960, 0.970, 0.97)
        )
    }

    /// High-legibility secondary label color calibrated so captions and floating HUD labels
    /// remain crisp and never turn muddy gray on dark frosted glass.
    public nonisolated static var textSecondaryNSColor: NSColor {
        adaptiveNSColor(
            light: (0.255, 0.258, 0.280, 0.86),
            dark: (0.855, 0.860, 0.885, 0.90)
        )
    }

    /// Refined muted metadata/hint text color maintaining crisp readability in Dark Mode.
    public nonisolated static var textTertiaryNSColor: NSColor {
        adaptiveNSColor(
            light: (0.350, 0.355, 0.380, 0.72),
            dark: (0.760, 0.768, 0.800, 0.76)
        )
    }

    /// Disabled control glyph/label foreground calibrated for Light and Dark Mode.
    public nonisolated static var textDisabledNSColor: NSColor {
        adaptiveNSColor(
            light: (0.310, 0.310, 0.330, 0.36),
            dark: (0.780, 0.785, 0.810, 0.42)
        )
    }

    /// Neutral tint veil overlaid onto `.regularMaterial` floating surfaces to prevent
    /// washed-out inactive gray vibrancy in Dark Mode `.nonactivatingPanel` windows.
    public nonisolated static var floatingGlassVeilNSColor: NSColor {
        adaptiveNSColor(
            light: (1.000, 1.000, 1.000, 0.44),
            dark: (0.125, 0.125, 0.132, 0.64)
        )
    }

    /// Crisp neutral hairline stroke around floating glass panels.
    public nonisolated static var floatingGlassBorderNSColor: NSColor {
        adaptiveNSColor(
            light: (0.000, 0.000, 0.000, 0.12),
            dark: (1.000, 1.000, 1.000, 0.16)
        )
    }

    /// Subtle neutral interactive chip/badge background fill inside floating panels and cards.
    public nonisolated static var subtleChipFillNSColor: NSColor {
        adaptiveNSColor(
            light: (0.000, 0.000, 0.000, 0.055),
            dark: (1.000, 1.000, 1.000, 0.105)
        )
    }

    /// Native grouped panel fill for Settings Center sections.
    public nonisolated static var cardSurfaceFillNSColor: NSColor {
        adaptiveNSColor(
            light: (1.000, 1.000, 1.000, 0.82),
            dark: (1.000, 1.000, 1.000, 0.055)
        )
    }

    /// Crisp subtle border around grouped sections.
    public nonisolated static var cardBorderNSColor: NSColor {
        adaptiveNSColor(
            light: (0.000, 0.000, 0.000, 0.08),
            dark: (1.000, 1.000, 1.000, 0.12)
        )
    }

    public nonisolated static var textPrimary: Color { Color(nsColor: textPrimaryNSColor) }
    public nonisolated static var textSecondary: Color { Color(nsColor: textSecondaryNSColor) }
    public nonisolated static var textTertiary: Color { Color(nsColor: textTertiaryNSColor) }
    public nonisolated static var textDisabled: Color { Color(nsColor: textDisabledNSColor) }
    public nonisolated static var floatingGlassVeil: Color { Color(nsColor: floatingGlassVeilNSColor) }
    public nonisolated static var floatingGlassBorder: Color { Color(nsColor: floatingGlassBorderNSColor) }
    public nonisolated static var subtleChipFill: Color { Color(nsColor: subtleChipFillNSColor) }
    public nonisolated static var cardSurfaceFill: Color { Color(nsColor: cardSurfaceFillNSColor) }
    public nonisolated static var cardBorder: Color { Color(nsColor: cardBorderNSColor) }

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
        if isDarkAppearance(appearance) {
            return CGColor(srgbRed: 0.310, green: 0.643, blue: 1.000, alpha: alpha)
        } else {
            return CGColor(srgbRed: 0.000, green: 0.431, blue: 0.902, alpha: alpha)
        }
    }

    public static func resolvedAccentFillCGColor(
        for appearance: NSAppearance? = nil,
        alpha: CGFloat = 1.0
    ) -> CGColor {
        if isDarkAppearance(appearance) {
            return CGColor(srgbRed: 0.039, green: 0.518, blue: 1.000, alpha: alpha)
        } else {
            return CGColor(srgbRed: 0.000, green: 0.478, blue: 1.000, alpha: alpha)
        }
    }

    /// Applies the requested Light / Dark / System appearance across the entire macOS application.
    public static func applyAppearance(_ mode: AppAppearanceMode) {
        if let app = NSApp {
            app.appearance = mode.nsAppearance
            for window in app.windows {
                window.appearance = mode.nsAppearance
            }
        }
        ToolCursorFactory.invalidateThemeCaches()
        NotificationCenter.default.post(name: .furlrThemeDidChange, object: nil)
    }

    private nonisolated static func adaptiveNSColor(
        light: (Double, Double, Double, Double),
        dark: (Double, Double, Double, Double)
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat(c.0),
                green: CGFloat(c.1),
                blue: CGFloat(c.2),
                alpha: CGFloat(c.3)
            )
        }
    }
}

public extension Notification.Name {
    static let furlrThemeDidChange = Notification.Name("com.furlr.themeDidChange")
}

/// Applies Furlr's native accent tint and Light/Dark/System appearance to any SwiftUI root view.
public struct FurlrThemeModifier: ViewModifier {
    public let registry: FeatureRegistry

    public init(registry: FeatureRegistry = .shared) {
        self.registry = registry
    }

    public func body(content: Content) -> some View {
        content
            .tint(AppTheme.accentFill)
            .preferredColorScheme(registry.appearanceMode.swiftUIColorScheme)
    }
}

public extension View {
    func furlrThemed(registry: FeatureRegistry = .shared) -> some View {
        modifier(FurlrThemeModifier(registry: registry))
    }

    /// Unified neutral frosted glass surface calibrated for both Light and Dark Mode
    /// across borderless floating panels (toolbar, save menu, tooltips, HUDs).
    func furlrFloatingGlass(cornerRadius: CGFloat = 11) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(.regularMaterial)
                    shape.fill(AppTheme.floatingGlassVeil)
                }
            }
            .overlay(
                shape.strokeBorder(AppTheme.floatingGlassBorder, lineWidth: 0.5)
            )
    }

    /// Unified neutral frosted glass capsule surface for pill HUDs.
    func furlrFloatingCapsuleGlass() -> some View {
        let shape = Capsule(style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(.regularMaterial)
                    shape.fill(AppTheme.floatingGlassVeil)
                }
            }
            .overlay(
                shape.strokeBorder(AppTheme.floatingGlassBorder, lineWidth: 0.5)
            )
    }
}
