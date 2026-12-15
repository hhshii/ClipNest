import ClipNestCore
import UIKit
import UniformTypeIdentifiers

/// Share Extension skeleton for capturing text and URLs from Safari, WeChat, Notes, etc.
/// Wire into a Share Extension target with App Group `group.com.clipnest.shared`.
final class ShareViewController: UIViewController {
    private let store = FileClipStore()

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task {
            await handleSharedItems()
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func handleSharedItems() async {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else { return }
        let deviceName = UIDevice.current.name
        let deviceID = UserDefaults(suiteName: AppGroupConfig.appGroupID)?.string(forKey: "clipnest.device.id")
            ?? UUID().uuidString

        for item in extensionItems {
            guard let attachments = item.attachments else { continue }
            for provider in attachments {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
                    let clip = ClipItem(
                        kind: .url,
                        text: url.absoluteString,
                        originDeviceID: deviceID,
                        originDeviceName: deviceName,
                        tags: ["url", "shared"]
                    )
                    _ = try? await store.upsert(clip)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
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
}
