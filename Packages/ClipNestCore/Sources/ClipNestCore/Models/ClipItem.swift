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

public struct ClipDeviceSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { deviceID }
    public let deviceID: String
    public let deviceName: String
    public let itemCount: Int
    public let lastSeenAt: Date

    public init(
        deviceID: String,
        deviceName: String,
        itemCount: Int,
        lastSeenAt: Date
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.itemCount = itemCount
        self.lastSeenAt = lastSeenAt
    }

    static func summarize(from items: [ClipItem], now: Date = Date()) -> [ClipDeviceSummary] {
        struct Accumulator {
            var deviceName: String
            var itemCount: Int
            var lastSeenAt: Date
            var latestUpdatedAt: Date
        }
        var grouped: [String: Accumulator] = [:]
        for item in items {
            guard !item.isDeleted,
                  !(item.expiresAt.map { $0 <= now } ?? false),
                  !item.originDeviceID.isEmpty else {
                continue
            }
            if var acc = grouped[item.originDeviceID] {
                acc.itemCount += 1
                if item.createdAt > acc.lastSeenAt
                    || (item.createdAt == acc.lastSeenAt && item.updatedAt > acc.latestUpdatedAt) {
                    acc.lastSeenAt = item.createdAt
                    acc.latestUpdatedAt = item.updatedAt
                    if !item.originDeviceName.isEmpty {
                        acc.deviceName = item.originDeviceName
                    }
                } else if acc.deviceName.isEmpty && !item.originDeviceName.isEmpty {
                    acc.deviceName = item.originDeviceName
                }
                grouped[item.originDeviceID] = acc
            } else {
                grouped[item.originDeviceID] = Accumulator(
                    deviceName: item.originDeviceName,
                    itemCount: 1,
                    lastSeenAt: item.createdAt,
                    latestUpdatedAt: item.updatedAt
                )
            }
        }
        return grouped
            .map { deviceID, acc in
                ClipDeviceSummary(
                    deviceID: deviceID,
                    deviceName: acc.deviceName,
                    itemCount: acc.itemCount,
                    lastSeenAt: acc.lastSeenAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.lastSeenAt != rhs.lastSeenAt {
                    return lhs.lastSeenAt > rhs.lastSeenAt
                }
                return lhs.deviceID < rhs.deviceID
            }
    }
}

public struct ClipItem: Identifiable, Codable, Hashable, Sendable {
    public static let syncKeyPrefix = "clipnest-key:"
    public static let pairingURIPrefix = "clipnest-pair://"
    public static let kdf2SaltPrefix = "clipnest-kdf2:"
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
    public var deletedAt: Date?
    public var hlcTimestamp: String?

    public var isDeleted: Bool {
        deletedAt != nil
    }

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
        expiresAt: Date? = nil,
        deletedAt: Date? = nil,
        hlcTimestamp: String? = nil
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
        self.deletedAt = deletedAt
        self.hlcTimestamp = hlcTimestamp
    }

    public static func isExcludedSecretText(_ text: String) -> Bool {
        if let rustResult = RustCoreBridge.isExcludedSecret(text) {
            return rustResult
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [syncKeyPrefix, pairingURIPrefix, kdf2SaltPrefix]
        return prefixes.contains { prefix in
            trimmed.count >= prefix.count && trimmed.prefix(prefix.count).lowercased() == prefix
        }
    }

    public func canUseContent(at now: Date = Date()) -> Bool {
        if let expiresAt, expiresAt <= now { return false }
        return text.map { !Self.isExcludedSecretText($0) } ?? true
    }

    var hasBinaryMedia: Bool {
        kind == .image || kind == .video || kind == .file
    }

    func matchesMediaHash(_ data: Data) -> Bool {
        if Self.computeHash(kind: kind, text: text, payloadData: data) == contentHash {
            return true
        }
        return kind == .image && text != nil && Self.computeHash(kind: kind, text: nil, payloadData: data) == contentHash
    }

    public static func computeHash(kind: ClipContentKind, text: String?, payloadData: Data?) -> String {
        if let rustHash = RustCoreBridge.computeContentHash(kind: kind.rawValue, text: text, payloadData: payloadData) {
            return rustHash
        }
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        if let text {
            hasher.update(data: Data(text.utf8))
        }
        if let payloadData {
            hasher.update(data: payloadData)
        }
        let digest = hasher.finalize()
        return Self.hexString(from: digest)
    }

    static func hexString<S: Sequence>(from bytes: S) -> String where S.Element == UInt8 {
        let hexDigits: [UInt8] = [
            0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
            0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
        ]
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public var formattedMediaSize: String? {
        guard let bytes = mediaByteSize ?? payloadData?.count, bytes > 0 else { return nil }
        if bytes < 1_000_000 {
            let kb = max(1, (bytes + 500) / 1_000)
            return "\(kb) KB"
        }
        let mb = Double(bytes) / 1_000_000.0
        return String(format: "%.1f MB", mb)
    }

    public var displayPreview: String {
        if let text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallbackMediaOrEmptyPreview
    }

    /// Fast bounded snippet for list/grid UI rendering so huge clipboard texts (e.g. 50KB+ logs)
    /// never force CoreText or String trimming to scan megabytes on the main thread.
    public func previewSnippet(maxLength: Int = 220) -> String {
        guard maxLength > 0 else { return fallbackMediaOrEmptyPreview }
        if let text, !text.isEmpty {
            var start = text.startIndex
            while start < text.endIndex, text[start].isWhitespace || text[start].isNewline {
                start = text.index(after: start)
            }
            if start < text.endIndex {
                var end = start
                var count = 0
                while end < text.endIndex && count < maxLength {
                    end = text.index(after: end)
                    count += 1
                }
                let truncated = end < text.endIndex
                var sliceEnd = end
                while sliceEnd > start {
                    let prev = text.index(before: sliceEnd)
                    if text[prev].isWhitespace || text[prev].isNewline {
                        sliceEnd = prev
                    } else {
                        break
                    }
                }
                if sliceEnd > start {
                    let prefix = String(text[start..<sliceEnd])
                    return truncated ? prefix + "…" : prefix
                }
            }
        }
        return fallbackMediaOrEmptyPreview
    }

    private var fallbackMediaOrEmptyPreview: String {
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
