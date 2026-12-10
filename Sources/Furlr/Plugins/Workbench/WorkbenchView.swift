import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Atomic Frame-Tracking PreferenceKeys (Eliminates Stale/Torn-Down Geometry Races)

private struct GalleryItemFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct ClusterCellFramesKey: PreferenceKey {
    static let defaultValue: [GridCoord: CGRect] = [:]
    static func reduce(value: inout [GridCoord: CGRect], nextValue: () -> [GridCoord: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct MissingSlotFramesKey: PreferenceKey {
    static let defaultValue: [GridCoord: CGRect] = [:]
    static func reduce(value: inout [GridCoord: CGRect], nextValue: () -> [GridCoord: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct LooseTileFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct GridCellFramesKey: PreferenceKey {
    static let defaultValue: [GridCoord: CGRect] = [:]
    static func reduce(value: inout [GridCoord: CGRect], nextValue: () -> [GridCoord: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Main Workbench interface supporting:
/// - Normal Mode: fixed-size square cached thumbnails in capture order, drag-to-reorder, hover copy/remove,
///   right-click actions, external file drop, clear-all confirmation, and click to enlarge & edit
/// - Combi Mode (switchable exclusively inside this window): Free Snap (fixed top cluster stage + scrollable tray +
///   magnetic animations) & 2×2 / 2×3 / 3×2 / 3×3 Grid Template stitching with configurable spacing & background;
///   clicking any thumbnail opens read-only enlarged preview without toolbar
public struct WorkbenchView: View {
    @Bindable public var store: WorkbenchStore
    @Bindable public var registry: FeatureRegistry
    public let hotkeyManager: HotkeyManager
    public let enlargedBridge: WorkbenchEnlargedEditorBridge
    public var targetScreenFrame: () -> CGRect?

    @State private var showClearConfirmPopover: Bool = false
    @State private var isExternalDropTargeted: Bool = false

    public init(
        store: WorkbenchStore,
        registry: FeatureRegistry,
        hotkeyManager: HotkeyManager,
        enlargedBridge: WorkbenchEnlargedEditorBridge,
        targetScreenFrame: @escaping () -> CGRect? = { NSScreen.main?.visibleFrame }
    ) {
        self.store = store
        self.registry = registry
        self.hotkeyManager = hotkeyManager
        self.enlargedBridge = enlargedBridge
        self.targetScreenFrame = targetScreenFrame
    }

    public var body: some View {
        ZStack {
            VStack(spacing: 0) {
                headerBar
                Divider()

                if let enlarged = store.enlargedItem {
                    if store.isCombiMode {
                        WorkbenchReadOnlyPreviewRepresentable(
                            item: enlarged,
                            onClose: {
                                store.enlargedItemID = nil
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        WorkbenchEnlargedEditorRepresentable(
                            item: enlarged,
                            registry: registry,
                            hotkeyManager: hotkeyManager,
                            bridge: enlargedBridge,
                            onSaveEditedImage: { newImage, newSize, newScale in
                                store.updateImage(for: enlarged.id, image: newImage, logicalSize: newSize, scaleFactor: newScale)
                            },
                            onCancel: {
                                store.enlargedItemID = nil
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if store.isCombiMode {
                    combiWorkspace
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    WorkbenchNormalGalleryView(store: store, targetScreenFrame: targetScreenFrame)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            if isExternalDropTargeted && store.enlargedItem == nil {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                    )
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down.on.square")
                                .font(.system(size: 28, weight: .medium))
                            Text("松开导入外部图片到工作台")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 620, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $isExternalDropTargeted) { providers in
            handleExternalFileDrop(providers: providers)
        }
    }

    private func handleExternalFileDrop(providers: [NSItemProvider]) -> Bool {
        guard store.enlargedItem == nil else { return false }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        let targetStore = store
        let screenProvider = targetScreenFrame
        Task { @MainActor in
            var importedCount = 0
            for provider in fileProviders {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data, let u = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: u)
                        } else if let u = item as? URL {
                            continuation.resume(returning: u)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let url, targetStore.importImage(from: url) != nil {
                    importedCount += 1
                }
            }
            if importedCount > 0 {
                FeedbackToastHUD.shared.show(
                    message: "已导入 \(importedCount) 张图片到工作台",
                    symbol: "square.grid.2x2",
                    onScreen: screenProvider()
                )
            }
        }
        return true
    }

    @ViewBuilder
    private var headerBar: some View {
        if let enlarged = store.enlargedItem {
            HStack(spacing: 10) {
                UniformIconButton(
                    symbol: "chevron.left",
                    tooltipTitle: store.isCombiMode ? "返回拼图 (Esc)" : "返回工作台 (Esc)"
                ) {
                    if !store.isCombiMode {
                        enlargedBridge.teardown()
                    }
                    store.enlargedItemID = nil
                }

                Text("\(enlarged.pixelWidth) × \(enlarged.pixelHeight) px")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)

                if store.isCombiMode {
                    Text("仅预览")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                }

                if enlarged.isCombiResult {
                    Text("拼图结果")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                }

                Spacer()

                HStack(spacing: 4) {
                    HoverSaveFormatButton { format in
                        if ClipboardWriter.saveImageWithPanel(
                            enlarged.image,
                            pointSize: enlarged.logicalSize,
                            format: format
                        ) {
                            FeedbackToastHUD.shared.show(
                                message: "已保存 \(format.displayTitle) 文件",
                                onScreen: targetScreenFrame()
                            )
                        }
                    }

                    UniformIconButton(
                        symbol: "trash",
                        tooltipTitle: "从工作台移除",
                        tone: .destructive
                    ) {
                        if !store.isCombiMode {
                            enlargedBridge.teardown()
                        }
                        store.remove(id: enlarged.id)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        } else {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("工作台")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("\(store.items.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                }

                Spacer(minLength: 8)

                if store.isCombiMode {
                    Picker("", selection: $store.combiInteractionStyle) {
                        ForEach(CombiInteractionStyle.allCases) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 148)

                    if store.combiInteractionStyle == .gridTemplate {
                        Picker("", selection: $store.combiGridPreset) {
                            ForEach(CombiGridPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 176)
                    }
                }

                HStack(spacing: 4) {
                    if !store.isCombiMode && !store.items.isEmpty {
                        UniformIconButton(
                            symbol: "trash",
                            tooltipTitle: "清空工作台",
                            tooltipDetail: "移除全部 \(store.items.count) 张图片",
                            tone: .destructive
                        ) {
                            showClearConfirmPopover.toggle()
                        }
                        .popover(isPresented: $showClearConfirmPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("确定清空工作台全部 \(store.items.count) 张图片？")
                                    .font(.system(size: 12.5, weight: .medium))
                                HStack {
                                    Spacer()
                                    Button("取消") {
                                        showClearConfirmPopover = false
                                    }
                                    .controlSize(.small)
                                    Button("清空全部") {
                                        showClearConfirmPopover = false
                                        store.clearAll()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.red)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                        }
                    }

                    UniformIconButton(
                        symbol: registry.autoHideWorkbenchOnCapture ? "eye.slash" : "eye",
                        tooltipTitle: "截屏时自动隐藏工作台",
                        tooltipDetail: registry.autoHideWorkbenchOnCapture
                            ? "已开启：截屏时临时隐藏，结束后自动恢复"
                            : "已关闭：截屏时保持工作台显示",
                        isSelected: registry.autoHideWorkbenchOnCapture
                    ) {
                        registry.autoHideWorkbenchOnCapture.toggle()
                    }
                }

                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 0.5, height: 16)

                HStack(spacing: 6) {
                    Text("Combi Mode")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(store.isCombiMode ? Color.primary : Color.secondary)
                    Toggle("", isOn: $store.isCombiMode)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                }
                .overlay(
                    AlwaysActiveHoverDetector(
                        tooltipTitle: "拼图模式 (Combi Mode)",
                        tooltipDetail: store.isCombiMode ? "已开启：自由吸附或网格模板拼图" : "开启后可将多张截图拼接为完整图片"
                    ) { _ in }
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        }
    }

    @ViewBuilder
    private var combiWorkspace: some View {
        switch store.combiInteractionStyle {
        case .freeSnap:
            CombiFreeSnapWorkspaceView(store: store, targetScreenFrame: targetScreenFrame)
        case .gridTemplate:
            CombiGridTemplateWorkspaceView(store: store, targetScreenFrame: targetScreenFrame)
        }
    }
}

// MARK: - Normal Gallery Mode (Fixed Square Cached Thumbnails, Drag Reorder, Copy/Save/Remove, Click to Enlarge)

private struct WorkbenchNormalGalleryView: View {
    @Bindable var store: WorkbenchStore
    let targetScreenFrame: () -> CGRect?

    @State private var itemFrames: [UUID: CGRect] = [:]
    @State private var draggingItemID: UUID?
    @State private var dragPointer: CGPoint = .zero
    @State private var hoveredTargetID: UUID?
    @State private var hoveredTileID: UUID?

    private static let coordSpace = "workbenchGallerySpace"
    private static let tileSize: CGFloat = 128

    var body: some View {
        if store.items.isEmpty {
            emptyStateView(
                symbol: "photo.on.rectangle.angled",
                title: "工作台暂无截图",
                subtitle: "区域框选确定复制后会自动保存到这里，也支持直接从访达拖入本地图片"
            )
        } else {
            ZStack(alignment: .topLeading) {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: Self.tileSize, maximum: Self.tileSize), spacing: 14)],
                        alignment: .leading,
                        spacing: 14
                    ) {
                        ForEach(Array(store.items.enumerated()), id: \.element.id) { index, item in
                            galleryTile(item: item, index: index)
                        }
                    }
                    .padding(18)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let dragID = draggingItemID, let draggedItem = store.items.first(where: { $0.id == dragID }) {
                    Image(nsImage: draggedItem.makeThumbnailNSImage())
                        .resizable()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        )
                        .shadow(color: Color.black.opacity(0.24), radius: 10, x: 0, y: 4)
                        .position(dragPointer)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: Self.coordSpace)
            .onPreferenceChange(GalleryItemFramesKey.self) { frames in
                itemFrames = frames
            }
            .onChange(of: store.items.map(\.id)) { _, validIDs in
                let valid = Set(validIDs)
                if let dragID = draggingItemID, !valid.contains(dragID) {
                    draggingItemID = nil
                    hoveredTargetID = nil
                }
            }
        }
    }

    private func galleryTile(item: WorkbenchItem, index: Int) -> some View {
        let isDragging = draggingItemID == item.id
        let isDropTarget = hoveredTargetID == item.id && draggingItemID != nil && draggingItemID != item.id
        let isHovered = hoveredTileID == item.id
        let spaceName = Self.coordSpace

        return Image(nsImage: item.makeThumbnailNSImage())
            .resizable()
            .frame(width: Self.tileSize, height: Self.tileSize)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isDropTarget ? Color.accentColor : Color.primary.opacity(0.14),
                        lineWidth: isDropTarget ? 2.5 : 0.5
                    )
            )
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    Text("#\(index + 1)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    if item.isCombiResult {
                        Text("拼图")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.62), in: Capsule())
                .padding(6)
            }
            .overlay(alignment: .topTrailing) {
                if isHovered && draggingItemID == nil {
                    HStack(spacing: 4) {
                        TileActionButton(symbol: "doc.on.doc", tooltip: "复制到剪贴板") {
                            copyItem(item)
                        }
                        TileActionButton(symbol: "xmark", tooltip: "从工作台移除") {
                            store.remove(id: item.id)
                        }
                    }
                    .padding(6)
                }
            }
            .opacity(isDragging ? 0.32 : 1.0)
            .shadow(color: Color.black.opacity(0.06), radius: 3, x: 0, y: 1)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: GalleryItemFramesKey.self,
                        value: [item.id: proxy.frame(in: .named(spaceName))]
                    )
                }
            )
            .onHover { hovering in
                hoveredTileID = hovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contextMenu {
                Button {
                    copyItem(item)
                } label: {
                    Label("复制到剪贴板", systemImage: "doc.on.doc")
                }
                Menu {
                    ForEach(ImageExportFormat.allCases) { format in
                        Button("另存为 \(format.displayTitle)…") {
                            saveItemToFile(item, format: format)
                        }
                    }
                } label: {
                    Label("另存为图片", systemImage: "square.and.arrow.down")
                }
                Divider()
                Button(role: .destructive) {
                    store.remove(id: item.id)
                } label: {
                    Label("从工作台移除", systemImage: "trash")
                }
            }
            .onTapGesture {
                guard draggingItemID == nil else { return }
                store.enlargedItemID = item.id
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        if draggingItemID == nil {
                            draggingItemID = item.id
                        }
                        dragPointer = value.location
                        if let target = itemFrames.first(where: { $0.key != item.id && $0.value.contains(value.location) })?.key {
                            if hoveredTargetID != target {
                                hoveredTargetID = target
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                                    store.moveItem(fromID: item.id, toID: target)
                                }
                            }
                        } else {
                            hoveredTargetID = nil
                        }
                    }
                    .onEnded { _ in
                        draggingItemID = nil
                        hoveredTargetID = nil
                    }
            )
    }

    private func copyItem(_ item: WorkbenchItem) {
        if ClipboardWriter.writeImage(item.image, pointSize: item.logicalSize) {
            FeedbackToastHUD.shared.show(message: "已复制到剪贴板", onScreen: targetScreenFrame())
        }
    }

    private func saveItemToFile(_ item: WorkbenchItem, format: ImageExportFormat = .png) {
        if ClipboardWriter.saveImageWithPanel(item.image, pointSize: item.logicalSize, format: format) {
            FeedbackToastHUD.shared.show(message: "已保存 \(format.displayTitle) 文件", onScreen: targetScreenFrame())
        }
    }
}

// MARK: - Combi Mode 1: Free Magnetic Snap Workspace (Pinned Top Cluster Stage + Scrollable Bottom Tray)

private struct CombiFreeSnapWorkspaceView: View {
    @Bindable var store: WorkbenchStore
    let targetScreenFrame: () -> CGRect?

    @State private var clusterCellFrames: [GridCoord: CGRect] = [:]
    @State private var missingSlotFrames: [GridCoord: CGRect] = [:]
    @State private var looseTileFrames: [UUID: CGRect] = [:]

    @State private var draggingItemID: UUID?
    @State private var dragPointer: CGPoint = .zero
    @State private var snapCandidate: CombiSnapCandidate?
    @State private var hoveredTileID: UUID?
    @State private var recentlySnappedID: UUID?
    @State private var snapPulseTask: Task<Void, Never>?

    private static let coordSpace = "combiFreeSnapSpace"
    private static let looseTileSize: CGFloat = 104

    var body: some View {
        let itemsMap = store.itemsByID
        let validation = store.freeSnapCluster.validation
        let looseItems = store.items.filter { !store.freeSnapCluster.contains(itemID: $0.id) }

        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    // Pinned top cluster stage: stays continuously visible even while scrolling through 20+ screenshots below!
                    if !store.freeSnapCluster.isEmpty {
                        GeometryReader { stageProxy in
                            let clusterTileSide = computeClusterTileSide(
                                for: stageProxy.size,
                                rows: store.freeSnapCluster.rowCount,
                                cols: store.freeSnapCluster.colCount
                            )
                            clusterStage(itemsMap: itemsMap, validation: validation, tileSide: clusterTileSide)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.92).combined(with: .opacity),
                            removal: .opacity
                        ))

                        Divider()
                    }

                    // Independent scrollable loose-item workspace / tray
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.freeSnapCluster.isEmpty ? "拖动图片靠近另一张图片的上下左右边沿吸附拼接（最多 3×3），单击缩略图可放大预览" : "工作台素材（向下或左右滑动找图后直接拖至上方拼图簇边沿或虚线空位）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)

                        if store.items.isEmpty {
                            emptyStateView(
                                symbol: "square.grid.2x2",
                                title: "工作台暂无图片",
                                subtitle: "请先截取或拖入至少 2 张图片后再开启 Combi Mode 拼接"
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if looseItems.isEmpty {
                            Text("全部图片均已加入当前拼图簇")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 12)
                        } else if !store.freeSnapCluster.isEmpty {
                            // Compact horizontal scrollable tray underneath pinned cluster stage
                            ScrollView(.horizontal, showsIndicators: true) {
                                HStack(spacing: 10) {
                                    ForEach(looseItems) { item in
                                        looseTileView(item: item, side: 82)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.bottom, 10)
                            }
                            .frame(height: 98)
                        } else {
                            // Full-board wrapping grid when no cluster exists yet
                            ScrollView {
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: Self.looseTileSize, maximum: Self.looseTileSize), spacing: 14)],
                                    alignment: .leading,
                                    spacing: 14
                                ) {
                                    ForEach(looseItems) { item in
                                        looseTileView(item: item, side: Self.looseTileSize)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.bottom, 16)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: store.freeSnapCluster.isEmpty ? .infinity : nil)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Magnetic snap preview ghost with mating-edge docking highlight
                if let candidate = snapCandidate {
                    magneticSnapGhostView(candidate: candidate)
                        .transition(.scale(scale: 0.86).combined(with: .opacity))
                }

                // Floating dragged thumbnail with gentle magnetic pull toward active snap target
                if let dragID = draggingItemID, let draggedItem = itemsMap[dragID] {
                    let isMagneticallyEngaged = snapCandidate != nil
                    let renderedPosition: CGPoint = {
                        guard let candidate = snapCandidate else { return dragPointer }
                        return CGPoint(
                            x: dragPointer.x * 0.68 + candidate.previewRect.midX * 0.32,
                            y: dragPointer.y * 0.68 + candidate.previewRect.midY * 0.32
                        )
                    }()

                    Image(nsImage: draggedItem.makeThumbnailNSImage())
                        .resizable()
                        .frame(width: 84, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: isMagneticallyEngaged ? 2.2 : 1.5)
                        )
                        .scaleEffect(isMagneticallyEngaged ? 0.94 : 1.0)
                        .shadow(
                            color: isMagneticallyEngaged ? Color.accentColor.opacity(0.36) : Color.black.opacity(0.24),
                            radius: isMagneticallyEngaged ? 12 : 10,
                            x: 0,
                            y: 4
                        )
                        .position(renderedPosition)
                        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isMagneticallyEngaged)
                        .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.82), value: renderedPosition)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: Self.coordSpace)
            .onPreferenceChange(ClusterCellFramesKey.self) { clusterCellFrames = $0 }
            .onPreferenceChange(MissingSlotFramesKey.self) { missingSlotFrames = $0 }
            .onPreferenceChange(LooseTileFramesKey.self) { looseTileFrames = $0 }
            .animation(.spring(response: 0.30, dampingFraction: 0.76), value: store.freeSnapCluster)

            Divider()
            combiBottomBar(
                store: store,
                validation: validation,
                canReset: !store.freeSnapCluster.isEmpty,
                saveTitle: "保存拼图",
                onReset: {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        store.freeSnapCluster.clear()
                    }
                },
                onSave: {
                    performStitchAndSave(slots: store.freeSnapCluster.cells) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            store.freeSnapCluster.clear()
                        }
                    }
                }
            )
        }
        .onDisappear {
            snapPulseTask?.cancel()
        }
    }

    private func computeClusterTileSide(for stageSize: CGSize, rows: Int, cols: Int) -> CGFloat {
        let maxW = floor((stageSize.width - 72) / CGFloat(max(1, cols)))
        let maxH = floor((stageSize.height - 72) / CGFloat(max(1, rows)))
        return min(108, max(58, min(maxW, maxH)))
    }

    private func magneticSnapGhostView(candidate: CombiSnapCandidate) -> some View {
        let iconName: String = {
            switch candidate.direction {
            case .top: return "arrow.down.to.line"
            case .bottom: return "arrow.up.to.line"
            case .left: return "arrow.right.to.line"
            case .right: return "arrow.left.to.line"
            case nil: return "plus"
            }
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                )
                .overlay {
                    Image(systemName: iconName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

            if let dir = candidate.direction {
                magneticEdgeBar(for: dir, in: candidate.previewRect.size)
            }
        }
        .frame(width: candidate.previewRect.width, height: candidate.previewRect.height)
        .position(x: candidate.previewRect.midX, y: candidate.previewRect.midY)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func magneticEdgeBar(for direction: CombiSnapDirection, in size: CGSize) -> some View {
        switch direction {
        case .top:
            Capsule()
                .fill(Color.accentColor)
                .frame(width: max(24, size.width * 0.72), height: 4)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .offset(y: 1)
        case .bottom:
            Capsule()
                .fill(Color.accentColor)
                .frame(width: max(24, size.width * 0.72), height: 4)
                .frame(maxHeight: .infinity, alignment: .top)
                .offset(y: -1)
        case .left:
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 4, height: max(24, size.height * 0.72))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .offset(x: 1)
        case .right:
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 4, height: max(24, size.height * 0.72))
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(x: -1)
        }
    }

    private func clusterStage(
        itemsMap: [UUID: WorkbenchItem],
        validation: CombiValidationResult,
        tileSide: CGFloat
    ) -> some View {
        let rows = store.freeSnapCluster.rowCount
        let cols = store.freeSnapCluster.colCount

        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("当前吸附拼接布局（\(rows)×\(cols)）")
                    .font(.system(size: 12, weight: .semibold))
                if !validation.isValid {
                    Text(validation.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            VStack(spacing: 0) {
                ForEach(0..<rows, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<cols, id: \.self) { col in
                            let coord = GridCoord(row: row, col: col)
                            if let itemID = store.freeSnapCluster.cells[coord], let item = itemsMap[itemID] {
                                clusterCellView(item: item, coord: coord, side: tileSide)
                                    .transition(.asymmetric(
                                        insertion: .scale(scale: 0.78).combined(with: .opacity),
                                        removal: .scale(scale: 0.85).combined(with: .opacity)
                                    ))
                            } else {
                                missingClusterSlotView(coord: coord, side: tileSide)
                            }
                        }
                    }
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(validation.isValid ? Color.accentColor.opacity(0.45) : Color.orange.opacity(0.65), lineWidth: 1)
            )
        }
        .padding(.horizontal, 16)
    }

    private func clusterCellView(item: WorkbenchItem, coord: GridCoord, side: CGFloat) -> some View {
        let isHovered = hoveredTileID == item.id
        let isDragging = draggingItemID == item.id
        let isSnapAnchor = snapCandidate?.anchorItemID == item.id
        let isRecentlySnapped = recentlySnappedID == item.id
        let spaceName = Self.coordSpace

        return Image(nsImage: item.makeThumbnailNSImage())
            .resizable()
            .frame(width: side, height: side)
            .overlay(
                Rectangle()
                    .strokeBorder(
                        isRecentlySnapped || isSnapAnchor ? Color.accentColor : Color.white.opacity(0.35),
                        lineWidth: isRecentlySnapped || isSnapAnchor ? 2.0 : 0.5
                    )
            )
            .overlay(alignment: .topTrailing) {
                if isHovered && draggingItemID == nil {
                    TileActionButton(symbol: "minus", tooltip: "移出当前拼图簇") {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            store.freeSnapCluster.remove(itemID: item.id)
                        }
                    }
                    .padding(4)
                }
            }
            .scaleEffect(isRecentlySnapped ? 1.06 : (isSnapAnchor ? 1.02 : 1.0))
            .opacity(isDragging ? 0.3 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.68), value: isRecentlySnapped)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isSnapAnchor)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ClusterCellFramesKey.self,
                        value: [coord: proxy.frame(in: .named(spaceName))]
                    )
                }
            )
            .onHover { hovering in
                hoveredTileID = hovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard draggingItemID == nil else { return }
                store.enlargedItemID = item.id
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        handleDragChanged(itemID: item.id, location: value.location)
                    }
                    .onEnded { value in
                        handleDragEnded(itemID: item.id, location: value.location, wasInCluster: true)
                    }
            )
    }

    private func missingClusterSlotView(coord: GridCoord, side: CGFloat) -> some View {
        let spaceName = Self.coordSpace
        let isTargeted = snapCandidate?.direction == nil && snapCandidate?.targetCoord == coord

        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(
                isTargeted ? Color.accentColor : Color.orange.opacity(0.85),
                style: StrokeStyle(lineWidth: isTargeted ? 2.0 : 1.5, dash: [5, 4])
            )
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isTargeted ? Color.accentColor.opacity(0.14) : Color.orange.opacity(0.08))
            )
            .overlay {
                VStack(spacing: 3) {
                    Image(systemName: "plus.square.dashed")
                        .font(.system(size: 14))
                    Text("拖入补齐")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundStyle(isTargeted ? Color.accentColor : .orange)
            }
            .frame(width: side, height: side)
            .scaleEffect(isTargeted ? 1.03 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isTargeted)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: MissingSlotFramesKey.self,
                        value: [coord: proxy.frame(in: .named(spaceName))]
                    )
                }
            )
    }

    private func looseTileView(item: WorkbenchItem, side: CGFloat) -> some View {
        let isDragging = draggingItemID == item.id
        let isHovered = hoveredTileID == item.id
        let isSnapAnchor = snapCandidate?.anchorItemID == item.id
        let spaceName = Self.coordSpace

        return Image(nsImage: item.makeThumbnailNSImage())
            .resizable()
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isSnapAnchor ? Color.accentColor : Color.primary.opacity(0.14),
                        lineWidth: isSnapAnchor ? 2.0 : 0.5
                    )
            )
            .overlay(alignment: .topTrailing) {
                if isHovered && draggingItemID == nil {
                    TileActionButton(symbol: "xmark", tooltip: "从工作台移除") {
                        store.remove(id: item.id)
                    }
                    .padding(5)
                }
            }
            .scaleEffect(isSnapAnchor ? 1.03 : 1.0)
            .opacity(isDragging ? 0.32 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isSnapAnchor)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: LooseTileFramesKey.self,
                        value: [item.id: proxy.frame(in: .named(spaceName))]
                    )
                }
            )
            .onHover { hovering in
                hoveredTileID = hovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
            }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .onTapGesture {
                guard draggingItemID == nil else { return }
                store.enlargedItemID = item.id
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        handleDragChanged(itemID: item.id, location: value.location)
                    }
                    .onEnded { value in
                        handleDragEnded(itemID: item.id, location: value.location, wasInCluster: false)
                    }
            )
    }

    private func handleDragChanged(itemID: UUID, location: CGPoint) {
        if draggingItemID == nil {
            draggingItemID = itemID
        }
        dragPointer = location

        let nextCandidate: CombiSnapCandidate?
        if store.freeSnapCluster.isEmpty {
            nextCandidate = CombiSnapCalculator.findLooseTileSnapTarget(
                dragPoint: location,
                draggedItemID: itemID,
                looseTileFrames: looseTileFrames
            )
        } else {
            nextCandidate = CombiSnapCalculator.findClusterSnapTarget(
                dragPoint: location,
                draggedItemID: itemID,
                cluster: store.freeSnapCluster,
                cellFrames: clusterCellFrames,
                missingSlotFrames: missingSlotFrames
            )
        }

        if nextCandidate != snapCandidate {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
                snapCandidate = nextCandidate
            }
        }
    }

    private func handleDragEnded(itemID: UUID, location: CGPoint, wasInCluster: Bool) {
        let candidate = snapCandidate
        draggingItemID = nil
        withAnimation(.easeOut(duration: 0.14)) {
            snapCandidate = nil
        }

        if let candidate {
            var didSnap = false
            withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) {
                if store.freeSnapCluster.isEmpty {
                    if let anchorID = candidate.anchorItemID, let direction = candidate.direction {
                        didSnap = store.freeSnapCluster.startPair(anchorID: anchorID, draggedID: itemID, direction: direction)
                    }
                } else if let anchorID = candidate.anchorItemID,
                          let anchorCoord = store.freeSnapCluster.coord(for: anchorID),
                          let direction = candidate.direction {
                    didSnap = store.freeSnapCluster.snap(itemID: itemID, adjacentTo: anchorCoord, direction: direction)
                } else if candidate.direction == nil {
                    didSnap = store.freeSnapCluster.place(itemID: itemID, at: candidate.targetCoord)
                }
            }
            if didSnap {
                triggerSnapPulse(for: itemID)
            }
        } else if wasInCluster {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                store.freeSnapCluster.remove(itemID: itemID)
            }
        }
    }

    private func triggerSnapPulse(for itemID: UUID) {
        snapPulseTask?.cancel()
        recentlySnappedID = itemID
        snapPulseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                if recentlySnappedID == itemID {
                    recentlySnappedID = nil
                }
            }
        }
    }

    private func performStitchAndSave(slots: [GridCoord: UUID], onSuccess: () -> Void) {
        guard let result = WorkbenchCombiRenderer.stitch(
            slots: slots,
            itemsByID: store.itemsByID,
            options: store.combiStitchOptions
        ) else {
            return
        }
        let copied = ClipboardWriter.writeImage(result.image, pointSize: result.logicalSize)
        store.append(
            image: result.image,
            logicalSize: result.logicalSize,
            scaleFactor: result.scaleFactor,
            isCombiResult: true
        )
        onSuccess()
        let msg = copied ? "拼图已保存至工作台并复制到剪贴板" : "拼图已保存至工作台"
        FeedbackToastHUD.shared.show(message: msg, symbol: "square.grid.2x2", onScreen: targetScreenFrame())
    }
}

// MARK: - Combi Mode 2: 2×2 / 2×3 / 3×2 / 3×3 Grid Template Workspace

private struct CombiGridTemplateWorkspaceView: View {
    @Bindable var store: WorkbenchStore
    let targetScreenFrame: () -> CGRect?

    @State private var cellFrames: [GridCoord: CGRect] = [:]
    @State private var draggingItemID: UUID?
    @State private var dragPointer: CGPoint = .zero
    @State private var hoveredDropCoord: GridCoord?
    @State private var hoveredTileID: UUID?

    private static let coordSpace = "combiGridSpace"
    private static let draggedPreviewSize = CGSize(width: 78, height: 78)

    var body: some View {
        let itemsMap = store.itemsByID
        let preset = store.combiGridPreset
        let validation = CombiLayoutValidator.validate(
            slots: store.gridTemplateSlots,
            maxRows: preset.rows,
            maxCols: preset.cols
        )
        let missingSet: Set<GridCoord> = {
            if case .notRectangular(_, _, let missing) = validation {
                return Set(missing)
            }
            return []
        }()
        let placedIDs = Set(store.gridTemplateSlots.values)

        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    GeometryReader { stageProxy in
                        let side = computeCellSide(for: stageProxy.size, rows: preset.rows, cols: preset.cols)
                        VStack(spacing: 6) {
                            ForEach(0..<preset.rows, id: \.self) { row in
                                HStack(spacing: 6) {
                                    ForEach(0..<preset.cols, id: \.self) { col in
                                        let coord = GridCoord(row: row, col: col)
                                        gridCellView(
                                            coord: coord,
                                            side: side,
                                            item: store.gridTemplateSlots[coord].flatMap { itemsMap[$0] },
                                            isMissingHint: missingSet.contains(coord),
                                            isDropHover: hoveredDropCoord == coord
                                        )
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(0.035))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("拖动下方工作台图片到上方 \(preset.title) 网格中（支持拼出任意 ≥2 张的实心矩形或完整宫格），单击缩略图可放大预览")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)

                        if store.items.isEmpty {
                            Text("工作台暂无图片，请先截屏或拖入本地图片后再进行拼图")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 12)
                        } else {
                            ScrollView(.horizontal, showsIndicators: true) {
                                HStack(spacing: 10) {
                                    ForEach(store.items) { item in
                                        trayTileView(item: item, isPlaced: placedIDs.contains(item.id))
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.bottom, 10)
                            }
                            .frame(height: 98)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let dragID = draggingItemID, let draggedItem = itemsMap[dragID] {
                    Image(nsImage: draggedItem.makeThumbnailNSImage())
                        .resizable()
                        .frame(width: Self.draggedPreviewSize.width, height: Self.draggedPreviewSize.height)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: hoveredDropCoord != nil ? 2.2 : 1.5)
                        )
                        .scaleEffect(hoveredDropCoord != nil ? 0.94 : 1.0)
                        .shadow(color: Color.black.opacity(0.24), radius: 10, x: 0, y: 4)
                        .position(dragPointer)
                        .animation(.spring(response: 0.2, dampingFraction: 0.8), value: hoveredDropCoord != nil)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: Self.coordSpace)
            .onPreferenceChange(GridCellFramesKey.self) { frames in
                cellFrames = frames
            }

            Divider()
            combiBottomBar(
                store: store,
                validation: validation,
                canReset: !store.gridTemplateSlots.isEmpty,
                saveTitle: "开始拼接并保存",
                onReset: {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                        store.gridTemplateSlots.removeAll()
                    }
                },
                onSave: {
                    performStitchAndSave(slots: store.gridTemplateSlots) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                            store.gridTemplateSlots.removeAll()
                        }
                    }
                }
            )
        }
    }

    private func computeCellSide(for stageSize: CGSize, rows: Int, cols: Int) -> CGFloat {
        let horizontalOverhead: CGFloat = 48 + CGFloat(max(0, cols - 1)) * 6
        let verticalOverhead: CGFloat = 44 + CGFloat(max(0, rows - 1)) * 6
        let maxW = floor((stageSize.width - horizontalOverhead) / CGFloat(max(1, cols)))
        let maxH = floor((stageSize.height - verticalOverhead) / CGFloat(max(1, rows)))
        return min(124, max(64, min(maxW, maxH)))
    }

    private func resolveDropTarget(at point: CGPoint) -> GridCoord? {
        CombiGridDropResolver.resolveDropCell(
            dragPoint: point,
            draggedPreviewSize: Self.draggedPreviewSize,
            cellFrames: cellFrames,
            validRows: store.combiGridPreset.rows,
            validCols: store.combiGridPreset.cols,
            toleranceMargin: 24.0
        )
    }

    private func gridCellView(
        coord: GridCoord,
        side: CGFloat,
        item: WorkbenchItem?,
        isMissingHint: Bool,
        isDropHover: Bool
    ) -> some View {
        let isHovered = item.map { hoveredTileID == $0.id } ?? false
        let spaceName = Self.coordSpace

        return ZStack {
            if let item {
                Image(nsImage: item.makeThumbnailNSImage())
                    .resizable()
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isDropHover ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: isDropHover ? 2.2 : 0.5)
                    )
                    .overlay(alignment: .topTrailing) {
                        if isHovered && draggingItemID == nil {
                            TileActionButton(symbol: "xmark", tooltip: "清空此格") {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                                    store.setGridSlot(coord, itemID: nil)
                                }
                            }
                            .padding(5)
                        }
                    }
                    .scaleEffect(isDropHover ? 1.03 : 1.0)
                    .opacity(draggingItemID == item.id ? 0.32 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isDropHover)
                    .onHover { hovering in
                        hoveredTileID = hovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .onTapGesture {
                        guard draggingItemID == nil else { return }
                        store.enlargedItemID = item.id
                    }
                    .gesture(
                        DragGesture(minimumDistance: 6, coordinateSpace: .named(spaceName))
                            .onChanged { value in
                                if draggingItemID == nil {
                                    draggingItemID = item.id
                                }
                                dragPointer = value.location
                                let nextHover = resolveDropTarget(at: value.location)
                                if nextHover != hoveredDropCoord {
                                    withAnimation(.spring(response: 0.2, dampingFraction: 0.8)) {
                                        hoveredDropCoord = nextHover
                                    }
                                }
                            }
                            .onEnded { value in
                                let dropCoord = resolveDropTarget(at: value.location)
                                draggingItemID = nil
                                hoveredDropCoord = nil
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
                                    if let dropCoord {
                                        store.setGridSlot(dropCoord, itemID: item.id)
                                    } else {
                                        store.setGridSlot(coord, itemID: nil)
                                    }
                                }
                            }
                    )
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isDropHover
                            ? Color.accentColor.opacity(0.18)
                            : (isMissingHint ? Color.orange.opacity(0.08) : Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isDropHover
                                    ? Color.accentColor
                                    : (isMissingHint ? Color.orange.opacity(0.85) : Color.primary.opacity(0.15)),
                                style: StrokeStyle(lineWidth: isDropHover ? 2.0 : (isMissingHint ? 1.5 : 0.75), dash: isDropHover || isMissingHint ? [5, 4] : [])
                            )
                    )
                    .overlay {
                        VStack(spacing: 3) {
                            Image(systemName: isDropHover ? "plus.circle.fill" : (isMissingHint ? "plus.square.dashed" : "photo.badge.plus"))
                                .font(.system(size: 16))
                            Text(isDropHover ? "松开添加" : (isMissingHint ? "需补齐" : "拖入此处"))
                                .font(.system(size: 10, weight: isDropHover ? .semibold : .regular))
                        }
                        .foregroundStyle(isDropHover ? Color.accentColor : (isMissingHint ? Color.orange : Color.secondary))
                    }
                    .frame(width: side, height: side)
                    .scaleEffect(isDropHover ? 1.03 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isDropHover)
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: GridCellFramesKey.self,
                    value: [coord: proxy.frame(in: .named(spaceName))]
                )
            }
        )
    }

    private func trayTileView(item: WorkbenchItem, isPlaced: Bool) -> some View {
        let isHovered = hoveredTileID == item.id
        let spaceName = Self.coordSpace

        return Image(nsImage: item.makeThumbnailNSImage())
            .resizable()
            .frame(width: 82, height: 82)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isPlaced ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: isPlaced ? 1.5 : 0.5)
            )
            .overlay(alignment: .bottomTrailing) {
                if isPlaced {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor, Color.white)
                        .padding(4)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isHovered && draggingItemID == nil {
                    TileActionButton(symbol: "xmark", tooltip: "从工作台移除") {
                        store.remove(id: item.id)
                    }
                    .padding(4)
                }
            }
            .opacity(draggingItemID == item.id ? 0.35 : 1.0)
            .onHover { hovering in
                hoveredTileID = hovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onTapGesture {
                guard draggingItemID == nil else { return }
                store.enlargedItemID = item.id
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        if draggingItemID == nil {
                            draggingItemID = item.id
                        }
                        dragPointer = value.location
                        let nextHover = resolveDropTarget(at: value.location)
                        if nextHover != hoveredDropCoord {
                            withAnimation(.spring(response: 0.2, dampingFraction: 0.8)) {
                                hoveredDropCoord = nextHover
                            }
                        }
                    }
                    .onEnded { value in
                        let dropCoord = resolveDropTarget(at: value.location)
                        draggingItemID = nil
                        hoveredDropCoord = nil
                        if let dropCoord {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
                                store.setGridSlot(dropCoord, itemID: item.id)
                            }
                        }
                    }
            )
    }

    private func performStitchAndSave(slots: [GridCoord: UUID], onSuccess: () -> Void) {
        guard let result = WorkbenchCombiRenderer.stitch(
            slots: slots,
            itemsByID: store.itemsByID,
            options: store.combiStitchOptions
        ) else {
            return
        }
        let copied = ClipboardWriter.writeImage(result.image, pointSize: result.logicalSize)
        store.append(
            image: result.image,
            logicalSize: result.logicalSize,
            scaleFactor: result.scaleFactor,
            isCombiResult: true
        )
        onSuccess()
        let msg = copied ? "拼图已保存至工作台并复制到剪贴板" : "拼图已保存至工作台"
        FeedbackToastHUD.shared.show(message: msg, symbol: "square.grid.2x2", onScreen: targetScreenFrame())
    }
}

// MARK: - Shared Restrained Components

@MainActor
@ViewBuilder
private func combiBottomBar(
    store: WorkbenchStore,
    validation: CombiValidationResult,
    canReset: Bool,
    saveTitle: String,
    onReset: @escaping @MainActor () -> Void,
    onSave: @escaping @MainActor () -> Void
) -> some View {
    HStack(spacing: 10) {
        Image(systemName: validation.isValid ? "checkmark.circle.fill" : "info.circle")
            .font(.system(size: 13))
            .foregroundStyle(validation.isValid ? Color.green : Color.secondary)

        Text(validation.statusMessage)
            .font(.system(size: 11.5))
            .foregroundStyle(validation.isValid ? Color.primary : Color.secondary)
            .lineLimit(1)
            .truncationMode(.tail)

        Spacer(minLength: 6)

        // Compact Combi output spacing & background selectors
        Picker("", selection: Binding(get: { store.combiSpacing }, set: { store.combiSpacing = $0 })) {
            ForEach(CombiSpacingPreset.allCases) { spacing in
                Text(spacing.title).tag(spacing)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 118)
        .help("拼接间隙")

        Picker("", selection: Binding(get: { store.combiBackground }, set: { store.combiBackground = $0 })) {
            ForEach(CombiBackgroundPreset.allCases) { bg in
                Text(bg.title).tag(bg)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 118)
        .help("留白/间隙衬底颜色")

        if canReset {
            UniformIconButton(
                symbol: "arrow.counterclockwise",
                tooltipTitle: "重置当前拼图",
                tooltipDetail: "清空当前拼图画布重新选择"
            ) {
                onReset()
            }
        }

        UniformIconButton(
            symbol: "checkmark",
            tooltipTitle: saveTitle,
            tooltipDetail: validation.isValid ? "同时保存到工作台与系统剪贴板" : validation.statusMessage,
            isDisabled: !validation.isValid,
            tone: .accentProminent
        ) {
            onSave()
        }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .background(.regularMaterial)
}

@ViewBuilder
private func emptyStateView(symbol: String, title: String, subtitle: String) -> some View {
    VStack(spacing: 10) {
        Image(systemName: symbol)
            .font(.system(size: 32, weight: .light))
            .foregroundStyle(.secondary)
        Text(title)
            .font(.system(size: 14, weight: .semibold))
        Text(subtitle)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
}

private struct TileActionButton: View {
    let symbol: String
    let tooltip: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button {
            FloatingHoverTooltipManager.shared.hide()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.black.opacity(isHovered ? 0.84 : 0.66), in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.6), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .overlay(
            AlwaysActiveHoverDetector(tooltipTitle: tooltip) { hovering in
                isHovered = hovering
            }
        )
    }
}
