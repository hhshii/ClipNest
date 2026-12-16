import ClipNestCore
import PhotosUI
import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel = IOSClipViewModel()
    @State private var showingSettings = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var searchTask: Task<Void, Never>?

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
                                "检测到其他设备密钥不一致，点此统一口令或密钥",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    categoryFilterBar
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }

                Section {
                    if viewModel.filteredItems.isEmpty {
                        emptyStateView
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(viewModel.filteredItems) { item in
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
                                        Label("去追踪复制", systemImage: "sparkles")
                                    }
                                    .tint(.blue)
                                }
                            }
                            .contextMenu {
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
                        }
                    }
                } header: {
                    HStack {
                        Text(sectionHeaderTitle)
                        Spacer()
                        if !viewModel.filteredItems.isEmpty {
                            Text("\(viewModel.filteredItems.count) 条")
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
            .searchable(text: $viewModel.searchText, prompt: "搜索内容、域名或设备")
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
                statusToolbarItem

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("同步设置", systemImage: "gearshape") {
                        showingSettings = true
                    }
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

    @ToolbarContentBuilder
    private var statusToolbarItem: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarLeading) {
                statusPillButton
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) {
                statusPillButton
            }
        }
    }

    private var statusPillButton: some View {
        Button {
            showingSettings = true
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isAnyRealtimeChannelConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(viewModel.liveStatusTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("同步状态：\(viewModel.liveStatusTitle)，房间 \(viewModel.roomFingerprint)")
        .accessibilityHint("轻点打开同步设置")
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ClipFilterCategory.allCases) { category in
                    let isSelected = viewModel.selectedCategory == category
                    Button {
                        viewModel.selectCategory(category)
                    } label: {
                        Label(category.rawValue, systemImage: category.systemImage)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var sectionHeaderTitle: String {
        switch viewModel.selectedCategory {
        case .all: return "最近剪贴板"
        case .pinned: return "置顶收藏"
        case .text: return "文本与色值"
        case .link: return "链接"
        case .media: return "图片与视频"
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if !viewModel.searchText.isEmpty {
            ContentUnavailableView.search(text: viewModel.searchText)
                .padding(.vertical, 28)
        } else if viewModel.selectedCategory != .all {
            ContentUnavailableView(
                "暂无\(viewModel.selectedCategory.rawValue)记录",
                systemImage: viewModel.selectedCategory.systemImage,
                description: Text("切换分类或从 Mac / iPad 复制内容后会立即显示在这里。")
            )
            .padding(.vertical, 28)
        } else {
            ContentUnavailableView(
                "暂无剪贴板记录",
                systemImage: "doc.on.clipboard",
                description: Text("在 Mac 上复制文字、截图或视频会自动同步到这里，也可点击底部按钮快速拉取或发送媒体。")
            )
            .padding(.vertical, 28)
        }
    }
}
