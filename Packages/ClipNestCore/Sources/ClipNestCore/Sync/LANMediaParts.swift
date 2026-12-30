import Foundation

/// Split only negotiated, one-shot image transfers. Each part fits in an ordinary LAN frame.
/// The final encrypted clip supplies the byte count and content hash used before storage.
struct LANMediaParts {
    static let partSize = 256 * 1024
    private static let maxTransfers = 3
    static let lifetime: Duration = .seconds(12)

    /// A widget's memory budget is smaller than the main app's. Stage verified
    /// parts in the process's private temporary directory and map the result.
    private final class Transfer {
        let sender: String
        let started = ContinuousClock.now
        private let file: URL
        private let handle: FileHandle
        private(set) var count = 0

        init(sender: String) throws {
            self.sender = sender
            file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var options: Data.WritingOptions = .withoutOverwriting
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try Data().write(to: file, options: options)
            do { handle = try FileHandle(forWritingTo: file) }
            catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }

        deinit {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
        }

        func append(_ bytes: Data) throws {
            try handle.write(contentsOf: bytes)
            count += bytes.count
        }

        func mappedData() throws -> Data {
            try Data(contentsOf: file, options: .alwaysMapped)
        }
    }

    private var pending: [UUID: Transfer] = [:]

    private static func authenticationData(for id: UUID, room: String, offset: Int) -> Data {
        E2EECrypto.blobAAD(roomID: room, blobID: "lan-image-v1:\(id.uuidString):\(offset)")
    }

    static func send(_ data: Data, for message: SyncEnvelope, crypto: E2EECrypto,
                     over lan: LANTransport, route: LANTransport.HandoffRoute) async throws {
        guard route.supportsMediaParts, data.count <= ClipImageEncoding.maxImageBytes else {
            throw SyncTransportError.encodingFailed
        }
        for offset in stride(from: 0, to: data.count, by: partSize) {
            try Task.checkCancellation()
            let start = data.startIndex + offset
            let bytes = data[start..<min(data.endIndex, start + partSize)]
            let aad = authenticationData(for: message.messageID, room: message.roomID, offset: offset)
            let encrypted = try crypto.sealBlob(bytes, authenticating: aad)
            var part = SyncEnvelope(messageID: message.messageID, roomID: message.roomID,
                                    senderDeviceID: message.senderDeviceID, ciphertext: encrypted)
            part.lanOperation = .mediaPart
            part.replyTo = message.replyTo
            part.mediaOffset = offset
            part.requestsOnly = message.requestsOnly
            try await lan.send(part, using: route)
        }
    }

    /// Returns true only for the first accepted part, when the expiry timer should start.
    mutating func append(_ part: SyncEnvelope, crypto: E2EECrypto) -> Bool {
        let id = part.messageID
        guard let offset = part.mediaOffset,
              offset >= 0, offset < ClipImageEncoding.maxImageBytes, offset.isMultiple(of: Self.partSize),
              part.ciphertext.count <= Self.partSize + 28,
              offset == (pending[id]?.count ?? 0),
              offset == 0 ? pending.count < Self.maxTransfers : pending[id]?.sender == part.senderDeviceID
        else { return false }
        let aad = Self.authenticationData(for: id, room: part.roomID, offset: offset)
        guard let bytes = try? crypto.openBlob(part.ciphertext, authenticating: aad),
              !bytes.isEmpty, offset + bytes.count <= ClipImageEncoding.maxImageBytes else { return false }
        do {
            if offset == 0 { pending[id] = try Transfer(sender: part.senderDeviceID) }
            try pending[id]?.append(bytes)
        } catch {
            pending.removeValue(forKey: id)
            return false
        }
        return offset == 0
    }

    mutating func take(for message: SyncEnvelope, expectedSize: Int?) -> Data? {
        guard let transfer = pending.removeValue(forKey: message.messageID),
              transfer.sender == message.senderDeviceID, transfer.count == expectedSize,
              ContinuousClock.now - transfer.started < Self.lifetime else { return nil }
        return try? transfer.mappedData()
    }

    mutating func discardExpired() {
        let now = ContinuousClock.now
        pending = pending.filter { now - $0.value.started < Self.lifetime }
    }

    mutating func discard(_ id: UUID) { pending.removeValue(forKey: id) }
}
