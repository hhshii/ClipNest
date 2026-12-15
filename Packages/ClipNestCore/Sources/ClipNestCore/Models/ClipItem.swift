import CryptoKit
import Foundation

public enum ClipContentKind: String, Codable, Hashable, Sendable, CaseIterable {
    case text
    case url
    case image
    case color
    case file
}

public struct ClipItem: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var kind: ClipContentKind
    public var text: String?
    public var payloadData: Data?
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
        self.contentHash = contentHash ?? Self.computeHash(kind: kind, text: text, payloadData: payloadData)
        self.originDeviceID = originDeviceID
        self.originDeviceName = originDeviceName
        self.isPinned = isPinned
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.expiresAt = expiresAt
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

    public var displayPreview: String {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch kind {
        case .image:
            let kb = (payloadData?.count ?? 0) / 1024
            return kb > 0 ? "[图片 \(kb) KB]" : "[图片]"
        case .file:
            return "[文件]"
        case .color:
            return "[颜色]"
        case .url:
            return "[链接]"
        case .text:
            return "[空文本]"
        }
    }
}
