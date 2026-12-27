import ClipNestCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// Share Extension for capturing text, URLs, images, and videos into the shared App Group store
/// and publishing over enabled remote channels (云中继 + iCloud).
final class ShareViewController: UIViewController {
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxRelayImageBytes = 10 * 1024 * 1024
    private static let maxICloudImageBytes = CloudKitTransport.maxKVSRawImageBytes

    private let store = SQLiteClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
    private let feedback = UINotificationFeedbackGenerator()
    private var hasHandledShare = false
    private var hasPresentedHUD = false

    private let cardContainer = UIView()
    private let cardView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let iconHaloView = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let statusIcon = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private var activeBorderTint: UIColor?

    private struct ShareOutcome: Sendable {
        enum Tone: Sendable { case green, orange }
        let succeeded: Bool
        let title, subtitle, symbol: String
        let tone: Tone
    }

    private struct ImagePayload {
        let fullJPEG: Data
        let compactICloudJPEG, thumbnailJPEG: Data?
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHUD()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (vc: ShareViewController, _) in
            vc.applyCardSurfaceColors(animated: false)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentHUDIfNeeded()
        guard !hasHandledShare else { return }
        hasHandledShare = true
        feedback.prepare()
        Task { [weak self] in
            guard let self else { return }
            let started = ContinuousClock.now
            let outcome = await handleSharedItems()
            let elapsed = started.duration(to: .now)
            if elapsed < .milliseconds(180) { try? await Task.sleep(for: .milliseconds(180) - elapsed) }
            guard !Task.isCancelled else { return }
            await MainActor.run { self.showResult(outcome) }
            try? await Task.sleep(for: outcome.succeeded ? .milliseconds(880) : .milliseconds(1380))
            guard !Task.isCancelled else { return }
            await MainActor.run { self.dismissHUDAndComplete() }
        }
    }

    // MARK: - HUD

    private func setupHUD() {
        view.backgroundColor = .clear
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.layer.shadowColor = UIColor.black.cgColor
        cardContainer.layer.shadowOpacity = 0.14
        cardContainer.layer.shadowRadius = 22
        cardContainer.layer.shadowOffset = CGSize(width: 0, height: 10)
        view.addSubview(cardContainer)

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.layer.cornerRadius = 22
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.75
        cardView.clipsToBounds = true
        applyCardSurfaceColors(animated: false)
        cardContainer.addSubview(cardView)

        iconHaloView.layer.cornerRadius = 15
        iconHaloView.alpha = 0
        iconHaloView.isUserInteractionEnabled = false
        spinner.hidesWhenStopped = false
        spinner.startAnimating()
        statusIcon.isHidden = true
        statusIcon.alpha = 0
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)

        let indicator = UIView()
        [indicator, iconHaloView, spinner, statusIcon].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        [iconHaloView, spinner, statusIcon].forEach(indicator.addSubview)

        titleLabel.text = "正在存到剪存…"
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .label
        subtitleLabel.text = "正在端到端加密并同步"
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 2

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 3
        let row = UIStackView(arrangedSubviews: [indicator, textStack])
        row.alignment = .center
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false
        cardView.contentView.addSubview(row)

        var constraints: [NSLayoutConstraint] = [
            cardContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cardContainer.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            cardContainer.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
            cardContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 244),
            cardView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            cardView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),
            cardView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            row.topAnchor.constraint(equalTo: cardView.contentView.topAnchor, constant: 18),
            row.bottomAnchor.constraint(equalTo: cardView.contentView.bottomAnchor, constant: -18),
            row.leadingAnchor.constraint(equalTo: cardView.contentView.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: cardView.contentView.trailingAnchor, constant: -20),
        ]
        for v in [indicator, iconHaloView] {
            constraints += [v.widthAnchor.constraint(equalToConstant: 30), v.heightAnchor.constraint(equalToConstant: 30)]
        }
        for v in [iconHaloView, spinner, statusIcon] {
            constraints += [v.centerXAnchor.constraint(equalTo: indicator.centerXAnchor), v.centerYAnchor.constraint(equalTo: indicator.centerYAnchor)]
        }
        NSLayoutConstraint.activate(constraints)

        cardContainer.alpha = 0
        if !UIAccessibility.isReduceMotionEnabled {
            cardContainer.transform = CGAffineTransform(translationX: 0, y: 10).scaledBy(x: 0.9, y: 0.9)
        }
    }

    @MainActor
    private func presentHUDIfNeeded() {
        guard !hasPresentedHUD else { return }
        hasPresentedHUD = true
        let reduce = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: reduce ? 0.18 : 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.view.backgroundColor = UIColor.black.withAlphaComponent(0.18)
            self.cardContainer.alpha = 1
        }
        if !reduce {
            UIView.animate(springDuration: 0.42, bounce: 0.20, initialSpringVelocity: 0.35, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.cardContainer.transform = .identity
            }
        }
    }

    @MainActor
    private func applyCardSurfaceColors(animated: Bool) {
        let isDark = traitCollection.userInterfaceStyle == .dark
        cardContainer.layer.shadowOpacity = isDark ? 0.34 : 0.14
        let target = (activeBorderTint?.withAlphaComponent(isDark ? 0.45 : 0.34) ?? UIColor.separator.withAlphaComponent(0.35)).cgColor
        if animated, let prev = cardView.layer.presentation()?.borderColor ?? cardView.layer.borderColor {
            let anim = CABasicAnimation(keyPath: "borderColor")
            anim.fromValue = prev
            anim.toValue = target
            anim.duration = UIAccessibility.isReduceMotionEnabled ? 0.16 : 0.24
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cardView.layer.add(anim, forKey: "clipnest.borderColor")
        }
        cardView.layer.borderColor = target
    }

    @MainActor
    private func showResult(_ outcome: ShareOutcome) {
        let reduce = UIAccessibility.isReduceMotionEnabled
        let tint: UIColor = outcome.tone == .green ? .systemGreen : .systemOrange
        activeBorderTint = tint
        statusIcon.image = UIImage(systemName: outcome.symbol)
        statusIcon.tintColor = tint
        statusIcon.isHidden = false
        statusIcon.alpha = 0
        statusIcon.transform = reduce ? .identity : CGAffineTransform(scaleX: 0.46, y: 0.46)
        iconHaloView.backgroundColor = tint.withAlphaComponent(0.22)
        iconHaloView.alpha = 0
        iconHaloView.transform = reduce ? .identity : CGAffineTransform(scaleX: 0.62, y: 0.62)

        UIView.animate(withDuration: reduce ? 0.14 : 0.16, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            self.spinner.alpha = 0
            if !reduce { self.spinner.transform = CGAffineTransform(scaleX: 0.55, y: 0.55) }
        } completion: { _ in
            self.spinner.stopAnimating()
            self.spinner.isHidden = true
        }

        applyCardSurfaceColors(animated: true)
        UIView.animate(withDuration: reduce ? 0.18 : 0.20, delay: reduce ? 0.04 : 0.05, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.statusIcon.alpha = 1
        }
        if !reduce {
            UIView.animate(springDuration: 0.44, bounce: 0.34, initialSpringVelocity: 0.45, delay: 0.04, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.statusIcon.transform = .identity
            }
            UIView.animate(withDuration: 0.22, delay: 0.04, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.iconHaloView.alpha = 1
                self.iconHaloView.transform = CGAffineTransform(scaleX: 1.24, y: 1.24)
            } completion: { _ in
                UIView.animate(withDuration: 0.36, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.iconHaloView.alpha = 0
                    self.iconHaloView.transform = CGAffineTransform(scaleX: 1.55, y: 1.55)
                }
            }
        }

        view.layoutIfNeeded()
        let dur: TimeInterval = reduce ? 0.16 : 0.22
        UIView.transition(with: titleLabel, duration: dur, options: [.transitionCrossDissolve, .beginFromCurrentState]) { self.titleLabel.text = outcome.title }
        UIView.transition(with: subtitleLabel, duration: dur, options: [.transitionCrossDissolve, .beginFromCurrentState]) { self.subtitleLabel.text = outcome.subtitle }
        if reduce {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) { self.view.layoutIfNeeded() }
        } else {
            UIView.animate(springDuration: 0.38, bounce: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.view.layoutIfNeeded() }
        }
        feedback.notificationOccurred(outcome.succeeded ? .success : .warning)
    }

    @MainActor
    private func dismissHUDAndComplete() {
        let reduce = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: reduce ? 0.16 : 0.22, delay: 0, options: [reduce ? .curveEaseOut : .curveEaseIn, .beginFromCurrentState]) {
            self.cardContainer.alpha = 0
            if !reduce { self.cardContainer.transform = CGAffineTransform(translationX: 0, y: 8).scaledBy(x: 0.9, y: 0.9) }
            self.view.backgroundColor = .clear
        } completion: { _ in self.extensionContext?.completeRequest(returningItems: nil) }
    }

    // MARK: - Share Processing

    private func handleSharedItems() async -> ShareOutcome {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem], !extensionItems.isEmpty else {
            return ShareOutcome(succeeded: false, title: "没有可保存的内容", subtitle: "未检测到文字、链接、图片或视频", symbol: "exclamationmark.circle.fill", tone: .orange)
        }

        let deviceName = UIDevice.current.name
        let deviceID = AppGroupConfig.loadOrCreateDeviceID()
        let prefs = AppleSyncPreferences.load(preferShared: true)
        let blobClient = prefs.relayClient(roomAuthToken: try? crypto.deriveRoomAuthToken())
        let cloudPolicy: ICloudCleanupPolicy? = prefs.cloudKitEnabled
            ? ICloudCleanupPolicy.load(from: UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard, fallback: .standard)
            : nil
        let publisher = ExtensionClipPublisher(store: store, mediaStore: mediaStore, crypto: crypto, client: blobClient, cloudPolicy: cloudPolicy)

        var savedCount = 0
        var syncedChannels = Set<SyncChannelKind>()
        var savedVideoWithoutRelay = false
        var seenStrings = Set<String>()

        func record(_ channels: [SyncChannelKind]?, isVideo: Bool = false) {
            guard let channels else { return }
            savedCount += 1
            syncedChannels.formUnion(channels)
            if isVideo && channels.isEmpty && blobClient == nil { savedVideoWithoutRelay = true }
        }

        for item in extensionItems {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
                   let (data, fileName, mime, thumb) = await loadVideoData(from: provider) {
                    let clip = ClipItem(kind: .video, thumbnailData: thumb, mediaFileName: fileName, mediaMimeType: mime, mediaByteSize: data.count, originDeviceID: deviceID, originDeviceName: deviceName, tags: ["video", "shared"])
                    record(try? await publisher.saveAndPublish(clip, media: data), isVideo: true)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                          let p = await loadImagePayload(from: provider, needsCompactICloud: prefs.cloudKitEnabled) {
                    let clip = ClipItem(kind: .image, thumbnailData: p.thumbnailJPEG, mediaFileName: "shared-image.jpg", mediaMimeType: "image/jpeg", mediaByteSize: p.fullJPEG.count, originDeviceID: deviceID, originDeviceName: deviceName, tags: ["image", "shared"])
                    record(try? await publisher.saveAndPublish(clip, media: p.fullJPEG, compactImage: p.compactICloudJPEG))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                          let url = await loadWebURL(from: provider),
                          !ClipItem.isExcludedSecretText(url.absoluteString), seenStrings.insert(url.absoluteString).inserted {
                    let clip = ClipItem(kind: .url, text: url.absoluteString, originDeviceID: deviceID, originDeviceName: deviceName, tags: ["url", "shared"])
                    record(try? await publisher.saveAndPublish(clip))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = await loadPlainText(from: provider) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !ClipItem.isExcludedSecretText(text), seenStrings.insert(trimmed).inserted else { continue }
                    let classified = ContentClassifier.classify(text: text)
                    let clip = ClipItem(kind: classified.kind, text: text, originDeviceID: deviceID, originDeviceName: deviceName, tags: classified.tags + ["shared"])
                    record(try? await publisher.saveAndPublish(clip))
                }
            }
        }

        guard savedCount > 0 else {
            return ShareOutcome(succeeded: false, title: "未保存新内容", subtitle: "内容可能已存在、受保护或暂不支持此格式", symbol: "exclamationmark.circle.fill", tone: .orange)
        }
        WidgetCenter.shared.reloadAllTimelines()
        let names = [syncedChannels.contains(.relay) ? "云中继" : nil, syncedChannels.contains(.cloudKit) ? "iCloud" : nil].compactMap { $0 }
        let subtitle = !names.isEmpty ? "已同步至 \(names.joined(separator: " · "))"
            : (savedVideoWithoutRelay ? "已保存到本机（视频跨设备需开启云中继）" : "已保存到本机，打开剪存可继续同步")
        return ShareOutcome(succeeded: true, title: savedCount > 1 ? "已存 \(savedCount) 项到剪存" : "已存到剪存", subtitle: subtitle, symbol: "checkmark.circle.fill", tone: .green)
    }

    // MARK: - Attachment Loaders (Low-Memory Safe)

    private func loadWebURL(from provider: NSItemProvider) async -> URL? {
        guard let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) else { return nil }
        if let url = loaded as? URL { return url.isFileURL ? nil : url }
        let str = (loaded as? String) ?? (loaded as? Data).flatMap { String(data: $0, encoding: .utf8) }
        guard let url = str.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }), !url.isFileURL else { return nil }
        return url
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        guard let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) else { return nil }
        return (loaded as? String) ?? (loaded as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? (loaded as? URL)?.absoluteString
    }

    private func loadVideoData(from provider: NSItemProvider) async -> (Data, String, String, Data?)? {
        if let copied = await copyFileRepresentation(from: provider, typeIdentifier: UTType.movie.identifier) {
            defer { try? FileManager.default.removeItem(at: copied) }
            if let result = await readVideoURL(copied) { return result }
        }
        guard let url = (try? await provider.loadItem(forTypeIdentifier: UTType.movie.identifier)) as? URL else { return nil }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return await readVideoURL(url)
    }

    private func readVideoURL(_ url: URL) async -> (Data, String, String, Data?)? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0, size <= Self.maxVideoBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty, data.count <= Self.maxVideoBytes else { return nil }
        let mime = url.pathExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"
        return (data, url.lastPathComponent, mime, await ClipImageEncoding.videoThumbnail(for: url))
    }

    /// Downsamples via ImageIO so 48MP HEIC photos stay under the 120MB extension memory ceiling.
    private func loadImagePayload(from provider: NSItemProvider, needsCompactICloud: Bool) async -> ImagePayload? {
        func fromSource(_ src: CGImageSource?) -> ImagePayload? {
            guard let src else { return nil }
            return encodePayload(needsCompact: needsCompactICloud) { maxPixel in
                ClipImageEncoding.thumbnail(from: src, maxPixelSize: maxPixel).map { UIImage(cgImage: ClipImageEncoding.flattenedOntoWhite($0)) }
            }
        }
        if let copied = await copyFileRepresentation(from: provider, typeIdentifier: UTType.image.identifier) {
            defer { try? FileManager.default.removeItem(at: copied) }
            if let p = fromSource(CGImageSourceCreateWithURL(copied as CFURL, nil)) { return p }
        }
        if let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier) {
            if let url = loaded as? URL {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let p = fromSource(CGImageSourceCreateWithURL(url as CFURL, nil)) { return p }
            }
            if let data = loaded as? Data, let p = fromSource(CGImageSourceCreateWithData(data as CFData, nil)) { return p }
            if let image = loaded as? UIImage {
                return encodePayload(needsCompact: needsCompactICloud) { ClipImageEncoding.resized(image, maxPixelSize: CGFloat($0)) }
            }
        }
        if let raw = await loadDataRepresentation(from: provider, typeIdentifier: UTType.image.identifier) {
            return fromSource(CGImageSourceCreateWithData(raw as CFData, nil))
        }
        return nil
    }

    private func encodePayload(needsCompact: Bool, resize: (Int) -> UIImage?) -> ImagePayload? {
        guard let full = resize(2048), let fullJPEG = compressedJPEG(full, maxBytes: Self.maxRelayImageBytes) else { return nil }
        let thumb = resize(240)?.jpegData(compressionQuality: 0.65)
        var compact: Data? = needsCompact && fullJPEG.count <= Self.maxICloudImageBytes ? fullJPEG : nil
        if needsCompact && compact == nil {
            for dim in [1280, 960, 720, 520] {
                if let img = resize(dim), let data = compressedJPEG(img, maxBytes: Self.maxICloudImageBytes) { compact = data; break }
            }
        }
        return ImagePayload(fullJPEG: fullJPEG, compactICloudJPEG: compact, thumbnailJPEG: thumb)
    }

    private func compressedJPEG(_ image: UIImage, maxBytes: Int) -> Data? {
        for q in [0.82, 0.68, 0.54, 0.40, 0.28] {
            if let d = image.jpegData(compressionQuality: q), d.count <= maxBytes { return d }
        }
        return nil
    }

    private func copyFileRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else { cont.resume(returning: nil); return }
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-share-\(UUID().uuidString).\(url.pathExtension.isEmpty ? "tmp" : url.pathExtension)")
                do { try FileManager.default.copyItem(at: url, to: dest); cont.resume(returning: dest) }
                catch { cont.resume(returning: nil) }
            }
        }
    }

    private func loadDataRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { cont in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in cont.resume(returning: data) }
        }
    }
}
