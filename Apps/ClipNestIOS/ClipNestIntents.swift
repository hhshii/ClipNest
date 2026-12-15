import AppIntents
import ClipNestCore
import UIKit
import WidgetKit

enum ClipNestIntentHelper {
    static func sharedDefaults() -> UserDefaults {
        UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard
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

    static func relayBlobClient() -> RelayBlobClient? {
        let shared = sharedDefaults()
        let rawURL = shared.string(forKey: "clipnest.sync.relay.url")
            ?? UserDefaults.standard.string(forKey: "clipnest.sync.relay.url")
            ?? AppGroupConfig.defaultRelayURLString
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return RelayBlobClient(relayBaseURL: url)
    }

    static func compressedJPEGData(from image: UIImage) -> Data? {
        for quality in [0.82, 0.65, 0.45] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= 20 * 1024 * 1024 {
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
        let blobClient = ClipNestIntentHelper.relayBlobClient()

        let (pasteText, pasteImage): (String?, UIImage?) = await MainActor.run {
            let pb = UIPasteboard.general
            if pb.hasStrings || pb.hasURLs {
                return (pb.string, nil)
            }
            if pb.hasImages {
                return (nil, pb.image)
            }
            return (pb.string, nil)
        }

        if let text = pasteText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let classified = ContentClassifier.classify(text: text)
            let item = ClipItem(
                kind: classified.kind,
                text: text,
                originDeviceID: deviceID,
                originDeviceName: deviceName,
                tags: classified.tags
            )
            _ = try await store.upsert(item)
            var synced = false
            if let blobClient, let envelope = try? crypto.seal(item: item, senderDeviceID: deviceID) {
                if (try? await blobClient.publishEnvelope(envelope)) != nil {
                    synced = true
                }
            }
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: synced ? "已保存并同步到其他设备。" : "已保存到本地剪贴板历史。")
        }

        if let image = pasteImage, let jpeg = ClipNestIntentHelper.compressedJPEGData(from: image) {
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
            _ = try await store.upsert(localItem)

            var synced = false
            if let blobClient, let roomID = try? crypto.deriveRoomID() {
                var wireItem = localItem
                wireItem.localMediaFileName = nil
                if jpeg.count <= SyncCoordinator.inlineRelayThresholdBytes {
                    wireItem.payloadData = jpeg
                } else if let encryptedBlob = try? crypto.sealBlob(jpeg) {
                    let blobID = itemID.uuidString.lowercased()
                    try? await blobClient.uploadEncryptedBlob(encryptedBlob, roomID: roomID, blobID: blobID)
                    wireItem.remoteBlobID = blobID
                }
                if let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID),
                   (try? await blobClient.publishEnvelope(envelope)) != nil {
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

        guard let blobClient = ClipNestIntentHelper.relayBlobClient(),
              let roomID = try? crypto.deriveRoomID() else {
            return .result(dialog: "同步中继尚未配置。")
        }

        let envelopes = (try? await blobClient.fetchRecentEnvelopes(roomID: roomID, deviceID: deviceID)) ?? []
        var latestItem: ClipItem?

        for envelope in envelopes {
            guard envelope.senderDeviceID != deviceID,
                  var item = try? crypto.open(envelope: envelope),
                  item.originDeviceID != deviceID else {
                continue
            }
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
            if let encrypted = try? await blobClient.downloadEncryptedBlob(roomID: roomID, blobID: blobID),
               let plain = try? crypto.openBlob(encrypted),
               let savedName = try? mediaStore.save(data: plain, id: newest.id, fileExtension: "jpg") {
                newest.localMediaFileName = savedName
                newest.updatedAt = Date()
                _ = try? await store.upsert(newest)
            }
        }

        if let text = newest.text {
            await MainActor.run { UIPasteboard.general.string = text }
            WidgetCenter.shared.reloadAllTimelines()
            return .result(dialog: "已拉取来自 \(newest.originDeviceName) 的文本，可直接粘贴。")
        }

        if newest.kind == .image,
           let localName = newest.localMediaFileName,
           let data = mediaStore.loadData(fileName: localName),
           let image = UIImage(data: data) {
            await MainActor.run { UIPasteboard.general.image = image }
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
            await MainActor.run { UIPasteboard.general.string = text }
        } else if item.kind == .image,
                  let localName = item.localMediaFileName,
                  let data = mediaStore.loadData(fileName: localName),
                  let image = UIImage(data: data) {
            await MainActor.run { UIPasteboard.general.image = image }
        }
        return .result()
    }
}
