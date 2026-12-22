import AppIntents
import ClipNestCore
import UIKit
import WidgetKit

extension Notification.Name {
    static let clipNestIntentDidUpdateStore = Notification.Name("app.fawen.clipnest.intentDidUpdateStore")
}

enum ClipNestIntentHelper {
    private static let pasteboardChangeCountKey = "clipnest.pasteboard.lastHandledChangeCount"

    static func sharedDefaults() -> UserDefaults {
        UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard
    }

    static func lastHandledPasteboardChangeCount() -> Int? {
        let shared = sharedDefaults()
        if let val = shared.object(forKey: pasteboardChangeCountKey) as? Int {
            return val
        }
        return UserDefaults.standard.object(forKey: pasteboardChangeCountKey) as? Int
    }

    static func markPasteboardChangeCountHandled(_ count: Int) {
        sharedDefaults().set(count, forKey: pasteboardChangeCountKey)
        UserDefaults.standard.set(count, forKey: pasteboardChangeCountKey)
    }

    static func deviceID() -> String {
        let shared = sharedDefaults()
        let key = "clipnest.device.id"
        if let existing = shared.string(forKey: key) ?? UserDefaults.standard.string(forKey: key) {
            shared.set(existing, forKey: key)
            return existing
        }
        let fresh = UUID().uuidString
        shared.set(fresh, forKey: key)
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    static func isRelayEnabled() -> Bool {
        let shared = sharedDefaults()
        if let val = shared.object(forKey: "clipnest.sync.relay.enabled") as? Bool {
            return val
        }
        if let val = UserDefaults.standard.object(forKey: "clipnest.sync.relay.enabled") as? Bool {
            return val
        }
        return AppGroupConfig.hasDefaultRelayURL
    }

    static func isCloudKitEnabled() -> Bool {
        let shared = sharedDefaults()
        if let val = shared.object(forKey: "clipnest.sync.cloudkit.enabled") as? Bool {
            return val
        }
        if let val = UserDefaults.standard.object(forKey: "clipnest.sync.cloudkit.enabled") as? Bool {
            return val
        }
        return false
    }

    static func isAutoWriteRemoteEnabled() -> Bool {
        let shared = sharedDefaults()
        if let val = shared.object(forKey: "clipnest.sync.autowrite.remote") as? Bool {
            return val
        }
        if let val = UserDefaults.standard.object(forKey: "clipnest.sync.autowrite.remote") as? Bool {
            return val
        }
        return true
    }

    @MainActor
    static func hasUnhandledLocalPasteboardChange() -> Bool {
        let currentCount = UIPasteboard.general.changeCount
        if let persisted = lastHandledPasteboardChangeCount() {
            if persisted > currentCount {
                markPasteboardChangeCountHandled(currentCount)
                return false
            }
            guard currentCount > 0 else { return false }
            return currentCount != persisted
        }
        return currentCount > 0
    }

    static func relayBlobClient(roomAuthToken: String? = nil) -> RelayBlobClient? {
        guard isRelayEnabled() else { return nil }
        let shared = sharedDefaults()
        let storedURL = (shared.string(forKey: "clipnest.sync.relay.url")
            ?? UserDefaults.standard.string(forKey: "clipnest.sync.relay.url"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawURL = (storedURL?.isEmpty == false ? storedURL! : AppGroupConfig.defaultRelayURLString)
        guard let url = RelayEndpoint.baseURL(from: rawURL) else {
            return nil
        }
        return RelayBlobClient(relayBaseURL: url, roomAuthToken: roomAuthToken)
    }

    static func compressedJPEGData(from image: UIImage, maxBytes: Int = 25 * 1024 * 1024) -> Data? {
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= maxBytes {
                return data
            }
        }
        for maxDim in [1440.0, 1080.0, 800.0, 640.0, 480.0] {
            let size = image.size
            let longest = max(size.width, size.height)
            guard longest > 0 else { return nil }
            let scale = min(1.0, maxDim / longest)
            let target = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
            let renderer = UIGraphicsImageRenderer(size: target)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            for quality in [0.72, 0.55, 0.4, 0.28] {
                if let data = resized.jpegData(compressionQuality: quality),
                   data.count <= maxBytes {
                    return data
                }
            }
        }
        return nil
    }

    static func thumbnailJPEGData(from image: UIImage, maxDimension: CGFloat = 240) -> Data? {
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

    @MainActor
    static func writeToPasteboard(_ item: ClipItem, image: UIImage? = nil) -> Bool {
        guard item.canUseContent() else { return false }
        let pasteboard = UIPasteboard.general
        if let text = item.text {
            pasteboard.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
        } else if let image {
            pasteboard.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true])
        } else {
            return false
        }
        markPasteboardChangeCountHandled(pasteboard.changeCount)
        return true
    }
}

/// One-tap foreground intent: brings the main app to foreground so iOS grants `UIPasteboard.general`
/// read access and full iCloud KVS + Relay entitlements, captures text/image, syncs, and reloads widgets.
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "推送当前剪贴板到电脑"
    static let description = IntentDescription("立即读取当前剪贴板的文字或图片，加密同步到其他设备并刷新小组件。")
    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = SQLiteClipStore()
        let mediaStore = MediaFileStore()
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = ClipNestIntentHelper.deviceID()
        let deviceName = await MainActor.run { UIDevice.current.name }
        let creds = try? crypto.sessionCredentials()
        let blobClient = ClipNestIntentHelper.relayBlobClient(roomAuthToken: creds?.roomAuthToken)

        let (pasteText, pasteImage, changeCount): (String?, UIImage?, Int) = await MainActor.run {
            let pasteboard = UIPasteboard.general
            let count = pasteboard.changeCount
            if pasteboard.hasStrings || pasteboard.hasURLs,
               let str = pasteboard.string,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (str, nil, count)
            }
            if pasteboard.hasImages, let img = pasteboard.image {
                return (nil, img, count)
            }
            return (pasteboard.string, nil, count)
        }

        if let text = pasteText {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if ClipItem.isExcludedSecretText(text) {
                ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
                return .result(dialog: "同步密钥不会自动收录到剪贴板历史。")
            }
            if !trimmed.isEmpty {
                ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
                let classified = ContentClassifier.classify(text: text)
                let item = ClipItem(
                    kind: classified.kind,
                    text: text,
                    originDeviceID: deviceID,
                    originDeviceName: deviceName,
                    tags: classified.tags
                )
                let outcome = try await store.upsert(item)
                let itemToBroadcast: ClipItem = switch outcome {
                case .inserted(let saved), .updated(let saved), .ignoredDuplicate(let saved):
                    saved
                }
                var synced = false
                if let envelope = try? crypto.seal(item: itemToBroadcast, senderDeviceID: deviceID) {
                    let cloudEnabled = ClipNestIntentHelper.isCloudKitEnabled()
                    let kvsSynced = cloudEnabled && CloudKitTransport.publishEnvelopeToKVS(
                        envelope,
                        cleanupPolicy: ICloudCleanupPolicy.load()
                    )
                    async let relaySynced: Bool = {
                        guard let blobClient else { return false }
                        return (try? await blobClient.publishEnvelope(envelope)) != nil
                    }()
                    async let cloudKitSynced: Bool = {
                        guard cloudEnabled else { return false }
                        return await CloudKitTransport.publishEnvelopeToCloudKit(envelope)
                    }()
                    let (relayOK, cloudKitOK) = await (relaySynced, cloudKitSynced)
                    synced = relayOK || kvsSynced || cloudKitOK
                }
                WidgetCenter.shared.reloadAllTimelines()
                await MainActor.run {
                    NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil)
                }
                return .result(dialog: synced ? "已保存并同步到其他设备。" : "已保存到本地剪贴板历史。")
            }
        }

        let cloudEnabled = ClipNestIntentHelper.isCloudKitEnabled()
        let cloudKitMaxImageBytes = 10 * 1024 * 1024
        let kvsCompactTargetBytes = CloudKitTransport.maxKVSRawImageBytes
        let imageMaxBytes = (blobClient == nil && cloudEnabled)
            ? cloudKitMaxImageBytes
            : 25 * 1024 * 1024
        if let image = pasteImage, let jpeg = ClipNestIntentHelper.compressedJPEGData(from: image, maxBytes: imageMaxBytes) {
            ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
            let itemID = UUID()
            let localName = try mediaStore.save(data: jpeg, id: itemID, fileExtension: "jpg")
            let thumb = ClipNestIntentHelper.thumbnailJPEGData(from: image)
            let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: jpeg)
            var localItem = ClipItem(
                id: itemID,
                kind: .image,
                thumbnailData: thumb,
                mediaFileName: "clipboard.jpg",
                mediaMimeType: "image/jpeg",
                mediaByteSize: jpeg.count,
                localMediaFileName: localName,
                contentHash: hash,
                originDeviceID: deviceID,
                originDeviceName: deviceName,
                tags: ["image"]
            )
            let outcome: UpsertOutcome
            do {
                outcome = try await store.upsert(localItem)
            } catch {
                mediaStore.delete(fileName: localName)
                throw error
            }
            if case .ignoredDuplicate(let existing) = outcome {
                mediaStore.delete(fileName: localName)
                localItem = existing
            }

            var kvsSynced = false
            var ckEnvelopeToPublish: SyncEnvelope?
            if cloudEnabled {
                let ckData: Data? = jpeg.count <= cloudKitMaxImageBytes
                    ? jpeg
                    : ClipNestIntentHelper.compressedJPEGData(from: image, maxBytes: cloudKitMaxImageBytes)
                if let ckData {
                    var ckItem = localItem
                    ckItem.localMediaFileName = nil
                    ckItem.remoteBlobID = nil
                    ckItem.payloadData = ckData
                    ckItem.mediaByteSize = ckData.count
                    if ckData.count != jpeg.count || ckData != jpeg {
                        ckItem.contentHash = ClipItem.computeHash(kind: .image, text: ckItem.text, payloadData: ckData)
                    }
                    ckEnvelopeToPublish = try? crypto.seal(item: ckItem, senderDeviceID: deviceID)
                }

                if let envelope = ckEnvelopeToPublish,
                   let encodedSize = CloudKitTransport.encodedEnvelopeByteCount(envelope),
                   encodedSize <= CloudKitTransport.maxSingleEnvelopeBytes {
                    kvsSynced = CloudKitTransport.publishEnvelopeToKVS(
                        envelope,
                        cleanupPolicy: ICloudCleanupPolicy.load()
                    )
                } else if let compactData = ClipNestIntentHelper.compressedJPEGData(from: image, maxBytes: kvsCompactTargetBytes) {
                    var kvsItem = localItem
                    kvsItem.localMediaFileName = nil
                    kvsItem.remoteBlobID = nil
                    kvsItem.thumbnailData = nil
                    kvsItem.payloadData = compactData
                    kvsItem.mediaByteSize = compactData.count
                    kvsItem.contentHash = ClipItem.computeHash(kind: .image, text: kvsItem.text, payloadData: compactData)
                    if let kvsEnvelope = try? crypto.seal(item: kvsItem, senderDeviceID: deviceID) {
                        kvsSynced = CloudKitTransport.publishEnvelopeToKVS(
                            kvsEnvelope,
                            cleanupPolicy: ICloudCleanupPolicy.load()
                        )
                    }
                }
            }

            let cloudKitEnvelope = ckEnvelopeToPublish
            async let relaySynced: Bool = {
                guard let blobClient, let creds else { return false }
                var wireItem = localItem
                wireItem.localMediaFileName = nil
                var uploadReady = true
                if jpeg.count <= SyncCoordinator.inlineRelayThresholdBytes {
                    wireItem.payloadData = jpeg
                } else {
                    let blobID = itemID.uuidString.lowercased()
                    let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
                    do {
                        let encryptedBlob = try crypto.sealBlob(jpeg, authenticating: aad)
                        try await blobClient.uploadEncryptedBlob(
                            encryptedBlob,
                            roomID: creds.roomID,
                            blobID: blobID,
                            roomAuthToken: creds.roomAuthToken
                        )
                        wireItem.remoteBlobID = blobID
                    } catch {
                        uploadReady = false
                    }
                }
                guard uploadReady,
                      let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID),
                      (try? await blobClient.publishEnvelope(envelope, roomAuthToken: creds.roomAuthToken)) != nil else {
                    return false
                }
                return true
            }()
            async let cloudKitSynced: Bool = {
                guard let cloudKitEnvelope else { return false }
                return await CloudKitTransport.publishEnvelopeToCloudKit(cloudKitEnvelope)
            }()

            let (relayOK, cloudKitOK) = await (relaySynced, cloudKitSynced)
            let synced = relayOK || kvsSynced || cloudKitOK
            WidgetCenter.shared.reloadAllTimelines()
            await MainActor.run {
                NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil)
            }
            return .result(dialog: synced ? "图片已加密同步到其他设备。" : "图片已保存到剪存。")
        }

        return .result(dialog: "当前剪贴板没有可同步的文字或图片。")
    }
}

/// Background-capable widget & control intent: fetches the latest clips via Relay and/or iCloud KVS
/// without opening the main app, updates shared history + widgets, and writes the newest item to pasteboard.
struct PullLatestClipIntent: AppIntent {
    static let title: LocalizedStringResource = "刷新剪存记录"
    static let description = IntentDescription("后台静默拉取其他设备最新复制的文字或图片，更新小组件列表并写入本机剪贴板。")
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = SQLiteClipStore()
        let mediaStore = MediaFileStore()
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = ClipNestIntentHelper.deviceID()

        guard let creds = try? crypto.sessionCredentials() else {
            return .result(dialog: "同步密钥未就绪。")
        }
        let blobClient = ClipNestIntentHelper.relayBlobClient(roomAuthToken: creds.roomAuthToken)
        let cloudEnabled = ClipNestIntentHelper.isCloudKitEnabled()
        guard blobClient != nil || cloudEnabled else {
            return .result(dialog: "同步通道尚未启用或配置。")
        }

        var relayEnvelopes: [SyncEnvelope] = []
        if let blobClient {
            relayEnvelopes = (try? await blobClient.fetchRecentEnvelopes(
                roomID: creds.roomID,
                deviceID: deviceID,
                roomAuthToken: creds.roomAuthToken,
                limit: 8
            )) ?? []
        }
        let kvsEnvelopes: [SyncEnvelope] = cloudEnabled
            ? CloudKitTransport.readEnvelopesFromKVS(limit: 8)
            : []

        let coordinator = SyncCoordinator(
            deviceID: deviceID,
            deviceName: await MainActor.run { UIDevice.current.name },
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            blobClient: blobClient
        )

        var importedIDs: Set<UUID> = []
        if !relayEnvelopes.isEmpty {
            let imported = await coordinator.handleIncomingBatch(
                relayEnvelopes,
                via: .relay,
                downloadRemoteMedia: false,
                source: .backfill
            )
            importedIDs.formUnion(imported.map(\.id))
        }
        if !kvsEnvelopes.isEmpty {
            let imported = await coordinator.handleIncomingBatch(
                kvsEnvelopes,
                via: .cloudKit,
                downloadRemoteMedia: false,
                source: .backfill
            )
            importedIDs.formUnion(imported.map(\.id))
        }

        let items = (try? await store.list()) ?? []
        guard let newest = items.filter({ importedIDs.contains($0.id) && $0.canUseContent() })
            .max(by: { $0.createdAt < $1.createdAt }) else {
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "暂未收到其他设备的新剪贴板内容。")
        }

        let hasUnhandledLocal = await ClipNestIntentHelper.hasUnhandledLocalPasteboardChange()
        let canAutoWrite = ClipNestIntentHelper.isAutoWriteRemoteEnabled() && !hasUnhandledLocal

        if canAutoWrite {
            if newest.text != nil, await ClipNestIntentHelper.writeToPasteboard(newest) {
                WidgetCenter.shared.reloadAllTimelines()
                await MainActor.run {
                    NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil)
                }
                return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的文本，可直接粘贴。")
            }

            if newest.kind == .image,
               let url = await coordinator.ensureLocalMediaURL(for: newest),
               let data = try? Data(contentsOf: url),
               let image = UIImage(data: data),
               await ClipNestIntentHelper.writeToPasteboard(newest, image: image) {
                WidgetCenter.shared.reloadAllTimelines()
                await MainActor.run {
                    NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil)
                }
                return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的图片，可直接粘贴。")
            }
        }

        WidgetCenter.shared.reloadAllTimelines()
        await MainActor.run {
            NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil)
        }
        guard newest.canUseContent() else {
            return .result(dialog: "最新收到的剪贴板内容已过期。")
        }
        if !canAutoWrite {
            return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的新内容（已保留本机剪贴板）。")
        }
        return .result(dialog: "已收到来自 \(newest.originDeviceName) 的媒体，打开剪存即可查看。")
    }
}

/// Interactive widget intent: copies a specific clip from shared history straight to system clipboard.
struct CopyClipByIDIntent: AppIntent {
    static let title: LocalizedStringResource = "复制剪存历史条目"
    static let description = IntentDescription("将指定的历史剪贴板条目写回系统剪贴板。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "条目 ID")
    var itemIDString: String

    init() {
        self.itemIDString = ""
    }

    init(itemID: UUID) {
        self.itemIDString = itemID.uuidString
    }

    func perform() async throws -> some IntentResult {
        guard let targetID = UUID(uuidString: itemIDString) else {
            return .result()
        }
        let store = SQLiteClipStore()
        let mediaStore = MediaFileStore()
        let items = (try? await store.list(limit: 100, query: nil, pinnedOnly: false)) ?? []
        guard let item = items.first(where: { $0.id == targetID }), item.canUseContent() else {
            return .result()
        }

        if item.text != nil {
            _ = await ClipNestIntentHelper.writeToPasteboard(item)
        } else if item.kind == .image,
                  let localName = item.localMediaFileName,
                  let data = mediaStore.loadData(fileName: localName),
                  let image = UIImage(data: data) {
            _ = await ClipNestIntentHelper.writeToPasteboard(item, image: image)
        }
        return .result()
    }
}
