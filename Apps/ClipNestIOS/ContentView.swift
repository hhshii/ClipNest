import AVFoundation
import AVKit
import ClipNestCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

private struct PickedMovieTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mp4" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("clipnest-picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

struct MediaPreviewTarget: Identifiable {
    let id = UUID()
    let item: ClipItem
    let fileURL: URL
}

struct IOSSyncPreferences: Equatable {
    private enum Keys {
        static let lanEnabled = "clipnest.sync.lan.enabled"
        static let relayEnabled = "clipnest.sync.relay.enabled"
        static let relayURL = "clipnest.sync.relay.url"
        static let cloudKitEnabled = "clipnest.sync.cloudkit.enabled"
        static let autoCaptureOnForeground = "clipnest.sync.autocapture.foreground"
        static let autoWriteRemoteToPasteboard = "clipnest.sync.autowrite.remote"
    }

    var lanEnabled: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var autoCaptureOnForeground: Bool
    var autoWriteRemoteToPasteboard: Bool

    static func load(from defaults: UserDefaults = .standard) -> IOSSyncPreferences {
        let lan = defaults.object(forKey: Keys.lanEnabled) as? Bool ?? true
        let relay = defaults.object(forKey: Keys.relayEnabled) as? Bool ?? true
        let url = defaults.string(forKey: Keys.relayURL) ?? AppGroupConfig.defaultRelayURLString
        let cloudKit = defaults.object(forKey: Keys.cloudKitEnabled) as? Bool ?? false
        let autoCapture = defaults.object(forKey: Keys.autoCaptureOnForeground) as? Bool ?? true
        let autoWrite = defaults.object(forKey: Keys.autoWriteRemoteToPasteboard) as? Bool ?? true
        return IOSSyncPreferences(
            lanEnabled: lan,
            relayEnabled: relay,
            relayURL: url,
            cloudKitEnabled: cloudKit,
            autoCaptureOnForeground: autoCapture,
            autoWriteRemoteToPasteboard: autoWrite
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        for target in [defaults, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap({ $0 }) {
            target.set(lanEnabled, forKey: Keys.lanEnabled)
            target.set(relayEnabled, forKey: Keys.relayEnabled)
            target.set(trimmedURL, forKey: Keys.relayURL)
            target.set(cloudKitEnabled, forKey: Keys.cloudKitEnabled)
            target.set(autoCaptureOnForeground, forKey: Keys.autoCaptureOnForeground)
            target.set(autoWriteRemoteToPasteboard, forKey: Keys.autoWriteRemoteToPasteboard)
        }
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
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxImageBytes = 25 * 1024 * 1024

    var items: [ClipItem] = []
    var searchText = ""
    var pinnedOnly = false
    var toastMessage: String?
    var syncPreferences: IOSSyncPreferences
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var keyMismatchWarning = false
    var previewTarget: MediaPreviewTarget?
    var isUploadingMedia = false

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var toastTask: Task<Void, Never>?
    private var statusPollTask: Task<Void, Never>?
    private var lastHandledPasteboardChangeCount: Int = -1
    private var hasStartedOnce = false

    init() {
        let prefs = IOSSyncPreferences.load()
        self.syncPreferences = prefs

        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = UIDevice.current.name
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))

        self.deviceID = deviceID
        self.deviceName = deviceName
        self.crypto = crypto
        self.roomFingerprint = crypto.roomFingerprint()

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

        Task {
            await startCurrentCoordinator()
            hasStartedOnce = true
            await reload()
            await refreshRuntimeStatus()
            await captureSystemPasteboardIfChanged()
            startStatusPolling()
        }
    }

    func handleSceneBecameActive() {
        guard hasStartedOnce else { return }
        Task {
            await reconnectTransports()
            await captureSystemPasteboardIfChanged()
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func thumbnailImage(for item: ClipItem) -> UIImage? {
        if let thumb = item.thumbnailData, let img = UIImage(data: thumb) {
            return img
        }
        if item.kind == .image {
            if let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let img = UIImage(data: data) {
                return img
            }
            if let payload = item.payloadData, let img = UIImage(data: payload) {
                return img
            }
        }
        return nil
    }

    func handlePickedPhotoItems(_ pickerItems: [PhotosPickerItem]) {
        guard !pickerItems.isEmpty else { return }
        Task {
            isUploadingMedia = true
            defer { isUploadingMedia = false }

            for pickerItem in pickerItems {
                let isVideo = pickerItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                if isVideo, let picked = try? await pickerItem.loadTransferable(type: PickedMovieTransferable.self) {
                    defer { try? FileManager.default.removeItem(at: picked.url) }
                    guard let data = try? Data(contentsOf: picked.url),
                          !data.isEmpty,
                          data.count <= Self.maxVideoBytes else {
                        showToast("视频超过 50 MB 上限，无法发送")
                        continue
                    }
                    showToast("正在加密同步视频…")
                    let thumb = await Self.generateVideoThumbnail(for: picked.url)
                    let ext = picked.url.pathExtension.lowercased()
                    let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
                    let report = try? await coordinator.captureLocalVideo(
                        data,
                        thumbnailData: thumb,
                        fileName: "video.\(ext.isEmpty ? "mp4" : ext)",
                        mimeType: mime
                    )
                    if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                        let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        showToast("视频已同步（\(label)）")
                    } else {
                        showToast("视频已保存到本地")
                    }
                } else if let rawData = try? await pickerItem.loadTransferable(type: Data.self),
                          let image = UIImage(data: rawData),
                          let jpeg = Self.compressedJPEGData(from: image, maxBytes: Self.maxImageBytes) {
                    showToast("正在加密同步图片…")
                    let thumb = Self.thumbnailJPEGData(from: image, maxDimension: 240)
                    let report = try? await coordinator.captureLocalImage(
                        jpeg,
                        thumbnailData: thumb,
                        fileName: "photo.jpg",
                        mimeType: "image/jpeg"
                    )
                    if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                        let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        showToast("图片已同步（\(label)）")
                    } else {
                        showToast("图片已保存到本地")
                    }
                }
            }
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func openMediaPreview(_ item: ClipItem) {
        Task {
            showToast("正在准备\(item.kind == .video ? "视频" : "图片")…")
            guard let url = await coordinator.ensureLocalMediaURL(for: item) else {
                showToast("媒体暂不可用或已过期")
                return
            }
            toastMessage = nil
            previewTarget = MediaPreviewTarget(item: item, fileURL: url)
            await reload()
        }
    }

    func captureSystemPasteboardIfChanged() async {
        guard syncPreferences.autoCaptureOnForeground else { return }
        let pasteboard = UIPasteboard.general
        let currentCount = pasteboard.changeCount
        guard currentCount != lastHandledPasteboardChangeCount else { return }

        if pasteboard.hasStrings || pasteboard.hasURLs {
            lastHandledPasteboardChangeCount = currentCount
            if let text = pasteboard.string,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let report = try? await coordinator.captureLocalText(text)
                if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                    let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                    showToast("已自动收录并经 \(label) 同步")
                }
                await reload()
            }
        } else if pasteboard.hasImages {
            lastHandledPasteboardChangeCount = currentCount
            if let image = pasteboard.image,
               let data = Self.compressedJPEGData(from: image, maxBytes: Self.maxImageBytes) {
                let thumb = Self.thumbnailJPEGData(from: image, maxDimension: 240)
                let report = try? await coordinator.captureLocalImage(data, thumbnailData: thumb, fileName: "clipboard.jpg")
                if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                    let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                    showToast("图片已自动收录并经 \(label) 同步")
                }
                await reload()
            }
        }
    }

    func applySyncPreferences(_ updated: IOSSyncPreferences) {
        var sanitized = updated
        sanitized.relayURL = updated.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.save()
        syncPreferences = sanitized

        let message = (sanitized.relayEnabled && sanitized.normalizedRelayURL == nil)
            ? "Relay 地址无效，请输入 wss:// 开头地址"
            : "同步已更新：\(sanitized.activeChannelsSummary)"
        restartCoordinator(with: sanitized, toast: message)
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            showToast("导出同步密钥失败")
            return
        }
        UIPasteboard.general.string = "clipnest-key:\(keyBase64)"
        lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
        showToast("已复制同步密钥，请到 Mac 设置中粘贴导入")
    }

    func importSyncKey(from text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = trimmed.hasPrefix("clipnest-key:")
            ? String(trimmed.dropFirst("clipnest-key:".count))
            : trimmed
        do {
            try crypto.importMasterKeyBase64(payload)
            roomFingerprint = crypto.roomFingerprint()
            keyMismatchWarning = false
            restartCoordinator(with: syncPreferences, toast: "已导入密钥 · 房间 \(roomFingerprint)")
        } catch {
            showToast("同步密钥格式无效")
        }
    }

    func applyPassphrase(_ passphrase: String) {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try crypto.applyPassphrase(trimmed)
            roomFingerprint = crypto.roomFingerprint()
            keyMismatchWarning = false
            restartCoordinator(with: syncPreferences, toast: "口令已生效 · 房间 \(roomFingerprint)")
        } catch {
            showToast("设置同步口令失败")
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func reload() async {
        items = (try? await coordinator.recentItems(
            limit: 100,
            query: searchText.isEmpty ? nil : searchText,
            pinnedOnly: pinnedOnly
        )) ?? []
        WidgetCenter.shared.reloadAllTimelines()
    }

    func refresh() async {
        await reconnectTransports()
        if let activeCloudKit = cloudKitTransport {
            _ = try? await activeCloudKit.pullRecent(limit: 20)
        }
        await captureSystemPasteboardIfChanged()
        await reload()
        await refreshRuntimeStatus()
    }

    func refreshRuntimeStatus() async {
        runtimeStatus = await coordinator.runtimeStatus()
        roomFingerprint = crypto.roomFingerprint()
    }

    func savePastedStrings(_ strings: [String]) {
        Task {
            for text in strings where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let report = try? await coordinator.captureLocalText(text)
                if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                    let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                    showToast("已保存并经 \(label) 同步")
                } else if report?.archivedToCloudKit == true {
                    showToast("已保存并归档至 CloudKit")
                } else {
                    showToast("已保存到本地剪贴板历史")
                }
            }
            lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func handleTap(on item: ClipItem) {
        if item.kind == .video {
            openMediaPreview(item)
        } else if item.kind == .image {
            copy(item)
        } else {
            copy(item)
        }
    }

    func copy(_ item: ClipItem, cleanURL: Bool = false, localOnly: Bool = false) {
        if item.kind == .image {
            Task {
                if let url = await coordinator.ensureLocalMediaURL(for: item),
                   let data = try? Data(contentsOf: url),
                   let image = UIImage(data: data) {
                    UIPasteboard.general.image = image
                    lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
                    showToast("已复制图片到剪贴板")
                } else {
                    showToast("图片正在下载中，请稍候")
                }
            }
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
        lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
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
            if let localName = item.localMediaFileName {
                mediaStore.delete(fileName: localName)
            }
            try? await store.delete(id: item.id)
            await reload()
        }
    }

    private func reconnectTransports() async {
        let previous = coordinator
        let (next, nextCloudKit) = Self.makeCoordinator(
            preferences: syncPreferences,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        coordinator = next
        cloudKitTransport = nextCloudKit
        await previous.stop()
        await startCurrentCoordinator()
    }

    private func restartCoordinator(with prefs: IOSSyncPreferences, toast: String) {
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
        showToast(toast)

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
            showToast("收到其他设备消息但密钥不一致，请在设置里统一口令或密钥")
        case .mediaReady(_, let localFileName):
            if syncPreferences.autoWriteRemoteToPasteboard,
               let data = mediaStore.loadData(fileName: localFileName),
               let image = UIImage(data: data) {
                UIPasteboard.general.image = image
                lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
            }
            showToast("远程媒体已下载完成")
            await reload()
        case .mediaTransferFailed(_, let reason):
            showToast("媒体同步失败：\(reason)")
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind) async {
        keyMismatchWarning = false
        if item.kind == .video {
            showToast("收到来自 \(item.originDeviceName) 的视频（\(channel.rawValue.uppercased())）")
        } else if item.kind == .image {
            if syncPreferences.autoWriteRemoteToPasteboard,
               let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let image = UIImage(data: data) {
                UIPasteboard.general.image = image
                lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
                showToast("已接收图片并写入剪贴板（\(channel.rawValue.uppercased())）")
            } else {
                showToast("收到来自 \(item.originDeviceName) 的图片，正在加载…")
            }
        } else if syncPreferences.autoWriteRemoteToPasteboard, let text = item.text {
            UIPasteboard.general.string = text
            lastHandledPasteboardChangeCount = UIPasteboard.general.changeCount
            showToast("已自动接收来自 \(item.originDeviceName) 并写入剪贴板（\(channel.rawValue.uppercased())）")
        } else {
            showToast("经 \(channel.rawValue.uppercased()) 收到来自 \(item.originDeviceName)")
        }
        await reload()
        await refreshRuntimeStatus()
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private static func generateVideoThumbnail(for url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let cgImage = try? await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.65)
    }

    private static func compressedJPEGData(from image: UIImage, maxBytes: Int) -> Data? {
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= maxBytes {
                return data
            }
        }
        return nil
    }

    private static func thumbnailJPEGData(from image: UIImage, maxDimension: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(size.width, size.height))
        let target = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.65)
    }

    private static func makeCoordinator(
        preferences: IOSSyncPreferences,
        deviceID: String,
        deviceName: String,
        store: FileClipStore,
        mediaStore: MediaFileStore,
        crypto: E2EECrypto
    ) -> (SyncCoordinator, CloudKitTransport?) {
        let lan: (any SyncTransport)? = preferences.lanEnabled
            ? LANTransport(deviceID: deviceID)
            : nil

        let relay: (any SyncTransport)?
        let blobClient: RelayBlobClient?
        if preferences.relayEnabled, let relayURL = preferences.normalizedRelayURL {
            let roomID = (try? crypto.deriveRoomID()) ?? loadOrCreateFallbackRoomID()
            relay = RelayTransport(baseURL: relayURL, roomID: roomID, deviceID: deviceID)
            blobClient = RelayBlobClient(relayBaseURL: relayURL)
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
        let shared = UserDefaults(suiteName: AppGroupConfig.appGroupID)
        if let existing = shared?.string(forKey: key) ?? UserDefaults.standard.string(forKey: key) {
            shared?.set(existing, forKey: key)
            UserDefaults.standard.set(existing, forKey: key)
            return existing
        }
        let fresh = UUID().uuidString
        shared?.set(fresh, forKey: key)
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel = IOSClipViewModel()
    @State private var showingSettings = false
    @State private var pickedPhotos: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        IOSChannelDot(label: "LAN", active: viewModel.runtimeStatus.lanConnected)
                        IOSChannelDot(label: "Relay", active: viewModel.runtimeStatus.relayConnected)
                        Spacer()
                        Text("房间 \(viewModel.roomFingerprint)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    if viewModel.keyMismatchWarning {
                        Button {
                            showingSettings = true
                        } label: {
                            Label("检测到其他设备密钥不一致，点此统一口令或密钥", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                    HStack(spacing: 10) {
                        PhotosPicker(
                            selection: $pickedPhotos,
                            maxSelectionCount: 5,
                            matching: .any(of: [.images, .videos])
                        ) {
                            Label(viewModel.isUploadingMedia ? "正在发送…" : "发图片 / 视频", systemImage: "photo.on.rectangle.angled")
                                .font(.subheadline.weight(.medium))
                        }
                        .disabled(viewModel.isUploadingMedia)

                        Spacer()

                        PasteButton(payloadType: String.self) { strings in
                            viewModel.savePastedStrings(strings)
                        }
                        .labelStyle(.iconOnly)
                    }
                    .padding(.vertical, 2)

                    Button {
                        viewModel.openAppSettings()
                    } label: {
                        Label("前往系统设置开启「从其他 App 粘贴 → 允许」", systemImage: "slider.horizontal.3")
                            .font(.caption)
                    }
                }

                Section(viewModel.pinnedOnly ? "置顶收藏" : "剪贴板历史") {
                    if viewModel.items.isEmpty {
                        ContentUnavailableView(
                            "暂无记录",
                            systemImage: "doc.on.clipboard",
                            description: Text("在 Mac 上复制文字、截图或视频会自动同步到这里，也可点上方直接发图片/视频。")
                        )
                    } else {
                        ForEach(viewModel.items) { item in
                            HStack(spacing: 12) {
                                if item.kind == .image || item.kind == .video {
                                    IOSMediaThumbnail(
                                        image: viewModel.thumbnailImage(for: item),
                                        isVideo: item.kind == .video,
                                        isPendingDownload: item.localMediaFileName == nil && item.remoteBlobID != nil
                                    )
                                }

                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.displayPreview)
                                        .lineLimit(3)
                                        .font(.body)
                                    HStack(spacing: 8) {
                                        if item.isPinned {
                                            Image(systemName: "pin.fill")
                                                .foregroundStyle(.orange)
                                        }
                                        if item.kind == .video {
                                            Image(systemName: "video.fill")
                                        } else if item.kind == .image {
                                            Image(systemName: "photo")
                                        }
                                        Text(item.originDeviceName)
                                        Text("·")
                                        Text(item.createdAt, style: .relative)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if item.kind == .image || item.kind == .video {
                                    Button {
                                        viewModel.openMediaPreview(item)
                                    } label: {
                                        Image(systemName: item.kind == .video ? "play.circle" : "eye")
                                            .font(.title3)
                                            .foregroundStyle(.tint)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                viewModel.handleTap(on: item)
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
            .onChange(of: pickedPhotos) { _, newItems in
                guard !newItems.isEmpty else { return }
                let batch = newItems
                pickedPhotos = []
                viewModel.handlePickedPhotoItems(batch)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    viewModel.handleSceneBecameActive()
                }
            }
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
            .sheet(item: $viewModel.previewTarget) { target in
                MediaPreviewSheet(target: target) {
                    viewModel.copy(target.item)
                }
            }
            .sheet(isPresented: $showingSettings) {
                IOSSyncSettingsSheet(
                    initialPreferences: viewModel.syncPreferences,
                    roomFingerprint: viewModel.roomFingerprint,
                    onCopyKey: { viewModel.copySyncKeyToPasteboard() },
                    onImportKey: { text in viewModel.importSyncKey(from: text) },
                    onApplyPassphrase: { phrase in viewModel.applyPassphrase(phrase) },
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

private struct IOSMediaThumbnail: View {
    let image: UIImage?
    let isVideo: Bool
    let isPendingDownload: Bool

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color(.secondarySystemBackground))
                Image(systemName: isVideo ? "video.fill" : "photo")
                    .foregroundStyle(.secondary)
            }
            if isPendingDownload {
                ProgressView()
                    .tint(.white)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
            } else if isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct MediaPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: MediaPreviewTarget
    let onCopyImage: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if target.item.kind == .video {
                    VideoPlayer(player: AVPlayer(url: target.fileURL))
                        .ignoresSafeArea(edges: .bottom)
                } else if let data = try? Data(contentsOf: target.fileURL),
                          let uiImage = UIImage(data: data) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .padding()
                    }
                } else {
                    ContentUnavailableView("无法预览该媒体", systemImage: "exclamationmark.triangle")
                }
            }
            .navigationTitle(target.item.mediaFileName ?? (target.item.kind == .video ? "视频预览" : "图片预览"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if target.item.kind == .image {
                        Button("拷贝") {
                            onCopyImage()
                        }
                    }
                    ShareLink(item: target.fileURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

private struct IOSChannelDot: View {
    let label: String
    let active: Bool

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(active ? .primary : .secondary)
        }
    }
}

private struct IOSSyncSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: IOSSyncPreferences
    @State private var passphrase = ""
    let roomFingerprint: String
    let onCopyKey: () -> Void
    let onImportKey: (String) -> Void
    let onApplyPassphrase: (String) -> Void
    let onSave: (IOSSyncPreferences) -> Void

    init(
        initialPreferences: IOSSyncPreferences,
        roomFingerprint: String,
        onCopyKey: @escaping () -> Void,
        onImportKey: @escaping (String) -> Void,
        onApplyPassphrase: @escaping (String) -> Void,
        onSave: @escaping (IOSSyncPreferences) -> Void
    ) {
        _draft = State(initialValue: initialPreferences)
        self.roomFingerprint = roomFingerprint
        self.onCopyKey = onCopyKey
        self.onImportKey = onImportKey
        self.onApplyPassphrase = onApplyPassphrase
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("自动同步行为") {
                    Toggle("打开剪存自动读取剪贴板", isOn: $draft.autoCaptureOnForeground)
                    Toggle("收到远程内容自动写入本机剪贴板", isOn: $draft.autoWriteRemoteToPasteboard)
                }

                Section("同步通道") {
                    Toggle("局域网直连 (LAN)", isOn: $draft.lanEnabled)
                    Toggle("加密中继 (Relay)", isOn: $draft.relayEnabled)
                    Toggle("iCloud 云端同步 (CloudKit)", isOn: $draft.cloudKitEnabled)
                }

                Section {
                    TextField(
                        "wss://clipnest-relay.fawen.workers.dev",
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
                        Text("所有文字、图片与视频均在本地完成 AES-256-GCM 加密后转发。")
                    }
                }

                Section {
                    LabeledContent("房间指纹", value: roomFingerprint)

                    HStack {
                        SecureField("输入与其他设备相同的口令", text: $passphrase)
                        Button("应用") {
                            onApplyPassphrase(passphrase)
                            passphrase = ""
                        }
                        .disabled(passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Button("复制同步密钥") {
                        onCopyKey()
                    }

                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first {
                            onImportKey(first)
                        }
                    }
                    .labelStyle(.titleAndIcon)
                } header: {
                    Text("多设备端到端加密配对")
                } footer: {
                    Text("若 Mac 与手机/iPad 的「房间指纹」不一致，在两端输入同一个自定义口令，或一端复制密钥、另一端点击粘贴导入即可立即互通。")
                }
            }
            .navigationTitle("同步设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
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
