import ClipNestCore
import UIKit
import UniformTypeIdentifiers

/// Share Extension for capturing images, URLs, and plain text from Photos, Safari, WeChat, Notes, etc.
final class ShareViewController: UIViewController {
    private var didStartHandling = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartHandling else { return }
        didStartHandling = true

        Task {
            await handleSharedItems()
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func handleSharedItems() async {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else { return }
        let store = FileClipStore()
        let deviceName = UIDevice.current.name
        let deviceID = Self.loadOrCreateDeviceID()

        for item in extensionItems {
            guard let attachments = item.attachments else { continue }
            for provider in attachments {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                   let jpegData = await loadImageJPEGData(from: provider),
                   !jpegData.isEmpty {
                    let clip = ClipItem(
                        kind: .image,
                        payloadData: jpegData,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: ["image", "shared"]
                    )
                    _ = try? await store.upsert(clip)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                          let url = await loadURL(from: provider) {
                    let clip = ClipItem(
                        kind: .url,
                        text: url.absoluteString,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: ["url", "shared"]
                    )
                    _ = try? await store.upsert(clip)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let classified = ContentClassifier.classify(text: text)
                    let clip = ClipItem(
                        kind: classified.kind,
                        text: text,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: classified.tags + ["shared"]
                    )
                    _ = try? await store.upsert(clip)
                }
            }
        }
    }

    private func loadImageJPEGData(from provider: NSItemProvider) async -> Data? {
        if let rawItem = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier) {
            if let image = rawItem as? UIImage {
                return image.jpegData(compressionQuality: 0.85)
            }
            if let url = rawItem as? URL {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                if let fileData = try? Data(contentsOf: url),
                   let image = UIImage(data: fileData) {
                    return image.jpegData(compressionQuality: 0.85)
                }
            }
            if let rawData = rawItem as? Data,
               let image = UIImage(data: rawData) {
                return image.jpegData(compressionQuality: 0.85)
            }
        }

        let fallbackData: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
        if let fallbackData, let image = UIImage(data: fallbackData) {
            return image.jpegData(compressionQuality: 0.85)
        }
        return nil
    }

    private func loadURL(from provider: NSItemProvider) async -> URL? {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) else {
            return nil
        }
        if let url = item as? URL {
            return url
        }
        if let urlString = item as? String {
            return URL(string: urlString)
        }
        return nil
    }

    private static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        let defaults = UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard
        if let existing = defaults.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: key)
        return fresh
    }
}
