import ClipNestCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum ClipFilterCategory: String, CaseIterable, Identifiable, Hashable {
    case all = "全部", pinned = "收藏", text = "文本", link = "链接", media = "媒体"
    var id: String { rawValue }

    var systemImage: String {
        switch self { case .all: "tray.full"; case .pinned: "pin"; case .text: "text.alignleft"; case .link: "link"; case .media: "photo.on.rectangle" }
    }

    func matches(_ item: ClipItem) -> Bool {
        switch self {
        case .all: true
        case .pinned: item.isPinned
        case .text: item.kind == .text || item.kind == .color
        case .link: item.kind == .url
        case .media: item.kind == .image || item.kind == .video || item.kind == .file
        }
    }
}

enum IOSDeviceFilter: Hashable, Identifiable {
    case all, local, device(id: String, name: String)

    var id: String {
        switch self { case .all: "all"; case .local: "local"; case .device(let id, _): "device:\(id)" }
    }

    var displayName: String {
        switch self { case .all: "全部设备"; case .local: "本机"; case .device(_, let name): name }
    }

    func matches(_ item: ClipItem, localDeviceID: String) -> Bool {
        switch self { case .all: true; case .local: item.originDeviceID == localDeviceID; case .device(let id, _): item.originDeviceID == id }
    }
}

struct PickedMovieTransferable: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mp4" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

struct MediaPreviewTarget: Identifiable, Transferable {
    let id = UUID(), item: ClipItem, fileURL: URL, sourceFrame: CGRect?

    init(item: ClipItem, fileURL: URL, sourceFrame: CGRect? = nil) {
        self.item = item; self.fileURL = fileURL; self.sourceFrame = sourceFrame
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { try $0.fileForSharing() }
            .exportingCondition { $0.item.kind == .image && $0.item.canUseContent() }
        FileRepresentation(exportedContentType: .movie) { try $0.fileForSharing() }
            .exportingCondition { $0.item.kind == .video && $0.item.canUseContent() }
    }

    private func fileForSharing() throws -> SentTransferredFile {
        guard item.canUseContent() else { throw CocoaError(.fileReadNoPermission) }
        return SentTransferredFile(fileURL)
    }
}

struct ToastBanner: Equatable, Identifiable {
    enum Tone: Equatable { case info, success, warning }
    let id = UUID()
    let message: String, systemImage: String, tone: Tone
}

typealias IOSSyncPreferences = AppleSyncPreferences
