import ClipNestCore
import PhotosUI
import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel = IOSClipViewModel()
    @State private var showingSettings = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var searchTask: Task<Void, Never>?

    private var showsHeroCard: Bool {
        viewModel.selectedCategory == .all
            && viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !viewModel.filteredItems.isEmpty
    }

    private var heroItem: ClipItem? {
        showsHeroCard ? viewModel.filteredItems.first : nil
    }

    private var listItems: [ClipItem] {
        showsHeroCard ? Array(viewModel.filteredItems.dropFirst()) : viewModel.filteredItems
    }

    var body: some View {
        let expiration = viewModel.nextExpiration
        NavigationStack {
            List {
                if viewModel.keyMismatchWarning {
                    Section {
                        Button {
                            showingSettings = true
                        } label: {
                            Label(
                                "其他设备密钥不一致，点此统一口令或密钥",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                        }
                    }
                }

                // 1. Focal Point: Latest Clipboard Hero Card
                if let heroItem {
                    Section {
                        LatestClipHeroCard(
                            item: heroItem,
                            previewImage: viewModel.heroImage(for: heroItem),
                            isOnline: viewModel.isAnySyncChannelConnected,
                            statusTitle: viewModel.liveStatusTitle,
                            onPrimaryAction: { viewModel.handleTap(on: heroItem) },
                            onPreviewMedia: { viewModel.openMediaPreview(heroItem) },
                            onCleanCopyURL: { viewModel.copy(heroItem, cleanURL: true) },
                            onTogglePin: { viewModel.togglePin(heroItem) },
                            onOpenSettings: { showingSettings = true }
                        )
                        .listRowInsets(EdgeInsets())
                        .contextMenu {
                            rowContextMenu(for: heroItem)
                        }
                    }
                }

                // 2. Quiet Category Strip (only when there are multiple items or a filter is active)
                if viewModel.items.count > 1 || viewModel.selectedCategory != .all {
                    Section {
                        categoryFilterBar
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }

                // 3. History List or Empty State
                if viewModel.filteredItems.isEmpty {
                    Section {
                        emptyStateView
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                } else if !listItems.isEmpty {
                    Section {
                        ForEach(listItems) { item in
                            ClipRowView(
                                item: item,
                                thumbnail: viewModel.thumbnailImage(for: item),
                                onPreviewMedia: {
                                    viewModel.openMediaPreview(item)
                                }
                            )
                            .onTapGesture {
                                viewModel.handleTap(on: item)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    viewModel.togglePin(item)
                                } label: {
                                    Label(item.isPinned ? "取消收藏" : "收藏", systemImage: item.isPinned ? "pin.slash" : "pin")
                                }
                                .tint(.orange)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    viewModel.delete(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }

                                if item.kind == .url {
                                    Button {
                                        viewModel.copy(item, cleanURL: true)
                                    } label: {
                                        Label("去追踪", systemImage: "sparkles")
                                    }
                                    .tint(.blue)
                                }
                            }
                            .contextMenu {
                                rowContextMenu(for: item)
                            }
                        }
                    } header: {
                        HStack {
                            Text(sectionHeaderTitle)
                            Spacer()
                            Text("\(listItems.count) 条")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .refreshable {
                await viewModel.refresh()
            }
            .navigationTitle("剪存")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $viewModel.searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索内容、链接或设备"
            )
            .adaptiveBottomGlassBar {
                LiquidGlassDock(
                    pickedPhotos: $pickedPhotos,
                    toast: viewModel.toast,
                    isPulling: viewModel.isPulling,
                    isUploadingMedia: viewModel.isUploadingMedia,
                    onPull: { viewModel.pullLatestFromDevices() },
                    onPasteStrings: { strings in viewModel.savePastedStrings(strings) }
                )
            }
            .toolbar {
                // Intentionally keep topBarLeading completely empty so neither iOS 26 title chrome
                // nor iPadOS 26 window controls ever overlap custom items.
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                    .accessibilityValue(viewModel.liveStatusTitle)
                }
            }
            .task {
                await viewModel.startIfNeeded()
            }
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
            .sheet(item: $viewModel.previewTarget) { target in
                if target.item.canUseContent() {
                    MediaPreviewSheet(target: target) {
                        viewModel.copy(target.item)
                    }
                }
            }
            .sheet(isPresented: $showingSettings) {
                IOSSyncSettingsSheet(
                    initialPreferences: viewModel.syncPreferences,
                    runtimeStatus: viewModel.runtimeStatus,
                    iCloudDiagnostics: viewModel.iCloudDiagnostics,
                    roomFingerprint: viewModel.roomFingerprint,
                    onCopyFingerprint: { viewModel.copyRoomFingerprint() },
                    onCopyDiagnostics: { viewModel.copyICloudDiagnostics() },
                    onCopyKey: { viewModel.copySyncKeyToPasteboard() },
                    onImportKey: { text in viewModel.importSyncKey(from: text) },
                    onApplyPassphrase: { phrase in viewModel.applyPassphrase(phrase) },
                    onOpenAppSettings: { viewModel.openAppSettings() },
                    onSave: { updated in
                        viewModel.applySyncPreferences(updated)
                    }
                )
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

    @ViewBuilder
    private func rowContextMenu(for item: ClipItem) -> some View {
        Button {
            viewModel.copy(item)
        } label: {
            Label("复制", systemImage: "doc.on.doc")
        }

        if item.kind == .url {
            Button {
                viewModel.copy(item, cleanURL: true)
            } label: {
                Label("去追踪参数复制", systemImage: "sparkles")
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

    /// Minimal, text-only filter pills with low visual noise so the Hero card keeps focus.
    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ClipFilterCategory.allCases) { category in
                    let isSelected = viewModel.selectedCategory == category
                    Button {
                        viewModel.selectCategory(category)
                    } label: {
                        Text(category.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .white : .secondary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.borderless)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var sectionHeaderTitle: String {
        switch viewModel.selectedCategory {
        case .all: return "历史记录"
        case .pinned: return "置顶收藏"
        case .text: return "文本"
        case .link: return "链接"
        case .media: return "图片与视频"
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        VStack(spacing: 14) {
            if !viewModel.searchText.isEmpty {
                ContentUnavailableView.search(text: viewModel.searchText)
            } else if viewModel.selectedCategory != .all {
                ContentUnavailableView(
                    "暂无\(viewModel.selectedCategory.rawValue)记录",
                    systemImage: viewModel.selectedCategory.systemImage,
                    description: Text("切换分类或从其他设备复制内容后会显示在这里。")
                )
            } else {
                Button {
                    showingSettings = true
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.isAnySyncChannelConnected ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(viewModel.liveStatusTitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.borderless)

                ContentUnavailableView(
                    "剪贴板为空",
                    systemImage: "doc.on.clipboard",
                    description: Text("在 Mac 或其他设备复制内容后会自动出现在这里，也可以点击底部「粘贴」或「拉取」。")
                )
            }
        }
        .padding(.vertical, 24)
    }
}
