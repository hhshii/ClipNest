import ClipNestCore
import PhotosUI
import SwiftUI

struct ContentView: View {
    private struct TileGeometryID: Hashable {
        let itemID: UUID
        let category: ClipFilterCategory
        let deviceFilter: IOSDeviceFilter
        let isRegular: Bool
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel = IOSClipViewModel()
    @State private var showingSettings = false
    @State private var showingPhotoPicker = false
    @State private var showingArchive = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var searchTask: Task<Void, Never>?

    // Compact inline search state
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFocused: Bool

    // Regular (iPad) split state
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    // Shared namespace so tapping a grid tile smoothly glides it into position #1
    @Namespace private var tileReorderNamespace

    private var visibleHomeItems: [ClipItem] {
        viewModel.cachedVisibleHomeItems
    }

    private var hiddenArchiveCount: Int {
        viewModel.cachedHiddenArchiveCount
    }

    private var showsCategoryBar: Bool {
        viewModel.items.count > 1 || viewModel.selectedCategory != .all
    }

    private var showsDeviceFilterStrip: Bool {
        viewModel.knownDevices.count > 1 || viewModel.selectedDeviceFilter != .all
    }

    private var currentLocalHighlightedItemID: ClipItem.ID? {
        if let hash = viewModel.currentLocalPasteboardHash {
            return visibleHomeItems.first(where: { $0.contentHash == hash })?.id
        }
        guard viewModel.selectedCategory == .all,
              viewModel.selectedDeviceFilter == .all,
              viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let newest = visibleHomeItems.first,
              viewModel.isLocalOrigin(newest) else {
            return nil
        }
        return newest.id
    }

    private var homeSections: [ClipTimeSection] {
        viewModel.cachedHomeSections
    }

    private var gridReorderAnimation: Animation {
        ClipMotion.adaptive(ClipMotion.reorder, reduceMotion: reduceMotion)
    }

    private var fluidAnimation: Animation {
        ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)
    }

    private var emptyStateID: String {
        if !viewModel.searchText.isEmpty {
            return "search"
        }
        if viewModel.selectedDeviceFilter != .all {
            return "device-\(viewModel.selectedDeviceFilter.id)-\(viewModel.selectedCategory.rawValue)"
        }
        if viewModel.selectedCategory != .all {
            return "category-\(viewModel.selectedCategory.rawValue)"
        }
        return "all"
    }

    var body: some View {
        let expiration = viewModel.nextExpiration
        ZStack {
            Group {
                if horizontalSizeClass == .regular {
                    regularBentoWorkspace
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.985))
                } else {
                    compactBentoWorkspace
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.985))
                }
            }
            .animation(fluidAnimation, value: horizontalSizeClass)

            if let target = viewModel.previewTarget, target.item.canUseContent() {
                MediaPreviewOverlay(
                    target: target,
                    placeholderThumbnail: viewModel.cachedThumbnail(for: target.item),
                    onCopyImage: {
                        viewModel.copy(target.item, showBannerToast: false)
                    },
                    onDismiss: {
                        viewModel.previewTarget = nil
                    }
                )
                .zIndex(100)
            }
        }
        .task {
            await viewModel.startIfNeeded()
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $pickedPhotos,
            maxSelectionCount: 5,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: pickedPhotos) { _, newItems in
            guard !newItems.isEmpty else { return }
            let batch = newItems
            pickedPhotos = []
            viewModel.handlePickedPhotoItems(batch)
        }
        .onChange(of: scenePhase) { _, newPhase in
            viewModel.handleScenePhaseChange(to: newPhase)
        }
        .onChange(of: viewModel.searchText) { _, query in
            searchTask?.cancel()
            searchTask = Task { await viewModel.reload(forSearch: query) }
        }
        .onDisappear {
            searchTask?.cancel()
        }
        .sensoryFeedback(.success, trigger: viewModel.successFeedbackCount)
        .sensoryFeedback(.selection, trigger: viewModel.selectionFeedbackCount)
        .sensoryFeedback(.warning, trigger: viewModel.warningFeedbackCount)
        .sheet(item: $viewModel.bigBangItem) { item in
            TextBigBangSheet(item: item) { selectedText, isFullCopy in
                viewModel.copyBigBangText(selectedText, from: item, isFullCopy: isFullCopy)
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showingSettings) {
            IOSSyncSettingsSheet(
                initialPreferences: viewModel.syncPreferences,
                runtimeStatus: viewModel.runtimeStatus,
                iCloudDiagnostics: viewModel.iCloudDiagnostics,
                roomFingerprint: viewModel.roomFingerprint,
                pairingURI: viewModel.makePairingURI(),
                onCopyFingerprint: { viewModel.copyRoomFingerprint() },
                onCopyDiagnostics: { viewModel.copyICloudDiagnostics() },
                onCopyKey: { viewModel.copySyncKeyToPasteboard() },
                onImportKey: { text in viewModel.importSyncKey(from: text) },
                onScanPairingURI: { uri in viewModel.importPairingURI(uri) },
                onApplyPassphrase: { phrase in await viewModel.applyPassphrase(phrase) },
                onOpenAppSettings: { viewModel.openAppSettings() },
                onRunICloudCleanupNow: { policy in
                    await viewModel.runICloudCleanupNow(policy: policy)
                },
                onSave: { updated in
                    viewModel.applySyncPreferences(updated)
                }
            )
            .onAppear {
                viewModel.reconcileICloudSettingsFromCloud()
            }
        }
        .task(id: expiration) {
            guard let expiration else { return }
            while expiration > .now, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow), tolerance: .zero)
            }
            guard !Task.isCancelled else { return }
            viewModel.discardExpiredContent()
        }
    }

    // MARK: - iPhone / Compact Uniform Widget Bento Workspace

    private var compactBentoWorkspace: some View {
        let twoColumns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
        ]

        return NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if viewModel.keyMismatchWarning {
                        keyMismatchCard
                            .padding(.horizontal, 16)
                            .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                    }

                    // Full-width 5-category capsule strip
                    if showsCategoryBar {
                        CategoryFilterBar(
                            selectedCategory: viewModel.selectedCategory,
                            countProvider: { viewModel.count(for: $0) },
                            onSelect: { viewModel.selectCategory($0) }
                        )
                        .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                    }

                    // Horizontal scrollable device origin filter strip when multiple devices exist
                    if showsDeviceFilterStrip {
                        DeviceFilterStrip(
                            selectedFilter: viewModel.selectedDeviceFilter,
                            localDeviceName: viewModel.localDeviceName,
                            totalCount: viewModel.totalDeviceItemCount,
                            localCount: viewModel.localDeviceItemCount,
                            remoteDevices: viewModel.remoteDevices,
                            onSelect: { viewModel.selectDeviceFilter($0) }
                        )
                        .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                    }

                    if visibleHomeItems.isEmpty {
                        if viewModel.hasLoadedOnce {
                            emptyStateView
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 16)
                                .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                        }
                    } else {
                        let currentItemID = currentLocalHighlightedItemID
                        ForEach(homeSections) { section in
                            VStack(alignment: .leading, spacing: 10) {
                                timeSectionHeader(title: section.bucket.rawValue, count: section.items.count)
                                    .padding(.horizontal, 20)
                                    .padding(.top, 4)

                                LazyVGrid(columns: twoColumns, spacing: 12) {
                                    ForEach(section.items) { item in
                                        widgetTile(
                                            for: item,
                                            isCurrent: item.id == currentItemID,
                                            isRegular: false
                                        )
                                        .transition(ClipTransition.card(reduceMotion: reduceMotion))
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .top))
                        }

                        if hiddenArchiveCount > 0 {
                            seeMoreButton
                                .padding(.horizontal, 16)
                                .padding(.top, 6)
                                .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 22)
                .animation(gridReorderAnimation, value: viewModel.visibleHomeItemIDs)
                .animation(fluidAnimation, value: viewModel.keyMismatchWarning)
                .animation(fluidAnimation, value: showsCategoryBar)
                .animation(fluidAnimation, value: showsDeviceFilterStrip)
                .animation(fluidAnimation, value: visibleHomeItems.isEmpty)
                .animation(fluidAnimation, value: hiddenArchiveCount > 0)
            }
            .background(Color(.systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await viewModel.refresh()
            }
            .toolbar(.hidden, for: .navigationBar)
            .adaptiveTopGlassBar {
                compactHeaderBar
            }
            .adaptiveBottomGlassBar {
                unifiedDock
            }
            .navigationDestination(isPresented: $showingArchive) {
                ClipArchiveView(
                    items: viewModel.cachedFilteredItems,
                    localDeviceID: viewModel.localDeviceID,
                    currentLocalPasteboardHash: viewModel.currentLocalPasteboardHash,
                    copyFeedback: viewModel.copyFeedback,
                    previewingItemID: viewModel.previewTarget?.item.id,
                    thumbnailSlotProvider: { thumbnailSlotIfNeeded(for: $0) },
                    onTap: { viewModel.handleTap(on: $0) },
                    onPreviewMedia: { item, frame in viewModel.openMediaPreview(item, sourceFrame: frame) },
                    onCleanCopyURL: { viewModel.copy($0, cleanURL: true, showBannerToast: false) },
                    onBigBang: { viewModel.openBigBang(for: $0) },
                    onTogglePin: { viewModel.togglePin($0) },
                    onDelete: { viewModel.delete($0) }
                )
            }
        }
    }

    /// Single-row bold brand header: "剪存" + live sync status pill on the left,
    /// Liquid Glass Search + Settings circular buttons on the right.
    private var compactHeaderBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Text("剪存")
                        .font(.title2.bold())
                        .foregroundStyle(.primary)

                    SyncChannelIconBar(
                        lanEnabled: viewModel.syncPreferences.lanEnabled,
                        lanPreferPeerToPeer: viewModel.syncPreferences.lanPreferPeerToPeer,
                        relayEnabled: viewModel.syncPreferences.relayEnabled,
                        relayURL: viewModel.syncPreferences.relayURL,
                        cloudKitEnabled: viewModel.syncPreferences.cloudKitEnabled,
                        runtimeStatus: viewModel.runtimeStatus,
                        iCloudDiagnostics: viewModel.iCloudDiagnostics,
                        style: .compactHeader
                    )
                }

                Spacer(minLength: 6)

                topBarGlassControls
            }

            if isSearchExpanded {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField("搜索内容、链接或设备", text: $viewModel.searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($isSearchFocused)

                    if !viewModel.searchText.isEmpty {
                        Button {
                            withAnimation(fluidAnimation) {
                                viewModel.searchText = ""
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .background(Color(.tertiarySystemFill), in: Circle())
                        }
                        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.86))
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                        .accessibilityLabel("清除搜索内容")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: ClipMetrics.minTouchTarget)
                .adaptiveGlassCapsule()
                .animation(
                    ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                    value: viewModel.searchText.isEmpty
                )
                .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
        .animation(fluidAnimation, value: isSearchExpanded)
    }

    private var topBarGlassControls: some View {
        AdaptiveGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(fluidAnimation) {
                        if isSearchExpanded {
                            viewModel.searchText = ""
                            isSearchFocused = false
                            isSearchExpanded = false
                        } else {
                            isSearchExpanded = true
                            isSearchFocused = true
                        }
                    }
                } label: {
                    Image(systemName: isSearchExpanded ? "xmark" : "magnifyingglass")
                        .font(.body.weight(.medium))
                        .foregroundStyle(isSearchExpanded ? Color.accentColor : .primary)
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .symbolEffectsRemoved(reduceMotion)
                        .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
                        .contentShape(Circle())
                        .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: isSearchExpanded)
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
                .adaptiveGlassCircle(interactive: true)
                .accessibilityLabel(isSearchExpanded ? "关闭搜索" : "搜索剪贴板")

                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
                .adaptiveGlassCircle(interactive: true)
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityLabel("设置")
                .accessibilityValue(viewModel.liveStatusTitle)
            }
        }
    }

    // MARK: - iPad / Regular Clean 2-Column Widget Bento Workspace

    private var regularBentoWorkspace: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            IPadSidebarView(
                selectedCategory: Binding(
                    get: { viewModel.selectedCategory },
                    set: { viewModel.selectCategory($0) }
                ),
                countProvider: { viewModel.count(for: $0) },
                selectedDeviceFilter: Binding(
                    get: { viewModel.selectedDeviceFilter },
                    set: { viewModel.selectDeviceFilter($0) }
                ),
                knownDevices: viewModel.knownDevices,
                localDeviceID: viewModel.localDeviceID,
                localDeviceName: viewModel.localDeviceName,
                totalItemCount: viewModel.totalDeviceItemCount,
                localItemCount: viewModel.localDeviceItemCount,
                syncPreferences: viewModel.syncPreferences,
                runtimeStatus: viewModel.runtimeStatus,
                iCloudDiagnostics: viewModel.iCloudDiagnostics,
                isAnyChannelConnected: viewModel.isAnySyncChannelConnected,
                liveStatusTitle: viewModel.liveStatusTitle,
                roomFingerprint: viewModel.roomFingerprint,
                keyMismatchWarning: viewModel.keyMismatchWarning,
                onCopyFingerprint: { viewModel.copyRoomFingerprint() },
                onOpenSettings: { showingSettings = true }
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            NavigationStack {
                regularWidgetGridCanvas
                    .navigationDestination(isPresented: $showingArchive) {
                        ClipArchiveView(
                            items: viewModel.cachedFilteredItems,
                            localDeviceID: viewModel.localDeviceID,
                            currentLocalPasteboardHash: viewModel.currentLocalPasteboardHash,
                            copyFeedback: viewModel.copyFeedback,
                            previewingItemID: viewModel.previewTarget?.item.id,
                            thumbnailSlotProvider: { thumbnailSlotIfNeeded(for: $0) },
                            onTap: { viewModel.handleTap(on: $0) },
                            onPreviewMedia: { item, frame in viewModel.openMediaPreview(item, sourceFrame: frame) },
                            onCleanCopyURL: { viewModel.copy($0, cleanURL: true, showBannerToast: false) },
                            onBigBang: { viewModel.openBigBang(for: $0) },
                            onTogglePin: { viewModel.togglePin($0) },
                            onDelete: { viewModel.delete($0) }
                        )
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var regularWidgetGridCanvas: some View {
        let adaptiveColumns = [
            GridItem(.adaptive(minimum: 185, maximum: 250), spacing: 14),
        ]

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if viewModel.keyMismatchWarning {
                    keyMismatchCard
                        .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                }

                if visibleHomeItems.isEmpty {
                    if viewModel.hasLoadedOnce {
                        emptyStateView
                            .frame(maxWidth: .infinity)
                            .padding(.top, 36)
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    }
                } else {
                    let currentItemID = currentLocalHighlightedItemID
                    ForEach(homeSections) { section in
                        VStack(alignment: .leading, spacing: 12) {
                            timeSectionHeader(title: section.bucket.rawValue, count: section.items.count)
                                .padding(.horizontal, 4)

                            LazyVGrid(columns: adaptiveColumns, spacing: 14) {
                                ForEach(section.items) { item in
                                    widgetTile(
                                        for: item,
                                        isCurrent: item.id == currentItemID,
                                        isRegular: true
                                    )
                                    .transition(ClipTransition.card(reduceMotion: reduceMotion))
                                }
                            }
                        }
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .top))
                    }

                    if hiddenArchiveCount > 0 {
                        seeMoreButton
                            .padding(.top, 6)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .animation(gridReorderAnimation, value: viewModel.visibleHomeItemIDs)
            .animation(fluidAnimation, value: viewModel.keyMismatchWarning)
            .animation(fluidAnimation, value: visibleHomeItems.isEmpty)
            .animation(fluidAnimation, value: hiddenArchiveCount > 0)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable {
            await viewModel.refresh()
        }
        .navigationTitle(sectionHeaderTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $viewModel.searchText,
            placement: .toolbar,
            prompt: "搜索内容、链接或设备"
        )
        .adaptiveBottomGlassBar {
            unifiedDock
        }
    }

    // MARK: - Shared Tile Builder, Dock, Sections & Archive Button

    private func thumbnailSlotIfNeeded(for item: ClipItem) -> ThumbnailSlot? {
        guard item.kind == .image || item.kind == .video else { return nil }
        return viewModel.thumbnailSlot(for: item)
    }

    @ViewBuilder
    private func widgetTile(for item: ClipItem, isCurrent: Bool, isRegular: Bool) -> some View {
        let activeFeedback = viewModel.copyFeedback?.itemID == item.id ? viewModel.copyFeedback : nil
        let isPreviewing = viewModel.previewTarget?.item.id == item.id

        let baseTile = ObservedBentoWidgetTile(
            item: item,
            thumbnailSlot: thumbnailSlotIfNeeded(for: item),
            isCurrent: isCurrent,
            isLocalOrigin: viewModel.isLocalOrigin(item),
            isBeingPreviewed: isPreviewing,
            activeCopyFeedback: activeFeedback,
            onTap: { viewModel.handleTap(on: item) },
            onPreviewMedia: { frame in viewModel.openMediaPreview(item, sourceFrame: frame) },
            onCleanCopyURL: { viewModel.copy(item, cleanURL: true, showBannerToast: false) },
            onBigBang: { viewModel.openBigBang(for: item) }
        )
        .contextMenu {
            rowContextMenu(for: item)
        }

        if reduceMotion {
            baseTile
        } else {
            baseTile
                .matchedGeometryEffect(
                    id: TileGeometryID(
                        itemID: item.id,
                        category: viewModel.selectedCategory,
                        deviceFilter: viewModel.selectedDeviceFilter,
                        isRegular: isRegular
                    ),
                    in: tileReorderNamespace
                )
        }
    }

    private var unifiedDock: some View {
        LiquidGlassDock(
            toast: viewModel.toast,
            isPulling: viewModel.isPulling,
            isPushing: viewModel.isUploadingMedia,
            onPull: { viewModel.pullLatestFromDevices() },
            onPushClipboard: { viewModel.pushCurrentPasteboard() },
            onPickMedia: { showingPhotoPicker = true }
        )
    }

    private var seeMoreButton: some View {
        Button {
            showingArchive = true
        } label: {
            HStack(spacing: 8) {
                Text("查看更多")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("还有 \(hiddenArchiveCount) 条更早记录")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(fluidAnimation, value: hiddenArchiveCount)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 52)
            .clipCardSurface(cornerRadius: 18)
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985))
    }

    private func timeSectionHeader(title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count) 条")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .contentTransition(.numericText())
                .animation(fluidAnimation, value: count)
        }
    }

    private var keyMismatchCard: some View {
        Button {
            showingSettings = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                Text("其他设备密钥不一致，点此统一口令或密钥")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .clipCardSurface(cornerRadius: 18, accentTint: .orange)
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985))
    }

    @ViewBuilder
    private func rowContextMenu(for item: ClipItem) -> some View {
        if item.kind != .video {
            Button {
                viewModel.copy(item, showBannerToast: false)
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }

        if item.kind == .url {
            Button {
                viewModel.copy(item, cleanURL: true, showBannerToast: false)
            } label: {
                Label("去追踪参数复制", systemImage: "sparkles")
            }
        }

        if item.kind != .image && item.kind != .video,
           let text = item.text,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                viewModel.openBigBang(for: item)
            } label: {
                Label(
                    item.kind == .url ? "拆解链接选取" : "分词选取",
                    systemImage: "scissors"
                )
            }
        }

        if item.kind == .image || item.kind == .video {
            Button {
                viewModel.openMediaPreview(item)
            } label: {
                Label(
                    item.kind == .video ? "播放视频" : "预览大图",
                    systemImage: item.kind == .video ? "play.fill" : "eye"
                )
            }
        }

        Button {
            viewModel.togglePin(item)
        } label: {
            Label(item.isPinned ? "取消收藏" : "置顶收藏", systemImage: item.isPinned ? "pin.slash" : "pin")
        }

        Divider()

        Button(role: .destructive) {
            viewModel.delete(item)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var sectionHeaderTitle: String {
        let categoryTitle: String
        switch viewModel.selectedCategory {
        case .all: categoryTitle = "全部记录"
        case .pinned: categoryTitle = "置顶收藏"
        case .text: categoryTitle = "文本"
        case .link: categoryTitle = "链接"
        case .media: categoryTitle = "图片与视频"
        }
        switch viewModel.selectedDeviceFilter {
        case .all:
            return categoryTitle
        case .local:
            return viewModel.selectedCategory == .all ? "本机" : "本机 · \(categoryTitle)"
        case .device(_, let name):
            return viewModel.selectedCategory == .all ? name : "\(name) · \(categoryTitle)"
        }
    }

    private var emptyStateView: some View {
        ZStack {
            Group {
                if !viewModel.searchText.isEmpty {
                    ContentUnavailableView(
                        "无匹配记录",
                        systemImage: "magnifyingglass",
                        description: Text("没有找到包含「\(viewModel.searchText)」的剪贴板内容。")
                    )
                } else if viewModel.selectedDeviceFilter != .all {
                    ContentUnavailableView {
                        Label(
                            "暂无来自「\(viewModel.selectedDeviceFilter.displayName)」的记录",
                            systemImage: viewModel.selectedDeviceFilter == .local
                                ? ClipFormatting.deviceSymbol(for: viewModel.localDeviceName)
                                : ClipFormatting.deviceSymbol(for: viewModel.selectedDeviceFilter.displayName)
                        )
                    } description: {
                        Text("当前筛选条件下没有内容，可切回全部设备查看。")
                    } actions: {
                        Button("查看全部设备") {
                            viewModel.selectDeviceFilter(.all)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if viewModel.selectedCategory != .all {
                    ContentUnavailableView(
                        "暂无\(viewModel.selectedCategory.rawValue)记录",
                        systemImage: viewModel.selectedCategory.systemImage,
                        description: Text("切换分类或从其他设备复制内容后会显示在这里。")
                    )
                } else {
                    ContentUnavailableView(
                        "剪贴板为空",
                        systemImage: "doc.on.clipboard",
                        description: Text("在 Mac 或其他设备复制内容后会自动出现在这里，也可以点击底部「推送」或「拉取」。")
                    )
                }
            }
            .id(emptyStateID)
            .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
        }
        .padding(.vertical, 32)
        .animation(fluidAnimation, value: emptyStateID)
    }
}

// MARK: - Isolated Per-Tile Thumbnail Observer

/// Narrow leaf wrapper that observes ONLY a single item's `ThumbnailSlot` so decoding one
/// thumbnail never invalidates sibling tiles or `ContentView.body`.
private struct ObservedBentoWidgetTile: View {
    let item: ClipItem
    let thumbnailSlot: ThumbnailSlot?
    var isCurrent: Bool = false
    var isLocalOrigin: Bool = false
    var isBeingPreviewed: Bool = false
    let activeCopyFeedback: ClipCopyFeedback?
    let onTap: () -> Void
    let onPreviewMedia: (CGRect?) -> Void
    let onCleanCopyURL: () -> Void
    let onBigBang: () -> Void

    var body: some View {
        BentoWidgetTile(
            item: item,
            previewImage: thumbnailSlot?.image,
            isCurrent: isCurrent,
            isLocalOrigin: isLocalOrigin,
            isBeingPreviewed: isBeingPreviewed,
            activeCopyFeedback: activeCopyFeedback,
            onTap: onTap,
            onPreviewMedia: onPreviewMedia,
            onCleanCopyURL: onCleanCopyURL,
            onBigBang: onBigBang
        )
    }
}

// MARK: - Full History Archive Page ("查看更多")

private struct ClipArchiveView: View {
    let items: [ClipItem]
    let localDeviceID: String
    let currentLocalPasteboardHash: String?
    let copyFeedback: ClipCopyFeedback?
    let previewingItemID: UUID?
    let thumbnailSlotProvider: (ClipItem) -> ThumbnailSlot?
    let onTap: (ClipItem) -> Void
    let onPreviewMedia: (ClipItem, CGRect?) -> Void
    let onCleanCopyURL: (ClipItem) -> Void
    let onBigBang: (ClipItem) -> Void
    let onTogglePin: (ClipItem) -> Void
    let onDelete: (ClipItem) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var archiveReorderNamespace
    @State private var query = ""

    private var filtered: [ClipItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return items }
        return items.filter { item in
            (item.text?.lowercased().contains(trimmed) ?? false)
                || item.originDeviceName.lowercased().contains(trimmed)
                || (item.mediaFileName?.lowercased().contains(trimmed) ?? false)
        }
    }

    var body: some View {
        let columns: [GridItem] = horizontalSizeClass == .regular
            ? [GridItem(.adaptive(minimum: 185, maximum: 250), spacing: 14)]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        let currentFiltered = filtered
        let currentIDs = currentFiltered.map(\.id)
        let currentSections = ClipTimeSection.group(currentFiltered)
        let fluid = ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)
        let reorder = ClipMotion.adaptive(ClipMotion.reorder, reduceMotion: reduceMotion)
        let emptyKey = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "empty" : "search"

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if currentFiltered.isEmpty {
                    ZStack {
                        Group {
                            if emptyKey == "search" {
                                ContentUnavailableView.search(text: query)
                            } else {
                                ContentUnavailableView(
                                    "暂无历史记录",
                                    systemImage: "clock.arrow.circlepath",
                                    description: Text("复制或同步的内容会显示在这里。")
                                )
                            }
                        }
                        .id(emptyKey)
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    }
                    .padding(.top, 48)
                    .animation(fluid, value: emptyKey)
                    .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                } else {
                    ForEach(currentSections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(section.bucket.rawValue)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(section.items.count) 条")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .contentTransition(.numericText())
                                    .animation(fluid, value: section.items.count)
                            }
                            .padding(.horizontal, 4)

                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(section.items) { item in
                                    archiveTile(for: item)
                                        .transition(ClipTransition.card(reduceMotion: reduceMotion))
                                }
                            }
                        }
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .top))
                    }
                }
            }
            .padding(.horizontal, horizontalSizeClass == .regular ? 24 : 16)
            .padding(.vertical, 14)
            .animation(reorder, value: currentIDs)
            .animation(fluid, value: currentFiltered.isEmpty)
            .animation(fluid, value: horizontalSizeClass)
        }
        .background(Color(.systemGroupedBackground))
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("全部历史（\(items.count)）")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "在全部历史中搜索")
    }

    @ViewBuilder
    private func archiveTile(for item: ClipItem) -> some View {
        let isCurrent = currentLocalPasteboardHash.map { item.contentHash == $0 } ?? false
        let tile = ObservedBentoWidgetTile(
            item: item,
            thumbnailSlot: thumbnailSlotProvider(item),
            isCurrent: isCurrent,
            isLocalOrigin: item.originDeviceID == localDeviceID,
            isBeingPreviewed: previewingItemID == item.id,
            activeCopyFeedback: copyFeedback?.itemID == item.id ? copyFeedback : nil,
            onTap: { onTap(item) },
            onPreviewMedia: { frame in onPreviewMedia(item, frame) },
            onCleanCopyURL: { onCleanCopyURL(item) },
            onBigBang: { onBigBang(item) }
        )
        .contextMenu {
            if item.kind != .video {
                Button { onTap(item) } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
            }
            if item.kind == .url {
                Button { onCleanCopyURL(item) } label: {
                    Label("去追踪参数复制", systemImage: "sparkles")
                }
            }
            if item.kind != .image && item.kind != .video,
               let text = item.text,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { onBigBang(item) } label: {
                    Label(item.kind == .url ? "拆解链接选取" : "分词选取", systemImage: "scissors")
                }
            }
            if item.kind == .image || item.kind == .video {
                Button { onPreviewMedia(item, nil) } label: {
                    Label(item.kind == .video ? "播放视频" : "预览大图", systemImage: item.kind == .video ? "play.fill" : "eye")
                }
            }
            Button { onTogglePin(item) } label: {
                Label(item.isPinned ? "取消收藏" : "置顶收藏", systemImage: item.isPinned ? "pin.slash" : "pin")
            }
            Divider()
            Button(role: .destructive) { onDelete(item) } label: {
                Label("删除", systemImage: "trash")
            }
        }

        if reduceMotion {
            tile
        } else {
            tile
                .matchedGeometryEffect(id: item.id, in: archiveReorderNamespace)
        }
    }
}
