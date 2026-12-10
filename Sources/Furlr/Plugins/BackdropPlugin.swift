import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Restrained native backdrop presentation styles (`plugin.backdrop`).
public enum BackdropPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case studioMist
    case cloudPaper
    case slateGraphite
    case softSky

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .studioMist: return "柔和雾灰"
        case .cloudPaper: return "极简云白"
        case .slateGraphite: return "深空石墨"
        case .softSky: return "淡雅天青"
        }
    }

    public var gradientColors: (top: CGColor, bottom: CGColor) {
        switch self {
        case .studioMist:
            return (
                CGColor(srgbRed: 0.90, green: 0.91, blue: 0.93, alpha: 1),
                CGColor(srgbRed: 0.82, green: 0.84, blue: 0.88, alpha: 1)
            )
        case .cloudPaper:
            return (
                CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
                CGColor(srgbRed: 0.92, green: 0.93, blue: 0.95, alpha: 1)
            )
        case .slateGraphite:
            return (
                CGColor(srgbRed: 0.22, green: 0.24, blue: 0.28, alpha: 1),
                CGColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1)
            )
        case .softSky:
            return (
                CGColor(srgbRed: 0.85, green: 0.91, blue: 0.97, alpha: 1),
                CGColor(srgbRed: 0.77, green: 0.85, blue: 0.95, alpha: 1)
            )
        }
    }
}

/// Candidate on-screen window discovered for magnetic snapping (`plugin.backdrop`).
public struct SnapWindowCandidate: Equatable, Sendable {
    public let windowID: CGWindowID
    /// Rect in display-local AppKit view coordinates (origin bottom-left, points).
    public let rectInDisplayView: CGRect
    public let title: String

    public init(windowID: CGWindowID, rectInDisplayView: CGRect, title: String) {
        self.windowID = windowID
        self.rectInDisplayView = rectInDisplayView
        self.title = title
    }
}

/// Pluggable window magnetic snap & restrained rounded-shadow backdrop compositor (`plugin.backdrop`).
public enum BackdropPlugin {
    /// Lists visible on-screen windows mapped to AppKit local coordinates for `display`.
    /// Called lazily ONLY when `plugin.backdrop` is enabled.
    public static func discoverWindows(
        on display: CapturedDisplay,
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) async -> [SnapWindowCandidate] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return []
        }

        // Convert ScreenCaptureKit global top-left window rects into display-local bottom-left view rects.
        let primaryScreenHeight = await MainActor.run {
            NSScreen.screens.first?.frame.height ?? display.screenFrame.height
        }

        var results: [SnapWindowCandidate] = []
        for win in content.windows {
            guard win.isOnScreen,
                  win.windowLayer == 0,
                  win.owningApplication?.processID != excludingPID,
                  win.frame.width >= 40,
                  win.frame.height >= 40 else {
                continue
            }

            // SCWindow.frame uses CG global top-left coordinates; convert to AppKit global bottom-left
            let appKitGlobalY = primaryScreenHeight - win.frame.maxY
            let appKitGlobalRect = CGRect(
                x: win.frame.minX,
                y: appKitGlobalY,
                width: win.frame.width,
                height: win.frame.height
            )

            let clippedGlobal = appKitGlobalRect.intersection(display.screenFrame)
            guard !clippedGlobal.isNull, clippedGlobal.width >= 40, clippedGlobal.height >= 40 else {
                continue
            }

            let localRect = CGRect(
                x: clippedGlobal.minX - display.screenFrame.minX,
                y: clippedGlobal.minY - display.screenFrame.minY,
                width: clippedGlobal.width,
                height: clippedGlobal.height
            )
            results.append(SnapWindowCandidate(
                windowID: win.windowID,
                rectInDisplayView: localRect,
                title: win.title ?? ""
            ))
        }
        return results
    }

    /// Captures a single window cleanly without its macOS drop shadow (`ignoreShadowsSingleWindow = true`).
    public static func captureWindowWithoutShadow(
        windowID: CGWindowID,
        scaleFactor: CGFloat
    ) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let target = content.windows.first(where: { $0.windowID == windowID }) else {
            return nil
        }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((target.frame.width * scaleFactor).rounded()))
        config.height = max(1, Int((target.frame.height * scaleFactor).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// Finds the topmost candidate window containing `viewPoint`.
    public static func hitTestWindow(at viewPoint: CGPoint, candidates: [SnapWindowCandidate]) -> SnapWindowCandidate? {
        candidates.first { $0.rectInDisplayView.contains(viewPoint) }
    }

    /// Wraps `foreground` with subtle rounded corners, restrained shadow, and a clean gradient backdrop.
    public static func composeBackdrop(
        around foreground: CGImage,
        preset: BackdropPreset = .studioMist,
        paddingPoints: CGFloat = 28,
        cornerRadiusPoints: CGFloat = 12,
        scaleFactor: CGFloat = 2.0
    ) -> CGImage? {
        let scale = max(1.0, scaleFactor)
        let padPx = Int((paddingPoints * scale).rounded())
        let outW = foreground.width + padPx * 2
        let outH = foreground.height + padPx * 2
        guard outW > 0, outH > 0 else { return foreground }

        guard let ctx = CompositeRenderer.makeBitmapContext(
            width: outW,
            height: outH,
            preferredColorSpace: foreground.colorSpace
        ) else {
            return foreground
        }

        // 1. Subtle restrained vertical linear gradient backdrop
        let pair = preset.gradientColors
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [pair.top, pair.bottom] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(outH)),
                end: CGPoint(x: 0, y: 0),
                options: []
            )
        }

        let cardRect = CGRect(x: CGFloat(padPx), y: CGFloat(padPx), width: CGFloat(foreground.width), height: CGFloat(foreground.height))
        let radiusPx = min(cornerRadiusPoints * scale, min(cardRect.width, cardRect.height) / 4)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: radiusPx, cornerHeight: radiusPx, transform: nil)

        // 2. Natural restrained macOS drop shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -8 * scale),
            blur: 22 * scale,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.24)
        )
        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        // 3. Rounded foreground screenshot clipped cleanly
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(foreground, in: cardRect)
        ctx.restoreGState()

        // 4. Crisp 0.5pt hairline inner border
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        ctx.setLineWidth(max(1, 0.5 * scale))
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()
    }
}
