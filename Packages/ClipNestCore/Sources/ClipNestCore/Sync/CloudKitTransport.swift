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
    public let cleanupPolicy: ICloudCleanupPolicy
    public let lastCleanupTime: Date?
    public let lastCleanupResult: String

    public init(
        accountStatus: String = "未启动",
        kvsKeyCount: Int = 0,
        cloudKitAvailable: Bool = false,
        lastUploadTime: Date? = nil,
        lastUploadResult: String = "尚未上传",
        lastPullTime: Date? = nil,
        lastPullResult: String = "尚未拉取",
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        lastCleanupTime: Date? = nil,
        lastCleanupResult: String = "未执行"
    ) {
        self.accountStatus = accountStatus
        self.kvsKeyCount = kvsKeyCount
        self.cloudKitAvailable = cloudKitAvailable
        self.lastUploadTime = lastUploadTime
        self.lastUploadResult = lastUploadResult
        self.lastPullTime = lastPullTime
        self.lastPullResult = lastPullResult
        self.cleanupPolicy = cleanupPolicy
        self.lastCleanupTime = lastCleanupTime
        self.lastCleanupResult = lastCleanupResult
    }
}

public struct ICloudCleanupReport: Equatable, Sendable {
    public let policy: ICloudCleanupPolicy
    public let deletedKVSCount: Int
    public let deletedCloudKitCount: Int
    public let errorDescription: String?

    public var totalDeletedCount: Int {
        deletedKVSCount + deletedCloudKitCount
    }

    public init(
        policy: ICloudCleanupPolicy,
        deletedKVSCount: Int,
        deletedCloudKitCount: Int,
        errorDescription: String? = nil
    ) {
        self.policy = policy
        self.deletedKVSCount = deletedKVSCount
        self.deletedCloudKitCount = deletedCloudKitCount
        self.errorDescription = errorDescription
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
    private static let cloudKitDeleteBatchSize = 200
    private static let autoCleanupInterval: TimeInterval = 15 * 60
    private static let sendsBeforeAutoCleanup = 10
    private static let maxZoneChangePages = 50
    private static let accountRecheckInterval: TimeInterval = 30
    private static let circuitCooldownInterval: TimeInterval = 5 * 60
    private static let zoneChangeTokenKeyPrefix = "clipnest.cloudkit.zone_token.v1."
    private static let customZoneID = CKRecordZone.ID(zoneName: "ClipNestSyncZone", ownerName: CKCurrentUserDefaultName)

    private let containerIdentifier: String
    private let recordType = "ClipEnvelope"
    private let kvs: NSUbiquitousKeyValueStore
    private let changeTokenDefaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var isStarted = false
    private var cloudKitAvailable = false
    private var lastAccountCheckTime: Date?
    private var cloudKitCircuitOpenedAt: Date?
    private var customZoneEnsured = false
    private var seenMessageIDs: Set<UUID> = []
    private var kvsObserver: NSObjectProtocol?
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?
    private var inFlightPullTask: Task<ICloudPullReport, Error>?
    private var kvsMetadataIndex: [String: (sentAt: Date, size: Int)] = [:]
    private var pendingBackgroundSaveTasks: [UUID: Task<Void, Never>] = [:]

    private var cleanupPolicy: ICloudCleanupPolicy
    private var lastCleanupTime: Date?
    private var lastCleanupResult: String
    private var lastCloudKitAutoCleanupAttempt: Date?
    private var sendsSinceLastCleanup = 0
    private var isCleanupRunning = false
    private var autoCleanupTask: Task<Void, Never>?
    private var onCleanupPolicySynced: (@Sendable (ICloudCleanupPolicy) async -> Void)?
    private var onRelayURLSynced: (@Sendable (String) async -> Void)?

    private var accountStatusText = "未启动"
    private var lastUploadTime: Date?
    private var lastUploadResult = "尚未上传"
    private var lastPullTime: Date?
    private var lastPullResult = "尚未拉取"

    public init(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        changeTokenDefaults: UserDefaults = .standard
    ) {
        self.containerIdentifier = containerIdentifier
        self.kvs = keyValueStore
        self.changeTokenDefaults = changeTokenDefaults
        self.cleanupPolicy = cleanupPolicy
        self.lastCleanupResult = cleanupPolicy.isEnabled ? "等待执行" : "已关闭"
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public static func clearStoredChangeToken(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        defaults: UserDefaults = .standard
    ) {
        defaults.removeObject(forKey: Self.zoneChangeTokenKey(for: containerIdentifier))
    }

    public func resetChangeToken() {
        clearChangeToken()
        seenMessageIDs.removeAll()
    }

    public func isAvailable() async -> Bool {
        isStarted
    }

    public func currentCleanupPolicy() async -> ICloudCleanupPolicy {
        cleanupPolicy
    }

    public func setOnCleanupPolicySynced(_ handler: (@Sendable (ICloudCleanupPolicy) async -> Void)?) {
        onCleanupPolicySynced = handler
    }

    public func setOnRelayURLSynced(_ handler: (@Sendable (String) async -> Void)?) {
        onRelayURLSynced = handler
    }

    /// Reconciles local and iCloud KVS cleanup configuration. If a newer remote configuration is found,
    /// updates this transport, persists it locally, and notifies `onCleanupPolicySynced`.
    @discardableResult
    public func syncCleanupPolicyFromICloud() async -> ICloudCleanupPolicy? {
        guard let syncedPolicy = ICloudCleanupPolicy.reconcileWithICloudKVS(keyValueStore: kvs) else {
            return nil
        }
        if syncedPolicy != cleanupPolicy {
            await updateCleanupPolicy(syncedPolicy, triggerImmediateCleanup: false)
        }
        await onCleanupPolicySynced?(syncedPolicy)
        return syncedPolicy
    }

    /// Reconciles local and iCloud KVS Relay URL configuration. If a newer valid remote URL is found,
    /// persists it locally and notifies `onRelayURLSynced`.
    @discardableResult
    public func syncRelayURLFromICloud() async -> String? {
        guard let syncedURL = ICloudRelayURLSync.reconcileWithICloudKVS(keyValueStore: kvs) else {
            return nil
        }
        await onRelayURLSynced?(syncedURL)
        return syncedURL
    }

    public func updateCleanupPolicy(
        _ policy: ICloudCleanupPolicy,
        triggerImmediateCleanup: Bool = false
    ) async {
        cleanupPolicy = policy
        lastCloudKitAutoCleanupAttempt = nil
        sendsSinceLastCleanup = 0
        if !policy.isEnabled {
            autoCleanupTask?.cancel()
            autoCleanupTask = nil
            lastCleanupResult = "已关闭"
            return
        }
        lastCleanupResult = "等待执行"
        let deletedKVS = pruneKVSKeys(now: Date(), policy: policy)
        if deletedKVS > 0 {
            _ = kvs.synchronize()
        }
        guard isStarted else { return }
        if triggerImmediateCleanup {
            _ = await runCleanupNow()
        } else {
            scheduleAutoCleanupIfNeeded(force: true)
        }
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
            lastPullResult: lastPullResult,
            cleanupPolicy: cleanupPolicy,
            lastCleanupTime: lastCleanupTime,
            lastCleanupResult: lastCleanupResult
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

        await refreshAccountStatusIfNeeded(force: true, kvsSynced: kvsSynced, hasUbiquityToken: hasUbiquityToken)

        guard cloudKitAvailable || hasUbiquityToken || kvsSynced else {
            isStarted = false
            throw SyncTransportError.notConnected
        }

        isStarted = true
        iCloudLogger.info("iCloud transport started: \(self.accountStatusText, privacy: .public)")

        _ = await syncCleanupPolicyFromICloud()
        _ = await syncRelayURLFromICloud()
        await ingestKVSEnvelopes(emitAll: false)
        scheduleAutoCleanupIfNeeded(force: false)
    }

    public func stop() async {
        isStarted = false
        cloudKitAvailable = false
        lastAccountCheckTime = nil
        cloudKitCircuitOpenedAt = nil
        accountStatusText = "已关闭"
        inFlightPullTask?.cancel()
        inFlightPullTask = nil
        for saveTask in pendingBackgroundSaveTasks.values {
            saveTask.cancel()
        }
        pendingBackgroundSaveTasks.removeAll()
        kvsMetadataIndex.removeAll()
        autoCleanupTask?.cancel()
        autoCleanupTask = nil
        if let observer = kvsObserver {
            NotificationCenter.default.removeObserver(observer)
            kvsObserver = nil
        }
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    /// Computes which KVS keys should be removed given both Apple's hard KVS safety budget
    /// (max 14 keys / 780 KiB) and the user's optional `ICloudCleanupPolicy`.
    internal static func keysToPruneFromKVS(
        entries: [(key: String, sentAt: Date, size: Int)],
        policy: ICloudCleanupPolicy,
        now: Date = Date()
    ) -> [String] {
        var keysToDelete: [String] = []
        var surviving: [(key: String, sentAt: Date, size: Int)] = []

        if let cutoff = policy.cutoffDate(relativeTo: now) {
            for entry in entries {
                if entry.sentAt < cutoff {
                    keysToDelete.append(entry.key)
                } else {
                    surviving.append(entry)
                }
            }
        } else {
            surviving = entries
        }

        surviving.sort { $0.sentAt > $1.sentAt }

        let effectiveMaxCount: Int = switch policy.mode {
        case .byCount:
            min(maxKVSEnvelopes, policy.maxCount)
        case .off, .byDays:
            maxKVSEnvelopes
        }

        var totalBytes = 0
        for (index, entry) in surviving.enumerated() {
            let overCount = index >= effectiveMaxCount
            let overBytes = index > 0 && (totalBytes + entry.size > maxTotalKVSBytes)
            if overCount || overBytes {
                keysToDelete.append(entry.key)
            } else {
                totalBytes += entry.size
            }
        }
        return keysToDelete
    }

    /// Lightweight static push for App Intents / Widgets when the main app is not running.
    @discardableResult
    public static func publishEnvelopeToKVS(
        _ envelope: SyncEnvelope,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        now: Date = Date()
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
        let keysToDelete = keysToPruneFromKVS(entries: entries, policy: cleanupPolicy, now: now)
        for obsoleteKey in keysToDelete {
            keyValueStore.removeObject(forKey: obsoleteKey)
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
            kvsMetadataIndex[key] = (sentAt: envelope.sentAt, size: encoded.count)
            _ = pruneKVSKeys(now: Date(), policy: cleanupPolicy)
            let synced = kvs.synchronize()
            kvsDelivered = synced
            kvsPart = synced ? "KVS 成功(\(Self.formatBytes(encoded.count)))" : "KVS 未同步"
        } else {
            kvsPart = "KVS 跳过(超 \(Self.maxSingleEnvelopeBytes / 1024)KB)"
        }

        // Fast path: once KVS accepts the envelope (<1ms), archive to CloudKit in the background.
        if kvsDelivered {
            lastUploadTime = Date()
            lastUploadResult = "\(kvsPart) · CK 后台归档中"
            let msgID = envelope.messageID
            let kvsSummary = kvsPart
            pendingBackgroundSaveTasks[msgID]?.cancel()
            pendingBackgroundSaveTasks[msgID] = Task { [weak self] in
                guard let self else { return }
                await self.archiveEnvelopeToCloudKitInBackground(envelope, kvsPart: kvsSummary)
                await self.clearBackgroundSaveTask(id: msgID)
            }
            return
        }

        let (ckDelivered, ckPart) = await saveEnvelopeToCloudKitWithRecovery(envelope)
        recordUploadOutcome(kvsPart: kvsPart, kvsDelivered: kvsDelivered, ckDelivered: ckDelivered, ckPart: ckPart)
        guard kvsDelivered || ckDelivered else { throw SyncTransportError.sendFailed(lastUploadResult) }
    }

    private func clearBackgroundSaveTask(id: UUID) {
        pendingBackgroundSaveTasks.removeValue(forKey: id)
    }

    private func archiveEnvelopeToCloudKitInBackground(_ envelope: SyncEnvelope, kvsPart: String) async {
        guard isStarted, !Task.isCancelled else { return }
        let (ckDelivered, ckPart) = await saveEnvelopeToCloudKitWithRecovery(envelope)
        guard isStarted else { return }
        recordUploadOutcome(kvsPart: kvsPart, kvsDelivered: true, ckDelivered: ckDelivered, ckPart: ckPart)
    }

    private func recordUploadOutcome(kvsPart: String, kvsDelivered: Bool, ckDelivered: Bool, ckPart: String?) {
        lastUploadTime = Date()
        if let ckPart, !kvsDelivered || !isCloudKitCircuitCurrentlyOpen(forceRetry: false) {
            lastUploadResult = "\(kvsPart) · \(ckPart)"
        } else {
            lastUploadResult = kvsPart
        }
        iCloudLogger.info("iCloud send result: \(self.lastUploadResult, privacy: .public)")
        if ckDelivered {
            sendsSinceLastCleanup += 1
            scheduleAutoCleanupIfNeeded(force: false)
        }
    }

    private func saveEnvelopeToCloudKitWithRecovery(_ envelope: SyncEnvelope) async -> (delivered: Bool, statusPart: String?) {
        if !cloudKitAvailable {
            await refreshAccountStatusIfNeeded(force: false)
        }
        guard cloudKitAvailable else { return (false, "CK 未就绪") }
        guard !isCloudKitCircuitCurrentlyOpen(forceRetry: false) else { return (false, nil) }
        do {
            try await saveToCloudKitCustomZone(envelope, userInitiated: true)
            cloudKitCircuitOpenedAt = nil
            return (true, "CK 成功")
        } catch where Self.isZoneNotFound(error) {
            customZoneEnsured = false
            clearChangeToken()
            do {
                try await saveToCloudKitCustomZone(envelope, userInitiated: true)
                cloudKitCircuitOpenedAt = nil
                return (true, "CK 成功")
            } catch {
                iCloudLogger.warning("CloudKit retry save failed: \(error.localizedDescription, privacy: .public)")
                return (false, "CK 失败(\(Self.shortError(error)))")
            }
        } catch where Self.isServerRejected(error) {
            cloudKitCircuitOpenedAt = Date()
            iCloudLogger.warning("CloudKit save rejected: \(error.localizedDescription, privacy: .public)")
            return (false, "仅 KVS（CK 容器暂不可用）")
        } catch {
            iCloudLogger.warning("CloudKit save failed: \(error.localizedDescription, privacy: .public)")
            return (false, "CK 失败(\(Self.shortError(error)))")
        }
    }

    /// Actively pulls recent envelopes from iCloud KVS and CloudKit Custom Zone, returning full diagnostics.
    /// Concurrent pull requests are coalesced so periodic polling and user-triggered pulls never stampede CloudKit.
    public func pullRecentWithReport(limit: Int = 20, userInitiated: Bool = false) async throws -> ICloudPullReport {
        guard isStarted else {
            lastPullTime = Date()
            lastPullResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }

        if let existing = inFlightPullTask {
            return try await existing.value
        }

        let task = Task<ICloudPullReport, Error> { [weak self] in
            guard let self else { throw SyncTransportError.notConnected }
            return try await self.performPullRecentWithReport(limit: limit, userInitiated: userInitiated)
        }
        inFlightPullTask = task
        defer { inFlightPullTask = nil }
        return try await task.value
    }

    private func performPullRecentWithReport(limit: Int, userInitiated: Bool) async throws -> ICloudPullReport {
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

        if !cloudKitAvailable {
            await refreshAccountStatusIfNeeded(force: userInitiated, kvsSynced: kvsSyncOK)
        }

        var ckCount = 0
        var ckUsedIncremental = false
        var ckErrorText: String?
        let circuitOpen = isCloudKitCircuitCurrentlyOpen(forceRetry: userInitiated)
        if cloudKitAvailable && !circuitOpen {
            do {
                let outcome = try await fetchFromCloudKitCustomZone(limit: limit, userInitiated: userInitiated)
                cloudKitCircuitOpenedAt = nil
                ckCount = outcome.envelopes.count
                ckUsedIncremental = outcome.wasIncremental
                for env in outcome.envelopes {
                    byID[env.messageID] = env
                }
            } catch {
                if Self.isServerRejected(error) {
                    cloudKitCircuitOpenedAt = Date()
                    ckErrorText = Self.shortError(error)
                } else {
                    ckErrorText = Self.shortError(error)
                }
                iCloudLogger.warning("CloudKit custom-zone fetch failed: \(error.localizedDescription, privacy: .public)")
            }
        } else if !cloudKitAvailable {
            ckErrorText = accountStatusText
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
            ckDesc = ckUsedIncremental ? " · CK 增量 \(ckCount) 条" : " · CK \(ckCount) 条"
        } else if cloudKitAvailable && !isCloudKitCircuitCurrentlyOpen(forceRetry: false) {
            ckDesc = ckUsedIncremental ? " · CK 增量已最新" : " · CK 0 条"
        } else {
            ckDesc = ""
        }
        lastPullTime = Date()
        lastPullResult = "KVS \(kvsEnvelopes.count) 条(\(kvsSyncOK ? "sync✓" : "sync✗"))\(ckDesc)"
        iCloudLogger.info("iCloud pull result: \(self.lastPullResult, privacy: .public)")

        _ = await syncCleanupPolicyFromICloud()
        _ = await syncRelayURLFromICloud()
        scheduleAutoCleanupIfNeeded(force: false)

        return ICloudPullReport(
            envelopes: result,
            kvsCount: kvsEnvelopes.count,
            cloudKitCount: ckCount,
            kvsSyncOK: kvsSyncOK,
            cloudKitError: ckErrorText
        )
    }

    /// Runs cleanup immediately according to the active `cleanupPolicy`, pruning both iCloud KVS
    /// and the CloudKit private custom zone (`ClipNestSyncZone`).
    @discardableResult
    public func runCleanupNow(now: Date = Date()) async -> ICloudCleanupReport {
        let activePolicy = cleanupPolicy
        guard activePolicy.isEnabled else {
            lastCleanupResult = "已关闭"
            return ICloudCleanupReport(policy: activePolicy, deletedKVSCount: 0, deletedCloudKitCount: 0)
        }
        guard !isCleanupRunning else {
            return ICloudCleanupReport(policy: activePolicy, deletedKVSCount: 0, deletedCloudKitCount: 0)
        }

        isCleanupRunning = true
        defer { isCleanupRunning = false }

        lastCloudKitAutoCleanupAttempt = now
        sendsSinceLastCleanup = 0

        let deletedKVS = pruneKVSKeys(now: now, policy: activePolicy)
        if deletedKVS > 0 {
            _ = kvs.synchronize()
        }

        var deletedCK = 0
        var ckErrorText: String?
        if isStarted && cloudKitAvailable && !isCloudKitCircuitCurrentlyOpen(forceRetry: false) {
            do {
                let container = CKContainer(identifier: containerIdentifier)
                let database = container.privateCloudDatabase
                try await ensureCustomZone(in: database, userInitiated: false)
                let records = try await fetchCloudKitRecordTimestamps(in: database, userInitiated: false)
                let toDelete = activePolicy.recordIDsToDelete(from: records, now: now)
                if !toDelete.isEmpty {
                    deletedCK = try await deleteCloudKitRecords(toDelete, in: database)
                }
            } catch {
                if Self.isServerRejected(error) {
                    cloudKitCircuitOpenedAt = Date()
                } else {
                    ckErrorText = Self.shortError(error)
                }
                iCloudLogger.warning("CloudKit cleanup failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        lastCleanupTime = Date()
        if let ckErrorText {
            if deletedKVS > 0 {
                lastCleanupResult = "KVS 清理 \(deletedKVS) 条 · CK 失败(\(ckErrorText))"
            } else {
                lastCleanupResult = "CK 清理失败(\(ckErrorText))"
            }
        } else if deletedCK > 0 && deletedKVS > 0 {
            lastCleanupResult = "已清理 CK \(deletedCK) 条 · KVS \(deletedKVS) 条"
        } else if deletedCK > 0 {
            lastCleanupResult = "已清理 CK \(deletedCK) 条"
        } else if deletedKVS > 0 {
            lastCleanupResult = "已清理 KVS \(deletedKVS) 条"
        } else {
            lastCleanupResult = "无需清理（\(activePolicy.summaryText)）"
        }
        iCloudLogger.info("iCloud cleanup result: \(self.lastCleanupResult, privacy: .public)")

        return ICloudCleanupReport(
            policy: activePolicy,
            deletedKVSCount: deletedKVS,
            deletedCloudKitCount: deletedCK,
            errorDescription: ckErrorText
        )
    }

    /// Convenience wrapper returning only envelopes.
    @discardableResult
    public func pullRecent(limit: Int = 20, userInitiated: Bool = false) async throws -> [SyncEnvelope] {
        try await pullRecentWithReport(limit: limit, userInitiated: userInitiated).envelopes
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
        kvsMetadataIndex.removeAll(keepingCapacity: true)
        _ = await syncCleanupPolicyFromICloud()
        _ = await syncRelayURLFromICloud()
        await ingestKVSEnvelopes(emitAll: false)
    }

    private func ingestKVSEnvelopes(emitAll: Bool) async {
        guard isStarted else { return }
        let envelopes = readAllKVSEnvelopes(skipSeen: !emitAll).sorted { $0.sentAt < $1.sentAt }
        for env in envelopes {
            if emitAll || seenMessageIDs.insert(env.messageID).inserted {
                continuation?.yield(env)
            }
        }
    }

    private func readAllKVSEnvelopes(skipSeen: Bool = false) -> [SyncEnvelope] {
        var envelopes: [SyncEnvelope] = []
        for (key, value) in kvs.dictionaryRepresentation where key.hasPrefix(Self.kvsKeyPrefix) {
            if skipSeen,
               let id = UUID(uuidString: String(key.dropFirst(Self.kvsKeyPrefix.count))),
               seenMessageIDs.contains(id) {
                continue
            }
            guard let data = value as? Data,
                  let env = try? decoder.decode(SyncEnvelope.self, from: data) else { continue }
            kvsMetadataIndex[key] = (sentAt: env.sentAt, size: data.count)
            envelopes.append(env)
        }
        return envelopes
    }

    @discardableResult
    private func pruneKVSKeys(now: Date = Date(), policy: ICloudCleanupPolicy) -> Int {
        let dict = kvs.dictionaryRepresentation
        var entries: [(key: String, sentAt: Date, size: Int)] = []
        entries.reserveCapacity(dict.count)
        var presentKeys: Set<String> = []
        var removedCount = 0
        for (key, value) in dict where key.hasPrefix(Self.kvsKeyPrefix) {
            guard let data = value as? Data else {
                kvs.removeObject(forKey: key)
                kvsMetadataIndex.removeValue(forKey: key)
                removedCount += 1
                continue
            }
            presentKeys.insert(key)
            if let cached = kvsMetadataIndex[key], cached.size == data.count {
                entries.append((key: key, sentAt: cached.sentAt, size: cached.size))
            } else {
                let sentAt = (try? decoder.decode(SyncEnvelope.self, from: data))?.sentAt ?? .distantPast
                kvsMetadataIndex[key] = (sentAt: sentAt, size: data.count)
                entries.append((key: key, sentAt: sentAt, size: data.count))
            }
        }
        for staleKey in kvsMetadataIndex.keys where !presentKeys.contains(staleKey) {
            kvsMetadataIndex.removeValue(forKey: staleKey)
        }
        let keysToDelete = Self.keysToPruneFromKVS(entries: entries, policy: policy, now: now)
        for key in keysToDelete {
            kvs.removeObject(forKey: key)
            kvsMetadataIndex.removeValue(forKey: key)
            removedCount += 1
        }
        return removedCount
    }

    private func scheduleAutoCleanupIfNeeded(force: Bool) {
        guard isStarted, cleanupPolicy.isEnabled, !isCleanupRunning else { return }
        let now = Date()
        let intervalElapsed = lastCloudKitAutoCleanupAttempt.map {
            now.timeIntervalSince($0) >= Self.autoCleanupInterval
        } ?? true
        let sendThresholdReached = sendsSinceLastCleanup >= Self.sendsBeforeAutoCleanup
        guard force || intervalElapsed || sendThresholdReached else { return }

        lastCloudKitAutoCleanupAttempt = now
        autoCleanupTask?.cancel()
        autoCleanupTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.runCleanupNow(now: now)
        }
    }

    // MARK: - Account Status, Circuit Breaker & Change Token Persistence

    private func refreshAccountStatusIfNeeded(
        force: Bool,
        kvsSynced: Bool? = nil,
        hasUbiquityToken: Bool? = nil
    ) async {
        let now = Date()
        if !force {
            if cloudKitAvailable { return }
            if let lastCheck = lastAccountCheckTime,
               now.timeIntervalSince(lastCheck) < Self.accountRecheckInterval {
                return
            }
        }
        lastAccountCheckTime = now

        let effectiveKVSSynced = kvsSynced ?? kvs.synchronize()
        let effectiveToken = hasUbiquityToken ?? (FileManager.default.ubiquityIdentityToken != nil)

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
        accountStatusText = "\(ckStatusLabel) · KVS \(effectiveKVSSynced ? "就绪" : "未同步") · Token \(effectiveToken ? "有" : "无")"
    }

    private func isCloudKitCircuitCurrentlyOpen(forceRetry: Bool, now: Date = Date()) -> Bool {
        if forceRetry {
            cloudKitCircuitOpenedAt = nil
            return false
        }
        let open = Self.isCircuitOpen(
            openedAt: cloudKitCircuitOpenedAt,
            now: now,
            cooldown: Self.circuitCooldownInterval,
            forceRetry: false
        )
        if !open && cloudKitCircuitOpenedAt != nil {
            cloudKitCircuitOpenedAt = nil
        }
        return open
    }

    internal static func isCircuitOpen(
        openedAt: Date?,
        now: Date = Date(),
        cooldown: TimeInterval = CloudKitTransport.circuitCooldownInterval,
        forceRetry: Bool = false
    ) -> Bool {
        guard !forceRetry, let openedAt else { return false }
        return now.timeIntervalSince(openedAt) < cooldown
    }

    internal static func selectLatestRecordIDs(
        from timestamps: [(id: CKRecord.ID, sentAt: Date)],
        limit: Int
    ) -> [CKRecord.ID] {
        guard limit > 0 else { return [] }
        return timestamps
            .sorted { $0.sentAt > $1.sentAt }
            .prefix(limit)
            .map(\.id)
    }

    private static func zoneChangeTokenKey(for containerIdentifier: String) -> String {
        "\(zoneChangeTokenKeyPrefix)\(containerIdentifier).\(customZoneID.zoneName)"
    }

    private func loadChangeToken() -> CKServerChangeToken? {
        let key = Self.zoneChangeTokenKey(for: containerIdentifier)
        guard let data = changeTokenDefaults.data(forKey: key) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveChangeToken(_ token: CKServerChangeToken?) {
        let key = Self.zoneChangeTokenKey(for: containerIdentifier)
        guard let token else {
            changeTokenDefaults.removeObject(forKey: key)
            return
        }
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
            changeTokenDefaults.set(data, forKey: key)
        }
    }

    private func clearChangeToken() {
        changeTokenDefaults.removeObject(forKey: Self.zoneChangeTokenKey(for: containerIdentifier))
    }

    // MARK: - Private CloudKit Custom Zone Helpers (High-Priority Operations + Incremental Sync)

    private struct ZoneFetchResult {
        let envelopes: [SyncEnvelope]
        let wasIncremental: Bool
    }

    private static func makeOperationConfig(userInitiated: Bool) -> CKOperation.Configuration {
        let config = CKOperation.Configuration()
        config.qualityOfService = userInitiated ? .userInitiated : .utility
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = userInitiated ? 15 : 25
        config.timeoutIntervalForResource = userInitiated ? 30 : 45
        return config
    }

    private func ensureCustomZone(in database: CKDatabase, userInitiated: Bool) async throws {
        guard !customZoneEnsured else { return }
        let zone = CKRecordZone(zoneID: Self.customZoneID)
        let result = try await database.configuredWith(configuration: Self.makeOperationConfig(userInitiated: userInitiated)) { db in
            try await db.modifyRecordZones(saving: [zone], deleting: [])
        }
        if case .failure(let error) = result.saveResults[Self.customZoneID] {
            throw error
        }
        customZoneEnsured = true
    }

    private func saveToCloudKitCustomZone(_ envelope: SyncEnvelope, userInitiated: Bool) async throws {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        try await ensureCustomZone(in: database, userInitiated: userInitiated)

        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: Self.customZoneID)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["version"] = envelope.version as CKRecordValue
        record["roomID"] = envelope.roomID as CKRecordValue
        record["senderDeviceID"] = envelope.senderDeviceID as CKRecordValue
        record["sentAt"] = envelope.sentAt as CKRecordValue
        record["ciphertext"] = envelope.ciphertext as CKRecordValue

        let result = try await database.configuredWith(configuration: Self.makeOperationConfig(userInitiated: userInitiated)) { db in
            try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys, atomically: false)
        }
        if case .failure(let error) = result.saveResults[recordID] {
            throw error
        }
    }

    private func fetchZoneChanges(
        in database: CKDatabase,
        since previousToken: CKServerChangeToken?,
        desiredKeys: [CKRecord.FieldKey]?,
        userInitiated: Bool
    ) async throws -> (records: [CKRecord], deletedIDs: [CKRecord.ID], token: CKServerChangeToken?) {
        try await database.configuredWith(configuration: Self.makeOperationConfig(userInitiated: userInitiated)) { db in
            var records: [CKRecord] = []
            var deletedIDs: [CKRecord.ID] = []
            var cursor = previousToken
            var pages = 0
            while pages < Self.maxZoneChangePages {
                pages += 1
                let page = try await db.recordZoneChanges(
                    inZoneWith: Self.customZoneID,
                    since: cursor,
                    desiredKeys: desiredKeys,
                    resultsLimit: 200
                )
                for outcome in page.modificationResultsByID.values {
                    if case .success(let mod) = outcome { records.append(mod.record) }
                }
                deletedIDs.append(contentsOf: page.deletions.map(\.recordID))
                cursor = page.changeToken
                if !page.moreComing { break }
            }
            return (records, deletedIDs, cursor)
        }
    }

    private func fetchFromCloudKitCustomZone(limit: Int, userInitiated: Bool) async throws -> ZoneFetchResult {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        try await ensureCustomZone(in: database, userInitiated: userInitiated)

        if let savedToken = loadChangeToken() {
            do {
                let delta = try await fetchZoneChanges(in: database, since: savedToken, desiredKeys: nil, userInitiated: userInitiated)
                if let nextToken = delta.token { saveChangeToken(nextToken) }
                let envelopes = decodeEnvelopes(from: delta.records, deleting: delta.deletedIDs)
                return ZoneFetchResult(envelopes: Array(envelopes.sorted { $0.sentAt > $1.sentAt }.prefix(limit)), wasIncremental: true)
            } catch where Self.isChangeTokenExpired(error) {
                iCloudLogger.info("CloudKit change token expired; falling back to lightweight bootstrap fetch")
                clearChangeToken()
            } catch where Self.isZoneNotFound(error) {
                customZoneEnsured = false
                clearChangeToken()
                try await ensureCustomZone(in: database, userInitiated: userInitiated)
                return ZoneFetchResult(envelopes: [], wasIncremental: false)
            }
        }

        // Cold-start 2-stage bootstrap: fetch lightweight `sentAt` metadata first, then full records for newest `limit`.
        do {
            let (timestamps, nextToken) = try await fetchCloudKitRecordTimestampsWithToken(in: database, userInitiated: userInitiated)
            let targetIDs = Self.selectLatestRecordIDs(from: timestamps, limit: limit)
            let fullRecords: [CKRecord] = targetIDs.isEmpty ? [] : try await database.configuredWith(
                configuration: Self.makeOperationConfig(userInitiated: userInitiated)
            ) { db in
                let results = try await db.records(for: targetIDs)
                return results.values.compactMap { if case .success(let r) = $0 { return r } else { return nil } }
            }
            if let nextToken { saveChangeToken(nextToken) }
            let envelopes = decodeEnvelopes(from: fullRecords, deleting: [])
            return ZoneFetchResult(envelopes: Array(envelopes.sorted { $0.sentAt > $1.sentAt }.prefix(limit)), wasIncremental: false)
        } catch where Self.isZoneNotFound(error) {
            customZoneEnsured = false
            clearChangeToken()
            try await ensureCustomZone(in: database, userInitiated: userInitiated)
            return ZoneFetchResult(envelopes: [], wasIncremental: false)
        }
    }

    private func decodeEnvelopes(from records: [CKRecord], deleting deletedIDs: [CKRecord.ID]) -> [SyncEnvelope] {
        var byID: [CKRecord.ID: SyncEnvelope] = [:]
        for record in records where record.recordType == recordType {
            guard let version = record["version"] as? Int,
                  let roomID = record["roomID"] as? String,
                  let senderDeviceID = record["senderDeviceID"] as? String,
                  let sentAt = record["sentAt"] as? Date,
                  let ciphertext = record["ciphertext"] as? Data,
                  let messageID = UUID(uuidString: record.recordID.recordName) else { continue }
            byID[record.recordID] = SyncEnvelope(
                version: version,
                messageID: messageID,
                roomID: roomID,
                senderDeviceID: senderDeviceID,
                sentAt: sentAt,
                ciphertext: ciphertext
            )
        }
        for deletedID in deletedIDs { byID.removeValue(forKey: deletedID) }
        return Array(byID.values)
    }

    private func fetchCloudKitRecordTimestamps(
        in database: CKDatabase,
        userInitiated: Bool
    ) async throws -> [(id: CKRecord.ID, sentAt: Date)] {
        try await fetchCloudKitRecordTimestampsWithToken(in: database, userInitiated: userInitiated).timestamps
    }

    private func fetchCloudKitRecordTimestampsWithToken(
        in database: CKDatabase,
        userInitiated: Bool
    ) async throws -> (timestamps: [(id: CKRecord.ID, sentAt: Date)], token: CKServerChangeToken?) {
        let changes = try await fetchZoneChanges(in: database, since: nil, desiredKeys: ["sentAt"], userInitiated: userInitiated)
        var byID: [CKRecord.ID: Date] = [:]
        for record in changes.records where record.recordType == recordType {
            byID[record.recordID] = (record["sentAt"] as? Date) ?? record.creationDate ?? .distantPast
        }
        for deletedID in changes.deletedIDs { byID.removeValue(forKey: deletedID) }
        return (byID.map { (id: $0.key, sentAt: $0.value) }, changes.token)
    }

    private func deleteCloudKitRecords(_ recordIDs: [CKRecord.ID], in database: CKDatabase) async throws -> Int {
        guard !recordIDs.isEmpty else { return 0 }
        var deletedTotal = 0
        var offset = 0
        while offset < recordIDs.count {
            let end = min(offset + Self.cloudKitDeleteBatchSize, recordIDs.count)
            let batch = Array(recordIDs[offset..<end])
            let result = try await database.modifyRecords(saving: [], deleting: batch, savePolicy: .ifServerRecordUnchanged, atomically: false)
            for outcome in result.deleteResults.values {
                switch outcome {
                case .success: deletedTotal += 1
                case .failure(let error):
                    if (error as? CKError)?.code != .unknownItem {
                        iCloudLogger.warning("CloudKit delete failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            offset = end
        }
        return deletedTotal
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }

    private static func isServerRejected(_ error: Error) -> Bool {
        (error as? CKError)?.code == .serverRejectedRequest
    }

    private static func isChangeTokenExpired(_ error: Error) -> Bool {
        (error as? CKError)?.code == .changeTokenExpired
    }

    private static func isZoneNotFound(_ error: Error) -> Bool {
        guard let code = (error as? CKError)?.code else { return false }
        return code == .zoneNotFound || code == .userDeletedZone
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
