import AppKit
import SwiftUI

/// App-wide unified icon button sizing & typography tokens.
/// Rule: all action controls default to uniform `28×28pt` icon-only presentation and reveal
/// their title / description immediately on hover.
public enum AppIconButtonMetrics {
    public static let width: CGFloat = 28.0
    public static let height: CGFloat = 28.0
    public static let symbolSize: CGFloat = 13.5
    public static let cornerRadius: CGFloat = 7.0
}

/// Descriptor emitted when the cursor hovers over a floating toolbar control.
public struct HoveredToolbarTooltip: Equatable, Sendable {
    public let text: String
    /// Horizontal center of the hovered control relative to the toolbar's leading edge.
    public let anchorMidXInToolbar: CGFloat

    public init(text: String, anchorMidXInToolbar: CGFloat) {
        self.text = text
        self.anchorMidXInToolbar = anchorMidXInToolbar
    }
}

/// Deterministic placement math for toolbar hover tooltips (AppKit bottom-left coordinates).
public enum ToolbarTooltipGeometry {
    /// Positions the tooltip bubble centered above the hovered control (preferred),
    /// flipping below the toolbar when near the top edge of `bounds`, and clamping horizontally.
    public static func tooltipFrame(
        anchorMidXInToolbar: CGFloat,
        toolbarFrame: CGRect,
        tooltipSize: CGSize,
        in bounds: CGRect,
        gap: CGFloat = 6.0,
        edgeInset: CGFloat = 8.0
    ) -> CGRect {
        let width = tooltipSize.width
        let height = tooltipSize.height

        let rawX = toolbarFrame.minX + anchorMidXInToolbar - width / 2.0
        let maxX = max(bounds.minX + edgeInset, bounds.maxX - edgeInset - width)
        let clampedX = min(max(bounds.minX + edgeInset, rawX), maxX)

        let aboveY = toolbarFrame.maxY + gap
        let belowY = toolbarFrame.minY - gap - height
        let y: CGFloat
        if aboveY + height <= bounds.maxY - edgeInset {
            y = aboveY
        } else if belowY >= bounds.minY + edgeInset {
            y = belowY
        } else {
            y = max(bounds.minY + edgeInset, min(aboveY, bounds.maxY - edgeInset - height))
        }

        return CGRect(x: clampedX.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Positions a screen-level floating tooltip or compact menu directly above (or flipped below)
    /// `anchorScreenRect` within `screenFrame` (AppKit bottom-left global coordinates).
    public static func screenAnchoredFrame(
        anchorScreenRect: CGRect,
        contentSize: CGSize,
        in screenFrame: CGRect,
        gap: CGFloat = 6.0,
        edgeInset: CGFloat = 8.0
    ) -> CGRect {
        let width = contentSize.width
        let height = contentSize.height

        let rawX = anchorScreenRect.midX - width / 2.0
        let maxX = max(screenFrame.minX + edgeInset, screenFrame.maxX - edgeInset - width)
        let clampedX = min(max(screenFrame.minX + edgeInset, rawX), maxX)

        let aboveY = anchorScreenRect.maxY + gap
        let belowY = anchorScreenRect.minY - gap - height
        let y: CGFloat
        if aboveY + height <= screenFrame.maxY - edgeInset {
            y = aboveY
        } else if belowY >= screenFrame.minY + edgeInset {
            y = belowY
        } else {
            y = max(screenFrame.minY + edgeInset, min(aboveY, screenFrame.maxY - edgeInset - height))
        }

        return CGRect(x: clampedX.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }
}

/// Restrained native HIG tooltip pill rendered with zero delay above all app windows & popovers.
public struct ToolbarTooltipBubbleView: View {
    public let text: String
    public let detail: String?

    public init(text: String, detail: String? = nil) {
        self.text = text
        self.detail = detail
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 2)
        .fixedSize()
        .furlrThemed()
    }
}

/// Non-interactive hosting view for floating tooltip pills (never intercepts pointer clicks).
@MainActor
public final class PassthroughTooltipHostView: NSHostingView<ToolbarTooltipBubbleView> {
    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Global non-clipping hover tooltip controller floating above `.screenSaver`, `NSWindow`, and `NSPopover`.
/// Ensures zero-delay hover tooltips work uniformly across Toolbar, Workbench, Scroll HUD, and Settings.
@MainActor
public final class FloatingHoverTooltipManager {
    public static let shared = FloatingHoverTooltipManager()

    private var panel: NSPanel?
    private var activeOwnerID: ObjectIdentifier?
    public private(set) var activeTitle: String?
    public private(set) var activeDetail: String?

    public var activeWindowID: CGWindowID? {
        guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    public init() {}

    public func show(
        title: String,
        detail: String? = nil,
        anchorScreenRect: CGRect,
        ownerID: ObjectIdentifier
    ) {
        guard !title.isEmpty, NSApp != nil else { return }
        // Immediately dismiss any lingering save-format menu so hovering adjacent buttons (Cancel / Confirm)
        // swaps cleanly with zero visual overlap.
        HoverSaveFormatMenuManager.shared.dismissImmediately()
        activeOwnerID = ownerID
        activeTitle = title
        activeDetail = detail

        let bubble = ToolbarTooltipBubbleView(text: title, detail: detail)
        let host = PassthroughTooltipHostView(rootView: bubble)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = host.intrinsicContentSize
        }

        let targetScreen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY)) }
            ?? NSScreen.main
        // Use full display frame so tooltips above `.screenSaver` overlays work near menu bar, Dock, and secondary displays.
        let screenFrame = targetScreen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = ToolbarTooltipGeometry.screenAnchoredFrame(
            anchorScreenRect: anchorScreenRect,
            contentSize: size,
            in: screenFrame
        )

        let tooltipPanel: NSPanel
        if let existing = panel {
            tooltipPanel = existing
            tooltipPanel.contentView = host
            tooltipPanel.setFrame(frame, display: true)
        } else {
            tooltipPanel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            tooltipPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
            tooltipPanel.isOpaque = false
            tooltipPanel.backgroundColor = .clear
            tooltipPanel.hasShadow = false
            tooltipPanel.ignoresMouseEvents = true
            tooltipPanel.hidesOnDeactivate = false
            tooltipPanel.isReleasedWhenClosed = false
            tooltipPanel.animationBehavior = .none
            tooltipPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            tooltipPanel.contentView = host
            panel = tooltipPanel
        }
        host.frame = CGRect(origin: .zero, size: frame.size)
        tooltipPanel.orderFrontRegardless()
    }

    public func hide(ownerID: ObjectIdentifier? = nil) {
        if let ownerID, activeOwnerID != ownerID {
            return
        }
        activeOwnerID = nil
        activeTitle = nil
        activeDetail = nil
        panel?.orderOut(nil)
    }

    public func tearDown() {
        activeOwnerID = nil
        activeTitle = nil
        activeDetail = nil
        panel?.contentView = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

/// Interactive hover-triggered multi-format save pill (`PNG | JPG | JPEG`) floating cleanly above/below
/// the Save icon without being clipped by toolbar or header bounds.
@MainActor
public final class HoverSaveFormatMenuManager {
    public static let shared = HoverSaveFormatMenuManager()

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var isPointerInTrigger: Bool = false
    private var isPointerInMenu: Bool = false
    private var activeOwnerID: ObjectIdentifier?

    public init() {}

    public func triggerHoverChanged(
        isHovering: Bool,
        anchorScreenRect: CGRect,
        ownerID: ObjectIdentifier,
        onSelectFormat: @escaping @MainActor (ImageExportFormat) -> Void
    ) {
        if isHovering {
            FloatingHoverTooltipManager.shared.hide()
            dismissTask?.cancel()
            dismissTask = nil
            activeOwnerID = ownerID
            isPointerInTrigger = true
            presentMenu(anchorScreenRect: anchorScreenRect, onSelectFormat: onSelectFormat)
        } else if activeOwnerID == ownerID {
            isPointerInTrigger = false
            scheduleDismissIfOutside()
        }
    }

    public var isMenuVisible: Bool {
        panel?.isVisible == true
    }

    public var activeWindowID: CGWindowID? {
        guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
        return CGWindowID(panel.windowNumber)
    }

    public func dismissImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        isPointerInTrigger = false
        isPointerInMenu = false
        activeOwnerID = nil
        panel?.orderOut(nil)
    }

    private func presentMenu(
        anchorScreenRect: CGRect,
        onSelectFormat: @escaping @MainActor (ImageExportFormat) -> Void
    ) {
        guard NSApp != nil else { return }

        let content = HoverSaveFormatMenuContentView(
            onHoverMenu: { [weak self] inside in
                guard let self else { return }
                self.isPointerInMenu = inside
                if inside {
                    self.dismissTask?.cancel()
                    self.dismissTask = nil
                } else {
                    self.scheduleDismissIfOutside()
                }
            },
            onSelect: { [weak self] format in
                self?.dismissImmediately()
                onSelectFormat(format)
            }
        )

        let host = NSHostingView(rootView: content)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if size.width <= 0 || size.height <= 0 {
            size = CGSize(width: 156, height: 34)
        }

        let targetScreen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY)) }
            ?? NSScreen.main
        let screenFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Small 2pt gap makes gliding from icon into format pill completely seamless
        let frame = ToolbarTooltipGeometry.screenAnchoredFrame(
            anchorScreenRect: anchorScreenRect,
            contentSize: size,
            in: screenFrame,
            gap: 3.0
        )

        let menuPanel: NSPanel
        if let existing = panel {
            menuPanel = existing
            menuPanel.contentView = host
            menuPanel.setFrame(frame, display: true)
        } else {
            menuPanel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            menuPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
            menuPanel.isOpaque = false
            menuPanel.backgroundColor = .clear
            menuPanel.hasShadow = false
            menuPanel.ignoresMouseEvents = false
            menuPanel.hidesOnDeactivate = false
            menuPanel.isReleasedWhenClosed = false
            menuPanel.animationBehavior = .none
            menuPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            menuPanel.contentView = host
            panel = menuPanel
        }
        host.frame = CGRect(origin: .zero, size: frame.size)
        menuPanel.orderFrontRegardless()
    }

    private func scheduleDismissIfOutside() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled else { return }
            if !self.isPointerInTrigger && !self.isPointerInMenu {
                self.dismissImmediately()
            }
        }
    }
}

private struct HoverSaveFormatMenuContentView: View {
    let onHoverMenu: @MainActor (Bool) -> Void
    let onSelect: @MainActor (ImageExportFormat) -> Void

    @State private var hoveredFormat: ImageExportFormat?

    var body: some View {
        HStack(spacing: 3) {
            Text("另存为")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .padding(.trailing, 2)

            ForEach(ImageExportFormat.allCases) { format in
                let isHovered = hoveredFormat == format
                Button {
                    onSelect(format)
                } label: {
                    Text(format.displayTitle)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isHovered ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isHovered ? AppTheme.accentFill : Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .overlay(
                    AlwaysActiveHoverDetector { hovering in
                        if hovering {
                            hoveredFormat = format
                        } else if hoveredFormat == format {
                            hoveredFormat = nil
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
        .fixedSize()
        .overlay(
            AlwaysActiveHoverDetector { inside in
                onHoverMenu(inside)
            }
        )
        .furlrThemed()
    }
}

/// AppKit-backed hover tracker using `.activeAlways` so hover states & floating tooltips fire immediately
/// even inside `.nonactivatingPanel` windows, popovers, and `LSUIElement` accessory windows.
public struct AlwaysActiveHoverDetector: NSViewRepresentable {
    public let tooltipTitle: String?
    public let tooltipDetail: String?
    public let onHoverChanged: (Bool) -> Void
    public let onScreenRectHoverChanged: ((Bool, CGRect, ObjectIdentifier) -> Void)?

    public init(
        tooltipTitle: String? = nil,
        tooltipDetail: String? = nil,
        onScreenRectHoverChanged: ((Bool, CGRect, ObjectIdentifier) -> Void)? = nil,
        onHoverChanged: @escaping (Bool) -> Void
    ) {
        self.tooltipTitle = tooltipTitle
        self.tooltipDetail = tooltipDetail
        self.onScreenRectHoverChanged = onScreenRectHoverChanged
        self.onHoverChanged = onHoverChanged
    }

    public func makeNSView(context: Context) -> HoverTrackingNSView {
        let view = HoverTrackingNSView()
        view.tooltipTitle = tooltipTitle
        view.tooltipDetail = tooltipDetail
        view.onHoverChanged = onHoverChanged
        view.onScreenRectHoverChanged = onScreenRectHoverChanged
        return view
    }

    public func updateNSView(_ nsView: HoverTrackingNSView, context: Context) {
        let tooltipChanged = nsView.tooltipTitle != tooltipTitle || nsView.tooltipDetail != tooltipDetail
        nsView.tooltipTitle = tooltipTitle
        nsView.tooltipDetail = tooltipDetail
        nsView.onHoverChanged = onHoverChanged
        nsView.onScreenRectHoverChanged = onScreenRectHoverChanged
        if tooltipChanged {
            nsView.refreshTooltipIfHovered()
        }
    }
}

/// Deterministic screen-coordinate hover hit-tester powered by AppKit local & global mouse monitors.
/// Eliminates macOS 14–27 SwiftUI `NSHostingView` + `.nonactivatingPanel` + `.screenSaver` `NSTrackingArea`
/// drop-outs so every icon button (including Toolbar Cancel/Confirm and inactive Scroll Capture HUD buttons)
/// always gets immediate hover styles and tooltips with zero Accessibility permissions required.
@MainActor
public final class HoverHitTestCoordinator {
    public static let shared = HoverHitTestCoordinator()

    private struct WeakView {
        weak var view: HoverTrackingNSView?
    }

    private var entries: [ObjectIdentifier: WeakView] = [:]
    private var localMoveMonitor: Any?
    private var localClickMonitor: Any?
    private var globalMoveMonitor: Any?

    public var hasActiveMonitors: Bool {
        localMoveMonitor != nil || globalMoveMonitor != nil
    }

    public init() {}

    public func register(_ view: HoverTrackingNSView) {
        entries[ObjectIdentifier(view)] = WeakView(view: view)
        ensureMonitorsInstalled()
    }

    public func unregister(_ view: HoverTrackingNSView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
        pruneAndManageMonitors()
    }

    public func evaluateAtCurrentMouseLocation() {
        evaluate(at: NSEvent.mouseLocation)
    }

    /// Deterministically hit-tests all mounted `HoverTrackingNSView`s against `screenPoint`.
    /// When `overrideTopWindowNumber` is `nil`, queries macOS WindowServer for the frontmost
    /// non-passthrough window at `screenPoint` so covered background windows never steal hover.
    public func evaluate(at screenPoint: CGPoint, overrideTopWindowNumber: Int? = nil) {
        pruneAndManageMonitors()
        guard !entries.isEmpty else { return }

        let topWindowNumber = overrideTopWindowNumber ?? NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)

        var matched: [(HoverTrackingNSView, CGRect)] = []
        var unmatched: [HoverTrackingNSView] = []

        for box in entries.values {
            guard let view = box.view else { continue }
            if let rect = view.visibleScreenRect(),
               rect.contains(screenPoint),
               let windowNumber = view.window?.windowNumber,
               (topWindowNumber == 0 || windowNumber == topWindowNumber) {
                matched.append((view, rect))
            } else {
                unmatched.append(view)
            }
        }

        // Exit previously hovered views FIRST so an exiting button never hides a newly entered button's tooltip.
        for view in unmatched {
            view.applyHoverState(false, screenRect: .zero)
        }
        for (view, rect) in matched {
            view.applyHoverState(true, screenRect: rect)
        }
    }

    public func tearDown() {
        entries.removeAll()
        removeMonitors()
    }

    private func pruneAndManageMonitors() {
        entries = entries.filter { $0.value.view != nil }
        if entries.isEmpty {
            removeMonitors()
        }
    }

    private func ensureMonitorsInstalled() {
        guard NSApp != nil, localMoveMonitor == nil else { return }

        localMoveMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .mouseEntered, .mouseExited, .scrollWheel]
        ) { [weak self] event in
            self?.evaluate(at: NSEvent.mouseLocation)
            return event
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { event in
            FloatingHoverTooltipManager.shared.hide()
            return event
        }

        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .scrollWheel]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluate(at: NSEvent.mouseLocation)
            }
        }
    }

    private func removeMonitors() {
        if let m = localMoveMonitor {
            NSEvent.removeMonitor(m)
            localMoveMonitor = nil
        }
        if let m = localClickMonitor {
            NSEvent.removeMonitor(m)
            localClickMonitor = nil
        }
        if let m = globalMoveMonitor {
            NSEvent.removeMonitor(m)
            globalMoveMonitor = nil
        }
    }
}

@MainActor
public final class HoverTrackingNSView: NSView {
    public var tooltipTitle: String?
    public var tooltipDetail: String?
    public var onHoverChanged: ((Bool) -> Void)?
    public var onScreenRectHoverChanged: ((Bool, CGRect, ObjectIdentifier) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastTrackedBounds: CGRect = .zero
    public private(set) var isCurrentlyHovered: Bool = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Essential on macOS 14+ (where clipsToBounds defaults to false):
        // prevents visibleRect & tracking regions from expanding to the entire parent window.
        self.clipsToBounds = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override func layout() {
        super.layout()
        if bounds != lastTrackedBounds {
            updateTrackingAreas()
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if bounds != lastTrackedBounds {
            updateTrackingAreas()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateTrackingAreas()
            HoverHitTestCoordinator.shared.register(self)
        } else {
            HoverHitTestCoordinator.shared.unregister(self)
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
        lastTrackedBounds = bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Track exact `bounds` without `.inVisibleRect` so hover hit-testing strictly matches
        // the 28×28 icon frame in `.screenSaver` overlays, `.nonactivatingPanel` HUDs, and popovers.
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public func visibleScreenRect() -> CGRect? {
        guard let window,
              window.isVisible,
              window.alphaValue > 0.01,
              !window.ignoresMouseEvents,
              !isHiddenOrHasHiddenAncestor,
              bounds.width > 0,
              bounds.height > 0 else {
            return nil
        }
        var rect = window.convertToScreen(convert(bounds, to: nil))
        var ancestor = superview
        while let current = ancestor {
            if let clipView = current as? NSClipView {
                let clipRect = window.convertToScreen(clipView.convert(clipView.bounds, to: nil))
                rect = rect.intersection(clipRect)
                if rect.isEmpty { return nil }
            }
            ancestor = current.superview
        }
        return rect.isEmpty ? nil : rect
    }

    public func refreshTooltipIfHovered() {
        guard isCurrentlyHovered else { return }
        let ownerID = ObjectIdentifier(self)
        if let title = tooltipTitle, !title.isEmpty, let screenRect = visibleScreenRect() {
            FloatingHoverTooltipManager.shared.show(
                title: title,
                detail: tooltipDetail,
                anchorScreenRect: screenRect,
                ownerID: ownerID
            )
        } else {
            FloatingHoverTooltipManager.shared.hide(ownerID: ownerID)
        }
    }

    public func applyHoverState(_ hovered: Bool, screenRect: CGRect) {
        if hovered {
            if !isCurrentlyHovered {
                isCurrentlyHovered = true
                onHoverChanged?(true)
                let ownerID = ObjectIdentifier(self)
                onScreenRectHoverChanged?(true, screenRect, ownerID)
                if let title = tooltipTitle, !title.isEmpty {
                    FloatingHoverTooltipManager.shared.show(
                        title: title,
                        detail: tooltipDetail,
                        anchorScreenRect: screenRect,
                        ownerID: ownerID
                    )
                }
            }
        } else if isCurrentlyHovered {
            isCurrentlyHovered = false
            onHoverChanged?(false)
            let ownerID = ObjectIdentifier(self)
            onScreenRectHoverChanged?(false, .zero, ownerID)
            if tooltipTitle != nil {
                FloatingHoverTooltipManager.shared.hide(ownerID: ownerID)
            }
        }
    }

    public override func mouseEntered(with event: NSEvent) {
        HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()
    }

    public override func mouseExited(with event: NSEvent) {
        HoverHitTestCoordinator.shared.evaluateAtCurrentMouseLocation()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            applyHoverState(false, screenRect: .zero)
            HoverHitTestCoordinator.shared.unregister(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }
}

/// Visual tone for app-wide uniform `28×28pt` icon-only buttons.
public enum UniformIconButtonTone {
    case standard
    case accentProminent
    case destructive
    case destructiveProminent
}

/// Canonical app-wide `28×28pt` icon-only button with instantaneous floating hover tooltip.
public struct UniformIconButton: View {
    public let symbol: String
    public let tooltipTitle: String
    public let tooltipDetail: String?
    public let isSelected: Bool
    public let isDisabled: Bool
    public let tone: UniformIconButtonTone
    public let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        symbol: String,
        tooltipTitle: String,
        tooltipDetail: String? = nil,
        isSelected: Bool = false,
        isDisabled: Bool = false,
        tone: UniformIconButtonTone = .standard,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.tooltipTitle = tooltipTitle
        self.tooltipDetail = tooltipDetail
        self.isSelected = isSelected
        self.isDisabled = isDisabled
        self.tone = tone
        self.action = action
    }

    public var body: some View {
        Button {
            FloatingHoverTooltipManager.shared.hide()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(
                    size: AppIconButtonMetrics.symbolSize,
                    weight: isProminentTone ? .semibold : .medium
                ))
                .foregroundStyle(foregroundColor)
                .frame(width: AppIconButtonMetrics.width, height: AppIconButtonMetrics.height)
                .background(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .fill(isProminentTone && isHovered && !isDisabled ? Color.white.opacity(0.22) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isProminentTone ? 1.0 : 0.5)
                )
                .shadow(
                    color: prominentHoverShadowColor,
                    radius: 5,
                    x: 0,
                    y: 1
                )
                .scaleEffect(isProminentTone && isHovered && !isDisabled ? 1.05 : 1.0)
                .animation(.easeOut(duration: 0.10), value: isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: tooltipTitle,
                tooltipDetail: tooltipDetail
            ) { hovering in
                isHovered = hovering
            }
        )
    }

    private var isProminentTone: Bool {
        tone == .accentProminent || tone == .destructiveProminent
    }

    private var prominentHoverShadowColor: Color {
        guard isHovered, !isDisabled else { return .clear }
        switch tone {
        case .accentProminent:
            return AppTheme.accentGlow.opacity(0.45)
        case .destructiveProminent:
            return Color.red.opacity(0.42)
        case .standard, .destructive:
            return .clear
        }
    }

    private var foregroundColor: Color {
        if isDisabled {
            return Color.secondary.opacity(0.42)
        }
        switch tone {
        case .accentProminent, .destructiveProminent:
            return .white
        case .destructive:
            return isHovered ? Color.red : Color.primary
        case .standard:
            return isSelected ? AppTheme.accent : Color.primary
        }
    }

    private var backgroundColor: Color {
        switch tone {
        case .accentProminent:
            return isDisabled ? Color.primary.opacity(0.07) : AppTheme.accentFill
        case .destructiveProminent:
            return isDisabled ? Color.primary.opacity(0.07) : Color.red
        case .destructive:
            return isHovered && !isDisabled ? Color.red.opacity(0.15) : Color.clear
        case .standard:
            if isSelected {
                return AppTheme.accent.opacity(isHovered && !isDisabled ? 0.24 : 0.16)
            }
            return isHovered && !isDisabled ? Color.primary.opacity(0.13) : Color.clear
        }
    }

    private var borderColor: Color {
        if tone == .standard, isSelected, !isDisabled {
            return AppTheme.accent.opacity(isHovered ? 0.42 : 0.24)
        }
        guard isHovered, !isDisabled else { return .clear }
        switch tone {
        case .accentProminent, .destructiveProminent:
            return Color.white.opacity(0.45)
        case .destructive:
            return Color.red.opacity(0.28)
        case .standard:
            return Color.primary.opacity(0.18)
        }
    }
}

/// Uniform `28×28pt` Save icon button that reveals a floating `PNG | JPG | JPEG` selector on hover.
public struct HoverSaveFormatButton: View {
    public let isPreviewMode: Bool
    public let onSelectFormat: @MainActor (ImageExportFormat) -> Void

    @State private var isHovered: Bool = false

    public init(
        isPreviewMode: Bool = false,
        onSelectFormat: @escaping @MainActor (ImageExportFormat) -> Void
    ) {
        self.isPreviewMode = isPreviewMode
        self.onSelectFormat = onSelectFormat
    }

    public var body: some View {
        Button {
            guard !isPreviewMode else { return }
            HoverSaveFormatMenuManager.shared.dismissImmediately()
            onSelectFormat(.png)
        } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: AppIconButtonMetrics.symbolSize, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: AppIconButtonMetrics.width, height: AppIconButtonMetrics.height)
                .background(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .fill(isHovered ? Color.primary.opacity(0.11) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppIconButtonMetrics.cornerRadius, style: .continuous)
                        .strokeBorder(isHovered ? Color.primary.opacity(0.14) : Color.clear, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(
            AlwaysActiveHoverDetector(
                tooltipTitle: isPreviewMode ? "另存为图片（PNG / JPG / JPEG）" : nil,
                onScreenRectHoverChanged: isPreviewMode ? nil : { hovering, screenRect, ownerID in
                    HoverSaveFormatMenuManager.shared.triggerHoverChanged(
                        isHovering: hovering,
                        anchorScreenRect: screenRect,
                        ownerID: ownerID,
                        onSelectFormat: onSelectFormat
                    )
                }
            ) { hovering in
                isHovered = hovering
            }
        )
    }
}
