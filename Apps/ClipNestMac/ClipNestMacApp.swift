import AppKit
import ClipNestCore
import OSLog
import ServiceManagement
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
        let lan = defaults.object(forKey: Keys.lanEnabled) != nil ? defaults.bool(forKey: Keys.lanEnabled) : true
        let relay = defaults.object(forKey: Keys.relayEnabled) != nil ? defaults.bool(forKey: Keys.relayEnabled) : true
        let url = defaults.string(forKey: Keys.relayURL) ?? AppGroupConfig.defaultRelayURLString
        let cloudKit = defaults.object(forKey: Keys.cloudKitEnabled) != nil ? defaults.bool(forKey: Keys.cloudKitEnabled) : false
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
        RelayEndpoint.baseURL(from: relayURL)
    }

    var activeChannelsSummary: String {
        var names: [String] = []
        if lanEnabled { names.append("局域网") }
        if relayEnabled, normalizedRelayURL != nil { names.append("云中继") }
        if cloudKitEnabled { names.append("iCloud") }
        return names.isEmpty ? "仅本地模式" : names.joined(separator: " · ")
    }
}

private func macChannelDisplayName(_ channel: SyncChannelKind) -> String {
    switch channel {
    case .lan: return "局域网"
    case .relay: return "云中继"
    case .cloudKit: return "iCloud"
    }
}

@MainActor
@Observable
final class MacAppViewModel {
    private static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    var items: [ClipItem] = []
    var isMonitoring = true
    var isPulling = false
    var statusText = "正在连接同步通道…"
    var showingSettings = false
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var iCloudDiagnostics = ICloudDiagnostics()
    var keyMismatchWarning = false

    var nextExpiration: Date? { items.lazy.compactMap(\.expiresAt).min() }

    var lanEnabled: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var launchAtLoginEnabled = false
    var launchAtLoginRequiresApproval = false
    var passphraseInput = ""
    private(set) var appliedRelayURL: String

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto
    private let monitor: MacClipboardMonitor

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var coordinatorGeneration: UInt64 = 0
    private var restartTask: Task<Void, Never>?
    private var statusPollTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var syncKeyPasteboardExport: (changeCount: Int, identifier: Data)?
    private var syncKeyPasteboardExpiry: Task<Void, Never>?

    init() {
        let prefs = MacSyncPreferences.load()
        self.lanEnabled = prefs.lanEnabled
        self.relayEnabled = prefs.relayEnabled
        self.relayURL = prefs.relayURL
        self.appliedRelayURL = prefs.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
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
        self.refreshLaunchAtLoginStatus()

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearExportedSyncKey() }
        }

        monitor.onLocalCopy = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                do {
                    let report = try await self.coordinator.captureLocalText(text)
                    await self.refreshRuntimeStatus()
                    self.statusText = self.deliveryStatusText(for: report, mediaPrefix: nil)
                    if !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit {
                        syncLogger.info("Synced local text (room=\(self.roomFingerprint, privacy: .private))")
                    } else {
                        syncLogger.warning("Captured local text locally only; no sync channel succeeded (room=\(self.roomFingerprint, privacy: .private))")
                    }
                } catch {
                    self.statusText = "同步失败：\(error.localizedDescription)"
                    syncLogger.error("Failed to capture/sync local text: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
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
                    await self.refreshRuntimeStatus()
                    self.statusText = self.deliveryStatusText(for: report, mediaPrefix: "图片")
                    if !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit {
                        syncLogger.info("Synced local image (\(media.data.count) B)")
                    } else {
                        syncLogger.warning("Saved local image (\(media.data.count) B) locally only")
                    }
                } catch {
                    self.statusText = "图片同步失败：\(error.localizedDescription)"
                    syncLogger.error("Failed to capture/sync local image: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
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
                    self.statusText = self.deliveryStatusText(for: report, mediaPrefix: "视频")
                    if !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit {
                        syncLogger.info("Synced local video (\(media.data.count) B)")
                    } else {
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
                self.discardExpiredItems()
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

    var hasUnsavedRelayURL: Bool {
        relayURL.trimmingCharacters(in: .whitespacesAndNewlines) != appliedRelayURL
    }

    var isDefaultRelayURL: Bool {
        relayURL.trimmingCharacters(in: .whitespacesAndNewlines) == AppGroupConfig.defaultRelayURLString
    }

    var hasAnySyncChannelEnabled: Bool {
        lanEnabled || (relayEnabled && isRelayURLValid) || cloudKitEnabled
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

    private func deliveryStatusText(for report: SyncDeliveryReport, mediaPrefix: String?) -> String {
        var channels: [String] = []
        if report.realtimeChannelsUsed.contains(.lan) { channels.append("局域网") }
        if report.realtimeChannelsUsed.contains(.relay) { channels.append("云中继") }
        if report.archivedToCloudKit { channels.append("iCloud") }
        let prefix = mediaPrefix ?? ""
        if !channels.isEmpty {
            return "\(prefix)已同步至 \(channels.joined(separator: " · "))"
        }
        if report.cloudError != nil {
            return "\(prefix)已保存到本地（iCloud 同步暂不可用）"
        }
        if !hasAnySyncChannelEnabled {
            return "\(prefix)已保存到本地（仅本地模式）"
        }
        return "\(prefix)已保存到本地（等待通道连接）"
    }

    /// Actively pulls the latest encrypted records from ALL currently enabled sync channels
    /// (云中继 + iCloud; 局域网 uses real-time peer-to-peer push).
    func pullLatestFromEnabledChannels() {
        guard !isPulling else { return }
        guard hasAnySyncChannelEnabled else {
            statusText = "当前为仅本地模式，请先开启至少一种同步方式"
            return
        }
        Task {
            isPulling = true
            defer { isPulling = false }

            statusText = "正在拉取最新内容…"
            let beforeIDs = Set(items.map(\.id))
            let expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
            var otherRoomCount = 0
            var pulledChannels: [String] = []

            if relayEnabled,
               let relayURL = currentPreferences.normalizedRelayURL,
               let roomAuth = try? crypto.deriveRoomAuthToken(),
               let blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: roomAuth),
               let roomID = try? crypto.deriveRoomID() {
                pulledChannels.append("云中继")
                if let envelopes = try? await blobClient.fetchRecentEnvelopes(
                    roomID: roomID,
                    deviceID: deviceID,
                    roomAuthToken: roomAuth
                ) {
                    for env in envelopes where env.senderDeviceID != deviceID {
                        if let expectedRoom, env.roomID.lowercased() != expectedRoom {
                            otherRoomCount += 1
                            continue
                        }
                        await coordinator.handleIncoming(envelope: env, via: .relay)
                    }
                }
            }

            if cloudKitEnabled, let activeCloudKit = cloudKitTransport {
                pulledChannels.append("iCloud")
                if let report = try? await activeCloudKit.pullRecentWithReport(limit: 20) {
                    for env in report.envelopes where env.senderDeviceID != deviceID {
                        if let expectedRoom, env.roomID.lowercased() != expectedRoom {
                            otherRoomCount += 1
                            continue
                        }
                        await coordinator.handleIncoming(envelope: env, via: .cloudKit)
                    }
                }
            }

            await reload()
            await refreshRuntimeStatus()
            let imported = items.filter { !beforeIDs.contains($0.id) }.count

            if imported > 0 {
                statusText = "已拉取 \(imported) 条新内容"
            } else if otherRoomCount > 0 {
                statusText = "发现其他设备记录，但房间指纹不一致（本机 \(roomFingerprint)）"
            } else if pulledChannels.isEmpty {
                statusText = "当前仅开启局域网，同网复制将自动秒传"
            } else {
                statusText = "已是最新（已检查 \(pulledChannels.joined(separator: " · "))）"
            }
        }
    }

    func syncICloudSilentlyIfNeeded() {
        guard cloudKitEnabled, let activeCloudKit = cloudKitTransport else { return }
        Task {
            _ = try? await activeCloudKit.pullRecentWithReport(limit: 20)
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func copyDebugDiagnostics() {
        let text = """
        [ClipNest Mac Debug]
        房间指纹: \(roomFingerprint)
        已开启通道: \(activeChannelsSummary)
        连接状态: 局域网=\(runtimeStatus.lanConnected) · 云中继=\(runtimeStatus.relayConnected) · iCloud=\(runtimeStatus.cloudKitAvailable)
        iCloud 账户: \(iCloudDiagnostics.accountStatus)
        iCloud 缓存键数: \(iCloudDiagnostics.kvsKeyCount)
        iCloud 最近上传: \(iCloudDiagnostics.lastUploadResult)
        iCloud 最近拉取: \(iCloudDiagnostics.lastPullResult)
        """
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        monitor.markCurrentPasteboardHandled()
        statusText = "已复制调试信息"
    }

    func setChannelEnabled(_ channel: SyncChannelKind, _ enabled: Bool) {
        let changed: Bool
        let displayName = macChannelDisplayName(channel)
        switch channel {
        case .lan:
            changed = lanEnabled != enabled
            lanEnabled = enabled
        case .relay:
            changed = relayEnabled != enabled
            relayEnabled = enabled
        case .cloudKit:
            changed = cloudKitEnabled != enabled
            cloudKitEnabled = enabled
        }
        guard changed else { return }

        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmedURL
        appliedRelayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()

        let action = enabled ? "已开启" : "已关闭"
        let message: String
        if channel == .relay, enabled, prefs.normalizedRelayURL == nil {
            message = "云中继地址须使用 wss:// 或 https://"
        } else if !hasAnySyncChannelEnabled {
            message = "\(action)\(displayName) · 仅本地模式"
        } else {
            message = "\(action)\(displayName) · 当前：\(prefs.activeChannelsSummary)"
        }
        restartCoordinator(with: prefs, statusMessage: message)
    }

    func toggleChannel(_ channel: SyncChannelKind) {
        switch channel {
        case .lan:
            setChannelEnabled(.lan, !lanEnabled)
        case .relay:
            setChannelEnabled(.relay, !relayEnabled)
        case .cloudKit:
            setChannelEnabled(.cloudKit, !cloudKitEnabled)
        }
    }

    func resetDefaultRelayURL() {
        relayURL = AppGroupConfig.defaultRelayURLString
        applySyncSettings()
    }

    func commitPendingRelayURLIfNeeded() {
        guard hasUnsavedRelayURL else { return }
        applySyncSettings()
    }

    func copyRoomFingerprintToPasteboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(roomFingerprint, forType: .string)
        monitor.markCurrentPasteboardHandled()
        statusText = "已复制房间指纹 \(roomFingerprint)"
    }

    func refreshLaunchAtLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLoginEnabled = true
            launchAtLoginRequiresApproval = false
        case .requiresApproval:
            launchAtLoginEnabled = true
            launchAtLoginRequiresApproval = true
        case .notRegistered, .notFound:
            launchAtLoginEnabled = false
            launchAtLoginRequiresApproval = false
        @unknown default:
            launchAtLoginEnabled = false
            launchAtLoginRequiresApproval = false
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
            if launchAtLoginRequiresApproval {
                statusText = "请在「系统设置 → 登录项」中允许剪存开机启动"
            } else {
                statusText = launchAtLoginEnabled ? "已开启开机自动启动" : "已关闭开机自动启动"
            }
        } catch {
            refreshLaunchAtLoginStatus()
            statusText = "开机启动设置失败：\(error.localizedDescription)"
            syncLogger.error("Failed to update SMAppService.mainApp (\(enabled, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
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
        appliedRelayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()

        restartCoordinator(with: prefs, statusMessage: (prefs.relayEnabled && prefs.normalizedRelayURL == nil)
            ? "云中继地址须使用 wss:// 或 https://"
            : "同步已更新：\(prefs.activeChannelsSummary)")
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            statusText = "导出同步密钥失败"
            return
        }
        let item = NSPasteboardItem()
        let identifier = Data(UUID().uuidString.utf8)
        item.setString(ClipItem.syncKeyPrefix + keyBase64, forType: .string)
        item.setData(identifier, forType: Self.concealedPasteboardType)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            statusText = "复制同步密钥失败"
            return
        }
        syncKeyPasteboardExport = (pasteboard.changeCount, identifier)
        syncKeyPasteboardExpiry?.cancel()
        syncKeyPasteboardExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ClipItem.syncKeyPasteboardLifetime))
            guard !Task.isCancelled else { return }
            self?.clearExportedSyncKey()
        }
        monitor.markCurrentPasteboardHandled()
        statusText = "已复制同步密钥，请在 2 分钟内到其他设备导入"
    }

    private func clearExportedSyncKey() {
        guard let export = syncKeyPasteboardExport else { return }
        syncKeyPasteboardExport = nil
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == export.changeCount,
              pasteboard.data(forType: Self.concealedPasteboardType) == export.identifier,
              pasteboard.changeCount == export.changeCount else { return }
        pasteboard.clearContents()
        monitor.markCurrentPasteboardHandled()
    }

    func importSyncKeyFromPasteboard() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            statusText = "剪贴板里没有同步密钥"
            return
        }
        let payload = ClipItem.isExcludedSecretText(raw) ? String(raw.dropFirst(ClipItem.syncKeyPrefix.count)) : raw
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
        guard item.canUseContent() else { return }
        if item.kind == .image || item.kind == .video {
            Task {
                guard let url = await coordinator.ensureLocalMediaURL(for: item), item.canUseContent() else {
                    statusText = "媒体仍在下载中，请稍候"
                    return
                }
                let image = item.kind == .image ? NSImage(contentsOf: url) : nil
                guard item.canUseContent() else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                if let image {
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
        guard item.canUseContent() else { return }
        Task {
            guard let url = await coordinator.ensureLocalMediaURL(for: item) else {
                statusText = "媒体文件尚未就绪"
                return
            }
            guard item.canUseContent() else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func togglePin(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        Task {
            _ = try? await store.togglePin(id: item.id)
            await reload()
        }
    }

    func reload() async {
        let recent = (try? await coordinator.recentItems(limit: 50)) ?? []
        let now = Date()
        items = recent.filter { $0.canUseContent(at: now) }
    }

    func discardExpiredItems() {
        let now = Date()
        guard let expiration = nextExpiration, expiration <= now else { return }
        items.removeAll { !$0.canUseContent(at: now) }
    }

    func refreshRuntimeStatus() async {
        runtimeStatus = await coordinator.runtimeStatus()
        roomFingerprint = crypto.roomFingerprint()
        if let activeCloudKit = cloudKitTransport {
            iCloudDiagnostics = await activeCloudKit.diagnostics()
        } else {
            iCloudDiagnostics = ICloudDiagnostics(accountStatus: "已关闭")
        }
    }

    private func restartCoordinator(with prefs: MacSyncPreferences, statusMessage: String) {
        coordinatorGeneration &+= 1
        let generation = coordinatorGeneration
        let priorTask = restartTask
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

        restartTask = Task {
            await priorTask?.value
            await previousCoordinator.stop()
            guard self.coordinatorGeneration == generation else { return }
            await startCurrentCoordinator()
            guard self.coordinatorGeneration == generation else { return }
            await reload()
            await refreshRuntimeStatus()
        }
    }

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                await self.refreshRuntimeStatus()
                tick += 1
                // Gentle periodic iCloud sync poll (~12s) when iCloud is enabled so iCloud-only mode
                // stays fresh even if macOS coalesces external KVS notifications.
                if tick % 4 == 0, let activeCloudKit = self.cloudKitTransport {
                    _ = try? await activeCloudKit.pullRecent(limit: 20)
                }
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
            guard let item = items.first(where: { $0.id == itemID }), item.canUseContent(),
                  item.localMediaFileName == localFileName else { return }
            if items.first?.id == itemID {
                let url = mediaStore.fileURL(for: localFileName)
                let image = NSImage(contentsOf: url)
                guard item.canUseContent() else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                if let image {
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
        guard item.canUseContent() else { return }
        keyMismatchWarning = false
        if item.kind == .image || item.kind == .video {
            if let localName = item.localMediaFileName {
                let url = mediaStore.fileURL(for: localName)
                let image = item.kind == .image ? NSImage(contentsOf: url) : nil
                guard item.canUseContent() else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                if let image {
                    pb.writeObjects([image, url as NSURL])
                } else {
                    pb.writeObjects([url as NSURL])
                }
                monitor.markCurrentPasteboardHandled()
                statusText = "刚经 \(macChannelDisplayName(channel)) 收到\(item.kind == .video ? "视频" : "图片")（来自 \(item.originDeviceName)）"
            } else {
                statusText = "收到来自 \(item.originDeviceName) 的\(item.kind == .video ? "视频" : "大图")，正在解密下载…"
            }
        } else if let text = item.text {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            monitor.markCurrentPasteboardHandled()
            statusText = "刚经 \(macChannelDisplayName(channel)) 收到来自 \(item.originDeviceName)"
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
        let credentials = try? crypto.transportCredentials()

        let lan: LANTransport? = if preferences.lanEnabled, let credentials {
            LANTransport(deviceID: deviceID, credentials: credentials.lan)
        } else {
            nil
        }

        let relay: (any SyncTransport)?
        let blobClient: RelayBlobClient?
        if preferences.relayEnabled, let credentials, let relayURL = preferences.normalizedRelayURL {
            relay = RelayTransport(
                baseURL: relayURL,
                roomID: credentials.roomID,
                deviceID: deviceID,
                roomAuthToken: credentials.roomAuthToken
            )
            blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: credentials.roomAuthToken)
        } else {
            relay = nil
            blobClient = nil
        }

        let cloudKit: CloudKitTransport? = preferences.cloudKitEnabled && credentials != nil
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
}

@main
struct ClipNestMacApp: App {
    @State private var viewModel = MacAppViewModel()

    var body: some Scene {
        MenuBarExtra("剪存", systemImage: "doc.on.clipboard") {
            let expiration = viewModel.nextExpiration
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(viewModel.showingSettings ? "设置" : "剪存 ClipNest")
                        .font(.headline)
                    Spacer()

                    if !viewModel.showingSettings {
                        Button {
                            viewModel.pullLatestFromEnabledChannels()
                        } label: {
                            HStack(spacing: 3) {
                                if viewModel.isPulling {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.down.circle")
                                }
                                Text("拉取")
                                    .font(.callout)
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(viewModel.isPulling)
                        .help("从所有已开启的同步方式拉取最新内容")

                        Button(viewModel.isMonitoring ? "暂停" : "恢复") {
                            viewModel.toggleMonitoring()
                        }
                        .buttonStyle(.borderless)
                    }

                    Button {
                        if viewModel.showingSettings {
                            viewModel.commitPendingRelayURLIfNeeded()
                        }
                        viewModel.showingSettings.toggle()
                    } label: {
                        Image(systemName: viewModel.showingSettings ? "xmark" : "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help(viewModel.showingSettings ? "返回剪贴板列表" : "设置")
                }

                HStack(spacing: 6) {
                    ChannelTogglePill(
                        label: "局域网",
                        enabled: viewModel.lanEnabled,
                        connected: viewModel.runtimeStatus.lanConnected,
                        helpText: viewModel.lanEnabled
                            ? "局域网（\(viewModel.runtimeStatus.lanConnected ? "已连接" : "等待同网设备")）· 点击关闭"
                            : "局域网（已关闭）· 点击开启"
                    ) {
                        viewModel.toggleChannel(.lan)
                    }

                    ChannelTogglePill(
                        label: "云中继",
                        enabled: viewModel.relayEnabled,
                        connected: viewModel.runtimeStatus.relayConnected,
                        helpText: viewModel.relayEnabled
                            ? "云中继（\(viewModel.runtimeStatus.relayConnected ? "已连接" : (viewModel.isRelayURLValid ? "连接中" : "地址无效"))）· 点击关闭"
                            : "云中继（已关闭）· 点击开启"
                    ) {
                        viewModel.toggleChannel(.relay)
                    }

                    ChannelTogglePill(
                        label: "iCloud",
                        enabled: viewModel.cloudKitEnabled,
                        connected: viewModel.runtimeStatus.cloudKitAvailable,
                        helpText: viewModel.cloudKitEnabled
                            ? "iCloud（\(viewModel.runtimeStatus.cloudKitAvailable ? "已就绪" : "检测中")）· 点击关闭"
                            : "iCloud（已关闭）· 点击开启"
                    ) {
                        viewModel.toggleChannel(.cloudKit)
                    }

                    Spacer(minLength: 4)

                    Button {
                        viewModel.copyRoomFingerprintToPasteboard()
                    } label: {
                        Text("房间 \(viewModel.roomFingerprint)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("点击复制房间指纹")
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
            .frame(width: 380)
            .onAppear {
                viewModel.discardExpiredItems()
                viewModel.syncICloudSilentlyIfNeeded()
            }
            .task(id: expiration) {
                guard let expiration else { return }
                while expiration > .now, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow), tolerance: .zero)
                }
                guard !Task.isCancelled else { return }
                viewModel.discardExpiredItems()
            }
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

private struct ChannelTogglePill: View {
    let label: String
    let enabled: Bool
    let connected: Bool
    let helpText: String
    let action: () -> Void

    private var dotColor: Color {
        guard enabled else { return .secondary.opacity(0.35) }
        return connected ? .green : .orange
    }

    private var fillColor: Color {
        guard enabled else { return .secondary.opacity(0.08) }
        return connected ? .green.opacity(0.14) : .orange.opacity(0.12)
    }

    private var strokeColor: Color {
        guard enabled else { return .secondary.opacity(0.2) }
        return connected ? .green.opacity(0.32) : .orange.opacity(0.28)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(enabled ? .primary : .secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(fillColor, in: Capsule())
            .overlay(Capsule().strokeBorder(strokeColor, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("\(label)，\(enabled ? (connected ? "已开启并连接" : "已开启等待连接") : "已关闭")")
        .accessibilityHint("点击切换开关")
    }
}

private struct ChannelSettingCard<ExtraContent: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    let statusLabel: String
    let statusColor: Color
    @Binding var isOn: Bool
    @ViewBuilder let extraContent: () -> ExtraContent

    init(
        icon: String,
        title: String,
        subtitle: String,
        statusLabel: String,
        statusColor: Color,
        isOn: Binding<Bool>,
        @ViewBuilder extraContent: @escaping () -> ExtraContent = { EmptyView() }
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.statusLabel = statusLabel
        self.statusColor = statusColor
        self._isOn = isOn
        self.extraContent = extraContent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(isOn ? statusColor : .secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.callout.weight(.medium))
                        Text(statusLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(statusColor.opacity(0.14), in: Capsule())
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Toggle("", isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            extraContent()
        }
        .padding(9)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct MacSyncSettingsView: View {
    @Bindable var viewModel: MacAppViewModel
    @State private var showDebugSection = false

    private var lanBinding: Binding<Bool> {
        Binding(
            get: { viewModel.lanEnabled },
            set: { viewModel.setChannelEnabled(.lan, $0) }
        )
    }

    private var relayBinding: Binding<Bool> {
        Binding(
            get: { viewModel.relayEnabled },
            set: { viewModel.setChannelEnabled(.relay, $0) }
        )
    }

    private var cloudKitBinding: Binding<Bool> {
        Binding(
            get: { viewModel.cloudKitEnabled },
            set: { viewModel.setChannelEnabled(.cloudKit, $0) }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { viewModel.launchAtLoginEnabled },
            set: { viewModel.setLaunchAtLogin($0) }
        )
    }

    private var launchAtLoginStatus: (String, Color) {
        if viewModel.launchAtLoginRequiresApproval { return ("需系统允许", .orange) }
        return viewModel.launchAtLoginEnabled ? ("已开启", .green) : ("已关闭", .secondary)
    }

    private var lanStatus: (String, Color) {
        guard viewModel.lanEnabled else { return ("已关闭", .secondary) }
        return viewModel.runtimeStatus.lanConnected ? ("已连接", .green) : ("等待设备", .orange)
    }

    private var relayStatus: (String, Color) {
        guard viewModel.relayEnabled else { return ("已关闭", .secondary) }
        if !viewModel.isRelayURLValid { return ("地址无效", .orange) }
        return viewModel.runtimeStatus.relayConnected ? ("已连接", .green) : ("连接中", .orange)
    }

    private var cloudKitStatus: (String, Color) {
        guard viewModel.cloudKitEnabled else { return ("已关闭", .secondary) }
        return viewModel.runtimeStatus.cloudKitAvailable ? ("已就绪", .green) : ("检测中", .orange)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("同步连接方式")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("开关立即生效")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                ChannelSettingCard(
                    icon: "wifi",
                    title: "局域网",
                    subtitle: "同 Wi-Fi 点对点极速直连",
                    statusLabel: lanStatus.0,
                    statusColor: lanStatus.1,
                    isOn: lanBinding
                )

                ChannelSettingCard(
                    icon: "bolt.horizontal.circle",
                    title: "云中继",
                    subtitle: "跨网络端到端加密实时同步",
                    statusLabel: relayStatus.0,
                    statusColor: relayStatus.1,
                    isOn: relayBinding
                ) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            TextField("wss://clipnest-relay.fawen.workers.dev", text: $viewModel.relayURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .onSubmit {
                                    viewModel.applySyncSettings()
                                }

                            Button("应用") {
                                viewModel.applySyncSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!viewModel.hasUnsavedRelayURL)

                            if !viewModel.isDefaultRelayURL {
                                Button("默认") {
                                    viewModel.resetDefaultRelayURL()
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help("恢复默认中继地址")
                            }
                        }

                        if viewModel.relayEnabled && !viewModel.isRelayURLValid {
                            Text("请输入有效的 wss:// 或 https:// 地址（明文仅限本机回环）。")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    .opacity(viewModel.relayEnabled ? 1 : 0.65)
                }

                ChannelSettingCard(
                    icon: "icloud",
                    title: "iCloud",
                    subtitle: "通过 Apple 账户私人云端同步",
                    statusLabel: cloudKitStatus.0,
                    statusColor: cloudKitStatus.1,
                    isOn: cloudKitBinding
                )

                if !viewModel.hasAnySyncChannelEnabled {
                    Label("所有连接方式已关闭，当前仅在本地保存剪贴板历史。", systemImage: "internaldrive")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }

                Divider()

                Text("通用设置")
                    .font(.caption.weight(.semibold))

                ChannelSettingCard(
                    icon: "power",
                    title: "开机自动启动",
                    subtitle: "登录 macOS 后自动在菜单栏后台常驻",
                    statusLabel: launchAtLoginStatus.0,
                    statusColor: launchAtLoginStatus.1,
                    isOn: launchAtLoginBinding
                ) {
                    if viewModel.launchAtLoginRequiresApproval {
                        HStack {
                            Text("需要在系统「登录项与扩展」中允许剪存。")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("打开系统设置") {
                                viewModel.openLoginItemsSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                Divider()

                HStack {
                    Text("多设备配对（房间指纹：\(viewModel.roomFingerprint)）")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button("复制指纹") {
                        viewModel.copyRoomFingerprintToPasteboard()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
                Text("确保 Mac 与手机/iPad 的「房间指纹」一致即可秒传文字、图片和视频。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    SecureField("输入自定义同步口令", text: $viewModel.passphraseInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            viewModel.applyPassphrase()
                        }
                    Button("应用口令") {
                        viewModel.applyPassphrase()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 8) {
                    Button("复制同步密钥") {
                        viewModel.copySyncKeyToPasteboard()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("粘贴导入密钥") {
                        viewModel.importSyncKeyFromPasteboard()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                    Button("完成") {
                        viewModel.commitPendingRelayURLIfNeeded()
                        viewModel.showingSettings = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 2)

                Divider()

                DisclosureGroup("Debug 调试信息", isExpanded: $showDebugSection) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("通道状态：局域网 \(viewModel.runtimeStatus.lanConnected ? "✓" : "✗") · 云中继 \(viewModel.runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(viewModel.runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("iCloud 账户：\(viewModel.iCloudDiagnostics.accountStatus) · 缓存 \(viewModel.iCloudDiagnostics.kvsKeyCount) 条")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("最近上传：\(viewModel.iCloudDiagnostics.lastUploadResult)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Text("最近拉取：\(viewModel.iCloudDiagnostics.lastPullResult)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Button("复制调试信息") {
                            viewModel.copyDebugDiagnostics()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .padding(.top, 2)
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.trailing, 2)
        }
        .frame(height: 390)
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus()
        }
    }
}
