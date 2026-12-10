import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Snapshot of a single online display captured purely in memory.
public struct CapturedDisplay: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    /// Global AppKit screen coordinates in points.
    public let screenFrame: CGRect
    /// Backing scale factor (e.g. 2.0 on Retina displays).
    public let scaleFactor: CGFloat
    /// Native Retina pixel image preserving the display's original CGColorSpace.
    public let image: CGImage

    public init(
        displayID: CGDirectDisplayID,
        screenFrame: CGRect,
        scaleFactor: CGFloat,
        image: CGImage
    ) {
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.scaleFactor = scaleFactor
        self.image = image
    }
}

public enum ScreenSnapshotError: LocalizedError, Sendable {
    case permissionDenied
    case noDisplaysFound
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得「录屏与系统音频录音」权限，请在系统设置中开启 Furlr 授权。"
        case .noDisplaysFound:
            return "未检测到可用显示器。"
        case .captureFailed(let reason):
            return "屏幕定格失败：\(reason)"
        }
    }
}

/// Core baseline service using ScreenCaptureKit to capture zero-latency Retina snapshots across all displays.
public enum ScreenSnapshotService {
    /// Non-blocking check for macOS Screen Recording permission.
    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Requests Screen Recording permission from macOS (shows system prompt if not yet determined).
    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Opens macOS System Settings directly to the Screen Recording privacy pane.
    @MainActor
    public static func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Captures all online displays concurrently at native Retina resolution without disk writes.
    /// Queries ScreenCaptureKit directly rather than pre-blocking on `CGPreflightScreenCaptureAccess()`,
    /// avoiding stale-preflight false negatives on macOS 15+/26+/27+.
    /// Any window IDs in `excludingWindowNumbers` are excluded at the ScreenCaptureKit compositor level
    /// so freshly hidden utility windows (e.g. Workbench or tooltips) never ghost into the snapshot.
    @MainActor
    public static func captureAllDisplays(
        excludingWindowNumbers: Set<CGWindowID> = []
    ) async throws -> [CapturedDisplay] {
        let screenInfoByID = collectScreenDescriptors()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: excludingWindowNumbers.isEmpty
            )
        } catch {
            let nsError = error as NSError
            if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.userDeclined.rawValue {
                throw ScreenSnapshotError.permissionDenied
            }
            if !hasScreenRecordingPermission() {
                throw ScreenSnapshotError.permissionDenied
            }
            throw ScreenSnapshotError.captureFailed(error.localizedDescription)
        }

        guard !content.displays.isEmpty else {
            throw ScreenSnapshotError.noDisplaysFound
        }

        let excludedSCWindows: [SCWindow] = excludingWindowNumbers.isEmpty
            ? []
            : content.windows.filter { excludingWindowNumbers.contains($0.windowID) }
        let displays = content.displays
        return try await withThrowingTaskGroup(of: CapturedDisplay?.self) { group in
            for scDisplay in displays {
                let displayID = scDisplay.displayID
                let descriptor = screenInfoByID[displayID]
                let screenFrame = descriptor?.frame ?? CGRect(
                    x: 0,
                    y: 0,
                    width: CGFloat(scDisplay.width),
                    height: CGFloat(scDisplay.height)
                )
                let scaleFactor = descriptor?.scaleFactor ?? 2.0
                let filterBox = SendableContentFilter(
                    filter: SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
                )

                group.addTask {
                    let config = SCStreamConfiguration()
                    config.width = max(1, Int((screenFrame.width * scaleFactor).rounded()))
                    config.height = max(1, Int((screenFrame.height * scaleFactor).rounded()))
                    config.showsCursor = false
                    config.scalesToFit = false
                    config.captureResolution = .best

                    let cgImage = try await SCScreenshotManager.captureImage(
                        contentFilter: filterBox.filter,
                        configuration: config
                    )
                    return CapturedDisplay(
                        displayID: displayID,
                        screenFrame: screenFrame,
                        scaleFactor: scaleFactor,
                        image: cgImage
                    )
                }
            }

            var results: [CapturedDisplay] = []
            for try await item in group {
                if let item {
                    results.append(item)
                }
            }

            guard !results.isEmpty else {
                throw ScreenSnapshotError.noDisplaysFound
            }
            return results.sorted { $0.screenFrame.minX < $1.screenFrame.minX }
        }
    }

    private struct SendableContentFilter: @unchecked Sendable {
        let filter: SCContentFilter
    }

    private struct ScreenDescriptor: Sendable {
        let frame: CGRect
        let scaleFactor: CGFloat
    }

    @MainActor
    private static func collectScreenDescriptors() -> [CGDirectDisplayID: ScreenDescriptor] {
        var result: [CGDirectDisplayID: ScreenDescriptor] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let id = CGDirectDisplayID(number.uint32Value)
            result[id] = ScreenDescriptor(
                frame: screen.frame,
                scaleFactor: max(1.0, screen.backingScaleFactor)
            )
        }
        return result
    }
}
