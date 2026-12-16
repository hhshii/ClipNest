import CloudKit
import Foundation
import OSLog

private let iCloudLogger = Logger(subsystem: "app.fawen.clipnest", category: "icloud-sync")

/// Phase 3 transport: zero-schema Apple iCloud sync powered by E2EE per-message
/// `NSUbiquitousKeyValueStore` (instant push across macOS/iOS, zero Dev/Prod environment split)
/// backed by best-effort CloudKit Custom Zone archival.
public actor CloudKitTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .cloudKit

    private static let kvsKeyPrefix = "clipnest.env.v1."
    private static let maxKVSEnvelopes = 14
    private static let maxSingleEnvelopeBytes = 420 * 1024
    private static let maxTotalKVSBytes = 780 * 1024
    private static let customZoneID = CKRecordZone.ID(zoneName: "ClipNestSyncZone", ownerName: CKCurrentUserDefaultName)

    private let containerIdentifier: String
    private let recordType = "ClipEnvelope"
    private let kvs: NSUbiquitousKeyValueStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var isStarted = false
    private var cloudKitAvailable = false
    private var customZoneEnsured = false
    private var seenMessageIDs: Set<UUID> = []
    private var kvsObserver: NSObjectProtocol?
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    public init(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) {
        self.containerIdentifier = containerIdentifier
        self.kvs = keyValueStore
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func isAvailable() async -> Bool {
        isStarted
    }

    public func start() async throws {
        ensureStream()

        // Register real-time external change observer on iCloud KVS.
        if kvsObserver == nil {
            kvsObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: kvs,
                queue: nil
            ) { [weak self] _ in
                Task {
                    await self?.ingestKVSEnvelopes(emitAll: false)
                }
            }
        }

        let kvsSynced = kvs.synchronize()
        let hasUbiquityToken = FileManager.default.ubiquityIdentityToken != nil

        var ckOK = false
        do {
            let container = CKContainer(identifier: containerIdentifier)
            let status = try await container.accountStatus()
            ckOK = (status == .available)
        } catch {
            iCloudLogger.warning("CloudKit accountStatus check failed: \(error.localizedDescription, privacy: .public)")
        }
        cloudKitAvailable = ckOK

        guard ckOK || hasUbiquityToken || kvsSynced else {
            isStarted = false
            throw SyncTransportError.notConnected
        }

        isStarted = true
        iCloudLogger.info("iCloud transport started (kvsSynced=\(kvsSynced, privacy: .public), ubiquity=\(hasUbiquityToken, privacy: .public), cloudKit=\(ckOK, privacy: .public))")

        // Immediately emit any envelopes already present in iCloud KVS.
        await ingestKVSEnvelopes(emitAll: false)
    }

    public func stop() async {
        isStarted = false
        cloudKitAvailable = false
        if let observer = kvsObserver {
            NotificationCenter.default.removeObserver(observer)
            kvsObserver = nil
        }
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        guard isStarted else { throw SyncTransportError.notConnected }

        var delivered = false
        let encoded = try encoder.encode(envelope)

        // 1. Primary zero-schema real-time iCloud path: per-message E2EE key in NSUbiquitousKeyValueStore.
        if encoded.count <= Self.maxSingleEnvelopeBytes {
            seenMessageIDs.insert(envelope.messageID)
            let key = Self.kvsKeyPrefix + envelope.messageID.uuidString.lowercased()
            kvs.set(encoded, forKey: key)
            pruneKVSKeys()
            _ = kvs.synchronize()
            delivered = true
            iCloudLogger.info("Saved envelope \(envelope.messageID.uuidString, privacy: .public) (\(encoded.count) B) to iCloud KVS")
        }

        // 2. Best-effort durable CloudKit Custom Zone save (no index requirement).
        if cloudKitAvailable {
            do {
                try await saveToCloudKitCustomZone(envelope)
                delivered = true
            } catch {
                iCloudLogger.warning("CloudKit custom-zone save skipped/failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        guard delivered else {
            throw SyncTransportError.sendFailed("iCloud 传输失败或内容超过 iCloud 单条大小上限")
        }
    }

    /// Actively pulls recent envelopes from iCloud KVS (and CloudKit Custom Zone if available).
    @discardableResult
    public func pullRecent(limit: Int = 20) async throws -> [SyncEnvelope] {
        guard isStarted else { throw SyncTransportError.notConnected }

        _ = kvs.synchronize()
        var byID: [UUID: SyncEnvelope] = [:]

        for env in readAllKVSEnvelopes() {
            byID[env.messageID] = env
        }

        if cloudKitAvailable {
            if let ckEnvelopes = try? await fetchFromCloudKitCustomZone(limit: limit) {
                for env in ckEnvelopes {
                    byID[env.messageID] = env
                }
            }
        }

        let sorted = byID.values
            .sorted { $0.sentAt > $1.sentAt }
            .prefix(limit)
        let result = Array(sorted)

        for env in result {
            if seenMessageIDs.insert(env.messageID).inserted {
                continuation?.yield(env)
            }
        }
        return result
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    // MARK: - Private iCloud KVS Helpers

    private func ingestKVSEnvelopes(emitAll: Bool) async {
        guard isStarted else { return }
        let envelopes = readAllKVSEnvelopes().sorted { $0.sentAt < $1.sentAt }
        for env in envelopes {
            if emitAll || seenMessageIDs.insert(env.messageID).inserted {
                continuation?.yield(env)
            }
        }
    }

    private func readAllKVSEnvelopes() -> [SyncEnvelope] {
        let dict = kvs.dictionaryRepresentation
        var envelopes: [SyncEnvelope] = []
        for (key, value) in dict where key.hasPrefix(Self.kvsKeyPrefix) {
            guard let data = value as? Data,
                  let env = try? decoder.decode(SyncEnvelope.self, from: data) else {
                continue
            }
            envelopes.append(env)
        }
        return envelopes
    }

    private func pruneKVSKeys() {
        let dict = kvs.dictionaryRepresentation
        var entries: [(key: String, sentAt: Date, size: Int)] = []
        for (key, value) in dict where key.hasPrefix(Self.kvsKeyPrefix) {
            guard let data = value as? Data else {
                kvs.removeObject(forKey: key)
                continue
            }
            let sentAt = (try? decoder.decode(SyncEnvelope.self, from: data))?.sentAt ?? .distantPast
            entries.append((key: key, sentAt: sentAt, size: data.count))
        }
        // Keep newest first; remove entries exceeding count or byte budget.
        entries.sort { $0.sentAt > $1.sentAt }
        var totalBytes = 0
        for (index, entry) in entries.enumerated() {
            let overCount = index >= Self.maxKVSEnvelopes
            let overBytes = index > 0 && (totalBytes + entry.size > Self.maxTotalKVSBytes)
            if overCount || overBytes {
                kvs.removeObject(forKey: entry.key)
            } else {
                totalBytes += entry.size
            }
        }
    }

    // MARK: - Private CloudKit Custom Zone Helpers (Zero Query Index Required)

    private func ensureCustomZone(in database: CKDatabase) async throws {
        guard !customZoneEnsured else { return }
        let zone = CKRecordZone(zoneID: Self.customZoneID)
        _ = try await database.modifyRecordZones(saving: [zone], deleting: [])
        customZoneEnsured = true
    }

    private func saveToCloudKitCustomZone(_ envelope: SyncEnvelope) async throws {
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase
        try await ensureCustomZone(in: database)

        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: Self.customZoneID)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["version"] = envelope.version as CKRecordValue
        record["roomID"] = envelope.roomID as CKRecordValue
        record["senderDeviceID"] = envelope.senderDeviceID as CKRecordValue
        record["sentAt"] = envelope.sentAt as CKRecordValue
        record["ciphertext"] = envelope.ciphertext as CKRecordValue
        _ = try await database.save(record)
    }

    private func fetchFromCloudKitCustomZone(limit: Int) async throws -> [SyncEnvelope] {
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase
        try await ensureCustomZone(in: database)

        let changes = try await database.recordZoneChanges(inZoneWith: Self.customZoneID, since: nil)
        var envelopes: [SyncEnvelope] = []
        for modification in changes.modificationResultsByID.values {
            guard case .success(let mod) = modification else { continue }
            let record = mod.record
            guard record.recordType == recordType,
                  let version = record["version"] as? Int,
                  let roomID = record["roomID"] as? String,
                  let senderDeviceID = record["senderDeviceID"] as? String,
                  let sentAt = record["sentAt"] as? Date,
                  let ciphertext = record["ciphertext"] as? Data,
                  let messageID = UUID(uuidString: record.recordID.recordName) else {
                continue
            }
            envelopes.append(
                SyncEnvelope(
                    version: version,
                    messageID: messageID,
                    roomID: roomID,
                    senderDeviceID: senderDeviceID,
                    sentAt: sentAt,
                    ciphertext: ciphertext
                )
            )
        }
        return Array(envelopes.sorted { $0.sentAt > $1.sentAt }.prefix(limit))
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }
}
