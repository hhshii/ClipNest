import AppKit
import ClipNestCore
import SwiftUI

private struct MacSyncPreferences: Equatable {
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

    static func load(from defaults: UserDefaults = .standard) -> MacSyncPreferences {
        let lan = defaults.object(forKey: Keys.lanEnabled) as? Bool ?? true
        let relay = defaults.object(forKey: Keys.relayEnabled) as? Bool ?? true
        let url = defaults.string(forKey: Keys.relayURL) ?? AppGroupConfig.defaultRelayURLString
        let cloudKit = defaults.object(forKey: Keys.cloudKitEnabled) as? Bool ?? false
        return MacSyncPreferences(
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
final class MacAppViewModel {
    var items: [ClipItem] = []
    var isMonitoring = true
    var statusText = "局域网直连就绪"
    var showingSettings = false

    var lanEnabled: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let crypto: E2EECrypto
    private let monitor: MacClipboardMonitor

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var suppressNextLocalHash: String?

    init() {
        let prefs = MacSyncPreferences.load()
        self.lanEnabled = prefs.lanEnabled
        self.relayEnabled = prefs.relayEnabled
        self.relayURL = prefs.relayURL
        self.cloudKitEnabled = prefs.cloudKitEnabled

        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = Host.current().localizedName ?? "Mac"
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))

        self.deviceID = deviceID
        self.deviceName = deviceName
        self.crypto = crypto

        let monitor = MacClipboardMonitor()
        self.monitor = monitor

        let (initialCoordinator, initialCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto
        )
        self.coordinator = initialCoordinator
        self.cloudKitTransport = initialCloudKit
        self.statusText = "同步就绪：\(prefs.activeChannelsSummary)"

        monitor.onLocalCopy = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
                if self.suppressNextLocalHash == hash {
                    self.suppressNextLocalHash = nil
                    return
                }
                _ = try? await self.coordinator.captureLocalText(text)
                await self.reload()
            }
        }

        Task {
            await startCurrentCoordinator()
            await reload()
            monitor.start()
        }
    }

    var isRelayURLValid: Bool {
        currentPreferences.normalizedRelayURL != nil
    }

    var activeChannelsSummary: String {
        currentPreferences.activeChannelsSummary
    }

    private var currentPreferences: MacSyncPreferences {
        MacSyncPreferences(
            lanEnabled: lanEnabled,
            relayEnabled: relayEnabled,
            relayURL: relayURL,
            cloudKitEnabled: cloudKitEnabled
        )
    }

    func applySyncSettings() {
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()

        let previousCoordinator = coordinator
        let (nextCoordinator, nextCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto
        )
        coordinator = nextCoordinator
        cloudKitTransport = nextCloudKit

        if prefs.relayEnabled && prefs.normalizedRelayURL == nil {
            statusText = "Relay 地址无效，请使用 wss:// 开头"
        } else {
            statusText = "同步已更新：\(prefs.activeChannelsSummary)"
        }

        Task {
            await previousCoordinator.stop()
            await startCurrentCoordinator()
            await reload()
        }
    }

    func toggleMonitoring() {
        isMonitoring.toggle()
        if isMonitoring {
            monitor.start()
            statusText = "正在自动监听剪贴板 · \(activeChannelsSummary)"
        } else {
            monitor.stop()
            statusText = "已暂停监听"
        }
    }

    func copyToPasteboard(_ item: ClipItem) {
        if item.kind == .image, let data = item.payloadData, let image = NSImage(data: data) {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([image])
            statusText = "已复制图片到剪贴板"
            return
        }
        guard let text = item.text else { return }
        suppressNextLocalHash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func togglePin(_ item: ClipItem) {
        Task {
            _ = try? await store.togglePin(id: item.id)
            await reload()
        }
    }

    func reload() async {
        items = (try? await coordinator.recentItems(limit: 50)) ?? []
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
        if item.kind == .image, let data = item.payloadData, let image = NSImage(data: data) {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([image])
        } else if let text = item.text {
            suppressNextLocalHash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        statusText = "刚通过 \(channel.rawValue.uppercased()) 收到来自 \(item.originDeviceName)"
        await reload()
    }

    private static func makeCoordinator(
        preferences: MacSyncPreferences,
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

@main
struct ClipNestMacApp: App {
    @State private var viewModel = MacAppViewModel()

    var body: some Scene {
        MenuBarExtra("剪存", systemImage: "doc.on.clipboard") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(viewModel.showingSettings ? "同步设置" : "剪存 ClipNest")
                        .font(.headline)
                    Spacer()
                    Button {
                        viewModel.showingSettings.toggle()
                    } label: {
                        Image(systemName: viewModel.showingSettings ? "xmark.circle" : "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help("同步设置")

                    if !viewModel.showingSettings {
                        Button(viewModel.isMonitoring ? "暂停" : "恢复") {
                            viewModel.toggleMonitoring()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                if viewModel.showingSettings {
                    MacSyncSettingsView(viewModel: viewModel)
                } else if viewModel.items.isEmpty {
                    Text("暂无剪贴板记录，复制任意内容即可自动收录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(viewModel.items) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    Button {
                                        viewModel.copyToPasteboard(item)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayPreview)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text("\(item.originDeviceName) · \(item.createdAt.formatted(date: .omitted, time: .shortened))")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        viewModel.togglePin(item)
                                    } label: {
                                        Image(systemName: item.isPinned ? "pin.fill" : "pin")
                                            .foregroundStyle(item.isPinned ? .orange : .secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(6)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                }

                Divider()

                HStack {
                    Text(viewModel.activeChannelsSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("退出剪存") {
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(12)
            .frame(width: 340)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MacSyncSettingsView: View {
    @Bindable var viewModel: MacAppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("局域网直连 (LAN)", isOn: $viewModel.lanEnabled)
            Text("同 Wi-Fi 下通过 Bonjour 毫秒级直连同步")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, -6)

            Toggle("加密中继 (Relay)", isOn: $viewModel.relayEnabled)
            VStack(alignment: .leading, spacing: 4) {
                TextField("wss://clipnest-relay.<subdomain>.workers.dev", text: $viewModel.relayURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                if viewModel.relayEnabled && !viewModel.isRelayURLValid {
                    Text("请输入有效的 wss:// 或 ws:// 中继地址")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("跨网络端到端加密转发，服务器无法解密内容")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("iCloud 云端同步 (CloudKit)", isOn: $viewModel.cloudKitEnabled)
            Text("私密数据库归档与历史记录恢复")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, -6)

            HStack {
                Spacer()
                Button("返回") {
                    viewModel.showingSettings = false
                }
                .buttonStyle(.bordered)

                Button("保存并应用") {
                    viewModel.applySyncSettings()
                    viewModel.showingSettings = false
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
    }
}
