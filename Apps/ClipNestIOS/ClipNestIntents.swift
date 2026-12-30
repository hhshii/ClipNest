import AppIntents
import ClipNestCore
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// Only the outcome is shared with Control Center. Never expose clipboard text
/// or previews on the lock screen.
enum HandoffControlStatus: String, Sendable {
    case ready, sent, copied, unchanged, conflict, permission, offline, history, preserved

    private static let key = "clipnest.handoff.control.status"

    static var current: Self {
        guard let value = ClipNestIntentHelper.sharedDefaults().string(forKey: key) else { return .ready }
        return Self(rawValue: value) ?? .ready
    }

    func show() {
        ClipNestIntentHelper.sharedDefaults().set(rawValue, forKey: Self.key)
        ControlCenter.shared.reloadControls(ofKind: SmartHandoffIntent.controlKind)
    }

    var title: String {
        switch self {
        case .ready: "智能接力"
        case .sent: "已发送"
        case .copied: "可以粘贴"
        case .unchanged: "没有更新"
        case .conflict: "两端都有更新"
        case .permission: "请允许粘贴"
        case .offline: "未连接"
        case .history: "已存入历史"
        case .preserved: "已保留剪贴板"
        }
    }

    var symbol: String {
        switch self {
        case .conflict: "exclamationmark.arrow.triangle.2.circlepath"
        case .permission: "hand.raised"
        case .offline: "wifi.exclamationmark"
        case .history: "tray"
        case .preserved: "exclamationmark.triangle"
        default: "arrow.left.arrow.right"
        }
    }
}

extension ClipNestIntentHelper {
    /// An unreadable clipboard and an empty one require different decisions.
    /// A failed read must never turn an intended send into a destructive pull.
    @MainActor
    static func readClipboard() async throws -> HandoffInput? {
        let board = UIPasteboard.general
        guard !board.contains(pasteboardTypes: protectedTypes) else { throw HandoffError.protectedInput }
        guard board.numberOfItems > 0 else { return nil }
        if board.hasStrings, let text = board.string, !text.isEmpty {
            guard !ClipItem.isExcludedSecretText(text) else { throw HandoffError.protectedInput }
            return .text(text)
        }
        if board.hasURLs, let url = board.url, !url.isFileURL { return .text(url.absoluteString) }
        if board.hasImages {
            for type in [UTType.png, .jpeg, .heic, .tiff] where board.contains(pasteboardTypes: [type.identifier]) {
                if let data = board.data(forPasteboardType: type.identifier) {
                    guard data.count <= ClipImageEncoding.maxImageBytes else { throw HandoffError.inputTooLarge }
                    return try await Task.detached(priority: .userInitiated) {
                        guard let image = HandoffInput.encodedImage(data, filename: "clipboard") else {
                            throw HandoffError.unsupportedInput
                        }
                        return image
                    }.value
                }
            }
            if let image = board.image,
               let data = ClipImageEncoding.jpegData(from: image, maxBytes: ClipImageEncoding.maxImageBytes) {
                return .image(data: data, thumbnail: ClipImageEncoding.thumbnailJPEGData(from: image),
                              name: "clipboard.jpg", mimeType: "image/jpeg")
            }
        }
        if board.hasStrings || board.hasURLs || board.hasImages {
            throw HandoffError.pastePermission
        }
        throw HandoffError.unsupportedInput
    }
}

/// A direct Control Center or Action button invocation can finish on top of
/// another app when the user has explicitly allowed cross-app paste access.
struct SmartHandoffIntent: AppIntent {
    static let controlKind = "app.fawen.clipnest.control.handoff"
    static let title: LocalizedStringResource = "智能接力"
    static let description = IntentDescription("与 Mac 双向收发剪贴板。两端都有更新时保留两边内容。请先在系统设置中允许剪存从其他 App 粘贴。")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let openAppWhenRun = false
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .widgetKitExtension }

    @Parameter(title: "接力方式", default: .smart) var direction: HandoffDirection
    static var parameterSummary: some ParameterSummary { Summary("\(\.$direction)") }

    init() {}
    init(direction: HandoffDirection) { self.direction = direction }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result: HandoffResult
        do {
            result = try await run()
        } catch {
            let status: HandoffControlStatus = (error as? HandoffError) == .pastePermission ? .permission : .preserved
            status.show()
            throw error
        }
        return .result(dialog: try result.feedback(for: direction.mode))
    }

    private func run() async throws -> HandoffResult {
        let count = UIPasteboard.general.changeCount
        // Control Center cancels actions that request a chooser. Keep both copies
        // intact and expose the two explicit directions as neighboring controls.
        let result = try await performHandoff($direction, count: count, canAsk: false) {
            try await ClipNestIntentHelper.readClipboard()
        }
        let status: HandoffControlStatus
        switch result {
        case .received(let item, let media):
            let copied = await ClipNestIntentHelper.writeToPasteboard(item, imageData: media, expectedCount: count)
            guard copied else { throw HandoffError.stale }
            await ClipNestIntentHelper.notifyStoreUpdated()
            status = .copied
        case .sent(let delivery):
            if delivery.channels.isEmpty { status = .offline }
            else { status = delivery.receipt == .received ? .history : .sent }
        case .preservedLocal: status = direction == .smart ? .conflict : .preserved
        case .offline: status = .offline
        case .unchanged, .empty, .initialized: status = .unchanged
        }
        status.show()
        return result
    }
}

struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "推送当前剪贴板到电脑"
    static let description = IntentDescription("立即读取当前剪贴板的文字或图片，加密同步到其他设备并刷新小组件。")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let prefs = AppleSyncPreferences.load(preferShared: true)
        let session = try await ClipNestIntentHelper.makeSession(preferences: prefs)
        let changeCount = UIPasteboard.general.changeCount
        guard let input = try await ClipNestIntentHelper.readClipboard() else {
            return .result(dialog: "当前剪贴板没有可同步的文字或图片。")
        }
        guard UIPasteboard.general.changeCount == changeCount else { throw HandoffError.stale }
        ClipNestIntentHelper.markPasteboardChangeCountHandled(changeCount)
        if !prefs.lanEnabled, !prefs.cloudKitEnabled, !prefs.relayEnabled || prefs.normalizedRelayURL == nil {
            let item = try input.makeItem(deviceID: AppGroupConfig.loadOrCreateDeviceID(), deviceName: await UIDevice.current.name)
            let media: Data?
            if case .image(let data, _, _, _) = input { media = data } else { media = nil }
            _ = try await session.publisher.saveAndPublish(item, media: media, manual: true)
            await ClipNestIntentHelper.notifyStoreUpdated()
            return .result(dialog: "已保存到本机历史。")
        }
        guard case .sent(let report) = try await session.perform(.send, input: input) else {
            return .result(dialog: "当前剪贴板没有可同步的内容。")
        }
        await ClipNestIntentHelper.notifyStoreUpdated()
        switch report.receipt {
        case .copied: return .result(dialog: "对方已写入剪贴板，可直接粘贴。")
        case .received: return .result(dialog: "对方已保存到历史，保留了原剪贴板。")
        case .sent: return .result(dialog: "已发送，尚未收到写入确认。")
        case .unavailable:
            return .result(dialog: report.channels.isEmpty ? "已暂存到本机，连接恢复后可再次接力。" : "已加密发送。")
        }
    }
}

/// Preserves existing widget and Siri bindings. Shortcuts can instead copy the value returned by 剪存接力.
struct PullLatestClipIntent: AppIntent {
    static let title: LocalizedStringResource = "刷新剪存记录"
    static let description = IntentDescription("通过已开启的通道取回最新内容，并根据设置更新剪贴板。")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let openAppWhenRun = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let prefs = AppleSyncPreferences.load(preferShared: true)
        let session = try await ClipNestIntentHelper.makeSession(preferences: prefs)
        let count = UIPasteboard.general.changeCount
        let result = try await session.perform(.pull)
        await ClipNestIntentHelper.notifyStoreUpdated()
        if case .offline = result { return .result(dialog: "暂时未连接到其他设备。") }
        guard case .received(let newest, let media) = result else {
            return .result(dialog: "暂无可取回的内容。")
        }
        guard prefs.autoWriteRemoteToPasteboard, !(await ClipNestIntentHelper.hasUnhandledLocalPasteboardChange()) else {
            return .result(dialog: "已更新剪存历史，保留了本机剪贴板。")
        }
        let written = await MainActor.run {
            ClipNestIntentHelper.writeToPasteboard(newest, imageData: media, expectedCount: count)
        }
        return .result(dialog: written ? "已写入剪贴板，可以粘贴。" : "已更新历史。要直接粘贴，请使用「剪存接力」快捷指令。")
    }
}

/// Interactive widget intent: copies a specific clip from shared history straight to system clipboard.
struct CopyClipByIDIntent: AppIntent {
    static let title: LocalizedStringResource = "复制剪存历史条目"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let description = IntentDescription("将指定的历史剪贴板条目写回系统剪贴板。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "条目 ID") var itemIDString: String

    init() { self.itemIDString = "" }
    init(itemID: UUID) { self.itemIDString = itemID.uuidString }

    func perform() async throws -> some IntentResult {
        guard let targetID = UUID(uuidString: itemIDString) else { return .result() }
        let store = SQLiteClipStore()
        let count = UIPasteboard.general.changeCount
        guard let item = try await store.item(id: targetID, includeDeleted: false),
              item.canUseContent(), item.kind != .video else { throw HandoffError.stale }
        let data = item.kind == .image ? item.localMediaFileName.flatMap(MediaFileStore().loadData(fileName:)) ?? item.payloadData : nil
        if item.kind == .image && data == nil { throw HandoffError.unavailableMedia }
        let ok = await MainActor.run {
            ClipNestIntentHelper.writeToPasteboard(item, imageData: data, expectedCount: count)
        }
        guard ok else { throw HandoffError.stale }
        return .result()
    }
}
