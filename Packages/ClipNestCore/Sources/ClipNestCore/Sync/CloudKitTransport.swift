import CloudKit
import Foundation
import OSLog

private let iCloudLogger = Logger(subsystem: "app.fawen.clipnest", category: "icloud-sync")

public struct ICloudDiagnostics: Equatable, Sendable {
    public let accountStatus: String
    public let kvsKeyCount: Int
    public let cloudKitAvailable: Bool
    public let lastUploadTime: Date?
    public let lastUploadResult: String
    public let lastPullTime: Date?
    public let lastPullResult: String

    public init(
        accountStatus: String = "未启动",
        kvsKeyCount: Int = 0,
        cloudKitAvailable: Bool = false,
        lastUploadTime: Date? = nil,
        lastUploadResult: String = "尚未上传",
        lastPullTime: Date? = nil,
        lastPullResult: String = "尚未拉取"
    ) {
        self.accountStatus = accountStatus
        self.kvsKeyCount = kvsKeyCount
        self.cloudKitAvailable = cloudKitAvailable
        self.lastUploadTime = lastUploadTime
        self.lastUploadResult = lastUploadResult
        self.lastPullTime = lastPullTime
        self.lastPullResult = lastPullResult
    }
}

public struct ICloudPullReport: Sendable {
    public let envelopes: [SyncEnvelope]
    public let kvsCount: Int
    public let cloudKitCount: Int
    public let kvsSyncOK: Bool
    public let cloudKitError: String?

    public init(
        envelopes: [SyncEnvelope],
        kvsCount: Int,
        cloudKitCount: Int,
        kvsSyncOK: Bool,
        cloudKitError: String?
    ) {
        self.envelopes = envelopes
        self.kvsCount = kvsCount
        self.cloudKitCount = cloudKitCount
        self.kvsSyncOK = kvsSyncOK
        self.cloudKitError = cloudKitError
    }
}

/// Phase 3 transport: zero-schema Apple iCloud sync powered by E2EE per-message
/// `NSUbiquitousKeyValueStore` (instant push across macOS/iOS, zero Dev/Prod environment split)
/// backed by best-effort CloudKit Custom Zone archival, with full upload/pull diagnostics.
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
    private var cloudKitCircuitOpen = false
    private var customZoneEnsured = false
    private var seenMessageIDs: Set<UUID> = []
    private var kvsObserver: NSObjectProtocol?
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    private var accountStatusText = "未启动"
    private var lastUploadTime: Date?
    private var lastUploadResult = "尚未上传"
    private var lastPullTime: Date?
    private var lastPullResult = "尚未拉取"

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

    public func diagnostics() async -> ICloudDiagnostics {
        let count = kvs.dictionaryRepresentation.keys.filter { $0.hasPrefix(Self.kvsKeyPrefix) }.count
        return ICloudDiagnostics(
            accountStatus: accountStatusText,
            kvsKeyCount: count,
            cloudKitAvailable: cloudKitAvailable,
            lastUploadTime: lastUploadTime,
            lastUploadResult: lastUploadResult,
            lastPullTime: lastPullTime,
            lastPullResult: lastPullResult
        )
    }

    public func start() async throws {
        ensureStream()

        if kvsObserver == nil {
            kvsObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: kvs,
                queue: nil
            ) { [weak self] notification in
                let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                let keysCount = (notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String])?.count ?? 0
                Task {
                    await self?.handleKVSExternalChange(reason: reason, changedKeyCount: keysCount)
                }
            }
        }

        let kvsSynced = kvs.synchronize()
        let hasUbiquityToken = FileManager.default.ubiquityIdentityToken != nil

        var ckOK = false
        var ckStatusLabel = ""
        do {
            let container = CKContainer(identifier: containerIdentifier)
            let status = try await container.accountStatus()
            switch status {
            case .available:
                ckOK = true
                ckStatusLabel = "CloudKit 可用"
            case .noAccount:
                ckStatusLabel = "未登录 iCloud"
            case .restricted:
                ckStatusLabel = "iCloud 受限"
            case .temporarilyUnavailable:
                ckStatusLabel = "iCloud 暂时不可用"
            case .couldNotDetermine:
                ckStatusLabel = "iCloud 状态未知"
            @unknown default:
                ckStatusLabel = "iCloud 状态(\(status.rawValue))"
            }
        } catch {
            ckStatusLabel = "CloudKit 检测失败(\(Self.shortError(error)))"
            iCloudLogger.warning("CloudKit accountStatus check failed: \(error.localizedDescription, privacy: .public)")
        }
        cloudKitAvailable = ckOK
        accountStatusText = "\(ckStatusLabel) · KVS \(kvsSynced ? "就绪" : "未同步") · Token \(hasUbiquityToken ? "有" : "无")"

        guard ckOK || hasUbiquityToken || kvsSynced else {
            isStarted = false
            throw SyncTransportError.notConnected
        }

        isStarted = true
        iCloudLogger.info("iCloud transport started: \(self.accountStatusText, privacy: .public)")

        await ingestKVSEnvelopes(emitAll: false)
    }

    public func stop() async {
        isStarted = false
        cloudKitAvailable = false
        accountStatusText = "已关闭"
        if let observer = kvsObserver {
            NotificationCenter.default.removeObserver(observer)
            kvsObserver = nil
        }
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    /// Lightweight static push for App Intents / Widgets when the main app is not running.
    @discardableResult
    public static func publishEnvelopeToKVS(
        _ envelope: SyncEnvelope,
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> Bool {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let encoded = try? enc.encode(envelope),
              encoded.count <= maxSingleEnvelopeBytes else {
            return false
        }
        let key = kvsKeyPrefix + envelope.messageID.uuidString.lowercased()
        keyValueStore.set(encoded, forKey: key)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let dict = keyValueStore.dictionaryRepresentation
        var entries: [(key: String, sentAt: Date, size: Int)] = []
        for (k, value) in dict where k.hasPrefix(kvsKeyPrefix) {
            guard let data = value as? Data else {
                keyValueStore.removeObject(forKey: k)
                continue
            }
            let sentAt = (try? dec.decode(SyncEnvelope.self, from: data))?.sentAt ?? .distantPast
            entries.append((key: k, sentAt: sentAt, size: data.count))
        }
        entries.sort { $0.sentAt > $1.sentAt }
        var totalBytes = 0
        for (index, entry) in entries.enumerated() {
            let overCount = index >= maxKVSEnvelopes
            let overBytes = index > 0 && (totalBytes + entry.size > maxTotalKVSBytes)
            if overCount || overBytes {
                keyValueStore.removeObject(forKey: entry.key)
            } else {
                totalBytes += entry.size
            }
        }
        return keyValueStore.synchronize()
    }

    /// Lightweight static pull for App Intents / Widgets when the main app is not running.
    public static func readEnvelopesFromKVS(
        limit: Int = 20,
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> [SyncEnvelope] {
        _ = keyValueStore.synchronize()
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let dict = keyValueStore.dictionaryRepresentation
        var envelopes: [SyncEnvelope] = []
        for (key, value) in dict where key.hasPrefix(kvsKeyPrefix) {
            guard let data = value as? Data,
                  let env = try? dec.decode(SyncEnvelope.self, from: data) else {
                continue
            }
            envelopes.append(env)
        }
        return Array(envelopes.sorted { $0.sentAt > $1.sentAt }.prefix(limit))
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        guard isStarted else {
            lastUploadTime = Date()
            lastUploadResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }

        let encoded = try encoder.encode(envelope)
        var kvsPart: String
        var kvsDelivered = false

        if encoded.count <= Self.maxSingleEnvelopeBytes {
            seenMessageIDs.insert(envelope.messageID)
            let key = Self.kvsKeyPrefix + envelope.messageID.uuidString.lowercased()
            kvs.set(encoded, forKey: key)
            pruneKVSKeys()
            let synced = kvs.synchronize()
            kvsDelivered = synced
            kvsPart = synced ? "KVS 成功(\(Self.formatBytes(encoded.count)))" : "KVS 未同步"
        } else {
            kvsPart = "KVS 跳过(超 \(Self.maxSingleEnvelopeBytes / 1024)KB)"
        }

        var ckPart: String?
        var ckDelivered = false
        if cloudKitAvailable && !cloudKitCircuitOpen {
            do {
                try await saveToCloudKitCustomZone(envelope)
                ckDelivered = true
                ckPart = "CK 成功"
            } catch {
                if Self.isServerRejected(error) {
                    cloudKitCircuitOpen = true
                    ckPart = "仅 KVS（CK 容器未初始化）"
                } else {
                    ckPart = "CK 失败(\(Self.shortError(error)))"
                }
                iCloudLogger.warning("CloudKit custom-zone save failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        lastUploadTime = Date()
        if let ckPart, !kvsDelivered || !cloudKitCircuitOpen {
            lastUploadResult = "\(kvsPart) · \(ckPart)"
        } else {
            lastUploadResult = kvsPart
        }
        iCloudLogger.info("iCloud send result: \(self.lastUploadResult, privacy: .public)")

        guard kvsDelivered || ckDelivered else {
            throw SyncTransportError.sendFailed(lastUploadResult)
        }
    }

    /// Actively pulls recent envelopes from iCloud KVS and CloudKit Custom Zone, returning full diagnostics.
    public func pullRecentWithReport(limit: Int = 20) async throws -> ICloudPullReport {
        guard isStarted else {
            lastPullTime = Date()
            lastPullResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }

        let kvsSyncOK = kvs.synchronize()
        var byID: [UUID: SyncEnvelope] = [:]

        let kvsEnvelopes = readAllKVSEnvelopes()
        for env in kvsEnvelopes {
            byID[env.messageID] = env
        }

        var ckCount = 0
        var ckErrorText: String?
        if cloudKitAvailable && !cloudKitCircuitOpen {
            do {
                let ckEnvelopes = try await fetchFromCloudKitCustomZone(limit: limit)
                ckCount = ckEnvelopes.count
                for env in ckEnvelopes {
                    byID[env.messageID] = env
                }
            } catch {
                if Self.isServerRejected(error) {
                    cloudKitCircuitOpen = true
                } else {
                    ckErrorText = Self.shortError(error)
                }
                iCloudLogger.warning("CloudKit custom-zone fetch failed: \(error.localizedDescription, privacy: .public)")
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

        let ckDesc: String
        if let ckErrorText {
            ckDesc = " · CK 失败(\(ckErrorText))"
        } else if ckCount > 0 {
            ckDesc = " · CK \(ckCount) 条"
        } else {
            ckDesc = ""
        }
        lastPullTime = Date()
        lastPullResult = "KVS \(kvsEnvelopes.count) 条(\(kvsSyncOK ? "sync✓" : "sync✗"))\(ckDesc)"
        iCloudLogger.info("iCloud pull result: \(self.lastPullResult, privacy: .public)")

        return ICloudPullReport(
            envelopes: result,
            kvsCount: kvsEnvelopes.count,
            cloudKitCount: ckCount,
            kvsSyncOK: kvsSyncOK,
            cloudKitError: ckErrorText
        )
    }

    /// Convenience wrapper returning only envelopes.
    @discardableResult
    public func pullRecent(limit: Int = 20) async throws -> [SyncEnvelope] {
        try await pullRecentWithReport(limit: limit).envelopes
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    // MARK: - Private iCloud KVS Helpers

    private func handleKVSExternalChange(reason: Int?, changedKeyCount: Int) async {
        let reasonLabel: String
        switch reason {
        case NSUbiquitousKeyValueStoreServerChange:
            reasonLabel = "云端推送"
        case NSUbiquitousKeyValueStoreInitialSyncChange:
            reasonLabel = "首次同步"
        case NSUbiquitousKeyValueStoreQuotaViolationChange:
            reasonLabel = "配额超限"
        case NSUbiquitousKeyValueStoreAccountChange:
            reasonLabel = "iCloud 账户变更"
        default:
            reasonLabel = "外部变更"
        }
        lastPullTime = Date()
        lastPullResult = "KVS \(reasonLabel)（\(changedKeyCount) 键）"
        await ingestKVSEnvelopes(emitAll: false)
    }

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

    private static func isServerRejected(_ error: Error) -> Bool {
        if let ck = error as? CKError, ck.code == .serverRejectedRequest {
            return true
        }
        return false
    }

    private static func shortError(_ error: Error) -> String {
        if let ck = error as? CKError {
            let serverDesc = (ck.userInfo["ServerErrorDescription"] as? String)
                ?? (ck.userInfo[NSLocalizedFailureReasonErrorKey] as? String)
                ?? (ck.userInfo[NSDebugDescriptionErrorKey] as? String)
            if let serverDesc, !serverDesc.isEmpty {
                return "CKError.\(ck.code.rawValue): \(serverDesc)"
            }
            return "CKError.\(ck.code.rawValue): \(ck.localizedDescription)"
        }
        return error.localizedDescription
    }

    private static func formatBytes(_ count: Int) -> String {
        if count >= 1024 {
            return String(format: "%.1fKB", Double(count) / 1024.0)
        }
        return "\(count)B"
    }
}
