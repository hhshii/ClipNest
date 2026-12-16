import AVFoundation
import ClipNestCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// Share Extension for capturing text, URLs, images, and videos from Photos, Safari, WeChat, etc.
/// Saves into the shared App Group container, shows a crisp frosted-glass status HUD, reloads widgets,
/// and syncs over all enabled remote channels (云中继 + iCloud KVS).
final class ShareViewController: UIViewController {
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxRelayImageBytes = 10 * 1024 * 1024
    private static let maxICloudImageBytes = 260 * 1024

    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
    private var hasHandledShare = false

    // MARK: - HUD Views

    private let cardView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let statusIcon = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHUD()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasHandledShare else { return }
        hasHandledShare = true

        Task {
            let outcome = await handleSharedItems()
            await MainActor.run {
                showResult(outcome)
            }
            let delayNs: UInt64 = outcome.succeeded ? 850_000_000 : 1_350_000_000
            try? await Task.sleep(nanoseconds: delayNs)
            await MainActor.run {
                UIView.animate(withDuration: 0.18, animations: {
                    self.cardView.alpha = 0
                    self.cardView.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                    self.view.backgroundColor = .clear
                }, completion: { _ in
                    self.extensionContext?.completeRequest(returningItems: nil)
                })
            }
        }
    }

    // MARK: - HUD Setup & Updates

    private func setupHUD() {
        view.backgroundColor = UIColor.black.withAlphaComponent(0.18)

        cardView.layer.cornerRadius = 22
        cardView.layer.cornerCurve = .continuous
        cardView.clipsToBounds = true
        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.layer.borderWidth = 0.5
        cardView.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).cgColor
        view.addSubview(cardView)

        spinner.hidesWhenStopped = true
        spinner.startAnimating()

        statusIcon.isHidden = true
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)

        let indicatorContainer = UIView()
        indicatorContainer.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        indicatorContainer.addSubview(spinner)
        indicatorContainer.addSubview(statusIcon)

        titleLabel.text = "正在存到剪存…"
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1

        subtitleLabel.text = "正在端到端加密并同步"
        subtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 2

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 3

        let rowStack = UIStackView(arrangedSubviews: [indicatorContainer, textStack])
        rowStack.axis = .horizontal
        rowStack.alignment = .center
        rowStack.spacing = 14
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        cardView.contentView.addSubview(rowStack)

        NSLayoutConstraint.activate([
            cardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cardView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            cardView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
            cardView.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),

            indicatorContainer.widthAnchor.constraint(equalToConstant: 28),
            indicatorContainer.heightAnchor.constraint(equalToConstant: 28),
            spinner.centerXAnchor.constraint(equalTo: indicatorContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: indicatorContainer.centerYAnchor),
            statusIcon.centerXAnchor.constraint(equalTo: indicatorContainer.centerXAnchor),
            statusIcon.centerYAnchor.constraint(equalTo: indicatorContainer.centerYAnchor),

            rowStack.topAnchor.constraint(equalTo: cardView.contentView.topAnchor, constant: 18),
            rowStack.bottomAnchor.constraint(equalTo: cardView.contentView.bottomAnchor, constant: -18),
            rowStack.leadingAnchor.constraint(equalTo: cardView.contentView.leadingAnchor, constant: 20),
            rowStack.trailingAnchor.constraint(equalTo: cardView.contentView.trailingAnchor, constant: -20),
        ])

        cardView.alpha = 0
        cardView.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
            self.cardView.alpha = 1
            self.cardView.transform = .identity
        }
    }

    private struct ShareOutcome: Sendable {
        let succeeded: Bool
        let title: String
        let subtitle: String
        let symbolName: String
        let tintColorName: String
    }

    @MainActor
    private func showResult(_ outcome: ShareOutcome) {
        spinner.stopAnimating()
        statusIcon.isHidden = false
        statusIcon.image = UIImage(systemName: outcome.symbolName)
        switch outcome.tintColorName {
        case "green":
            statusIcon.tintColor = .systemGreen
        case "orange":
            statusIcon.tintColor = .systemOrange
        default:
            statusIcon.tintColor = .tintColor
        }
        titleLabel.text = outcome.title
        subtitleLabel.text = outcome.subtitle

        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(outcome.succeeded ? .success : .warning)
    }

    // MARK: - Share Processing

    private func handleSharedItems() async -> ShareOutcome {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem], !extensionItems.isEmpty else {
            return ShareOutcome(
                succeeded: false,
                title: "没有可保存的内容",
                subtitle: "未检测到文字、链接、图片或视频",
                symbolName: "exclamationmark.circle.fill",
                tintColorName: "orange"
            )
        }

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
        let cloudEnabled = (sharedDefaults?.object(forKey: "clipnest.sync.cloudkit.enabled") as? Bool)
            ?? (UserDefaults.standard.object(forKey: "clipnest.sync.cloudkit.enabled") as? Bool)
            ?? true
        let relayURLString = sharedDefaults?.string(forKey: "clipnest.sync.relay.url")
            ?? UserDefaults.standard.string(forKey: "clipnest.sync.relay.url")
            ?? AppGroupConfig.defaultRelayURLString

        let creds = try? crypto.sessionCredentials()
        let blobClient: RelayBlobClient? = relayEnabled
            ? RelayEndpoint.baseURL(from: relayURLString).flatMap {
                RelayBlobClient(relayBaseURL: $0, roomAuthToken: creds?.roomAuthToken)
            }
            : nil

        var savedCount = 0
        var syncedChannels = Set<String>()
        var savedVideoWithoutRelay = false
        var seenStrings = Set<String>()

        for item in extensionItems {
            guard let attachments = item.attachments else { continue }
            for provider in attachments {
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    if let (videoData, fileName, mimeType, thumb) = await loadVideoData(from: provider) {
                        let channels = await saveAndPublishMedia(
                            kind: .video,
                            data: videoData,
                            compactICloudData: nil,
                            thumbnailData: thumb,
                            fileName: fileName,
                            mimeType: mimeType,
                            tags: ["video", "shared"],
                            deviceID: deviceID,
                            deviceName: deviceName,
                            blobClient: blobClient,
                            cloudEnabled: cloudEnabled
                        )
                        if let channels {
                            savedCount += 1
                            syncedChannels.formUnion(channels)
                            if channels.isEmpty && blobClient == nil {
                                savedVideoWithoutRelay = true
                            }
                        }
                        continue
                    }
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let payload = await loadImagePayload(from: provider, needsCompactICloud: cloudEnabled) {
                        let channels = await saveAndPublishMedia(
                            kind: .image,
                            data: payload.fullJPEG,
                            compactICloudData: payload.compactICloudJPEG,
                            thumbnailData: payload.thumbnailJPEG,
                            fileName: "shared-image.jpg",
                            mimeType: "image/jpeg",
                            tags: ["image", "shared"],
                            deviceID: deviceID,
                            deviceName: deviceName,
                            blobClient: blobClient,
                            cloudEnabled: cloudEnabled
                        )
                        if let channels {
                            savedCount += 1
                            syncedChannels.formUnion(channels)
                        }
                        continue
                    }
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = await loadWebURL(from: provider),
                   !ClipItem.isExcludedSecretText(url.absoluteString) {
                    let urlString = url.absoluteString
                    guard seenStrings.insert(urlString).inserted else { continue }
                    let clip = ClipItem(
                        kind: .url,
                        text: urlString,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: ["url", "shared"]
                    )
                    if let channels = await saveAndPublishText(
                        clip,
                        blobClient: blobClient,
                        cloudEnabled: cloudEnabled
                    ) {
                        savedCount += 1
                        syncedChannels.formUnion(channels)
                    }
                    continue
                }

                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let text = await loadPlainText(from: provider) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          !ClipItem.isExcludedSecretText(text),
                          seenStrings.insert(trimmed).inserted else {
                        continue
                    }
                    let classified = ContentClassifier.classify(text: text)
                    let clip = ClipItem(
                        kind: classified.kind,
                        text: text,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: classified.tags + ["shared"]
                    )
                    if let channels = await saveAndPublishText(
                        clip,
                        blobClient: blobClient,
                        cloudEnabled: cloudEnabled
                    ) {
                        savedCount += 1
                        syncedChannels.formUnion(channels)
                    }
                }
            }
        }

        if savedCount > 0 {
            WidgetCenter.shared.reloadAllTimelines()
            let orderedChannels = ["云中继", "iCloud"].filter { syncedChannels.contains($0) }
            let title = savedCount > 1 ? "已存 \(savedCount) 项到剪存" : "已存到剪存"
            let subtitle: String
            if !orderedChannels.isEmpty {
                subtitle = "已同步至 \(orderedChannels.joined(separator: " · "))"
            } else if savedVideoWithoutRelay {
                subtitle = "已保存到本机（视频跨设备需开启云中继）"
            } else {
                subtitle = "已保存到本机，打开剪存可继续同步"
            }
            return ShareOutcome(
                succeeded: true,
                title: title,
                subtitle: subtitle,
                symbolName: "checkmark.circle.fill",
                tintColorName: "green"
            )
        }

        return ShareOutcome(
            succeeded: false,
            title: "未保存新内容",
            subtitle: "内容可能已存在、受保护或暂不支持此格式",
            symbolName: "exclamationmark.circle.fill",
            tintColorName: "orange"
        )
    }

    // MARK: - Save & Publish

    private func saveAndPublishText(
        _ clip: ClipItem,
        blobClient: RelayBlobClient?,
        cloudEnabled: Bool
    ) async -> [String]? {
        guard clip.canUseContent(), let outcome = try? await store.upsert(clip) else { return nil }
        if case .ignoredDuplicate = outcome { return nil }

        var delivered: [String] = []
        guard clip.canUseContent(),
              let envelope = try? crypto.seal(item: clip, senderDeviceID: clip.originDeviceID) else {
            return delivered
        }

        if let blobClient {
            do {
                try await blobClient.publishEnvelope(envelope)
                delivered.append("云中继")
            } catch {}
        }

        if cloudEnabled, CloudKitTransport.publishEnvelopeToKVS(envelope) {
            delivered.append("iCloud")
        }

        return delivered
    }

    private func saveAndPublishMedia(
        kind: ClipContentKind,
        data: Data,
        compactICloudData: Data?,
        thumbnailData: Data?,
        fileName: String,
        mimeType: String,
        tags: [String],
        deviceID: String,
        deviceName: String,
        blobClient: RelayBlobClient?,
        cloudEnabled: Bool
    ) async -> [String]? {
        let itemID = UUID()
        let ext = MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName)
        guard let localName = try? mediaStore.save(data: data, id: itemID, fileExtension: ext) else {
            return nil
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
            return nil
        }
        if case .ignoredDuplicate = outcome {
            mediaStore.delete(fileName: localName)
            return nil
        }

        var delivered: [String] = []
        guard localItem.canUseContent(), let creds = try? crypto.sessionCredentials() else {
            return delivered
        }

        // 1. Publish via 云中继 (supports full-resolution images and videos)
        if let blobClient {
            var wireItem = localItem
            wireItem.localMediaFileName = nil
            var relayReady = true
            if data.count <= SyncCoordinator.inlineRelayThresholdBytes {
                wireItem.payloadData = data
            } else {
                let blobID = itemID.uuidString.lowercased()
                let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
                do {
                    let encryptedBlob = try crypto.sealBlob(data, authenticating: aad)
                    guard localItem.canUseContent() else { return delivered }
                    try await blobClient.uploadEncryptedBlob(
                        encryptedBlob,
                        roomID: creds.roomID,
                        blobID: blobID,
                        roomAuthToken: creds.roomAuthToken
                    )
                    wireItem.remoteBlobID = blobID
                } catch {
                    relayReady = false
                }
            }
            if relayReady,
               wireItem.canUseContent(),
               let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID) {
                do {
                    try await blobClient.publishEnvelope(envelope, roomAuthToken: creds.roomAuthToken)
                    delivered.append("云中继")
                } catch {}
            }
        }

        // 2. Publish via iCloud KVS (compact E2EE image <= 260 KB)
        if cloudEnabled, kind == .image, let compactData = compactICloudData ?? (data.count <= Self.maxICloudImageBytes ? data : nil) {
            var cloudItem = localItem
            cloudItem.localMediaFileName = nil
            cloudItem.remoteBlobID = nil
            cloudItem.payloadData = compactData
            cloudItem.mediaByteSize = compactData.count
            if cloudItem.canUseContent(),
               let envelope = try? crypto.seal(item: cloudItem, senderDeviceID: deviceID),
               CloudKitTransport.publishEnvelopeToKVS(envelope) {
                delivered.append("iCloud")
            }
        }

        return delivered
    }

    // MARK: - Attachment Loaders (Low-Memory Safe)

    private struct ImagePayload {
        let fullJPEG: Data
        let compactICloudJPEG: Data?
        let thumbnailJPEG: Data?
    }

    private func loadWebURL(from provider: NSItemProvider) async -> URL? {
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) {
            if let url = loaded as? URL, !url.isFileURL {
                return url
            }
            if let data = loaded as? Data,
               let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = URL(string: str),
               !url.isFileURL {
                return url
            }
            if let str = loaded as? String,
               let url = URL(string: str.trimmingCharacters(in: .whitespacesAndNewlines)),
               !url.isFileURL {
                return url
            }
        }
        return nil
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) {
            if let text = loaded as? String { return text }
            if let data = loaded as? Data, let text = String(data: data, encoding: .utf8) { return text }
            if let url = loaded as? URL { return url.absoluteString }
        }
        return nil
    }

    private func loadVideoData(from provider: NSItemProvider) async -> (Data, String, String, Data?)? {
        if let copiedURL = await copyFileRepresentation(from: provider, typeIdentifier: UTType.movie.identifier) {
            defer { try? FileManager.default.removeItem(at: copiedURL) }
            if let result = await readVideoURL(copiedURL) {
                return result
            }
        }
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.movie.identifier),
           let url = loaded as? URL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            return await readVideoURL(url)
        }
        return nil
    }

    private func readVideoURL(_ url: URL) async -> (Data, String, String, Data?)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize,
              size > 0,
              size <= Self.maxVideoBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty,
              data.count <= Self.maxVideoBytes else {
            return nil
        }
        let ext = url.pathExtension.lowercased()
        let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
        let thumb = await generateVideoThumbnail(for: url)
        return (data, url.lastPathComponent, mime, thumb)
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

    /// Loads and downsamples an image using ImageIO so 48MP HEIC photos never hit the 120MB extension memory ceiling.
    private func loadImagePayload(from provider: NSItemProvider, needsCompactICloud: Bool) async -> ImagePayload? {
        if let copiedURL = await copyFileRepresentation(from: provider, typeIdentifier: UTType.image.identifier) {
            defer { try? FileManager.default.removeItem(at: copiedURL) }
            if let source = CGImageSourceCreateWithURL(copiedURL as CFURL, nil),
               let payload = encodePayload(from: source, needsCompactICloud: needsCompactICloud) {
                return payload
            }
        }

        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier) {
            if let url = loaded as? URL {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let payload = encodePayload(from: source, needsCompactICloud: needsCompactICloud) {
                    return payload
                }
            }
            if let data = loaded as? Data,
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let payload = encodePayload(from: source, needsCompactICloud: needsCompactICloud) {
                return payload
            }
            if let image = loaded as? UIImage {
                return encodePayload(from: image, needsCompactICloud: needsCompactICloud)
            }
        }

        if let rawData = await loadDataRepresentation(from: provider, typeIdentifier: UTType.image.identifier),
           let source = CGImageSourceCreateWithData(rawData as CFData, nil) {
            return encodePayload(from: source, needsCompactICloud: needsCompactICloud)
        }
        return nil
    }

    private func encodePayload(from source: CGImageSource, needsCompactICloud: Bool) -> ImagePayload? {
        guard let fullImage = downsample(source: source, maxPixelSize: 2048),
              let fullJPEG = compressedJPEGData(from: fullImage, maxBytes: Self.maxRelayImageBytes) else {
            return nil
        }
        let thumbImage = downsample(source: source, maxPixelSize: 240)
        let thumbJPEG = thumbImage?.jpegData(compressionQuality: 0.65)

        var compactJPEG: Data?
        if needsCompactICloud {
            if fullJPEG.count <= Self.maxICloudImageBytes {
                compactJPEG = fullJPEG
            } else {
                compactJPEG = makeCompactICloudJPEG(from: source)
            }
        }
        return ImagePayload(fullJPEG: fullJPEG, compactICloudJPEG: compactJPEG, thumbnailJPEG: thumbJPEG)
    }

    private func encodePayload(from image: UIImage, needsCompactICloud: Bool) -> ImagePayload? {
        let resized = resizeImage(image, maxDimension: 2048)
        guard let fullJPEG = compressedJPEGData(from: resized, maxBytes: Self.maxRelayImageBytes) else {
            return nil
        }
        let thumbJPEG = resizeImage(image, maxDimension: 240).jpegData(compressionQuality: 0.65)
        var compactJPEG: Data?
        if needsCompactICloud {
            if fullJPEG.count <= Self.maxICloudImageBytes {
                compactJPEG = fullJPEG
            } else {
                for dim in [1280.0, 960.0, 720.0, 520.0] {
                    let candidate = resizeImage(image, maxDimension: dim)
                    if let data = compressedJPEGData(from: candidate, maxBytes: Self.maxICloudImageBytes) {
                        compactJPEG = data
                        break
                    }
                }
            }
        }
        return ImagePayload(fullJPEG: fullJPEG, compactICloudJPEG: compactJPEG, thumbnailJPEG: thumbJPEG)
    }

    private func downsample(source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private func makeCompactICloudJPEG(from source: CGImageSource) -> Data? {
        for maxPixel in [1280, 960, 720, 520] {
            guard let img = downsample(source: source, maxPixelSize: maxPixel) else { continue }
            if let data = compressedJPEGData(from: img, maxBytes: Self.maxICloudImageBytes) {
                return data
            }
        }
        return nil
    }

    private func compressedJPEGData(from image: UIImage, maxBytes: Int) -> Data? {
        for quality in [0.82, 0.68, 0.54, 0.40, 0.28] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= maxBytes {
                return data
            }
        }
        return nil
    }

    private func resizeImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = min(1.0, maxDimension / max(size.width, size.height))
        guard scale < 1.0 else { return image }
        let target = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private func copyFileRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = url.pathExtension.isEmpty ? "tmp" : url.pathExtension
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("clipnest-share-\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    continuation.resume(returning: dest)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadDataRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}
