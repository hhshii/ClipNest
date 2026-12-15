import CloudKit
import Foundation

/// Phase 3 transport: manual CloudKit Private Database sync for durable history, device restore,
/// and zero-config cross-network fallback when Relay is disabled.
public actor CloudKitTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .cloudKit

    private let containerIdentifier: String
    private let recordType = "ClipEnvelope"
    private var isStarted = false
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    public init(containerIdentifier: String = AppGroupConfig.iCloudContainerID) {
        self.containerIdentifier = containerIdentifier
    }

    public func isAvailable() async -> Bool {
        isStarted
    }

    public func start() async throws {
        ensureStream()
        let container = CKContainer(identifier: containerIdentifier)
        let status = try await container.accountStatus()
        guard status == .available else {
            isStarted = false
            throw SyncTransportError.notConnected
        }
        isStarted = true
    }

    public func stop() async {
        isStarted = false
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        guard isStarted else { throw SyncTransportError.notConnected }
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase

        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["version"] = envelope.version as CKRecordValue
        record["roomID"] = envelope.roomID as CKRecordValue
        record["senderDeviceID"] = envelope.senderDeviceID as CKRecordValue
        record["sentAt"] = envelope.sentAt as CKRecordValue
        record["ciphertext"] = envelope.ciphertext as CKRecordValue

        _ = try await database.save(record)
    }

    /// Actively pulls recent envelopes (faster and more predictable than waiting for silent pushes).
    public func pullRecent(limit: Int = 20) async throws -> [SyncEnvelope] {
        guard isStarted else { throw SyncTransportError.notConnected }
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase

        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        query.sortDescriptors = [NSSortDescriptor(key: "sentAt", ascending: false)]

        let (matchResults, _) = try await database.records(matching: query, resultsLimit: limit)
        var envelopes: [SyncEnvelope] = []
        for (_, result) in matchResults {
            guard case .success(let record) = result,
                  let version = record["version"] as? Int,
                  let roomID = record["roomID"] as? String,
                  let senderDeviceID = record["senderDeviceID"] as? String,
                  let sentAt = record["sentAt"] as? Date,
                  let ciphertext = record["ciphertext"] as? Data,
                  let messageID = UUID(uuidString: record.recordID.recordName) else {
                continue
            }
            let envelope = SyncEnvelope(
                version: version,
                messageID: messageID,
                roomID: roomID,
                senderDeviceID: senderDeviceID,
                sentAt: sentAt,
                ciphertext: ciphertext
            )
            envelopes.append(envelope)
            continuation?.yield(envelope)
        }
        return envelopes
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }
}
