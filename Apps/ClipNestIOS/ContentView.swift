import ClipNestCore
import PhotosUI
import SwiftUI

private func bentoGridColumns(isRegular: Bool) -> [GridItem] {
    isRegular ? [GridItem(.adaptive(minimum: 185, maximum: 250), spacing: 14)]
        : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
}

private struct ClipTileActions {
    let thumbnailSlot: (ClipItem) -> ThumbnailSlot?
    let onTap: (ClipItem) -> Void, onCopy: (ClipItem) -> Void
    let onPreviewMedia: (ClipItem, CGRect?) -> Void, onCleanCopyURL: (ClipItem) -> Void
    let onBigBang: (ClipItem) -> Void, onTogglePin: (ClipItem) -> Void, onDelete: (ClipItem) -> Void
}

struct ContentView: View {
    private struct TileGeometryID: Hashable {
        let itemID: UUID, category: ClipFilterCategory, deviceFilter: IOSDeviceFilter, isRegular: Bool
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel = IOSClipViewModel()
    private enum SettingsRoute: String, Identifiable {
        case settings, handoff
        var id: String { rawValue }
    }

    @State private var settingsRoute: SettingsRoute?
    @State private var showingPhotoPicker = false
    @State private var showingArchive = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFocused: Bool
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Namespace private var tileReorderNamespace

    private var visibleHomeItems: [ClipItem] { viewModel.cachedVisibleHomeItems }
    private var hiddenArchiveCount: Int { viewModel.cachedHiddenArchiveCount }
    private var showsCategoryBar: Bool { viewModel.items.count > 1 || viewModel.selectedCategory != .all }
    private var showsDeviceFilterStrip: Bool { viewModel.knownDevices.count > 1 || viewModel.selectedDeviceFilter != .all }
    private var fluid: Animation { ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion) }

    private var tileActions: ClipTileActions {
        ClipTileActions(
            thumbnailSlot: { ($0.kind == .image || $0.kind == .video) ? viewModel.thumbnailSlot(for: $0) : nil },
            onTap: { viewModel.handleTap(on: $0) }, onCopy: { viewModel.copy($0, showBannerToast: false) },
            onPreviewMedia: { viewModel.openMediaPreview($0, sourceFrame: $1) },
            onCleanCopyURL: { viewModel.copy($0, cleanURL: true, showBannerToast: false) },
            onBigBang: { viewModel.openBigBang(for: $0) }, onTogglePin: { viewModel.togglePin($0) }, onDelete: { viewModel.delete($0) }
        )
    }

    private var currentLocalHighlightedItemID: ClipItem.ID? {
        if let hash = viewModel.currentLocalPasteboardHash { return visibleHomeItems.first(where: { $0.contentHash == hash })?.id }
        guard viewModel.selectedCategory == .all, viewModel.selectedDeviceFilter == .all,
              viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let newest = visibleHomeItems.first, viewModel.isLocalOrigin(newest) else { return nil }
        return newest.id
    }

    private var emptyStateID: String {
        if !viewModel.searchText.isEmpty { return "search" }
        if viewModel.selectedDeviceFilter != .all { return "device-\(viewModel.selectedDeviceFilter.id)-\(viewModel.selectedCategory.rawValue)" }
        return viewModel.selectedCategory != .all ? "category-\(viewModel.selectedCategory.rawValue)" : "all"
    }

    var body: some View {
        let expiration = viewModel.nextExpiration
        ZStack {
            Group { if horizontalSizeClass == .regular { regularBentoWorkspace } else { compactBentoWorkspace } }
                .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.985))
                .clipAnim(ClipMotion.fluid, reduceMotion, value: horizontalSizeClass)

            if let target = viewModel.previewTarget, target.item.canUseContent() {
                MediaPreviewOverlay(
                    target: target, placeholderThumbnail: viewModel.cachedThumbnail(for: target.item),
                    onCopyImage: { viewModel.copy(target.item, showBannerToast: false) }, onDismiss: { viewModel.previewTarget = nil }
                ).zIndex(100)
            }
        }
        .task { await viewModel.startIfNeeded() }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $pickedPhotos, maxSelectionCount: 5, matching: .any(of: [.images, .videos]))
        .onChange(of: pickedPhotos) { _, newItems in guard !newItems.isEmpty else { return }; pickedPhotos = []; viewModel.handlePickedPhotoItems(newItems) }
        .onChange(of: scenePhase) { _, newPhase in viewModel.handleScenePhaseChange(to: newPhase) }
        .onChange(of: viewModel.searchText) { _, query in searchTask?.cancel(); searchTask = Task { await viewModel.reload(forSearch: query) } }
        .onDisappear { searchTask?.cancel() }
        .sensoryFeedback(.success, trigger: viewModel.successFeedbackCount)
        .sensoryFeedback(.selection, trigger: viewModel.selectionFeedbackCount)
        .sensoryFeedback(.warning, trigger: viewModel.warningFeedbackCount)
        .sheet(item: $viewModel.bigBangItem) { item in
            TextBigBangSheet(item: item) { viewModel.copyBigBangText($0, from: item, isFullCopy: $1) }
                .presentationDetents([.large]).presentationDragIndicator(.visible).presentationCornerRadius(28)
        }
        .sheet(item: $settingsRoute) { route in
            IOSSyncSettingsSheet(
                showHandoffImmediately: route == .handoff,
                initialPreferences: viewModel.syncPreferences, runtimeStatus: viewModel.runtimeStatus,
                iCloudDiagnostics: viewModel.iCloudDiagnostics, roomFingerprint: viewModel.roomFingerprint, pairingURI: viewModel.makePairingURI(),
                onCopyFingerprint: { viewModel.copyRoomFingerprint() }, onCopyDiagnostics: { viewModel.copyICloudDiagnostics() },
                onCopyKey: { viewModel.copySyncKeyToPasteboard() }, onImportKey: { viewModel.importSyncKey(from: $0) },
                onScanPairingURI: { viewModel.importPairingURI($0) }, onApplyPassphrase: { await viewModel.applyPassphrase($0) },
                onOpenAppSettings: { viewModel.openAppSettings() }, onRunICloudCleanupNow: { await viewModel.runICloudCleanupNow(policy: $0) },
                onSave: { viewModel.applySyncPreferences($0) }
            ).onAppear { viewModel.reconcileICloudSettingsFromCloud() }
        }
        .task(id: expiration) {
            guard let expiration else { return }
            while expiration > .now, !Task.isCancelled { try? await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow), tolerance: .zero) }
            if !Task.isCancelled { viewModel.discardExpiredContent() }
        }
    }

    private var compactBentoWorkspace: some View {
        NavigationStack {
            bentoScrollCanvas(isRegular: false) {
                if showsCategoryBar {
                    CategoryFilterBar(selectedCategory: viewModel.selectedCategory, countProvider: { viewModel.count(for: $0) }, onSelect: { viewModel.selectCategory($0) })
                        .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                }
                if showsDeviceFilterStrip {
                    DeviceFilterStrip(
                        selectedFilter: viewModel.selectedDeviceFilter, localDeviceName: viewModel.localDeviceName,
                        totalCount: viewModel.totalDeviceItemCount, localCount: viewModel.localDeviceItemCount,
                        remoteDevices: viewModel.remoteDevices, onSelect: { viewModel.selectDeviceFilter($0) }
                    ).transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .adaptiveTopGlassBar { compactHeaderBar }
        }
    }

    private var regularBentoWorkspace: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            IPadSidebarView(
                selectedCategory: Binding(get: { viewModel.selectedCategory }, set: { viewModel.selectCategory($0) }),
                countProvider: { viewModel.count(for: $0) },
                selectedDeviceFilter: Binding(get: { viewModel.selectedDeviceFilter }, set: { viewModel.selectDeviceFilter($0) }),
                remoteDevices: viewModel.remoteDevices, localDeviceName: viewModel.localDeviceName,
                totalItemCount: viewModel.totalDeviceItemCount, localItemCount: viewModel.localDeviceItemCount,
                syncPreferences: viewModel.syncPreferences, runtimeStatus: viewModel.runtimeStatus, iCloudDiagnostics: viewModel.iCloudDiagnostics,
                isAnyChannelConnected: viewModel.isAnySyncChannelConnected, liveStatusTitle: viewModel.liveStatusTitle,
                roomFingerprint: viewModel.roomFingerprint, keyMismatchWarning: viewModel.keyMismatchWarning,
                onCopyFingerprint: { viewModel.copyRoomFingerprint() }, onOpenSettings: { settingsRoute = .settings }
            ).navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            NavigationStack {
                bentoScrollCanvas(isRegular: true) { EmptyView() }
                    .navigationTitle(sectionHeaderTitle).navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $viewModel.searchText, placement: .toolbar, prompt: "搜索内容、链接或设备")
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func bentoScrollCanvas<Header: View>(isRegular: Bool, @ViewBuilder header: () -> Header) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: isRegular ? 16 : 12) {
                if viewModel.keyMismatchWarning {
                    keyMismatchCard.padding(.horizontal, isRegular ? 0 : 16).transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
                }
                header()
                if visibleHomeItems.isEmpty {
                    if viewModel.hasLoadedOnce {
                        emptyStateView.frame(maxWidth: .infinity).padding(.horizontal, isRegular ? 0 : 16).padding(.top, isRegular ? 36 : 0)
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    }
                } else {
                    let currentItemID = currentLocalHighlightedItemID
                    ClipSectionedGrid(
                        sections: viewModel.cachedHomeSections, columns: bentoGridColumns(isRegular: isRegular),
                        gridSpacing: isRegular ? 14 : 12, sectionSpacing: isRegular ? 12 : 10,
                        headerHorizontalPadding: isRegular ? 4 : 20, headerTopPadding: isRegular ? 0 : 4, gridHorizontalPadding: isRegular ? 0 : 16,
                        isCurrentItem: { $0.id == currentItemID }, isLocalOrigin: { viewModel.isLocalOrigin($0) },
                        previewingItemID: viewModel.previewTarget?.item.id, copyFeedback: viewModel.copyFeedback,
                        geometryID: { TileGeometryID(itemID: $0.id, category: viewModel.selectedCategory, deviceFilter: viewModel.selectedDeviceFilter, isRegular: isRegular) },
                        namespace: tileReorderNamespace, actions: tileActions
                    )
                    if hiddenArchiveCount > 0 {
                        seeMoreButton.padding(.horizontal, isRegular ? 0 : 16).padding(.top, 6)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                    }
                }
            }
            .padding(.horizontal, isRegular ? 24 : 0).padding(.top, isRegular ? 12 : 4).padding(.bottom, isRegular ? 24 : 22)
            .clipAnim(ClipMotion.reorder, reduceMotion, value: viewModel.visibleHomeItemIDs)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: viewModel.keyMismatchWarning)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: showsCategoryBar)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: showsDeviceFilterStrip)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: visibleHomeItems.isEmpty)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: hiddenArchiveCount > 0)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable { await viewModel.refresh() }
        .adaptiveBottomGlassBar {
            LiquidGlassDock(toast: viewModel.toast, isPulling: viewModel.isPulling, isPushing: viewModel.isUploadingMedia,
                            onPull: { viewModel.pullLatestFromDevices() }, onPushClipboard: { viewModel.pushCurrentPasteboard() }, onPickMedia: { showingPhotoPicker = true })
        }
        .navigationDestination(isPresented: $showingArchive) {
            ClipArchiveView(items: viewModel.cachedFilteredItems, localDeviceID: viewModel.localDeviceID,
                            currentLocalPasteboardHash: viewModel.currentLocalPasteboardHash, copyFeedback: viewModel.copyFeedback,
                            previewingItemID: viewModel.previewTarget?.item.id, actions: tileActions)
        }
    }

    private var compactHeaderBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Text("剪存").font(.title2.bold()).foregroundStyle(.primary)
                    SyncChannelIconBar(
                        lanEnabled: viewModel.syncPreferences.lanEnabled, lanPreferPeerToPeer: viewModel.syncPreferences.lanPreferPeerToPeer,
                        relayEnabled: viewModel.syncPreferences.relayEnabled, relayURL: viewModel.syncPreferences.relayURL,
                        cloudKitEnabled: viewModel.syncPreferences.cloudKitEnabled, runtimeStatus: viewModel.runtimeStatus,
                        iCloudDiagnostics: viewModel.iCloudDiagnostics, style: .compactHeader
                    )
                }
                Spacer(minLength: 6)
                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(fluid) {
                                if isSearchExpanded { viewModel.searchText = ""; isSearchFocused = false; isSearchExpanded = false }
                                else { isSearchExpanded = true; isSearchFocused = true }
                            }
                        } label: {
                            Image(systemName: isSearchExpanded ? "xmark" : "magnifyingglass").font(.body.weight(.medium))
                                .foregroundStyle(isSearchExpanded ? Color.accentColor : .primary).clipSymbolReplace(reduceMotion)
                                .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget).contentShape(Circle())
                                .clipAnim(ClipMotion.gentle, reduceMotion, value: isSearchExpanded)
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.90)).adaptiveGlassCircle(interactive: true)
                            .accessibilityLabel(isSearchExpanded ? "关闭搜索" : "搜索剪贴板")

                        Button { settingsRoute = .settings } label: {
                            Image(systemName: "gearshape").font(.body.weight(.medium)).foregroundStyle(.primary)
                                .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget).contentShape(Circle())
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.90)).adaptiveGlassCircle(interactive: true)
                            .keyboardShortcut(",", modifiers: .command).accessibilityLabel("设置").accessibilityValue(viewModel.liveStatusTitle)
                    }
                }
            }

            if isSearchExpanded {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("搜索内容、链接或设备", text: $viewModel.searchText)
                        .font(.subheadline).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search).focused($isSearchFocused)
                    if !viewModel.searchText.isEmpty {
                        Button { withAnimation(fluid) { viewModel.searchText = "" } } label: {
                            Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.secondary)
                                .frame(width: 24, height: 24).background(Color(.tertiarySystemFill), in: Circle())
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.86)).transition(ClipTransition.pop(reduceMotion: reduceMotion))
                            .accessibilityLabel("清除搜索内容")
                    }
                }
                .padding(.horizontal, 14).frame(minHeight: ClipMetrics.minTouchTarget).adaptiveGlassCapsule()
                .clipAnim(ClipMotion.micro, reduceMotion, value: viewModel.searchText.isEmpty)
                .transition(ClipTransition.slideDown(reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 6)
        .clipAnim(ClipMotion.fluid, reduceMotion, value: isSearchExpanded)
    }

    private var seeMoreButton: some View {
        Button { showingArchive = true } label: {
            HStack(spacing: 8) {
                Text("查看更多").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text("还有 \(hiddenArchiveCount) 条更早记录").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .contentTransition(.numericText()).clipAnim(ClipMotion.fluid, reduceMotion, value: hiddenArchiveCount)
                Spacer(); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(.horizontal, 18).frame(minHeight: 52).clipCardSurface(cornerRadius: 18)
        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985))
    }

    private var keyMismatchCard: some View {
        Button { settingsRoute = .settings } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                    .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                Text("其他设备密钥不一致，点此统一口令或密钥").font(.subheadline.weight(.medium)).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(.horizontal, 16).padding(.vertical, 12).clipCardSurface(cornerRadius: 18, accentTint: .orange)
        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985))
    }

    private var sectionHeaderTitle: String {
        let cat: String = switch viewModel.selectedCategory {
        case .all: "全部记录"; case .pinned: "置顶收藏"; case .text: "文本"; case .link: "链接"; case .media: "图片与视频"
        }
        switch viewModel.selectedDeviceFilter {
        case .all: return cat
        case .local: return viewModel.selectedCategory == .all ? "本机" : "本机 · \(cat)"
        case .device(_, let name): return viewModel.selectedCategory == .all ? name : "\(name) · \(cat)"
        }
    }

    private var emptyStateView: some View {
        ZStack {
            Group {
                if !viewModel.searchText.isEmpty {
                    ContentUnavailableView("无匹配记录", systemImage: "magnifyingglass", description: Text("没有找到包含「\(viewModel.searchText)」的剪贴板内容。"))
                } else if viewModel.selectedDeviceFilter != .all {
                    let symbol = ClipFormatting.deviceSymbol(for: viewModel.selectedDeviceFilter == .local ? viewModel.localDeviceName : viewModel.selectedDeviceFilter.displayName)
                    ContentUnavailableView {
                        Label("暂无来自「\(viewModel.selectedDeviceFilter.displayName)」的记录", systemImage: symbol)
                    } description: { Text("当前筛选条件下没有内容，可切回全部设备查看。") } actions: {
                        Button("查看全部设备") { viewModel.selectDeviceFilter(.all) }.buttonStyle(.borderedProminent)
                    }
                } else if viewModel.selectedCategory != .all {
                    ContentUnavailableView("暂无\(viewModel.selectedCategory.rawValue)记录", systemImage: viewModel.selectedCategory.systemImage,
                                           description: Text("切换分类或从其他设备复制内容后会显示在这里。"))
                } else {
                    ContentUnavailableView {
                        Label("还没有复制记录", systemImage: "doc.on.clipboard")
                    } description: {
                        Text("设置快捷接力，在常用 App 里就能和 Mac 互相复制。")
                    } actions: {
                        Button("设置快捷接力") { settingsRoute = .handoff }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }.id(emptyStateID).transition(ClipTransition.softScale(reduceMotion: reduceMotion))
        }.padding(.vertical, 32).clipAnim(ClipMotion.fluid, reduceMotion, value: emptyStateID)
    }
}

// MARK: - Shared Sectioned Grid & Archive Page

private struct ClipSectionedGrid<GeoID: Hashable>: View {
    let sections: [ClipTimeSection], columns: [GridItem]
    var gridSpacing: CGFloat = 12, sectionSpacing: CGFloat = 10
    var headerHorizontalPadding: CGFloat = 4, headerTopPadding: CGFloat = 0, gridHorizontalPadding: CGFloat = 0
    let isCurrentItem: (ClipItem) -> Bool, isLocalOrigin: (ClipItem) -> Bool
    let previewingItemID: UUID?, copyFeedback: ClipCopyFeedback?
    let geometryID: (ClipItem) -> GeoID, namespace: Namespace.ID, actions: ClipTileActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ForEach(sections) { section in
            VStack(alignment: .leading, spacing: sectionSpacing) {
                HStack(alignment: .firstTextBaseline) {
                    Text(section.bucket.rawValue).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(section.items.count) 条").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        .contentTransition(.numericText()).clipAnim(ClipMotion.fluid, reduceMotion, value: section.items.count)
                }.padding(.horizontal, headerHorizontalPadding).padding(.top, headerTopPadding)

                LazyVGrid(columns: columns, spacing: gridSpacing) {
                    ForEach(section.items) { tile(for: $0).transition(ClipTransition.card(reduceMotion: reduceMotion)) }
                }.padding(.horizontal, gridHorizontalPadding)
            }.transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .top))
        }
    }

    @ViewBuilder
    private func tile(for item: ClipItem) -> some View {
        let base = ObservedBentoWidgetTile(
            item: item, thumbnailSlot: actions.thumbnailSlot(item), isCurrent: isCurrentItem(item), isLocalOrigin: isLocalOrigin(item),
            isBeingPreviewed: previewingItemID == item.id, activeCopyFeedback: copyFeedback?.itemID == item.id ? copyFeedback : nil, actions: actions
        ).contextMenu {
            if item.kind != .video { Button { actions.onCopy(item) } label: { Label("复制", systemImage: "doc.on.doc") } }
            if item.kind == .url { Button { actions.onCleanCopyURL(item) } label: { Label("去追踪参数复制", systemImage: "sparkles") } }
            if item.kind != .image && item.kind != .video, let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { actions.onBigBang(item) } label: { Label(item.kind == .url ? "拆解链接选取" : "分词选取", systemImage: "scissors") }
            }
            if item.kind == .image || item.kind == .video {
                Button { actions.onPreviewMedia(item, nil) } label: {
                    Label(item.kind == .video ? "播放视频" : "预览大图", systemImage: item.kind == .video ? "play.fill" : "eye")
                }
            }
            Button { actions.onTogglePin(item) } label: { Label(item.isPinned ? "取消收藏" : "置顶收藏", systemImage: item.isPinned ? "pin.slash" : "pin") }
            Divider()
            Button(role: .destructive) { actions.onDelete(item) } label: { Label("删除", systemImage: "trash") }
        }
        if reduceMotion { base } else { base.matchedGeometryEffect(id: geometryID(item), in: namespace) }
    }
}

private struct ObservedBentoWidgetTile: View {
    let item: ClipItem, thumbnailSlot: ThumbnailSlot?, isCurrent: Bool, isLocalOrigin: Bool
    let isBeingPreviewed: Bool, activeCopyFeedback: ClipCopyFeedback?, actions: ClipTileActions

    var body: some View {
        BentoWidgetTile(
            item: item, previewImage: thumbnailSlot?.image, isCurrent: isCurrent, isLocalOrigin: isLocalOrigin,
            isBeingPreviewed: isBeingPreviewed, activeCopyFeedback: activeCopyFeedback,
            onTap: { actions.onTap(item) }, onPreviewMedia: { actions.onPreviewMedia(item, $0) },
            onCleanCopyURL: { actions.onCleanCopyURL(item) }, onBigBang: { actions.onBigBang(item) }
        )
    }
}

private struct ClipArchiveView: View {
    let items: [ClipItem], localDeviceID: String, currentLocalPasteboardHash: String?
    let copyFeedback: ClipCopyFeedback?, previewingItemID: UUID?, actions: ClipTileActions

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var archiveReorderNamespace
    @State private var query = ""
    @State private var sections: [ClipTimeSection] = []
    @State private var filteredIDs: [UUID] = []

    private func rebuildArchiveCache() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = trimmed.isEmpty ? items : items.filter {
            ($0.text?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || $0.originDeviceName.localizedCaseInsensitiveContains(trimmed)
                || ($0.mediaFileName?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
        sections = ClipTimeSection.group(filtered); filteredIDs = filtered.map(\.id)
    }

    var body: some View {
        let emptyKey = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "empty" : "search"
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if filteredIDs.isEmpty {
                    ZStack {
                        Group {
                            if emptyKey == "search" { ContentUnavailableView.search(text: query) }
                            else { ContentUnavailableView("暂无历史记录", systemImage: "clock.arrow.circlepath", description: Text("复制或同步的内容会显示在这里。")) }
                        }.id(emptyKey).transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    }.padding(.top, 48).clipAnim(ClipMotion.fluid, reduceMotion, value: emptyKey)
                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                } else {
                    ClipSectionedGrid(
                        sections: sections, columns: bentoGridColumns(isRegular: horizontalSizeClass == .regular),
                        isCurrentItem: { item in currentLocalPasteboardHash.map { item.contentHash == $0 } ?? false },
                        isLocalOrigin: { $0.originDeviceID == localDeviceID }, previewingItemID: previewingItemID,
                        copyFeedback: copyFeedback, geometryID: { $0.id }, namespace: archiveReorderNamespace, actions: actions
                    )
                }
            }
            .padding(.horizontal, horizontalSizeClass == .regular ? 24 : 16).padding(.vertical, 14)
            .clipAnim(ClipMotion.reorder, reduceMotion, value: filteredIDs)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: filteredIDs.isEmpty)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: horizontalSizeClass)
        }
        .background(Color(.systemGroupedBackground)).scrollDismissesKeyboard(.interactively)
        .navigationTitle("全部历史（\(items.count)）").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "在全部历史中搜索")
        .onAppear(perform: rebuildArchiveCache)
        .onChange(of: query) { _, _ in rebuildArchiveCache() }
        .onChange(of: items) { _, _ in rebuildArchiveCache() }
    }
}
