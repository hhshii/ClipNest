import AVFoundation
import ClipNestCore
import UIKit
import UniformTypeIdentifiers

/// Share Extension for capturing videos, images, URLs, and text from Photos, Safari, WeChat, etc.
/// Saves into the shared App Group container and publishes immediately over the E2EE Relay HTTP endpoint.
final class ShareViewController: UIViewController {
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxImageBytes = 25 * 1024 * 1024

    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
    private var hasHandledShare = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasHandledShare else { return }
        hasHandledShare = true

        Task {
            await handleSharedItems()
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func handleSharedItems() async {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else { return }
        let deviceName = UIDevice.current.name
        let sharedDefaults = UserDefaults(suiteName: AppGroupConfig.appGroupID)
        let deviceIDKey = "clipnest.device.id"
        let deviceID = sharedDefaults?.string(forKey: deviceIDKey)
            ?? UserDefaults.standard.string(forKey: deviceIDKey)
            ?? UUID().uuidString
        sharedDefaults?.set(deviceID, forKey: deviceIDKey)
        UserDefaults.standard.set(deviceID, forKey: deviceIDKey)

        let relayEnabled = (sharedDefaults?.object(forKey: "clipnest.sync.relay.enabled") as? Bool)
            ?? (UserDefaults.standard.object(forKey: "clipnest.sync.relay.enabled") as? Bool)
            ?? true
        let relayURLString = sharedDefaults?.string(forKey: "clipnest.sync.relay.url")
            ?? UserDefaults.standard.string(forKey: "clipnest.sync.relay.url")
            ?? AppGroupConfig.defaultRelayURLString
        let creds = try? crypto.sessionCredentials()
        let blobClient: RelayBlobClient? = relayEnabled
            ? RelayEndpoint.baseURL(from: relayURLString).flatMap { RelayBlobClient(relayBaseURL: $0, roomAuthToken: creds?.roomAuthToken) }
            : nil

        for item in extensionItems {
            guard let attachments = item.attachments else { continue }
            for provider in attachments {
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    if let (videoData, fileName, mimeType, thumb) = await loadVideoData(from: provider) {
                        await saveAndPublishMedia(
                            kind: .video,
                            data: videoData,
                            thumbnailData: thumb,
                            fileName: fileName,
                            mimeType: mimeType,
                            tags: ["video", "shared"],
                            deviceID: deviceID,
                            deviceName: deviceName,
                            blobClient: blobClient
                        )
                        continue
                    }
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let (jpegData, thumb) = await loadImageJPEGData(from: provider) {
                        await saveAndPublishMedia(
                            kind: .image,
                            data: jpegData,
                            thumbnailData: thumb,
                            fileName: "shared-image.jpg",
                            mimeType: "image/jpeg",
                            tags: ["image", "shared"],
                            deviceID: deviceID,
                            deviceName: deviceName,
                            blobClient: blobClient
                        )
                        continue
                    }
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
                   !url.isFileURL,
                   !ClipItem.isExcludedSecretText(url.absoluteString) {
                    let clip = ClipItem(
                        kind: .url,
                        text: url.absoluteString,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: ["url", "shared"]
                    )
                    await saveAndPublishText(clip, blobClient: blobClient)
                    continue
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !ClipItem.isExcludedSecretText(text) else { continue }
                    let classified = ContentClassifier.classify(text: text)
                    let clip = ClipItem(
                        kind: classified.kind,
                        text: text,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: classified.tags + ["shared"]
                    )
                    await saveAndPublishText(clip, blobClient: blobClient)
                }
            }
        }
    }

    private func saveAndPublishText(_ clip: ClipItem, blobClient: RelayBlobClient?) async {
        guard clip.canUseContent(), let outcome = try? await store.upsert(clip) else { return }
        if case .ignoredDuplicate = outcome { return }
        if clip.canUseContent(), let blobClient, let envelope = try? crypto.seal(item: clip, senderDeviceID: clip.originDeviceID) {
            try? await blobClient.publishEnvelope(envelope)
        }
    }

    private func saveAndPublishMedia(
        kind: ClipContentKind,
        data: Data,
        thumbnailData: Data?,
        fileName: String,
        mimeType: String,
        tags: [String],
        deviceID: String,
        deviceName: String,
        blobClient: RelayBlobClient?
    ) async {
        let itemID = UUID()
        let ext = MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName)
        guard let localName = try? mediaStore.save(data: data, id: itemID, fileExtension: ext) else {
            return
        }
        let hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)
        let localItem = ClipItem(
            id: itemID,
            kind: kind,
            payloadData: nil,
            thumbnailData: thumbnailData,
            mediaFileName: fileName,
            mediaMimeType: mimeType,
            mediaByteSize: data.count,
            localMediaFileName: localName,
            contentHash: hash,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: tags
        )
        guard localItem.canUseContent(), let outcome = try? await store.upsert(localItem) else {
            mediaStore.delete(fileName: localName)
            return
        }
        if case .ignoredDuplicate = outcome {
            mediaStore.delete(fileName: localName)
            return
        }

        guard localItem.canUseContent(), let blobClient, let creds = try? crypto.sessionCredentials() else { return }
        var wireItem = localItem
        wireItem.localMediaFileName = nil
        if data.count <= SyncCoordinator.inlineRelayThresholdBytes {
            wireItem.payloadData = data
        } else {
            let blobID = itemID.uuidString.lowercased()
            let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
            do {
                let encryptedBlob = try crypto.sealBlob(data, authenticating: aad)
                guard localItem.canUseContent() else { return }
                try await blobClient.uploadEncryptedBlob(
                    encryptedBlob,
                    roomID: creds.roomID,
                    blobID: blobID,
                    roomAuthToken: creds.roomAuthToken
                )
                wireItem.remoteBlobID = blobID
            } catch {
                // Never publish a broken remoteBlobID if upload failed.
                return
            }
        }
        if wireItem.canUseContent(), let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID) {
            try? await blobClient.publishEnvelope(envelope, roomAuthToken: creds.roomAuthToken)
        }
    }

    private func loadVideoData(from provider: NSItemProvider) async -> (Data, String, String, Data?)? {
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.movie.identifier),
           let url = loaded as? URL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url),
                  !data.isEmpty,
                  data.count <= Self.maxVideoBytes else {
                return nil
            }
            let ext = url.pathExtension.lowercased()
            let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
            let thumb = await generateVideoThumbnail(for: url)
            return (data, url.lastPathComponent, mime, thumb)
        }
        return nil
    }

    private func generateVideoThumbnail(for url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let cgImage = try? await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.65)
    }

    private func loadImageJPEGData(from provider: NSItemProvider) async -> (Data, Data?)? {
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier) {
            if let image = loaded as? UIImage {
                return encodeImageAndThumb(image)
            }
            if let url = loaded as? URL {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                    return encodeImageAndThumb(image)
                }
            }
            if let data = loaded as? Data, let image = UIImage(data: data) {
                return encodeImageAndThumb(image)
            }
        }
        if let rawData = await loadDataRepresentation(from: provider, typeIdentifier: UTType.image.identifier),
           let image = UIImage(data: rawData) {
            return encodeImageAndThumb(image)
        }
        return nil
    }

    private func encodeImageAndThumb(_ image: UIImage) -> (Data, Data?)? {
        guard let jpeg = compressedJPEGData(from: image) else { return nil }
        let thumb = thumbnailJPEGData(from: image, maxDimension: 240)
        return (jpeg, thumb)
    }

    private func loadDataRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func compressedJPEGData(from image: UIImage) -> Data? {
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= Self.maxImageBytes {
                return data
            }
        }
        return nil
    }

    private func thumbnailJPEGData(from image: UIImage, maxDimension: CGFloat) -> Data? {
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
