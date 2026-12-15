import AppIntents
import ClipNestCore
import UIKit

/// Exposes a one-tap "Save Clipboard" intent that users can bind to the Action Button,
/// Back Tap, Control Center, or Shortcuts without leaving their current app.
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "保存当前剪贴板到剪存"
    static let description = IntentDescription("立即将系统剪贴板内容收录到剪存，并同步到其他设备。")
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = await MainActor.run { UIPasteboard.general.string }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .result(dialog: "当前剪贴板没有可保存的文本。")
        }

        let store = FileClipStore()
        let deviceName = await MainActor.run { UIDevice.current.name }
        let deviceID = UserDefaults.standard.string(forKey: "clipnest.device.id") ?? UUID().uuidString
        let classification = ContentClassifier.classify(text: text)
        let item = ClipItem(
            kind: classification.kind,
            text: text,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: classification.tags
        )
        _ = try await store.upsert(item)
        return .result(dialog: "已保存到剪存。")
    }
}

struct ClipNestShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveClipboardIntent(),
            phrases: [
                "用\(.applicationName)保存剪贴板",
                "存到\(.applicationName)",
            ],
            shortTitle: "保存剪贴板",
            systemImageName: "doc.on.clipboard"
        )
    }
}
