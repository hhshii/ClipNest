import AppIntents
import ClipNestCore
import UIKit
import WidgetKit

extension Notification.Name {
    static let clipNestIntentDidUpdateStore = Notification.Name("app.fawen.clipnest.intentDidUpdateStore")
}

enum ClipNestIntentHelper {
    private static let pasteboardChangeCountKey = "clipnest.pasteboard.lastHandledChangeCount"

    static func sharedDefaults() -> UserDefaults { UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard }

    static func lastHandledPasteboardChangeCount() -> Int? {
        (sharedDefaults().object(forKey: pasteboardChangeCountKey) as? Int)
            ?? (UserDefaults.standard.object(forKey: pasteboardChangeCountKey) as? Int)
    }

    static func markPasteboardChangeCountHandled(_ count: Int) {
        sharedDefaults().set(count, forKey: pasteboardChangeCountKey)
        UserDefaults.standard.set(count, forKey: pasteboardChangeCountKey)
    }

    @MainActor
    static func hasUnhandledLocalPasteboardChange() -> Bool {
        let current = UIPasteboard.general.changeCount
        guard let persisted = lastHandledPasteboardChangeCount() else { return current > 0 }
        if persisted > current { markPasteboardChangeCountHandled(current); return false }
        return current > 0 && current != persisted
    }

    @MainActor
    static func writeToPasteboard(_ item: ClipItem, image: UIImage? = nil) -> Bool {
        guard item.canUseContent() else { return false }
        let pb = UIPasteboard.general
        // Image `text` is OCR text only; copying an image restores the image itself.
        if let image { pb.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true]) }
        else if item.kind != .image, let text = item.text { pb.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true]) }
        else { return false }
        markPasteboardChangeCountHandled(pb.changeCount)
        return true
    }

    static func notifyStoreUpdated() async {
        WidgetCenter.shared.reloadAllTimelines()
        await MainActor.run { NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil) }
    }
}

/// Foreground intent: captures pasteboard text/image, publishes via `ExtensionClipPublisher`, and reloads widgets.
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "推送当前剪贴板到电脑"
    static let description = IntentDescription("立即读取当前剪贴板的文字或图片，加密同步到其他设备并刷新小组件。")
    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = AppGroupConfig.loadOrCreateDeviceID(), prefs = AppleSyncPreferences.load(preferShared: true)
        let deviceName = await MainActor.run { UIDevice.current.name }
        let client = prefs.relayClient(roomAuthToken: (try? crypto.sessionCredentials())?.roomAuthToken)
        let publisher = ExtensionClipPublisher(
            store: SQLiteClipStore(), mediaStore: MediaFileStore(), crypto: crypto,
            client: client, cloudPolicy: prefs.cloudKitEnabled ? ICloudCleanupPolicy.load() : nil
        )

        let (pasteText, pasteImage, changeCount): (String?, UIImage?, Int) = await MainActor.run {
            let pb = UIPasteboard.general, count = pb.changeCount
            if pb.hasStrings, let str = pb.string, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (str, nil, count) }
            if pb.hasImages, let img = pb.image { return (nil, img, count) }
            if !pb.hasStrings, pb.hasURLs, let url = pb.url, !url.isFileURL { return (url.absoluteString, nil, count) }
            return (nil, nil, count)
        }

        if let text = pasteText {
            ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
            if ClipItem.isExcludedSecretText(text) { return .result(dialog: "同步密钥不会自动收录到剪贴板历史。") }
            let classified = ContentClassifier.classify(text: text)
            let item = ClipItem(kind: classified.kind, text: text, originDeviceID: deviceID, originDeviceName: deviceName, tags: classified.tags)
            let channels = try await publisher.saveAndPublish(item, manual: true) ?? []
            await ClipNestIntentHelper.notifyStoreUpdated()
            return .result(dialog: channels.isEmpty ? "已保存到本地剪贴板历史。" : "已保存并同步到其他设备。")
        }

        let maxBytes = (client == nil && prefs.cloudKitEnabled) ? SyncCoordinator.maxCloudKitImageBytes : 25 * 1024 * 1024
        if let image = pasteImage, let jpeg = ClipImageEncoding.jpegData(from: image, maxBytes: maxBytes) {
            ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
            let item = ClipItem(
                kind: .image, thumbnailData: ClipImageEncoding.thumbnailJPEGData(from: image),
                mediaFileName: "clipboard.jpg", mediaMimeType: "image/jpeg", mediaByteSize: jpeg.count,
                originDeviceID: deviceID, originDeviceName: deviceName, tags: ["image"]
            )
            let cloudImage = (prefs.cloudKitEnabled && jpeg.count > SyncCoordinator.maxCloudKitImageBytes)
                ? ClipImageEncoding.jpegData(from: image, maxBytes: SyncCoordinator.maxCloudKitImageBytes) : nil
            let channels = try await publisher.saveAndPublish(item, media: jpeg, cloudImage: cloudImage, manual: true) ?? []
            await ClipNestIntentHelper.notifyStoreUpdated()
            return .result(dialog: channels.isEmpty ? "图片已保存到剪存。" : "图片已加密同步到其他设备。")
        }

        return .result(dialog: "当前剪贴板没有可同步的文字或图片。")
    }
}

/// Background-capable widget & control intent: pulls latest clips via Relay and/or iCloud KVS without opening the app.
struct PullLatestClipIntent: AppIntent {
    static let title: LocalizedStringResource = "刷新剪存记录"
    static let description = IntentDescription("后台静默拉取其他设备最新复制的文字或图片，更新小组件列表并写入本机剪贴板。")
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = SQLiteClipStore(), mediaStore = MediaFileStore()
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = AppGroupConfig.loadOrCreateDeviceID(), prefs = AppleSyncPreferences.load(preferShared: true)
        guard let creds = try? crypto.sessionCredentials() else { return .result(dialog: "同步密钥未就绪。") }
        let blobClient = prefs.relayClient(roomAuthToken: creds.roomAuthToken)
        guard blobClient != nil || prefs.cloudKitEnabled else { return .result(dialog: "同步通道尚未启用或配置。") }

        let relayBatch = (try? await blobClient?.fetchRecentEnvelopes(roomID: creds.roomID, deviceID: deviceID, roomAuthToken: creds.roomAuthToken, limit: 8)) ?? []
        let kvsBatch = prefs.cloudKitEnabled ? CloudKitTransport.readEnvelopesFromKVS(limit: 8) : []
        let coordinator = SyncCoordinator(
            deviceID: deviceID, deviceName: await MainActor.run { UIDevice.current.name },
            store: store, mediaStore: mediaStore, crypto: crypto, blobClient: blobClient
        )

        var importedIDs: Set<UUID> = []
        for (batch, ch) in [(relayBatch, SyncChannelKind.relay), (kvsBatch, SyncChannelKind.cloudKit)] where !batch.isEmpty {
            importedIDs.formUnion(await coordinator.handleIncomingBatch(batch, via: ch, downloadRemoteMedia: false, source: .backfill).map(\.id))
        }

        let items = (try? await store.list()) ?? []
        guard let newest = items.filter({ importedIDs.contains($0.id) && $0.canUseContent() }).max(by: { $0.createdAt < $1.createdAt }) else {
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "暂未收到其他设备的新剪贴板内容。")
        }

        let hasUnhandled = await ClipNestIntentHelper.hasUnhandledLocalPasteboardChange()
        let canAutoWrite = prefs.autoWriteRemoteToPasteboard && !hasUnhandled
        if canAutoWrite {
            if newest.kind != .image, newest.text != nil, await ClipNestIntentHelper.writeToPasteboard(newest) {
                await ClipNestIntentHelper.notifyStoreUpdated()
                return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的文本，可直接粘贴。")
            }
            if newest.kind == .image, let url = await coordinator.ensureLocalMediaURL(for: newest),
               let data = try? Data(contentsOf: url), let image = UIImage(data: data),
               await ClipNestIntentHelper.writeToPasteboard(newest, image: image) {
                await ClipNestIntentHelper.notifyStoreUpdated()
                return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的图片，可直接粘贴。")
            }
        }

        await ClipNestIntentHelper.notifyStoreUpdated()
        guard newest.canUseContent() else { return .result(dialog: "最新收到的剪贴板内容已过期。") }
        if !canAutoWrite { return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的新内容（已保留本机剪贴板）。") }
        return .result(dialog: "已收到来自 \(newest.originDeviceName) 的媒体，打开剪存即可查看。")
    }
}

/// Interactive widget intent: copies a specific clip from shared history straight to system clipboard.
struct CopyClipByIDIntent: AppIntent {
    static let title: LocalizedStringResource = "复制剪存历史条目"
    static let description = IntentDescription("将指定的历史剪贴板条目写回系统剪贴板。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "条目 ID") var itemIDString: String

    init() { self.itemIDString = "" }
    init(itemID: UUID) { self.itemIDString = itemID.uuidString }

    func perform() async throws -> some IntentResult {
        guard let targetID = UUID(uuidString: itemIDString) else { return .result() }
        let mediaStore = MediaFileStore()
        let items = (try? await SQLiteClipStore().list(limit: 100, query: nil, pinnedOnly: false)) ?? []
        guard let item = items.first(where: { $0.id == targetID }), item.canUseContent() else { return .result() }
        if item.kind == .image {
            if let data = item.localMediaFileName.flatMap(mediaStore.loadData(fileName:)) ?? item.payloadData, let image = UIImage(data: data) {
                _ = await ClipNestIntentHelper.writeToPasteboard(item, image: image)
            }
        } else if item.text != nil {
            _ = await ClipNestIntentHelper.writeToPasteboard(item)
        }
        return .result()
    }
}
