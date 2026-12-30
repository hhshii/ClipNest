import AppIntents
import ClipNestCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WidgetKit

enum HandoffDirection: String, AppEnum {
    case smart, send, pull, sendChanges, pullUpdates

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "接力方式"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .smart: "智能收发",
        .send: "发送到 Mac",
        .pull: "从 Mac 取回",
        .sendChanges: "仅发送本机变化",
        .pullUpdates: "仅取回远端更新",
    ]

    var mode: HandoffMode {
        switch self {
        case .smart: .smart
        case .send: .send
        case .pull: .pull
        case .sendChanges: .sendChanges
        case .pullUpdates: .pullUpdates
        }
    }
}

/// A manual shortcut normally has "Show When Run" disabled. If it could leave the user
/// pasting old data, surface a system error even with that setting.
struct ClipboardHandoffFailure: LocalizedError, CustomLocalizedStringResourceConvertible {
    let localizedStringResource: LocalizedStringResource
    var errorDescription: String? { String(localized: localizedStringResource) }
    init(_ message: LocalizedStringResource) { self.localizedStringResource = message }
}

extension Notification.Name {
    static let clipNestIntentDidUpdateStore = Notification.Name("app.fawen.clipnest.intentDidUpdateStore")
}

enum ClipNestIntentHelper {
    static let protectedTypes = ClipItem.protectedPasteboardTypes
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
        if UIPasteboard.general.numberOfItems == 0 { return false }
        guard let persisted = lastHandledPasteboardChangeCount() else { return current > 0 }
        if persisted > current { markPasteboardChangeCountHandled(current); return false }
        return current > 0 && current != persisted
    }

    @MainActor
    static func writeToPasteboard(_ item: ClipItem, text: String? = nil, imageData: Data? = nil,
                                  localOnly: Bool = true, expectedCount: Int) -> Bool {
        let board = UIPasteboard.general
        guard !item.isDeleted, item.canUseContent(), board.changeCount == expectedCount else { return false }
        if item.kind == .image {
            // Keep the original bytes, including alpha and orientation. UIImage would make
            // the pasteboard transcode the image and could make it look like a new copy.
            guard let imageData, let type = ClipImageEncoding.pasteboardType(for: imageData),
                  board.changeCount == expectedCount else { return false }
            board.setItems([[type.identifier: imageData]], options: [.localOnly: localOnly])
        } else if item.kind != .video, let text = text ?? item.text, !ClipItem.isExcludedSecretText(text) {
            board.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: localOnly])
        } else { return false }
        guard board.changeCount != expectedCount, item.kind == .image ? board.hasImages : board.hasStrings else { return false }
        markPasteboardChangeCountHandled(board.changeCount)
        return true
    }

    static func makeSession(preferences: AppleSyncPreferences) async throws -> ClipboardHandoff {
        let keychain = KeychainKeyProvider(synchronizable: true)
        keychain.invalidateCache()
        return try ClipboardHandoff(deviceID: AppGroupConfig.loadOrCreateDeviceID(), deviceName: await UIDevice.current.name,
                                    preferences: preferences, crypto: E2EECrypto(keyProvider: keychain))
    }

    static func notifyStoreUpdated() async {
        WidgetCenter.shared.reloadAllTimelines()
        await MainActor.run { NotificationCenter.default.post(name: .clipNestIntentDidUpdateStore, object: nil) }
    }
}

extension AppIntent {
    func performHandoff(_ direction: IntentParameter<HandoffDirection>, count: Int, canAsk: Bool = true,
                        read: () async throws -> HandoffInput?) async throws -> HandoffResult {
        let mode = direction.wrappedValue.mode
        let preferences = AppleSyncPreferences.load(preferShared: true)
        let session = try await ClipNestIntentHelper.makeSession(preferences: preferences)
        do {
            let input = mode == .pull ? nil : try await read()
            let result = try await session.perform(mode, input: input, inputIsCurrent: {
                UIPasteboard.general.changeCount == count
            }) {
                canAsk ? try await chooseHandoffDirection(direction) : .keep
            }
            if case .sent = result {
                if UIPasteboard.general.changeCount == count {
                    ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
                }
                await ClipNestIntentHelper.notifyStoreUpdated()
            }
            return result
        } catch let error as HandoffError where mode.isAutomatic {
            switch error {
            case .busy, .stale, .inputTooLarge, .unsupportedInput, .protectedInput: return .preservedLocal
            default: throw error
            }
        }
    }

    private func chooseHandoffDirection(_ parameter: IntentParameter<HandoffDirection>) async throws -> HandoffChoice {
        let prompt: IntentDialog = "两边都有新内容，这次要使用哪一边？"
        if #available(iOS 26.0, *) {
            let send = IntentChoiceOption(title: "发送到 Mac")
            let pull = IntentChoiceOption(title: "从 Mac 取回")
            let chosen = try await requestChoice(between: [send, pull, .cancel], dialog: prompt)
            if chosen == send { return .send }
            return chosen == pull ? .pull : .keep
        }
        let selected = try await parameter.requestDisambiguation(among: [.send, .pull], dialog: prompt)
        return selected == .send ? .send : .pull
    }
}

extension HandoffInput {
    static func encodedImage(_ data: Data, filename: String) -> HandoffInput? {
        if let original = ClipImageEncoding.originalImage(data, fileName: filename) {
            return .image(data: original.data, thumbnail: original.thumbnail, name: original.fileName, mimeType: original.mimeType)
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = ClipImageEncoding.thumbnail(from: source, maxPixelSize: 3072),
           let jpeg = ClipImageEncoding.jpegData(from: image, quality: 0.9) {
            let thumb = ClipImageEncoding.thumbnail(from: source, maxPixelSize: 240)
                .flatMap { ClipImageEncoding.jpegData(from: $0, quality: 0.65) }
            return .image(data: jpeg, thumbnail: thumb, name: "image.jpg", mimeType: "image/jpeg")
        }
        return nil
    }
}

extension HandoffResult {
    func feedback(for mode: HandoffMode) throws -> IntentDialog {
        switch self {
        case .received: return "已取回内容。"
        case .sent(let delivery):
            if !mode.isAutomatic {
                if delivery.channels.isEmpty {
                    throw ClipboardHandoffFailure("暂时无法送达。内容已存到本机，连接恢复后可再次接力。")
                }
                if delivery.receipt == .received {
                    throw ClipboardHandoffFailure("对方已收到，尚未确认写入剪贴板。可以从对方的剪存历史中复制。")
                }
            }
            switch delivery.receipt {
            case .copied: return "对方已写入剪贴板，可直接粘贴。"
            case .received: return "对方已存入历史，保留了原剪贴板。"
            case .sent: return "已发送，尚未收到写入确认。"
            case .unavailable:
                return delivery.channels.isEmpty ? "已暂存到本机，连接恢复后可再次接力。" : "已加密发送，等待对方接收。"
            }
        case .unchanged: return "剪贴板没有更新。"
        case .preservedLocal:
            if mode == .smart { return "两端都有新内容，已分别保留。请选择「发到 Mac」或「从 Mac 取回」。" }
            return "已保留本机剪贴板。"
        case .initialized: return "已记住当前状态，下次有变化时接力。"
        case .offline:
            if !mode.isAutomatic {
                throw ClipboardHandoffFailure("暂时无法接力。请确认 Mac 上的剪存正在运行，且两端的房间指纹一致。")
            }
            return "未连接到其他设备，已保留本机剪贴板。"
        case .empty:
            if mode == .pull { throw ClipboardHandoffFailure("暂无可取回的内容。请在 Mac 上重新复制一次。") }
            return "没有可取回的新内容。"
        }
    }
}
