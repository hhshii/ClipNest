import CryptoKit
import Foundation

public enum ClipContentKind: String, Codable, Hashable, Sendable, CaseIterable {
    case text, url, image, video, color, file
}

public struct ClipDeviceSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { deviceID }
    public let deviceID: String, deviceName: String, itemCount: Int, lastSeenAt: Date

    public init(deviceID: String, deviceName: String, itemCount: Int, lastSeenAt: Date) {
        self.deviceID = deviceID; self.deviceName = deviceName; self.itemCount = itemCount; self.lastSeenAt = lastSeenAt
    }

    static func summarize(from items: [ClipItem], now: Date = Date()) -> [ClipDeviceSummary] {
        var grouped: [String: (name: String, count: Int, lastSeen: Date, updated: Date)] = [:]
        for item in items where !item.isDeleted && !(item.expiresAt.map { $0 <= now } ?? false) && !item.originDeviceID.isEmpty {
            if var acc = grouped[item.originDeviceID] {
                acc.count += 1
                if item.createdAt > acc.lastSeen || (item.createdAt == acc.lastSeen && item.updatedAt > acc.updated) {
                    acc.lastSeen = item.createdAt; acc.updated = item.updatedAt
                    if !item.originDeviceName.isEmpty { acc.name = item.originDeviceName }
                } else if acc.name.isEmpty && !item.originDeviceName.isEmpty { acc.name = item.originDeviceName }
                grouped[item.originDeviceID] = acc
            } else {
                grouped[item.originDeviceID] = (item.originDeviceName, 1, item.createdAt, item.updatedAt)
            }
        }
        return grouped.map { ClipDeviceSummary(deviceID: $0.key, deviceName: $0.value.name, itemCount: $0.value.count, lastSeenAt: $0.value.lastSeen) }
            .sorted { $0.lastSeenAt != $1.lastSeenAt ? $0.lastSeenAt > $1.lastSeenAt : $0.deviceID < $1.deviceID }
    }
}

public struct ClipItem: Identifiable, Codable, Hashable, Sendable {
    public static let syncKeyPrefix = "clipnest-key:", pairingURIPrefix = "clipnest-pair://", kdf2SaltPrefix = "clipnest-kdf2:"
    public static let syncKeyPasteboardLifetime: TimeInterval = 120

    public let id: UUID
    public var kind: ClipContentKind, text: String?, payloadData: Data?, thumbnailData: Data?
    public var mediaFileName: String?, mediaMimeType: String?, mediaByteSize: Int?, remoteBlobID: String?, localMediaFileName: String?
    public var contentHash: String, originDeviceID: String, originDeviceName: String, isPinned: Bool, tags: [String]
    public var createdAt: Date, updatedAt: Date, expiresAt: Date?, deletedAt: Date?, hlcTimestamp: String?
    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: UUID = UUID(), kind: ClipContentKind, text: String? = nil, payloadData: Data? = nil, thumbnailData: Data? = nil,
        mediaFileName: String? = nil, mediaMimeType: String? = nil, mediaByteSize: Int? = nil,
        remoteBlobID: String? = nil, localMediaFileName: String? = nil, contentHash: String? = nil,
        originDeviceID: String, originDeviceName: String, isPinned: Bool = false, tags: [String] = [],
        createdAt: Date = Date(), updatedAt: Date? = nil, expiresAt: Date? = nil, deletedAt: Date? = nil, hlcTimestamp: String? = nil
    ) {
        self.id = id; self.kind = kind; self.text = text; self.payloadData = payloadData; self.thumbnailData = thumbnailData
        self.mediaFileName = mediaFileName; self.mediaMimeType = mediaMimeType; self.mediaByteSize = mediaByteSize ?? payloadData?.count
        self.remoteBlobID = remoteBlobID; self.localMediaFileName = localMediaFileName
        self.contentHash = contentHash ?? Self.computeHash(kind: kind, text: text, payloadData: payloadData)
        self.originDeviceID = originDeviceID; self.originDeviceName = originDeviceName; self.isPinned = isPinned; self.tags = tags
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
        self.expiresAt = expiresAt; self.deletedAt = deletedAt; self.hlcTimestamp = hlcTimestamp
    }

    public static func isExcludedSecretText(_ text: String) -> Bool {
        if let r = RustCoreBridge.isExcludedSecret(text) { return r }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return [syncKeyPrefix, pairingURIPrefix, kdf2SaltPrefix].contains { t.count >= $0.count && t.prefix($0.count).lowercased() == $0 }
    }

    public func canUseContent(at now: Date = Date()) -> Bool {
        if let expiresAt, expiresAt <= now { return false }
        return text.map { !Self.isExcludedSecretText($0) } ?? true
    }

    var hasBinaryMedia: Bool { kind == .image || kind == .video || kind == .file }

    func matchesMediaHash(_ data: Data) -> Bool {
        Self.computeHash(kind: kind, text: text, payloadData: data) == contentHash ||
            (kind == .image && text != nil && Self.computeHash(kind: kind, text: nil, payloadData: data) == contentHash)
    }

    public static func computeHash(kind: ClipContentKind, text: String?, payloadData: Data?) -> String {
        if let h = RustCoreBridge.computeContentHash(kind: kind.rawValue, text: text, payloadData: payloadData) { return h }
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        if let text { hasher.update(data: Data(text.utf8)) }
        if let payloadData { hasher.update(data: payloadData) }
        return Self.hexString(from: hasher.finalize())
    }

    static func hexString<S: Sequence>(from bytes: S) -> String where S.Element == UInt8 {
        let hex: [UInt8] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66]
        var out: [UInt8] = []; out.reserveCapacity(64)
        for b in bytes { out.append(hex[Int(b >> 4)]); out.append(hex[Int(b & 0x0F)]) }
        return String(decoding: out, as: UTF8.self)
    }

    public var formattedMediaSize: String? {
        guard let bytes = mediaByteSize ?? payloadData?.count, bytes > 0 else { return nil }
        return bytes < 1_000_000 ? "\(max(1, (bytes + 500) / 1_000)) KB" : String(format: "%.1f MB", Double(bytes) / 1_000_000.0)
    }

    public var displayPreview: String {
        if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return fallbackMediaOrEmptyPreview
    }

    public func previewSnippet(maxLength: Int = 220) -> String {
        guard maxLength > 0, let text, !text.isEmpty else { return fallbackMediaOrEmptyPreview }
        var start = text.startIndex
        while start < text.endIndex, text[start].isWhitespace || text[start].isNewline { start = text.index(after: start) }
        guard start < text.endIndex else { return fallbackMediaOrEmptyPreview }
        var end = start, count = 0
        while end < text.endIndex && count < maxLength { end = text.index(after: end); count += 1 }
        let truncated = end < text.endIndex
        var sliceEnd = end
        while sliceEnd > start {
            let prev = text.index(before: sliceEnd)
            if text[prev].isWhitespace || text[prev].isNewline { sliceEnd = prev } else { break }
        }
        guard sliceEnd > start else { return fallbackMediaOrEmptyPreview }
        return String(text[start..<sliceEnd]) + (truncated ? "…" : "")
    }

    private var fallbackMediaOrEmptyPreview: String {
        switch kind {
        case .image: return formattedMediaSize.map { "[图片 · \($0)]" } ?? "[图片]"
        case .video: let n = mediaFileName ?? "视频"; return formattedMediaSize.map { "[\(n) · \($0)]" } ?? "[\(n)]"
        case .file: return mediaFileName ?? "[文件]"
        case .color: return "[颜色]"
        case .url: return "[链接]"
        case .text: return "[空文本]"
        }
    }
}
