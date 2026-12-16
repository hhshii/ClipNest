import CryptoKit
import Foundation

public enum ClipContentKind: String, Codable, Hashable, Sendable, CaseIterable {
    case text
    case url
    case image
    case video
    case color
    case file
}

public struct ClipItem: Identifiable, Codable, Hashable, Sendable {
    public static let syncKeyPrefix = "clipnest-key:"
    public static let syncKeyPasteboardLifetime: TimeInterval = 120

    public let id: UUID
    public var kind: ClipContentKind
    public var text: String?
    public var payloadData: Data?
    public var thumbnailData: Data?
    public var mediaFileName: String?
    public var mediaMimeType: String?
    public var mediaByteSize: Int?
    public var remoteBlobID: String?
    public var localMediaFileName: String?
    public var contentHash: String
    public var originDeviceID: String
    public var originDeviceName: String
    public var isPinned: Bool
    public var tags: [String]
    public var createdAt: Date
    public var updatedAt: Date
    public var expiresAt: Date?

    public init(
        id: UUID = UUID(),
        kind: ClipContentKind,
        text: String? = nil,
        payloadData: Data? = nil,
        thumbnailData: Data? = nil,
        mediaFileName: String? = nil,
        mediaMimeType: String? = nil,
        mediaByteSize: Int? = nil,
        remoteBlobID: String? = nil,
        localMediaFileName: String? = nil,
        contentHash: String? = nil,
        originDeviceID: String,
        originDeviceName: String,
        isPinned: Bool = false,
        tags: [String] = [],
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.payloadData = payloadData
        self.thumbnailData = thumbnailData
        self.mediaFileName = mediaFileName
        self.mediaMimeType = mediaMimeType
        self.mediaByteSize = mediaByteSize ?? payloadData?.count
        self.remoteBlobID = remoteBlobID
        self.localMediaFileName = localMediaFileName
        self.contentHash = contentHash ?? Self.computeHash(kind: kind, text: text, payloadData: payloadData)
        self.originDeviceID = originDeviceID
        self.originDeviceName = originDeviceName
        self.isPinned = isPinned
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.expiresAt = expiresAt
    }

    public static func isExcludedSecretText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.prefix(syncKeyPrefix.count).lowercased() == syncKeyPrefix
    }

    public func canUseContent(at now: Date = Date()) -> Bool {
        if let expiresAt, expiresAt <= now { return false }
        return text.map { !Self.isExcludedSecretText($0) } ?? true
    }

    var hasBinaryMedia: Bool {
        kind == .image || kind == .video || kind == .file
    }

    func matchesMediaHash(_ data: Data) -> Bool {
        Self.computeHash(kind: kind, text: text, payloadData: data) == contentHash
    }

    public static func computeHash(kind: ClipContentKind, text: String?, payloadData: Data?) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        if let text {
            hasher.update(data: Data(text.utf8))
        }
        if let payloadData {
            hasher.update(data: payloadData)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public var formattedMediaSize: String? {
        guard let bytes = mediaByteSize ?? payloadData?.count, bytes > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    public var displayPreview: String {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch kind {
        case .image:
            if let size = formattedMediaSize {
                return "[图片 · \(size)]"
            }
            return "[图片]"
        case .video:
            let name = mediaFileName ?? "视频"
            if let size = formattedMediaSize {
                return "[\(name) · \(size)]"
            }
            return "[\(name)]"
        case .file:
            return mediaFileName ?? "[文件]"
        case .color:
            return "[颜色]"
        case .url:
            return "[链接]"
        case .text:
            return "[空文本]"
        }
    }
}
