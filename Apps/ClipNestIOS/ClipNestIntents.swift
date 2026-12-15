import AppIntents
import ClipNestCore
import UIKit
import WidgetKit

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
        return true
    }

    static func relayBlobClient(roomAuthToken: String? = nil) -> RelayBlobClient? {
        guard isRelayEnabled() else { return nil }
        let shared = sharedDefaults()
        let rawURL = shared.string(forKey: "clipnest.sync.relay.url")
            ?? UserDefaults.standard.string(forKey: "clipnest.sync.relay.url")
            ?? AppGroupConfig.defaultRelayURLString
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return RelayBlobClient(relayBaseURL: url, roomAuthToken: roomAuthToken)
    }

    static func compressedJPEGData(from image: UIImage) -> Data? {
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= 25 * 1024 * 1024 {
                return data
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
}

/// One-tap background intent: captures current iOS/iPadOS clipboard (text or image),
/// saves to shared history, and pushes immediately to Mac/iPad over E2EE Relay without opening ClipNest.
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "推送当前剪贴板到电脑"
    static let description = IntentDescription("不用打开剪存，直接将当前剪贴板的文字或图片加密同步到其他设备。")
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = FileClipStore()
        let mediaStore = MediaFileStore()
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = ClipNestIntentHelper.deviceID()
        let deviceName = await MainActor.run { UIDevice.current.name }
        let creds = try? crypto.sessionCredentials()
        let blobClient = ClipNestIntentHelper.relayBlobClient(roomAuthToken: creds?.roomAuthToken)

        let (pasteText, pasteImage, changeCount): (String?, UIImage?, Int) = await MainActor.run {
            let pb = UIPasteboard.general
            let count = pb.changeCount
            if pb.hasStrings || pb.hasURLs {
                return (pb.string, nil, count)
            }
            if pb.hasImages {
                return (nil, pb.image, count)
            }
            return (pb.string, nil, count)
        }

        if let text = pasteText {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("clipnest-key:") {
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
                if case .ignoredDuplicate = outcome {
                    return .result(dialog: "当前内容已是最新，无需重复同步。")
                }
                var synced = false
                if let blobClient, let envelope = try? crypto.seal(item: item, senderDeviceID: deviceID) {
                    if (try? await blobClient.publishEnvelope(envelope)) != nil {
                        synced = true
                    }
                }
                WidgetCenter.shared.reloadAllTimelines()
                return .result(dialog: synced ? "已保存并同步到其他设备。" : "已保存到本地剪贴板历史。")
            }
        }

        if let image = pasteImage, let jpeg = ClipNestIntentHelper.compressedJPEGData(from: image) {
            ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
            let itemID = UUID()
            let localName = try mediaStore.save(data: jpeg, id: itemID, fileExtension: "jpg")
            let thumb = ClipNestIntentHelper.thumbnailJPEGData(from: image)
            let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: jpeg)
            let localItem = ClipItem(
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
            let outcome = try await store.upsert(localItem)
            if case .ignoredDuplicate = outcome {
                mediaStore.delete(fileName: localName)
                return .result(dialog: "该图片已同步，无需重复上传。")
            }

            var synced = false
            if let blobClient, let creds {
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
                if uploadReady,
                   let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID),
                   (try? await blobClient.publishEnvelope(envelope, roomAuthToken: creds.roomAuthToken)) != nil {
                    synced = true
                }
            }
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: synced ? "图片已加密同步到其他设备。" : "图片已保存到剪存。")
        }

        return .result(dialog: "当前剪贴板没有可同步的文字或图片。")
    }
}

/// One-tap background intent: fetches the latest clip pushed from Mac/other devices via E2EE Relay,
/// decrypts locally, saves to shared history, and writes straight into iOS/iPadOS system pasteboard.
struct PullLatestClipIntent: AppIntent {
    static let title: LocalizedStringResource = "拉取电脑最新剪贴板"
    static let description = IntentDescription("不用打开剪存，直接从其他设备拉取最新复制的文字或图片并写入本机剪贴板。")
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = FileClipStore()
        let mediaStore = MediaFileStore()
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let deviceID = ClipNestIntentHelper.deviceID()

        guard let creds = try? crypto.sessionCredentials(),
              let blobClient = ClipNestIntentHelper.relayBlobClient(roomAuthToken: creds.roomAuthToken) else {
            return .result(dialog: "同步中继尚未启用或配置。")
        }

        let envelopes = (try? await blobClient.fetchRecentEnvelopes(
            roomID: creds.roomID,
            deviceID: deviceID,
            roomAuthToken: creds.roomAuthToken
        )) ?? []
        var latestItem: ClipItem?

        for envelope in envelopes {
            guard envelope.senderDeviceID != deviceID,
                  envelope.roomID.lowercased() == creds.roomID.lowercased(),
                  var item = try? crypto.open(envelope: envelope),
                  item.originDeviceID != deviceID else {
                continue
            }
            item.localMediaFileName = nil
            if let raw = item.payloadData, (item.kind == .image || item.kind == .video || item.kind == .file) {
                let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
                if let savedName = try? mediaStore.save(data: raw, id: item.id, fileExtension: ext) {
                    item.localMediaFileName = savedName
                    item.mediaByteSize = item.mediaByteSize ?? raw.count
                    item.payloadData = nil
                }
            }
            _ = try? await store.upsert(item)
            if latestItem == nil || item.createdAt > latestItem!.createdAt {
                latestItem = item
            }
        }

        guard var newest = latestItem else {
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "暂未收到其他设备的新剪贴板内容。")
        }

        // Download encrypted blob on demand if it's an image stored remotely.
        if newest.kind == .image, newest.localMediaFileName == nil, let blobID = newest.remoteBlobID {
            let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
            if let encrypted = try? await blobClient.downloadEncryptedBlob(
                roomID: creds.roomID,
                blobID: blobID,
                roomAuthToken: creds.roomAuthToken
            ),
               let plain = try? crypto.openBlob(encrypted, authenticating: aad),
               ClipItem.computeHash(kind: newest.kind, text: nil, payloadData: plain) == newest.contentHash,
               let savedName = try? mediaStore.save(data: plain, id: newest.id, fileExtension: "jpg") {
                newest.localMediaFileName = savedName
                _ = try? await store.updateLocalMedia(id: newest.id, localMediaFileName: savedName, mediaByteSize: plain.count)
            }
        }

        if let text = newest.text {
            let count = await MainActor.run {
                UIPasteboard.general.string = text
                return UIPasteboard.general.changeCount
            }
            ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的文本，可直接粘贴。")
        }

        if newest.kind == .image,
           let localName = newest.localMediaFileName,
           let data = mediaStore.loadData(fileName: localName),
           let image = UIImage(data: data) {
            let count = await MainActor.run {
                UIPasteboard.general.image = image
                return UIPasteboard.general.changeCount
            }
            ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的图片，可直接粘贴。")
        }

        WidgetCenter.shared.reloadAllTimelines()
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
        let store = FileClipStore()
        let mediaStore = MediaFileStore()
        let items = (try? await store.list(limit: 100, query: nil, pinnedOnly: false)) ?? []
        guard let item = items.first(where: { $0.id == targetID }) else {
            return .result()
        }

        if let text = item.text {
            let count = await MainActor.run {
                UIPasteboard.general.string = text
                return UIPasteboard.general.changeCount
            }
            ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
        } else if item.kind == .image,
                  let localName = item.localMediaFileName,
                  let data = mediaStore.loadData(fileName: localName),
                  let image = UIImage(data: data) {
            let count = await MainActor.run {
                UIPasteboard.general.image = image
                return UIPasteboard.general.changeCount
            }
            ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
        }
        return .result()
    }
}
