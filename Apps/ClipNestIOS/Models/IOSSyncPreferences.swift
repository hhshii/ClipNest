import ClipNestCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum ClipFilterCategory: String, CaseIterable, Identifiable, Hashable {
    case all = "全部"
    case pinned = "收藏"
    case text = "文本"
    case link = "链接"
    case media = "媒体"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .all: return "tray.full"
        case .pinned: return "pin"
        case .text: return "text.alignleft"
        case .link: return "link"
        case .media: return "photo.on.rectangle"
        }
    }

    func matches(_ item: ClipItem) -> Bool {
        switch self {
        case .all:
            return true
        case .pinned:
            return item.isPinned
        case .text:
            return item.kind == .text || item.kind == .color
        case .link:
            return item.kind == .url
        case .media:
            return item.kind == .image || item.kind == .video || item.kind == .file
        }
    }
}

enum IOSDeviceFilter: Hashable, Identifiable {
    case all
    case local
    case device(id: String, name: String)

    var id: String {
        switch self {
        case .all:
            return "all"
        case .local:
            return "local"
        case .device(let id, _):
            return "device:\(id)"
        }
    }

    var displayName: String {
        switch self {
        case .all:
            return "全部设备"
        case .local:
            return "本机"
        case .device(_, let name):
            return name
        }
    }

    func matches(_ item: ClipItem, localDeviceID: String) -> Bool {
        switch self {
        case .all:
            return true
        case .local:
            return item.originDeviceID == localDeviceID
        case .device(let id, _):
            return item.originDeviceID == id
        }
    }
}

struct PickedMovieTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mp4" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("clipnest-picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

struct MediaPreviewTarget: Identifiable, Transferable {
    let id = UUID()
    let item: ClipItem
    let fileURL: URL
    let sourceFrame: CGRect?

    init(item: ClipItem, fileURL: URL, sourceFrame: CGRect? = nil) {
        self.item = item
        self.fileURL = fileURL
        self.sourceFrame = sourceFrame
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { (target: Self) in
            try target.fileForSharing()
        }
        .exportingCondition { $0.item.kind == .image && $0.item.canUseContent() }
        FileRepresentation(exportedContentType: .movie) { (target: Self) in
            try target.fileForSharing()
        }
        .exportingCondition { $0.item.kind == .video && $0.item.canUseContent() }
    }

    private func fileForSharing() throws -> SentTransferredFile {
        guard item.canUseContent() else { throw CocoaError(.fileReadNoPermission) }
        return SentTransferredFile(fileURL)
    }
}

struct ToastBanner: Equatable, Identifiable {
    enum Tone: Equatable {
        case info
        case success
        case warning
    }

    let id = UUID()
    let message: String
    let systemImage: String
    let tone: Tone
}

struct IOSSyncPreferences: Equatable {
    private enum Keys {
        static let lanEnabled = "clipnest.sync.lan.enabled"
        static let lanPreferPeerToPeer = "clipnest.sync.lan.p2p_only"
        static let relayEnabled = "clipnest.sync.relay.enabled"
        static let relayURL = "clipnest.sync.relay.url"
        static let cloudKitEnabled = "clipnest.sync.cloudkit.enabled"
        static let autoCaptureOnForeground = "clipnest.sync.autocapture.foreground"
        static let autoWriteRemoteToPasteboard = "clipnest.sync.autowrite.remote"
    }

    var lanEnabled: Bool
    var lanPreferPeerToPeer: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var iCloudCleanupPolicy: ICloudCleanupPolicy
    var autoCaptureOnForeground: Bool
    var autoWriteRemoteToPasteboard: Bool

    static func load(from defaults: UserDefaults = .standard) -> IOSSyncPreferences {
        let shared = UserDefaults(suiteName: AppGroupConfig.appGroupID)
        let lan = (defaults.object(forKey: Keys.lanEnabled) ?? shared?.object(forKey: Keys.lanEnabled)) as? Bool ?? true
        let lanP2P = (defaults.object(forKey: Keys.lanPreferPeerToPeer) ?? shared?.object(forKey: Keys.lanPreferPeerToPeer)) as? Bool ?? false
        let relay = (defaults.object(forKey: Keys.relayEnabled) ?? shared?.object(forKey: Keys.relayEnabled)) as? Bool ?? AppGroupConfig.hasDefaultRelayURL
        let storedURL = (defaults.string(forKey: Keys.relayURL) ?? shared?.string(forKey: Keys.relayURL))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (storedURL?.isEmpty == false ? storedURL! : AppGroupConfig.defaultRelayURLString)
        let cloudKit = (defaults.object(forKey: Keys.cloudKitEnabled) ?? shared?.object(forKey: Keys.cloudKitEnabled)) as? Bool ?? false
        let cleanupPolicy = ICloudCleanupPolicy.load(from: defaults, fallback: shared)
        let autoCapture = (defaults.object(forKey: Keys.autoCaptureOnForeground) ?? shared?.object(forKey: Keys.autoCaptureOnForeground)) as? Bool ?? true
        let autoWrite = (defaults.object(forKey: Keys.autoWriteRemoteToPasteboard) ?? shared?.object(forKey: Keys.autoWriteRemoteToPasteboard)) as? Bool ?? true
        return IOSSyncPreferences(
            lanEnabled: lan,
            lanPreferPeerToPeer: lanP2P,
            relayEnabled: relay,
            relayURL: url,
            cloudKitEnabled: cloudKit,
            iCloudCleanupPolicy: cleanupPolicy,
            autoCaptureOnForeground: autoCapture,
            autoWriteRemoteToPasteboard: autoWrite
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = [defaults, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
        for target in targets {
            target.set(lanEnabled, forKey: Keys.lanEnabled)
            target.set(lanPreferPeerToPeer, forKey: Keys.lanPreferPeerToPeer)
            target.set(relayEnabled, forKey: Keys.relayEnabled)
            target.set(trimmedURL, forKey: Keys.relayURL)
            target.set(cloudKitEnabled, forKey: Keys.cloudKitEnabled)
            target.set(autoCaptureOnForeground, forKey: Keys.autoCaptureOnForeground)
            target.set(autoWriteRemoteToPasteboard, forKey: Keys.autoWriteRemoteToPasteboard)
        }
        iCloudCleanupPolicy.save(to: targets)
    }

    var normalizedRelayURL: URL? {
        RelayEndpoint.baseURL(from: relayURL)
    }

    var activeChannelsSummary: String {
        var names: [String] = []
        if lanEnabled { names.append(lanPreferPeerToPeer ? "局域网(仅P2P)" : "局域网") }
        if relayEnabled, normalizedRelayURL != nil { names.append("云中继") }
        if cloudKitEnabled { names.append("iCloud") }
        return names.isEmpty ? "仅本地模式" : names.joined(separator: " · ")
    }
}
