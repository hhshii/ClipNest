import Foundation

public struct SyncEnvelope: Codable, Hashable, Sendable {
    public static let currentVersion: Int = 1

    public let version: Int
    public let messageID: UUID
    public let roomID: String
    public let senderDeviceID: String
    public let sentAt: Date
    public let ciphertext: Data

    public init(
        version: Int = SyncEnvelope.currentVersion,
        messageID: UUID = UUID(),
        roomID: String,
        senderDeviceID: String,
        sentAt: Date = Date(),
        ciphertext: Data
    ) {
        self.version = version
        self.messageID = messageID
        self.roomID = roomID
        self.senderDeviceID = senderDeviceID
        self.sentAt = sentAt
        self.ciphertext = ciphertext
    }

    /// Lightweight LAN control envelope requesting peers on the same TLS-authenticated room
    /// to reply with their most recent clipboard items. Real AES-GCM payloads are always >= 28 bytes.
    public var isLANPullRequest: Bool {
        ciphertext.isEmpty
    }

    public static func lanPullRequest(roomID: String, senderDeviceID: String) -> SyncEnvelope {
        SyncEnvelope(
            roomID: roomID,
            senderDeviceID: senderDeviceID,
            ciphertext: Data()
        )
    }
}
