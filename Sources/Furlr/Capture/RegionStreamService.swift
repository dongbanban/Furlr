import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
@preconcurrency import ScreenCaptureKit

/// Lazily initialized ScreenCaptureKit region stream powering manual vertical scrolling capture.
/// Captures only the locked selection rectangle at up to 30fps while excluding Furlr's own overlay & HUD windows.
@MainActor
public final class RegionStreamService: NSObject {
    public var onFrame: (@Sendable (CGImage) -> Void)?
    public var onError: (@MainActor (Error) -> Void)?

    private var stream: SCStream?
    private var outputBridge: StreamOutputBridge?
    private var activeStartToken: UUID?
    private let sampleQueue = DispatchQueue(label: "com.furlr.scroll-stream", qos: .userInteractive)

    public override init() {
        super.init()
    }

    /// Starts streaming frames from `selectionRectInView` (AppKit bottom-left view points) on `display`.
    /// Passing `targetPixelSize` aligns stream output pixel dimensions identically with the seeded `initialCrop`.
    public func start(
        display: CapturedDisplay,
        selectionRectInView: CGRect,
        targetPixelSize: CGSize? = nil,
        excludingWindowNumbers: Set<CGWindowID>,
        frameRate: Int = 30,
        showsCursor: Bool = false
    ) async throws {
        await stop()

        let token = UUID()
        activeStartToken = token

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard activeStartToken == token else { return }

        guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) else {
            throw ScreenSnapshotError.noDisplaysFound
        }

        let excludedSCWindows = content.windows.filter { excludingWindowNumbers.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)

        let sel = selectionRectInView.standardized
        // Convert AppKit bottom-left rect in display-local points to SCStreamConfiguration top-left sourceRect
        let topLeftY = max(0, display.screenFrame.height - sel.maxY)
        let sourceRect = CGRect(x: sel.minX, y: topLeftY, width: sel.width, height: sel.height)

        let safeFPS = max(1, min(frameRate, 60))
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(1, Int((targetPixelSize?.width ?? (sel.width * display.scaleFactor)).rounded()))
        config.height = max(1, Int((targetPixelSize?.height ?? (sel.height * display.scaleFactor)).rounded()))
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(safeFPS))
        config.queueDepth = 3
        config.showsCursor = showsCursor
        config.scalesToFit = false
        config.captureResolution = .best
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let frameHandler = self.onFrame
        let bridge = StreamOutputBridge(
            onFrame: { image in
                frameHandler?(image)
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    self?.onError?(error)
                }
            }
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: bridge)
        try scStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
        try await scStream.startCapture()

        // Guard against stop() having been called while startCapture() was awaiting
        guard activeStartToken == token else {
            try? await scStream.stopCapture()
            return
        }

        self.outputBridge = bridge
        self.stream = scStream
    }

    public func stop() async {
        activeStartToken = nil
        let activeStream = stream
        stream = nil
        outputBridge = nil
        if let activeStream {
            try? await activeStream.stopCapture()
        }
    }
}

/// Non-actor bridge receiving SCStream video frames on the high-priority sample queue.
private final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onFrame: @Sendable (CGImage) -> Void
    private let onError: @Sendable (Error) -> Void

    init(
        onFrame: @escaping @Sendable (CGImage) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.onFrame = onFrame
        self.onError = onError
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else {
            return
        }

        // Only process complete frames carrying fresh pixels
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            return
        }
        onFrame(cgImage)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
    }
}
