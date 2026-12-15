import AppKit
import ClipNestCore
import OSLog
import SwiftUI

private let syncLogger = Logger(subsystem: "app.fawen.clipnest", category: "mac-sync")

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
    var statusText = "正在连接同步通道…"
    var showingSettings = false
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var keyMismatchWarning = false

    var lanEnabled: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var passphraseInput = ""

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto
    private let monitor: MacClipboardMonitor

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var statusPollTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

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
        self.roomFingerprint = crypto.roomFingerprint()

        let monitor = MacClipboardMonitor()
        self.monitor = monitor

        let (initialCoordinator, initialCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        self.coordinator = initialCoordinator
        self.cloudKitTransport = initialCloudKit
        self.statusText = "同步就绪：\(prefs.activeChannelsSummary)"

        monitor.onLocalCopy = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                do {
                    let report = try await self.coordinator.captureLocalText(text)
                    if !report.realtimeChannelsUsed.isEmpty {
                        let channels = report.realtimeChannelsUsed.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        self.statusText = "已同步至 \(channels)"
                        syncLogger.info("Synced local text via \(channels, privacy: .public) (room=\(self.roomFingerprint, privacy: .public))")
                    } else {
                        self.statusText = "已保存到本地（等待通道连接）"
                        syncLogger.warning("Captured local text locally only; no realtime channel succeeded (room=\(self.roomFingerprint, privacy: .public))")
                    }
                } catch {
                    self.statusText = "同步失败：\(error.localizedDescription)"
                    syncLogger.error("Failed to capture/sync local text: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
                await self.refreshRuntimeStatus()
            }
        }

        monitor.onLocalImageCopy = { [weak self] media in
            guard let self else { return }
            Task { @MainActor in
                self.statusText = "正在同步图片…"
                do {
                    let report = try await self.coordinator.captureLocalImage(
                        media.data,
                        thumbnailData: media.thumbnailData,
                        fileName: media.fileName,
                        mimeType: media.mimeType
                    )
                    if !report.realtimeChannelsUsed.isEmpty {
                        let channels = report.realtimeChannelsUsed.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        self.statusText = "图片已同步至 \(channels)"
                        syncLogger.info("Synced local image (\(media.data.count) B) via \(channels, privacy: .public)")
                    } else {
                        self.statusText = "图片已保存到本地（等待通道连接）"
                        syncLogger.warning("Saved local image (\(media.data.count) B) locally only")
                    }
                } catch {
                    self.statusText = "图片同步失败：\(error.localizedDescription)"
                    syncLogger.error("Failed to capture/sync local image: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
                await self.refreshRuntimeStatus()
            }
        }

        monitor.onLocalVideoCopy = { [weak self] media in
            guard let self else { return }
            Task { @MainActor in
                self.statusText = "正在加密同步视频（\(media.fileName)）…"
                do {
                    let report = try await self.coordinator.captureLocalVideo(
                        media.data,
                        thumbnailData: media.thumbnailData,
                        fileName: media.fileName,
                        mimeType: media.mimeType
                    )
                    if !report.realtimeChannelsUsed.isEmpty {
                        let channels = report.realtimeChannelsUsed.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        self.statusText = "视频已同步至 \(channels)"
                        syncLogger.info("Synced local video (\(media.data.count) B) via \(channels, privacy: .public)")
                    } else {
                        self.statusText = "视频已保存到本地（等待通道连接）"
                        syncLogger.warning("Saved local video (\(media.data.count) B) locally only")
                    }
                } catch {
                    self.statusText = "视频同步失败：\(error.localizedDescription)"
                    syncLogger.error("Failed to capture/sync local video: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
                await self.refreshRuntimeStatus()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                syncLogger.info("Mac woke from sleep; restarting sync coordinator")
                self.restartCoordinator(with: self.currentPreferences, statusMessage: "唤醒重连同步通道…")
            }
        }

        Task {
            await startCurrentCoordinator()
            await reload()
            await refreshRuntimeStatus()
            monitor.start()
            startStatusPolling()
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

    func thumbnailImage(for item: ClipItem) -> NSImage? {
        if let thumb = item.thumbnailData, let img = NSImage(data: thumb) {
            return img
        }
        if item.kind == .image {
            if let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let img = NSImage(data: data) {
                return img
            }
            if let payload = item.payloadData, let img = NSImage(data: payload) {
                return img
            }
        }
        return nil
    }

    func applySyncSettings() {
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()

        restartCoordinator(with: prefs, statusMessage: (prefs.relayEnabled && prefs.normalizedRelayURL == nil)
            ? "Relay 地址无效，请使用 wss:// 开头"
            : "同步已更新：\(prefs.activeChannelsSummary)")
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            statusText = "导出同步密钥失败"
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("clipnest-key:\(keyBase64)", forType: .string)
        monitor.markCurrentPasteboardHandled()
        statusText = "已复制同步密钥，请到手机设置中点「粘贴导入」"
    }

    func importSyncKeyFromPasteboard() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            statusText = "剪贴板里没有同步密钥"
            return
        }
        let payload = raw.hasPrefix("clipnest-key:") ? String(raw.dropFirst("clipnest-key:".count)) : raw
        do {
            try crypto.importMasterKeyBase64(payload)
            roomFingerprint = crypto.roomFingerprint()
            keyMismatchWarning = false
            restartCoordinator(with: currentPreferences, statusMessage: "已导入同步密钥 · 房间 \(roomFingerprint)")
        } catch {
            statusText = "无效的同步密钥格式"
        }
    }

    func applyPassphrase() {
        let trimmed = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            statusText = "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符"
            return
        }
        let activeCrypto = crypto
        statusText = "正在安全派生密钥…"
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try activeCrypto.applyPassphrase(trimmed)
                }.value
                passphraseInput = ""
                roomFingerprint = crypto.roomFingerprint()
                keyMismatchWarning = false
                restartCoordinator(with: currentPreferences, statusMessage: "口令已生效 · 房间 \(roomFingerprint)")
            } catch E2EEError.passphraseTooShort(let minLen) {
                statusText = "同步口令至少需要 \(minLen) 位字符"
            } catch {
                statusText = "设置同步口令失败"
            }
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
        if item.kind == .image || item.kind == .video {
            Task {
                guard let url = await coordinator.ensureLocalMediaURL(for: item) else {
                    statusText = "媒体仍在下载中，请稍候"
                    return
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                if item.kind == .image, let image = NSImage(contentsOf: url) {
                    pb.writeObjects([image, url as NSURL])
                    monitor.markCurrentPasteboardHandled()
                    statusText = "已复制图片到剪贴板"
                } else {
                    pb.writeObjects([url as NSURL])
                    monitor.markCurrentPasteboardHandled()
                    statusText = "已复制视频文件，可直接 Cmd+V 粘贴"
                }
            }
            return
        }
        guard let text = item.text else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        monitor.markCurrentPasteboardHandled()
        statusText = "已复制到剪贴板"
    }

    func revealMediaInFinder(_ item: ClipItem) {
        Task {
            guard let url = await coordinator.ensureLocalMediaURL(for: item) else {
                statusText = "媒体文件尚未就绪"
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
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

    func refreshRuntimeStatus() async {
        runtimeStatus = await coordinator.runtimeStatus()
        roomFingerprint = crypto.roomFingerprint()
    }

    private func restartCoordinator(with prefs: MacSyncPreferences, statusMessage: String) {
        let previousCoordinator = coordinator
        let (nextCoordinator, nextCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        coordinator = nextCoordinator
        cloudKitTransport = nextCloudKit
        statusText = statusMessage

        Task {
            await previousCoordinator.stop()
            await startCurrentCoordinator()
            await reload()
            await refreshRuntimeStatus()
        }
    }

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.refreshRuntimeStatus()
            }
        }
    }

    private func startCurrentCoordinator() async {
        let activeCoordinator = coordinator
        let activeCloudKit = cloudKitTransport
        await activeCoordinator.setOnRemoteItemReceived { [weak self] item, channel in
            await self?.handleRemoteItem(item, via: channel)
        }
        await activeCoordinator.setOnDiagnosticEvent { [weak self] event in
            await self?.handleDiagnosticEvent(event)
        }
        await activeCoordinator.start()
        if let activeCloudKit {
            Task {
                _ = try? await activeCloudKit.pullRecent(limit: 20)
            }
        }
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            keyMismatchWarning = true
            statusText = "收到设备消息但密钥不一致，请在设置中同步口令/密钥"
        case .mediaReady(let itemID, let localFileName):
            await reload()
            if items.first?.id == itemID {
                let url = mediaStore.fileURL(for: localFileName)
                let pb = NSPasteboard.general
                pb.clearContents()
                if let image = NSImage(contentsOf: url) {
                    pb.writeObjects([image, url as NSURL])
                } else {
                    pb.writeObjects([url as NSURL])
                }
                monitor.markCurrentPasteboardHandled()
                statusText = "远程媒体已下载完成，可直接 Cmd+V 粘贴"
            } else {
                statusText = "远程媒体已缓存到本地历史"
            }
        case .mediaTransferFailed(_, let reason):
            statusText = "媒体传输失败：\(reason)"
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind) async {
        keyMismatchWarning = false
        if item.kind == .image || item.kind == .video {
            if let localName = item.localMediaFileName {
                let url = mediaStore.fileURL(for: localName)
                let pb = NSPasteboard.general
                pb.clearContents()
                if item.kind == .image, let image = NSImage(contentsOf: url) {
                    pb.writeObjects([image, url as NSURL])
                } else {
                    pb.writeObjects([url as NSURL])
                }
                monitor.markCurrentPasteboardHandled()
                statusText = "刚经 \(channel.rawValue.uppercased()) 收到\(item.kind == .video ? "视频" : "图片")（来自 \(item.originDeviceName)）"
            } else {
                statusText = "收到来自 \(item.originDeviceName) 的\(item.kind == .video ? "视频" : "大图")，正在解密下载…"
            }
        } else if let text = item.text {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            monitor.markCurrentPasteboardHandled()
            statusText = "刚经 \(channel.rawValue.uppercased()) 收到来自 \(item.originDeviceName)"
        }
        await reload()
        await refreshRuntimeStatus()
    }

    private static func makeCoordinator(
        preferences: MacSyncPreferences,
        deviceID: String,
        deviceName: String,
        store: FileClipStore,
        mediaStore: MediaFileStore,
        crypto: E2EECrypto
    ) -> (SyncCoordinator, CloudKitTransport?) {
        let creds = try? crypto.sessionCredentials()
        let roomID = creds?.roomID ?? loadOrCreateFallbackRoomID()
        let roomAuth = creds?.roomAuthToken

        let lan: (any SyncTransport)? = preferences.lanEnabled
            ? LANTransport(deviceID: deviceID, roomTag: crypto.lanRoomTag(), expectedRoomID: roomID)
            : nil

        let relay: (any SyncTransport)?
        let blobClient: RelayBlobClient?
        if preferences.relayEnabled, let relayURL = preferences.normalizedRelayURL {
            relay = RelayTransport(
                baseURL: relayURL,
                roomID: roomID,
                deviceID: deviceID,
                roomAuthToken: roomAuth
            )
            blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: roomAuth)
        } else {
            relay = nil
            blobClient = nil
        }

        let cloudKit: CloudKitTransport? = preferences.cloudKitEnabled
            ? CloudKitTransport()
            : nil

        let coordinator = SyncCoordinator(
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            lanTransport: lan,
            relayTransport: relay,
            cloudKitTransport: cloudKit,
            blobClient: blobClient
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

                HStack(spacing: 8) {
                    ChannelStatusBadge(label: "LAN", active: viewModel.runtimeStatus.lanConnected)
                    ChannelStatusBadge(label: "Relay", active: viewModel.runtimeStatus.relayConnected)
                    Spacer()
                    Text("房间 \(viewModel.roomFingerprint)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(viewModel.keyMismatchWarning ? .orange : .secondary)

                Divider()

                if viewModel.showingSettings {
                    MacSyncSettingsView(viewModel: viewModel)
                } else if viewModel.items.isEmpty {
                    Text("暂无记录，复制文字、截图或在访达复制视频即可自动同步。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(viewModel.items) { item in
                                HStack(alignment: .center, spacing: 8) {
                                    Button {
                                        viewModel.copyToPasteboard(item)
                                    } label: {
                                        HStack(spacing: 8) {
                                            if item.kind == .image || item.kind == .video {
                                                MacMediaThumbnail(
                                                    image: viewModel.thumbnailImage(for: item),
                                                    isVideo: item.kind == .video
                                                )
                                            }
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
                                    }
                                    .buttonStyle(.plain)

                                    if item.kind == .image || item.kind == .video {
                                        Button {
                                            viewModel.revealMediaInFinder(item)
                                        } label: {
                                            Image(systemName: "folder")
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.borderless)
                                        .help("在访达中显示")
                                    }

                                    Button {
                                        viewModel.togglePin(item)
                                    } label: {
                                        Image(systemName: item.isPinned ? "pin.fill" : "pin")
                                            .foregroundStyle(item.isPinned ? .orange : .secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(8)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(height: min(max(CGFloat(viewModel.items.count) * 58 + 8, 96), 340))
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
            .frame(width: 360)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MacMediaThumbnail: View {
    let image: NSImage?
    let isVideo: Bool

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(.quaternary)
                Image(systemName: isVideo ? "video.fill" : "photo")
                    .foregroundStyle(.secondary)
            }
            if isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct ChannelStatusBadge: View {
    let label: String
    let active: Bool

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .foregroundStyle(active ? .primary : .secondary)
        }
    }
}

private struct MacSyncSettingsView: View {
    @Bindable var viewModel: MacAppViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("局域网直连 (LAN)", isOn: $viewModel.lanEnabled)
                Toggle("加密中继 (Relay)", isOn: $viewModel.relayEnabled)
                TextField("wss://clipnest-relay.fawen.workers.dev", text: $viewModel.relayURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)

                Toggle("iCloud 云端同步 (CloudKit)", isOn: $viewModel.cloudKitEnabled)

                Divider()

                Text("多设备配对（房间指纹：\(viewModel.roomFingerprint)）")
                    .font(.caption.weight(.semibold))
                Text("确保 Mac 与手机/iPad 的「房间指纹」一致即可秒传文字、图片和视频。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    SecureField("输入自定义同步口令", text: $viewModel.passphraseInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("应用口令") {
                        viewModel.applyPassphrase()
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 8) {
                    Button("复制同步密钥") {
                        viewModel.copySyncKeyToPasteboard()
                    }
                    .buttonStyle(.bordered)
                    Button("粘贴导入密钥") {
                        viewModel.importSyncKeyFromPasteboard()
                    }
                    .buttonStyle(.bordered)
                }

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
        .frame(height: 310)
    }
}
