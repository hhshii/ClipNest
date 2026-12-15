import ClipNestCore
import SwiftUI
import UIKit

@MainActor
@Observable
final class IOSClipViewModel {
    var items: [ClipItem] = []
    var searchText = ""
    var pinnedOnly = false
    var toastMessage: String?

    private let store = FileClipStore()
    private let coordinator: SyncCoordinator

    init() {
        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = UIDevice.current.name
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let lan = LANTransport(deviceID: deviceID)

        self.coordinator = SyncCoordinator(
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto,
            lanTransport: lan
        )

        Task {
            await coordinator.start()
            await reload()
        }
    }

    func reload() async {
        items = (try? await coordinator.recentItems(
            limit: 100,
            query: searchText.isEmpty ? nil : searchText,
            pinnedOnly: pinnedOnly
        )) ?? []
    }

    func savePastedStrings(_ strings: [String]) {
        Task {
            for text in strings where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let report = try? await coordinator.captureLocalText(text)
                if let channel = report?.realtimeChannelUsed {
                    showToast("已保存并经 \(channel.rawValue.uppercased()) 同步")
                } else {
                    showToast("已保存到本地剪贴板历史")
                }
            }
            await reload()
        }
    }

    func copy(_ item: ClipItem, cleanURL: Bool = false, localOnly: Bool = false) {
        guard var text = item.text else { return }
        if cleanURL && item.kind == .url {
            text = ContentClassifier.cleanTrackingParameters(from: text)
        }
        var options: [UIPasteboard.OptionsKey: Any] = [:]
        if localOnly {
            options[.localOnly] = true
        }
        if options.isEmpty {
            UIPasteboard.general.string = text
        } else {
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: options)
        }
        showToast(cleanURL ? "已复制净化后的链接" : "已复制到剪贴板")
    }

    func togglePin(_ item: ClipItem) {
        Task {
            _ = try? await store.togglePin(id: item.id)
            await reload()
        }
    }

    func delete(_ item: ClipItem) {
        Task {
            try? await store.delete(id: item.id)
            await reload()
        }
    }

    private func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2))
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

struct ContentView: View {
    @State private var viewModel = IOSClipViewModel()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("一键免弹窗收录")
                                .font(.subheadline.weight(.medium))
                            Text("点击系统粘贴按钮即可保存并同步到 Mac")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        PasteButton(payloadType: String.self) { strings in
                            viewModel.savePastedStrings(strings)
                        }
                        .labelStyle(.titleAndIcon)
                    }
                    .padding(.vertical, 4)
                }

                Section(viewModel.pinnedOnly ? "置顶收藏" : "剪贴板历史") {
                    if viewModel.items.isEmpty {
                        ContentUnavailableView(
                            "暂无记录",
                            systemImage: "doc.on.clipboard",
                            description: Text("点击上方粘贴按钮，或在 Mac 上复制内容自动同步过来。")
                        )
                    } else {
                        ForEach(viewModel.items) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.displayPreview)
                                    .lineLimit(3)
                                    .font(.body)
                                HStack(spacing: 8) {
                                    if item.isPinned {
                                        Image(systemName: "pin.fill")
                                            .foregroundStyle(.orange)
                                    }
                                    Text(item.originDeviceName)
                                    Text("·")
                                    Text(item.createdAt, style: .relative)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                viewModel.copy(item)
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    viewModel.togglePin(item)
                                } label: {
                                    Label(item.isPinned ? "取消置顶" : "置顶", systemImage: "pin")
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
                        }
                    }
                }
            }
            .navigationTitle("剪存")
            .searchable(text: $viewModel.searchText, prompt: "搜索历史、标签或设备")
            .onChange(of: viewModel.searchText) {
                Task { await viewModel.reload() }
            }
            .onChange(of: viewModel.pinnedOnly) {
                Task { await viewModel.reload() }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        viewModel.pinnedOnly.toggle()
                    } label: {
                        Image(systemName: viewModel.pinnedOnly ? "pin.circle.fill" : "pin.circle")
                    }
                    .accessibilityLabel("筛选收藏")
                }
            }
            .overlay(alignment: .bottom) {
                if let message = viewModel.toastMessage {
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.toastMessage)
        }
    }
}
