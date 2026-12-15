import ClipNestCore
import SwiftUI
import UIKit

struct IOSSyncPreferences: Equatable {
    private enum Keys {
        static let lanEnabled = "clipnest.sync.lan.enabled"
        static let relayEnabled = "clipnest.sync.relay.enabled"
        static let relayURL = "clipnest.sync.relay.url"
        static let cloudKitEnabled = "clipnest.sync.cloudkit.enabled"
    }

    var lanEnabled: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool

    static func load(from defaults: UserDefaults = .standard) -> IOSSyncPreferences {
        let lan = defaults.object(forKey: Keys.lanEnabled) as? Bool ?? true
        let relay = defaults.object(forKey: Keys.relayEnabled) as? Bool ?? true
        let url = defaults.string(forKey: Keys.relayURL) ?? AppGroupConfig.defaultRelayURLString
        let cloudKit = defaults.object(forKey: Keys.cloudKitEnabled) as? Bool ?? false
        return IOSSyncPreferences(
            lanEnabled: lan,
            relayEnabled: relay,
            relayURL: url,
            cloudKitEnabled: cloudKit
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(lanEnabled, forKey: Keys.lanEnabled)
        defaults.set(relayEnabled, forKey: Keys.relayEnabled)
        defaults.set(relayURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.relayURL)
        defaults.set(cloudKitEnabled, forKey: Keys.cloudKitEnabled)
    }

    var normalizedRelayURL: URL? {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        switch scheme {
        case "wss", "ws":
            break
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        default:
            return nil
        }
        return components.url
    }

    var activeChannelsSummary: String {
        var names: [String] = []
        if lanEnabled { names.append("LAN") }
        if relayEnabled, normalizedRelayURL != nil { names.append("Relay") }
        if cloudKitEnabled { names.append("CloudKit") }
        return names.isEmpty ? "仅本地模式" : names.joined(separator: " · ")
    }
}

@MainActor
@Observable
final class IOSClipViewModel {
    var items: [ClipItem] = []
    var searchText = ""
    var pinnedOnly = false
    var toastMessage: String?
    var syncPreferences: IOSSyncPreferences

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let crypto: E2EECrypto

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var toastTask: Task<Void, Never>?

    init() {
        let prefs = IOSSyncPreferences.load()
        self.syncPreferences = prefs

        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = UIDevice.current.name
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))

        self.deviceID = deviceID
        self.deviceName = deviceName
        self.crypto = crypto

        let (initialCoordinator, initialCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto
        )
        self.coordinator = initialCoordinator
        self.cloudKitTransport = initialCloudKit

        Task {
            await startCurrentCoordinator()
            await reload()
        }
    }

    func applySyncPreferences(_ updated: IOSSyncPreferences) {
        var sanitized = updated
        sanitized.relayURL = updated.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.save()
        syncPreferences = sanitized

        let previousCoordinator = coordinator
        let (nextCoordinator, nextCloudKit) = Self.makeCoordinator(
            preferences: sanitized,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto
        )
        coordinator = nextCoordinator
        cloudKitTransport = nextCloudKit

        if sanitized.relayEnabled && sanitized.normalizedRelayURL == nil {
            showToast("Relay 地址无效，请输入 wss:// 开头地址")
        } else {
            showToast("同步已更新：\(sanitized.activeChannelsSummary)")
        }

        Task {
            await previousCoordinator.stop()
            await startCurrentCoordinator()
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

    func refresh() async {
        if let activeCloudKit = cloudKitTransport {
            _ = try? await activeCloudKit.pullRecent(limit: 20)
        }
        await reload()
    }

    func savePastedStrings(_ strings: [String]) {
        Task {
            for text in strings where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let report = try? await coordinator.captureLocalText(text)
                if let channel = report?.realtimeChannelUsed {
                    showToast("已保存并经 \(channel.rawValue.uppercased()) 同步")
                } else if report?.archivedToCloudKit == true {
                    showToast("已保存并归档至 CloudKit")
                } else {
                    showToast("已保存到本地剪贴板历史")
                }
            }
            await reload()
        }
    }

    func copy(_ item: ClipItem, cleanURL: Bool = false, localOnly: Bool = false) {
        if item.kind == .image, let data = item.payloadData, let image = UIImage(data: data) {
            UIPasteboard.general.image = image
            showToast("已复制图片到剪贴板")
            return
        }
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

    private func startCurrentCoordinator() async {
        let activeCoordinator = coordinator
        let activeCloudKit = cloudKitTransport
        await activeCoordinator.setOnRemoteItemReceived { [weak self] item, channel in
            await self?.handleRemoteItem(item, via: channel)
        }
        await activeCoordinator.start()
        if let activeCloudKit {
            Task {
                _ = try? await activeCloudKit.pullRecent(limit: 20)
            }
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind) async {
        showToast("经 \(channel.rawValue.uppercased()) 收到来自 \(item.originDeviceName)")
        await reload()
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private static func makeCoordinator(
        preferences: IOSSyncPreferences,
        deviceID: String,
        deviceName: String,
        store: FileClipStore,
        crypto: E2EECrypto
    ) -> (SyncCoordinator, CloudKitTransport?) {
        let lan: (any SyncTransport)? = preferences.lanEnabled
            ? LANTransport(deviceID: deviceID)
            : nil

        let relay: (any SyncTransport)?
        if preferences.relayEnabled, let relayURL = preferences.normalizedRelayURL {
            let roomID = (try? crypto.deriveRoomID()) ?? loadOrCreateFallbackRoomID()
            relay = RelayTransport(baseURL: relayURL, roomID: roomID, deviceID: deviceID)
        } else {
            relay = nil
        }

        let cloudKit: CloudKitTransport? = preferences.cloudKitEnabled
            ? CloudKitTransport()
            : nil

        let coordinator = SyncCoordinator(
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto,
            lanTransport: lan,
            relayTransport: relay,
            cloudKitTransport: cloudKit
        )
        return (coordinator, cloudKit)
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

    private static func loadOrCreateFallbackRoomID() -> String {
        let key = "clipnest.fallback.room.id"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

struct ContentView: View {
    @State private var viewModel = IOSClipViewModel()
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("一键免弹窗收录")
                                .font(.subheadline.weight(.medium))
                            Text("点击系统粘贴按钮即可保存并同步（\(viewModel.syncPreferences.activeChannelsSummary)）")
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
                                    if item.kind == .image {
                                        Image(systemName: "photo")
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
            .refreshable {
                await viewModel.refresh()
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        viewModel.pinnedOnly.toggle()
                    } label: {
                        Image(systemName: viewModel.pinnedOnly ? "pin.circle.fill" : "pin.circle")
                    }
                    .accessibilityLabel("筛选收藏")

                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("同步设置")
                }
            }
            .sheet(isPresented: $showingSettings) {
                IOSSyncSettingsSheet(
                    initialPreferences: viewModel.syncPreferences,
                    onSave: { updated in
                        viewModel.applySyncPreferences(updated)
                    }
                )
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

private struct IOSSyncSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: IOSSyncPreferences
    let onSave: (IOSSyncPreferences) -> Void

    init(initialPreferences: IOSSyncPreferences, onSave: @escaping (IOSSyncPreferences) -> Void) {
        _draft = State(initialValue: initialPreferences)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $draft.lanEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("局域网直连 (LAN)")
                            Text("同 Wi-Fi 下通过 Bonjour 毫秒级直连")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $draft.relayEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("加密中继 (Relay)")
                            Text("跨网络 WebSocket 实时转发，端到端加密")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $draft.cloudKitEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("iCloud 云端同步 (CloudKit)")
                            Text("通过私有数据库归档与跨设备恢复历史")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("同步通道")
                }

                Section {
                    TextField(
                        "wss://clipnest-relay.<subdomain>.workers.dev",
                        text: $draft.relayURL
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                } header: {
                    Text("中继服务器地址")
                } footer: {
                    if draft.relayEnabled && draft.normalizedRelayURL == nil {
                        Text("请输入有效的 wss:// 或 ws:// 中继地址后生效。")
                            .foregroundStyle(.orange)
                    } else {
                        Text("填写自建 Cloudflare Workers Relay 地址，所有数据均在本地完成 AES-GCM 加密后上传。")
                    }
                }

                Section("生效预览") {
                    LabeledContent("已启用通道", value: draft.activeChannelsSummary)
                }
            }
            .navigationTitle("同步设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
