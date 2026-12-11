import Carbon.HIToolbox
import Foundation
import Testing
@testable import FurlrCore

@Suite("FeatureRegistry & Pluggable Kernel")
@MainActor
struct FeatureRegistryTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.furlr.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("Default enabled set matches core pluggable specification")
    func defaultEnabledFeatures() {
        let defaults = makeIsolatedDefaults()
        let registry = FeatureRegistry(defaults: defaults)

        #expect(registry.isEnabled(.rectangle))
        #expect(registry.isEnabled(.arrow))
        #expect(registry.isEnabled(.highlight))
        #expect(registry.isEnabled(.text))
        #expect(registry.isEnabled(.mosaic))
        #expect(registry.isEnabled(.palette))
        #expect(registry.isEnabled(.scrollCapture))
        #expect(registry.isEnabled(.workbench))

        // Extended & optional plugins default off
        #expect(!registry.isEnabled(.ellipse))
        #expect(!registry.isEnabled(.freehand))
        #expect(!registry.isEnabled(.counter))
        #expect(!registry.isEnabled(.ocr))
        #expect(!registry.isEnabled(.pin))
        #expect(!registry.isEnabled(.smartRedact))
        #expect(!registry.isEnabled(.inspector))
        #expect(!registry.isEnabled(.backdrop))
        #expect(!registry.isEnabled(.tableExtract))
        #expect(!registry.isEnabled(.subjectLift))

        #expect(registry.isPaletteVisible)
        #expect(registry.isUndoButtonVisible)
        #expect(registry.isScrollCaptureEnabled)
        #expect(!registry.isPureSelectionMode)
    }

    @Test("Palette automatically hides when all colorable annotation tools are disabled")
    func paletteAutoHidesWithoutColorableTools() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        registry.applyPureSelectionPreset()
        registry.setEnabled(.palette, true)
        registry.setEnabled(.mosaic, true) // Mosaic does not use color styling

        #expect(registry.isEnabled(.palette))
        #expect(!registry.hasColorableAnnotationTools)
        #expect(!registry.isPaletteVisible)
        #expect(registry.isUndoButtonVisible) // Mosaic still produces editable items

        registry.setEnabled(.rectangle, true)
        #expect(registry.hasColorableAnnotationTools)
        #expect(registry.isPaletteVisible)
    }

    @Test("Pure selection mode hides all pluggable sections and undo button")
    func pureSelectionModeToolbarDescriptor() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        registry.applyPureSelectionPreset()

        let layout = ToolbarLayoutDescriptor.from(registry: registry)
        #expect(registry.isPureSelectionMode)
        #expect(layout.isPureBaseline)
        #expect(layout.annotationTools.isEmpty)
        #expect(!layout.showsPalette)
        #expect(!layout.showsScrollCapture)
        #expect(layout.actionPlugins.isEmpty)
        #expect(!layout.showsUndoRedo)
    }

    @Test("Disabled features never intercept single-key shortcuts")
    func disabledFeatureReleasesShortcut() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        #expect(registry.feature(forShortcut: "r") == .rectangle)
        #expect(registry.feature(forShortcut: "R") == .rectangle)

        registry.setEnabled(.rectangle, false)
        #expect(registry.feature(forShortcut: "r") == nil)

        // Extended plugin shortcut only resolves when explicitly enabled
        #expect(registry.feature(forShortcut: "o") == nil)
        registry.setEnabled(.ocr, true)
        #expect(registry.feature(forShortcut: "o") == .ocr)
    }

    @Test("Active tool self-heals to pointer when current module is disabled")
    func activeToolSelfHealing() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        let hotkeyManager = HotkeyManager(spec: registry.hotkeySpec)
        let coordinator = CaptureSessionCoordinator(registry: registry, hotkeyManager: hotkeyManager)

        coordinator.selectTool(.feature(.arrow))
        #expect(coordinator.activeTool == .feature(.arrow))

        registry.setEnabled(.arrow, false)
        #expect(coordinator.activeTool == .pointer)
    }

    @Test("Registry persists enabled modules, hotkey, and default styles")
    func persistenceRoundTrip() {
        let suiteName = "com.furlr.persist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = FeatureRegistry(defaults: defaults)
        writer.applyPureSelectionPreset()
        writer.setEnabled(.rectangle, true)
        writer.setEnabled(.ocr, true)
        writer.hotkeySpec = HotkeySpec(keyCode: UInt32(kVK_ANSI_4), carbonModifiers: UInt32(cmdKey | shiftKey))
        let customTeal = AnnotationColorPreset.custom(red: 0.12, green: 0.68, blue: 0.64)
        #expect(customTeal.hexString == "#1FADA3")
        #expect(customTeal.rgbComponents.r == 31)
        #expect(customTeal.rgbComponents.g == 173)
        #expect(customTeal.rgbComponents.b == 163)
        writer.defaultColor = customTeal
        writer.defaultStrokeWidth = .thick
        writer.defaultFontSize = 22
        writer.highlightMode = .rectangle
        writer.mosaicPixelScale = 18

        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.enabledFeatures == [.rectangle, .ocr])
        #expect(reader.hotkeySpec.displayString == "⇧⌘4")
        #expect(reader.defaultColor == customTeal)
        #expect(reader.defaultStrokeWidth == .thick)
        #expect(reader.defaultFontSize == 22)
        #expect(reader.highlightMode == .rectangle)
        #expect(reader.mosaicPixelScale == 18)
    }

    @Test("HotkeyManager reference-counts suspension reasons cleanly")
    func hotkeySuspensionReasons() {
        let manager = HotkeyManager(spec: .defaultCapture)
        #expect(manager.currentSpec.displayString == "⌃Z")
        #expect(HotkeySpec.selectAllConflictSpec.displayString == "⌘A")
        #expect(manager.suspendReasons.isEmpty)

        manager.setSuspended(true, reason: .settingsWindowActive)
        manager.setSuspended(true, reason: .textInputActive)
        #expect(manager.suspendReasons.count == 2)

        manager.setSuspended(false, reason: .textInputActive)
        #expect(!manager.suspendReasons.isEmpty)
        #expect(manager.suspendReasons.contains(.settingsWindowActive))

        manager.setSuspended(false, reason: .settingsWindowActive)
        #expect(manager.suspendReasons.isEmpty)
    }

    @Test("Noble theme palette defaults to Royal Amethyst, persists Light/Dark preference, and calibrates tones per appearance")
    func nobleThemeAndAppearancePersistence() {
        let suiteName = "com.furlr.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = FeatureRegistry(defaults: defaults)
        #expect(writer.themePalette == .royalAmethyst)
        #expect(writer.appearanceMode == .system)

        writer.themePalette = .champagneGold
        writer.appearanceMode = .dark

        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.themePalette == .champagneGold)
        #expect(reader.appearanceMode == .dark)

        // Every noble palette must provide distinct light/dark calibrated foreground tones
        // where dark-mode foreground accents have higher luminance than light-mode foreground accents.
        for palette in AppThemePalette.allCases {
            let light = palette.lightTones.accent
            let dark = palette.darkTones.accent
            let lightLuma = 0.2126 * light.r + 0.7152 * light.g + 0.0722 * light.b
            let darkLuma = 0.2126 * dark.r + 0.7152 * dark.g + 0.0722 * dark.b
            #expect(darkLuma > lightLuma)
            #expect(light != dark)
        }

        // Appearance modes map cleanly to AppKit NSAppearance & SwiftUI ColorScheme
        #expect(AppAppearanceMode.system.nsAppearance == nil)
        #expect(AppAppearanceMode.system.swiftUIColorScheme == nil)
        #expect(AppAppearanceMode.light.nsAppearance?.name == .aqua)
        #expect(AppAppearanceMode.light.swiftUIColorScheme == .light)
        #expect(AppAppearanceMode.dark.nsAppearance?.name == .darkAqua)
        #expect(AppAppearanceMode.dark.swiftUIColorScheme == .dark)
    }
}
