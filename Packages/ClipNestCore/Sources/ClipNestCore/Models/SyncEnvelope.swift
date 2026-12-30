import Foundation

/// Shared wire settings for encrypted items, envelopes and relay responses.
/// Configure once. JSONEncoder and JSONDecoder are Sendable on all supported Apple platforms.
enum SyncJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .withoutEscapingSlashes
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

public struct SyncEnvelope: Codable, Hashable, Sendable {
    public static let currentVersion: Int = 1

    public let version: Int
    public let messageID: UUID
    public let roomID: String
    public let senderDeviceID: String
    public let sentAt: Date
    public let ciphertext: Data
    public var isBackfill: Bool?
    /// Only interpreted on authenticated LAN connections. Older peers ignore the extra keys.
    enum LANOperation: String, Codable, Sendable {
        case latest, latestItem, empty, push, received, copied, mediaPart
    }
    enum LANMedia: String, Codable, Sendable {
        case supported, attached
    }
    var lanOperation: LANOperation?
    var replyTo: UUID?
    var requestsOnly: Bool?
    var lanMedia: LANMedia?
    var mediaOffset: Int?
    var newerThanCopy: String?

    public init(
        version: Int = SyncEnvelope.currentVersion,
        messageID: UUID = UUID(),
        roomID: String,
        senderDeviceID: String,
        sentAt: Date = Date(),
        ciphertext: Data,
        isBackfill: Bool? = nil
    ) {
        self.version = version
        self.messageID = messageID
        self.roomID = roomID
        self.senderDeviceID = senderDeviceID
        self.sentAt = sentAt
        self.ciphertext = ciphertext
        self.isBackfill = (isBackfill == true) ? true : nil
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case messageID
        case roomID
        case senderDeviceID
        case sentAt
        case ciphertext
        case isBackfill
        case lanOperation, replyTo, requestsOnly, lanMedia, mediaOffset, newerThanCopy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        self.messageID = try container.decode(UUID.self, forKey: .messageID)
        self.roomID = try container.decode(String.self, forKey: .roomID)
        self.senderDeviceID = try container.decode(String.self, forKey: .senderDeviceID)
        self.sentAt = try container.decode(Date.self, forKey: .sentAt)
        self.ciphertext = try container.decode(Data.self, forKey: .ciphertext)
        let decodedBackfill = try container.decodeIfPresent(Bool.self, forKey: .isBackfill)
        self.isBackfill = (decodedBackfill == true) ? true : nil
        lanOperation = try container.decodeIfPresent(String.self, forKey: .lanOperation).flatMap(LANOperation.init(rawValue:))
        replyTo = try container.decodeIfPresent(UUID.self, forKey: .replyTo)
        requestsOnly = try container.decodeIfPresent(Bool.self, forKey: .requestsOnly)
        lanMedia = try container.decodeIfPresent(String.self, forKey: .lanMedia).flatMap(LANMedia.init(rawValue:))
        mediaOffset = try container.decodeIfPresent(Int.self, forKey: .mediaOffset)
        newerThanCopy = try container.decodeIfPresent(String.self, forKey: .newerThanCopy)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(messageID, forKey: .messageID)
        try container.encode(roomID, forKey: .roomID)
        try container.encode(senderDeviceID, forKey: .senderDeviceID)
        try container.encode(sentAt, forKey: .sentAt)
        try container.encode(ciphertext, forKey: .ciphertext)
        if isBackfill == true {
            try container.encode(true, forKey: .isBackfill)
        }
        try container.encodeIfPresent(lanOperation, forKey: .lanOperation)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        try container.encodeIfPresent(requestsOnly, forKey: .requestsOnly)
        try container.encodeIfPresent(lanMedia, forKey: .lanMedia)
        try container.encodeIfPresent(mediaOffset, forKey: .mediaOffset)
        try container.encodeIfPresent(newerThanCopy, forKey: .newerThanCopy)
    }

    /// Lightweight LAN control envelope requesting peers on the same TLS-authenticated room
    /// to reply with their most recent clipboard items. Real AES-GCM payloads are always >= 28 bytes.
    public var isLANPullRequest: Bool {
        ciphertext.isEmpty && (lanOperation == nil || lanOperation == .latest)
    }

    public static func lanPullRequest(roomID: String, senderDeviceID: String) -> SyncEnvelope {
        SyncEnvelope(
            roomID: roomID,
            senderDeviceID: senderDeviceID,
            ciphertext: Data()
        )
    }
}
