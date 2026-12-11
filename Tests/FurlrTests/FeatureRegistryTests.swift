import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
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

    @Test("Appearance mode persists cleanly and single native accent calibrates contrast for Light and Dark Mode")
    func appearancePersistenceAndSingleNativeAccent() throws {
        let suiteName = "com.furlr.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = FeatureRegistry(defaults: defaults)
        #expect(writer.appearanceMode == .system)

        writer.appearanceMode = .dark

        let reader = FeatureRegistry(defaults: defaults)
        #expect(reader.appearanceMode == .dark)

        // Single native accent must have higher luminance in Dark Mode than in Light Mode
        let lightAppearance = try #require(NSAppearance(named: .aqua))
        let darkAppearance = try #require(NSAppearance(named: .darkAqua))
        var lightLuma: CGFloat = 0
        var darkLuma: CGFloat = 0
        lightAppearance.performAsCurrentDrawingAppearance {
            let c = AppTheme.accentNSColor.usingColorSpace(.sRGB)!
            lightLuma = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        }
        darkAppearance.performAsCurrentDrawingAppearance {
            let c = AppTheme.accentNSColor.usingColorSpace(.sRGB)!
            darkLuma = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        }
        #expect(darkLuma > lightLuma)

        // Appearance modes map cleanly to AppKit NSAppearance & SwiftUI ColorScheme
        #expect(AppAppearanceMode.system.nsAppearance == nil)
        #expect(AppAppearanceMode.system.swiftUIColorScheme == nil)
        #expect(AppAppearanceMode.light.nsAppearance?.name == .aqua)
        #expect(AppAppearanceMode.light.swiftUIColorScheme == .light)
        #expect(AppAppearanceMode.dark.nsAppearance?.name == .darkAqua)
        #expect(AppAppearanceMode.dark.swiftUIColorScheme == .dark)
    }

    @Test("Spotlight feature uses concise title and AppTheme typography calibrates high Dark Mode contrast")
    func spotlightRenameAndDarkModeTypographyContrast() throws {
        #expect(PluggableFeature.spotlight.title == "聚光灯")

        let darkAppearance = try #require(NSAppearance(named: .darkAqua))
        let lightAppearance = try #require(NSAppearance(named: .aqua))

        var darkSecondaryLuma: CGFloat = 0
        var lightSecondaryLuma: CGFloat = 0
        var darkPrimaryLuma: CGFloat = 0

        darkAppearance.performAsCurrentDrawingAppearance {
            let sec = AppTheme.textSecondaryNSColor.usingColorSpace(.sRGB)!
            darkSecondaryLuma = 0.2126 * sec.redComponent + 0.7152 * sec.greenComponent + 0.0722 * sec.blueComponent
            let pri = AppTheme.textPrimaryNSColor.usingColorSpace(.sRGB)!
            darkPrimaryLuma = 0.2126 * pri.redComponent + 0.7152 * pri.greenComponent + 0.0722 * pri.blueComponent
        }
        lightAppearance.performAsCurrentDrawingAppearance {
            let sec = AppTheme.textSecondaryNSColor.usingColorSpace(.sRGB)!
            lightSecondaryLuma = 0.2126 * sec.redComponent + 0.7152 * sec.greenComponent + 0.0722 * sec.blueComponent
        }

        // Dark mode secondary text ("另存为", captions, tooltips) must be bright & legible (not dim gray)
        #expect(darkSecondaryLuma >= 0.82)
        #expect(darkPrimaryLuma >= 0.94)
        #expect(lightSecondaryLuma <= 0.35)
    }

    @Test("FloatingToolbarView stays single-row for default core set and wraps into compact two-row dock when all plugins are enabled")
    func adaptiveToolbarSingleAndTwoRowSizing() {
        let registry = FeatureRegistry(defaults: makeIsolatedDefaults())
        let defaultLayout = ToolbarLayoutDescriptor.from(registry: registry)
        #expect(defaultLayout.totalItemCount(includesSaveButton: true) == 12)
        #expect(!defaultLayout.usesTwoRowLayout(includesSaveButton: true))

        let singleHost = NSHostingView(rootView: FloatingToolbarView(
            registry: registry,
            isPreviewMode: true,
            actions: FloatingToolbarActions(onSaveToFile: { _ in })
        ))
        singleHost.layoutSubtreeIfNeeded()
        let singleSize = singleHost.fittingSize
        #expect(singleSize.width > 300 && singleSize.width <= 430)
        #expect(singleSize.height < 52)

        // Enable every pluggable feature: toolbar must switch to two compact rows instead of sprawling >750pt wide
        registry.enableAllFeatures()
        let allLayout = ToolbarLayoutDescriptor.from(registry: registry)
        #expect(allLayout.usesTwoRowLayout(includesSaveButton: true))

        let twoRowHost = NSHostingView(rootView: FloatingToolbarView(
            registry: registry,
            isPreviewMode: true,
            actions: FloatingToolbarActions(onSaveToFile: { _ in })
        ))
        twoRowHost.layoutSubtreeIfNeeded()
        let twoRowSize = twoRowHost.fittingSize
        #expect(twoRowSize.width <= 460)
        #expect(twoRowSize.height >= 64 && twoRowSize.height <= 90)
    }
}
