import CloudKit
import Foundation
#if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import ImageIO
import UniformTypeIdentifiers
#endif
import OSLog

private let iCloudLogger = Logger(subsystem: "app.fawen.clipnest", category: "icloud-sync")

public enum KVSPublishResult: Equatable, Sendable {
    case delivered(encodedBytes: Int), payloadTooLarge(encodedBytes: Int, limit: Int), encodingFailed, synchronizeFailed(encodedBytes: Int)
    public var isDelivered: Bool { if case .delivered = self { return true }; return false }
}

public struct ICloudDiagnostics: Equatable, Sendable {
    public let accountStatus: String, kvsKeyCount: Int, cloudKitAvailable: Bool
    public let lastUploadTime: Date?, lastUploadResult: String
    public let lastPullTime: Date?, lastPullResult: String
    public let cleanupPolicy: ICloudCleanupPolicy, lastCleanupTime: Date?, lastCleanupResult: String

    public init(
        accountStatus: String = "未启动", kvsKeyCount: Int = 0, cloudKitAvailable: Bool = false,
        lastUploadTime: Date? = nil, lastUploadResult: String = "尚未上传",
        lastPullTime: Date? = nil, lastPullResult: String = "尚未拉取",
        cleanupPolicy: ICloudCleanupPolicy = .disabled, lastCleanupTime: Date? = nil, lastCleanupResult: String = "未执行"
    ) {
        self.accountStatus = accountStatus; self.kvsKeyCount = kvsKeyCount; self.cloudKitAvailable = cloudKitAvailable
        self.lastUploadTime = lastUploadTime; self.lastUploadResult = lastUploadResult
        self.lastPullTime = lastPullTime; self.lastPullResult = lastPullResult
        self.cleanupPolicy = cleanupPolicy; self.lastCleanupTime = lastCleanupTime; self.lastCleanupResult = lastCleanupResult
    }
}

public struct ICloudCleanupReport: Equatable, Sendable {
    public let policy: ICloudCleanupPolicy, deletedKVSCount: Int, deletedCloudKitCount: Int, errorDescription: String?
    public var totalDeletedCount: Int { deletedKVSCount + deletedCloudKitCount }
    public init(policy: ICloudCleanupPolicy, deletedKVSCount: Int, deletedCloudKitCount: Int, errorDescription: String? = nil) {
        self.policy = policy; self.deletedKVSCount = deletedKVSCount
        self.deletedCloudKitCount = deletedCloudKitCount; self.errorDescription = errorDescription
    }
}

public struct ICloudPullReport: Sendable {
    public let envelopes: [SyncEnvelope], kvsCount: Int, newKVSCount: Int, cloudKitCount: Int, kvsSyncOK: Bool, cloudKitError: String?
    public init(envelopes: [SyncEnvelope], kvsCount: Int, newKVSCount: Int = 0, cloudKitCount: Int, kvsSyncOK: Bool, cloudKitError: String?) {
        self.envelopes = envelopes; self.kvsCount = kvsCount; self.newKVSCount = newKVSCount
        self.cloudKitCount = cloudKitCount; self.kvsSyncOK = kvsSyncOK; self.cloudKitError = cloudKitError
    }
}

private final class SyncEngineDelegateBridge: CKSyncEngineDelegate, @unchecked Sendable {
    private weak var transport: CloudKitTransport?
    init(transport: CloudKitTransport) { self.transport = transport }
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async { await transport?.handleSyncEngineEvent(event, syncEngine: syncEngine) }
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await transport?.nextRecordZoneChangeBatch(context, syncEngine: syncEngine)
    }
}

/// Apple iCloud hybrid sync transport combining zero-schema iCloud KVS + CloudKit private custom zone (`CKSyncEngine`).
public actor CloudKitTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .cloudKit
    private struct EnvelopeDate: Decodable { let sentAt: Date }

    private static let kvsKeyPrefix = "clipnest.env.v1."
    private static let maxKVSEnvelopes = 14
    public static let maxSingleEnvelopeBytes = 420 * 1024
    public static let maxKVSRawImageBytes = 210 * 1024
    internal static let maxTotalKVSBytes = 680 * 1024
    private static let autoCleanupInterval: TimeInterval = 15 * 60
    private static let sendsBeforeAutoCleanup = 10
    private static let accountRecheckInterval: TimeInterval = 30
    private static let circuitCooldownInterval: TimeInterval = 5 * 60
    private static let legacyZoneChangeTokenKeyPrefix = "clipnest.cloudkit.zone_token.v1."
    private static let syncEngineStateKeyPrefix = "clipnest.cloudkit.sync_engine_state.v1."
    private static let maxCachedEnvelopes = 200
    internal static let inlineCiphertextLimitBytes = 256 * 1024
    internal static let customZoneID = CKRecordZone.ID(zoneName: "ClipNestSyncZone", ownerName: CKCurrentUserDefaultName)
    internal static let recordType = "ClipEnvelope"

    private let containerIdentifier: String
    private let kvs: NSUbiquitousKeyValueStore
    private let changeTokenDefaults: UserDefaults
    private let assetTempDirectory: URL
    private let kvsEnvelopeReader: (@Sendable (Int) -> [SyncEnvelope])?
    private let kvsSynchronizer: (@Sendable () -> Bool)?
    private let kvsPublisher: (@Sendable (SyncEnvelope) -> KVSPublishResult)?
    private let accountStatusProvider: (@Sendable () async throws -> CKAccountStatus)?
    private let testSyncEngineConfigurator: (@Sendable (CKSyncEngine.State.Serialization?) -> Void)?
    private let skipSettingsReconcileForTesting: Bool

    private var isStarted = false, cloudKitAvailable = false, customZoneEnsured = false, testSyncEngineConfigured = false
    private var lastAccountCheckTime: Date?, cloudKitCircuitOpenedAt: Date?, directZoneChangeToken: CKServerChangeToken?
    private var seenMessageIDs: Set<UUID> = [], streamedMessageIDs: Set<UUID> = []
    private var hasIncomingStreamConsumer = false
    private var kvsObserver: NSObjectProtocol?
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?, stream: AsyncStream<SyncEnvelope>?
    private var inFlightPullTask: Task<ICloudPullReport, Error>?
    private var syncEngine: CKSyncEngine?, delegateBridge: SyncEngineDelegateBridge?

    private var pendingOutgoingEnvelopes: [CKRecord.ID: SyncEnvelope] = [:]
    private var serverRecordOverrides: [CKRecord.ID: CKRecord] = [:]
    private var pendingAssetURLs: [CKRecord.ID: URL] = [:]
    private var lastSendErrorByRecordID: [CKRecord.ID: String] = [:]
    private var fetchedEnvelopesByID: [UUID: SyncEnvelope] = [:]
    private var knownRecordTimestamps: [CKRecord.ID: Date] = [:]
    private var hasListedZoneForCleanup = false, isCapturingPull = false
    private var activePullFetchedIDs: Set<UUID> = [], activePullFetchError: String?

    private var cleanupPolicy: ICloudCleanupPolicy
    private var lastCleanupTime: Date?, lastCleanupResult: String, lastCloudKitAutoCleanupAttempt: Date?
    private var sendsSinceLastCleanup = 0, isCleanupRunning = false
    private var autoCleanupTask: Task<Void, Never>?
    private var onCleanupPolicySynced: (@Sendable (ICloudCleanupPolicy) async -> Void)?
    private var onRelayURLSynced: (@Sendable (String) async -> Void)?
    private var accountStatusText = "未启动", lastUploadResult = "尚未上传", lastPullResult = "尚未拉取"
    private var lastUploadTime: Date?, lastPullTime: Date?

    public init(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        changeTokenDefaults: UserDefaults = .standard
    ) {
        self.init(
            containerIdentifier: containerIdentifier, keyValueStore: keyValueStore, cleanupPolicy: cleanupPolicy,
            changeTokenDefaults: changeTokenDefaults, skipSettingsReconcileForTesting: false
        )
    }

    internal init(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        changeTokenDefaults: UserDefaults = .standard,
        kvsEnvelopeReader: (@Sendable (Int) -> [SyncEnvelope])? = nil,
        kvsSynchronizer: (@Sendable () -> Bool)? = nil,
        kvsPublisher: (@Sendable (SyncEnvelope) -> KVSPublishResult)? = nil,
        accountStatusProvider: (@Sendable () async throws -> CKAccountStatus)? = nil,
        testSyncEngineConfigurator: (@Sendable (CKSyncEngine.State.Serialization?) -> Void)? = nil,
        skipSettingsReconcileForTesting: Bool = true
    ) {
        self.containerIdentifier = containerIdentifier; self.kvs = keyValueStore; self.changeTokenDefaults = changeTokenDefaults
        self.cleanupPolicy = cleanupPolicy; self.lastCleanupResult = cleanupPolicy.isEnabled ? "等待执行" : "已关闭"
        self.assetTempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-ck-assets", isDirectory: true)
        self.kvsEnvelopeReader = kvsEnvelopeReader; self.kvsSynchronizer = kvsSynchronizer; self.kvsPublisher = kvsPublisher
        self.accountStatusProvider = accountStatusProvider; self.testSyncEngineConfigurator = testSyncEngineConfigurator
        self.skipSettingsReconcileForTesting = skipSettingsReconcileForTesting
    }

    public static func clearStoredChangeToken(containerIdentifier: String = AppGroupConfig.iCloudContainerID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.syncEngineStateKey(for: containerIdentifier))
        defaults.removeObject(forKey: Self.legacyZoneChangeTokenKey(for: containerIdentifier))
    }

    private func clearZoneCache(includePending: Bool = false) {
        customZoneEnsured = false; directZoneChangeToken = nil
        seenMessageIDs.removeAll(); streamedMessageIDs.removeAll()
        fetchedEnvelopesByID.removeAll(); knownRecordTimestamps.removeAll(); hasListedZoneForCleanup = false
        if includePending {
            pendingOutgoingEnvelopes.removeAll(); serverRecordOverrides.removeAll(); cleanupAllPendingAssets()
        }
    }

    public func resetChangeToken() async {
        Self.clearStoredChangeToken(containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
        clearZoneCache(); serverRecordOverrides.removeAll()
        guard isStarted, cloudKitAvailable else { return }
        await syncEngine?.cancelOperations()
        syncEngine = nil; delegateBridge = nil; testSyncEngineConfigured = false
        if let configurator = testSyncEngineConfigurator { testSyncEngineConfigured = true; configurator(nil) }
        else { configureSyncEngine(stateSerialization: nil) }
    }

    public func isAvailable() async -> Bool { isStarted }
    public func currentCleanupPolicy() async -> ICloudCleanupPolicy { cleanupPolicy }
    public func setOnCleanupPolicySynced(_ handler: (@Sendable (ICloudCleanupPolicy) async -> Void)?) { onCleanupPolicySynced = handler }
    public func setOnRelayURLSynced(_ handler: (@Sendable (String) async -> Void)?) { onRelayURLSynced = handler }

    @discardableResult
    public func syncCleanupPolicyFromICloud() async -> ICloudCleanupPolicy? {
        guard let synced = ICloudCleanupPolicy.reconcileWithICloudKVS(keyValueStore: kvs) else { return nil }
        if synced != cleanupPolicy { await updateCleanupPolicy(synced, triggerImmediateCleanup: false) }
        await onCleanupPolicySynced?(synced)
        return synced
    }

    @discardableResult
    public func syncRelayURLFromICloud() async -> String? {
        guard let synced = ICloudRelayURLSync.reconcileWithICloudKVS(keyValueStore: kvs) else { return nil }
        await onRelayURLSynced?(synced)
        return synced
    }

    public func updateCleanupPolicy(_ policy: ICloudCleanupPolicy, triggerImmediateCleanup: Bool = false) async {
        cleanupPolicy = policy; lastCloudKitAutoCleanupAttempt = nil; sendsSinceLastCleanup = 0
        guard policy.isEnabled else { autoCleanupTask?.cancel(); autoCleanupTask = nil; lastCleanupResult = "已关闭"; return }
        lastCleanupResult = "等待执行"
        guard isStarted else { return }
        if triggerImmediateCleanup { _ = await runCleanupNow() } else { scheduleAutoCleanupIfNeeded(force: true) }
    }

    public func diagnostics() async -> ICloudDiagnostics {
        let kvsCount = kvs.dictionaryRepresentation.keys.reduce(into: 0) { if $1.hasPrefix(Self.kvsKeyPrefix) { $0 += 1 } }
        return ICloudDiagnostics(
            accountStatus: accountStatusText, kvsKeyCount: kvsCount, cloudKitAvailable: cloudKitAvailable,
            lastUploadTime: lastUploadTime, lastUploadResult: lastUploadResult,
            lastPullTime: lastPullTime, lastPullResult: lastPullResult,
            cleanupPolicy: cleanupPolicy, lastCleanupTime: lastCleanupTime, lastCleanupResult: lastCleanupResult
        )
    }

    public func start() async throws {
        ensureStream()
        if kvsObserver == nil {
            kvsObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs, queue: nil
            ) { [weak self] notification in
                let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                let keys = (notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]) ?? []
                Task { await self?.handleKVSSettingsExternalChange(reason: reason, changedKeys: keys) }
            }
        }
        let kvsSynced = synchronizeKVS()
        let hasUbiquityToken = FileManager.default.ubiquityIdentityToken != nil
        await refreshAccountStatusIfNeeded(force: true, kvsSynced: kvsSynced)
        guard cloudKitAvailable || hasUbiquityToken || kvsSynced else { isStarted = false; throw SyncTransportError.notConnected }
        isStarted = true
        ensureSyncEngineConfiguredIfNeeded()
        iCloudLogger.info("iCloud hybrid transport started (KVS + CKSyncEngine): \(self.accountStatusText, privacy: .public)")
        if !skipSettingsReconcileForTesting { _ = await syncCleanupPolicyFromICloud(); _ = await syncRelayURLFromICloud() }
        ingestKVSEnvelopes(emitAll: false)
        scheduleAutoCleanupIfNeeded(force: false)
    }

    public func stop() async {
        isStarted = false; cloudKitAvailable = false; lastAccountCheckTime = nil; cloudKitCircuitOpenedAt = nil
        directZoneChangeToken = nil; customZoneEnsured = false; testSyncEngineConfigured = false; accountStatusText = "已关闭"
        inFlightPullTask?.cancel(); inFlightPullTask = nil; autoCleanupTask?.cancel(); autoCleanupTask = nil
        await syncEngine?.cancelOperations(); syncEngine = nil; delegateBridge = nil
        cleanupAllPendingAssets(); pendingOutgoingEnvelopes.removeAll(); serverRecordOverrides.removeAll(); lastSendErrorByRecordID.removeAll()
        if let observer = kvsObserver { NotificationCenter.default.removeObserver(observer); kvsObserver = nil }
        hasIncomingStreamConsumer = false; streamedMessageIDs.removeAll()
        continuation?.finish(); continuation = nil; stream = nil
    }

    // MARK: - KVS Static Helpers

    internal static func keysToPruneFromKVS(
        entries: [(key: String, sentAt: Date, size: Int)], policy: ICloudCleanupPolicy, now: Date = Date()
    ) -> [String] {
        var toDelete: [String] = [], surviving: [(key: String, sentAt: Date, size: Int)] = []
        if let cutoff = policy.cutoffDate(relativeTo: now) {
            for e in entries { if e.sentAt < cutoff { toDelete.append(e.key) } else { surviving.append(e) } }
        } else {
            surviving = entries
        }
        surviving.sort { $0.sentAt > $1.sentAt }
        let maxCount = policy.mode == .byCount ? min(maxKVSEnvelopes, policy.maxCount) : maxKVSEnvelopes
        var totalBytes = 0
        for (i, e) in surviving.enumerated() {
            if i >= maxCount || (i > 0 && totalBytes + e.size > maxTotalKVSBytes) { toDelete.append(e.key) }
            else { totalBytes += e.size }
        }
        return toDelete
    }

    public nonisolated static func encodedEnvelopeByteCount(_ envelope: SyncEnvelope) -> Int? {
        let header = SyncEnvelope(version: envelope.version, messageID: envelope.messageID, roomID: envelope.roomID,
                                  senderDeviceID: envelope.senderDeviceID, sentAt: envelope.sentAt, ciphertext: Data(), isBackfill: envelope.isBackfill)
        guard let headerSize = try? SyncJSON.encoder.encode(header).count else { return nil }
        return headerSize + ((envelope.ciphertext.count + 2) / 3) * 4
    }

    static func fitsKVS(_ envelope: SyncEnvelope) -> Bool {
        envelope.ciphertext.count <= maxSingleEnvelopeBytes / 4 * 3 && (encodedEnvelopeByteCount(envelope) ?? .max) <= maxSingleEnvelopeBytes
    }

    public nonisolated static func compactImageDataForKVS(from imageData: Data, maxBytes: Int = maxKVSRawImageBytes) -> Data? {
        guard !imageData.isEmpty, maxBytes > 0 else { return nil }
        if imageData.count <= maxBytes { return imageData }
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, opts as CFDictionary) else { return nil }
        let orientation = ((CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
        let dimensions = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        if let width = dimensions?[kCGImagePropertyPixelWidth] as? Int,
           let height = dimensions?[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
           width <= 4_000_000 / height,
           let full = CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary) {
            let opaque = ClipImageEncoding.flattenedOntoWhite(full)
            for q in [0.78, 0.65, 0.50, 0.35] {
                if let jpeg = ClipImageEncoding.jpegData(from: opaque, quality: q, orientation: orientation), jpeg.count <= maxBytes { return jpeg }
            }
        }
        for maxPx in [1440, 1080, 800, 640, 480] {
            let thumbOpts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPx]
            guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { continue }
            let opaque = ClipImageEncoding.flattenedOntoWhite(scaled)
            for q in [0.72, 0.55, 0.40, 0.28] {
                if let jpeg = ClipImageEncoding.jpegData(from: opaque, quality: q), jpeg.count <= maxBytes { return jpeg }
            }
        }
        #endif
        return nil
    }

    @discardableResult
    public static func publishEnvelopeToKVSWithResult(
        _ envelope: SyncEnvelope, keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled, now: Date = Date()
    ) -> KVSPublishResult {
        if envelope.ciphertext.count > maxSingleEnvelopeBytes / 4 * 3, let size = encodedEnvelopeByteCount(envelope) {
            return .payloadTooLarge(encodedBytes: size, limit: maxSingleEnvelopeBytes)
        }
        guard let encoded = try? SyncJSON.encoder.encode(envelope) else { return .encodingFailed }
        guard encoded.count <= maxSingleEnvelopeBytes else { return .payloadTooLarge(encodedBytes: encoded.count, limit: maxSingleEnvelopeBytes) }
        let key = kvsKeyPrefix + envelope.messageID.uuidString.lowercased()
        var entries: [(key: String, sentAt: Date, size: Int)] = []
        for (k, value) in keyValueStore.dictionaryRepresentation where k.hasPrefix(kvsKeyPrefix) && k != key {
            guard let data = value as? Data else { keyValueStore.removeObject(forKey: k); continue }
            let sentAt = (try? SyncJSON.decoder.decode(EnvelopeDate.self, from: data))?.sentAt ?? .distantPast
            entries.append((k, sentAt, data.count))
        }
        entries.append((key, envelope.sentAt, encoded.count))
        for obsolete in keysToPruneFromKVS(entries: entries, policy: cleanupPolicy, now: now) where obsolete != key {
            keyValueStore.removeObject(forKey: obsolete)
        }
        keyValueStore.set(encoded, forKey: key)
        return keyValueStore.synchronize() ? .delivered(encodedBytes: encoded.count) : .synchronizeFailed(encodedBytes: encoded.count)
    }

    @discardableResult
    public static func publishEnvelopeToKVS(
        _ envelope: SyncEnvelope, keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled, now: Date = Date()
    ) -> Bool {
        publishEnvelopeToKVSWithResult(envelope, keyValueStore: keyValueStore, cleanupPolicy: cleanupPolicy, now: now).isDelivered
    }

    public static func readEnvelopesFromKVS(limit: Int = 8, keyValueStore: NSUbiquitousKeyValueStore = .default) -> [SyncEnvelope] {
        _ = keyValueStore.synchronize()
        var envelopes: [SyncEnvelope] = []
        for (key, value) in keyValueStore.dictionaryRepresentation where key.hasPrefix(kvsKeyPrefix) {
            guard let data = value as? Data, var env = try? SyncJSON.decoder.decode(SyncEnvelope.self, from: data) else { continue }
            env.isBackfill = true; envelopes.append(env)
        }
        return envelopes.sorted { $0.sentAt > $1.sentAt }.prefix(max(0, limit)).sorted { $0.sentAt < $1.sentAt }
    }

    public nonisolated static func isCloudKitRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo) != nil
    }

    /// CloudKit can continue waiting for connectivity after cancellation. Keep that wait
    /// outside a short-lived action and let the system tear down its outstanding request.
    static func boundedHandoffRequest<Value: Sendable>(
        _ timeout: Duration, fallback: Value, work: @escaping @Sendable () async -> Value
    ) async -> Value {
        guard !Task.isCancelled else { return fallback }
        let (results, sink) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let request = Task { sink.yield(await work()); sink.finish() }
        let deadline = Task { try? await Task.sleep(for: timeout); sink.finish() }
        defer { request.cancel(); deadline.cancel(); sink.finish() }
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? fallback
    }

    /// Read only metadata first, then retrieve the latest record's payload. This uses the
    /// existing private zone without advancing the app's CKSyncEngine cursor.
    static func recentHandoffEnvelopes(roomID: String, deviceID: String) async -> [SyncEnvelope] {
        await boundedHandoffRequest(.seconds(2), fallback: []) {
            let db = CKContainer(identifier: AppGroupConfig.iCloudContainerID).privateCloudDatabase
            let fields = ["sentAt", "roomID", "senderDeviceID"]
            var cursor: CKServerChangeToken?
            var candidates: [CKRecord.ID: Date] = [:]
            repeat {
                guard !Task.isCancelled,
                      let changes = try? await db.recordZoneChanges(inZoneWith: customZoneID, since: cursor,
                                                                     desiredKeys: fields, resultsLimit: 200) else { return [] }
                for (id, change) in changes.modificationResultsByID {
                    guard case .success(let value) = change, value.record.recordType == recordType,
                          value.record["roomID"] as? String == roomID, value.record["senderDeviceID"] as? String != deviceID,
                          let date = value.record["sentAt"] as? Date, Date().timeIntervalSince(date) <= 120 else { continue }
                    candidates[id] = date
                }
                for deletion in changes.deletions { candidates.removeValue(forKey: deletion.recordID) }
                cursor = changes.changeToken
                if !changes.moreComing { break }
            } while !Task.isCancelled
            guard !Task.isCancelled, let id = candidates.max(by: { $0.value < $1.value })?.key,
                  let record = try? await db.record(for: id), var envelope = decodeEnvelope(from: record) else { return [] }
            envelope.isBackfill = true
            return [envelope]
        }
    }

    @discardableResult
    public static func publishEnvelopeToCloudKit(_ envelope: SyncEnvelope, containerIdentifier: String = AppGroupConfig.iCloudContainerID) async -> Bool {
        let container = CKContainer(identifier: containerIdentifier)
        guard (try? await container.accountStatus()) == .available, let built = try? Self.makeRecord(for: envelope) else { return false }
        defer { if let url = built.tempAssetURL { try? FileManager.default.removeItem(at: url) } }
        let db = container.privateCloudDatabase
        do { _ = try await db.save(built.record); return true }
        catch {
            guard Self.isZoneNotFound(error), (try? await db.save(CKRecordZone(zoneID: customZoneID))) != nil else { return false }
            return (try? await db.save(built.record)) != nil
        }
    }

    // MARK: - Send, Pull & Cleanup

    @discardableResult
    public func handleRemoteNotification() async -> Bool {
        guard isStarted, let report = try? await pullRecentWithReport(limit: 8, userInitiated: false) else { return false }
        return report.cloudKitCount > 0 || report.newKVSCount > 0
    }

    private func synchronizeKVS() -> Bool { kvsSynchronizer?() ?? kvs.synchronize() }

    private func readKVSEnvelopes(limit: Int) -> [SyncEnvelope] {
        guard let reader = kvsEnvelopeReader else { return Self.readEnvelopesFromKVS(limit: limit, keyValueStore: kvs) }
        return reader(limit).sorted { $0.sentAt > $1.sentAt }.prefix(max(0, limit)).sorted { $0.sentAt < $1.sentAt }.map {
            var e = $0; e.isBackfill = true; return e
        }
    }

    @discardableResult
    private func deliverKVSEnvelopes(_ envelopes: [SyncEnvelope], emitAll: Bool) -> Int {
        var newCount = 0
        for var env in envelopes.sorted(by: { $0.sentAt < $1.sentAt }) {
            env.isBackfill = true; cacheFetchedEnvelope(env)
            guard seenMessageIDs.insert(env.messageID).inserted || emitAll else { continue }
            if hasIncomingStreamConsumer { continuation?.yield(env); streamedMessageIDs.insert(env.messageID) }
            newCount += 1
        }
        return newCount
    }

    private func ingestKVSEnvelopes(emitAll: Bool) { _ = deliverKVSEnvelopes(readKVSEnvelopes(limit: Self.maxKVSEnvelopes), emitAll: emitAll) }

    private func publishToKVS(_ envelope: SyncEnvelope) -> KVSPublishResult {
        kvsPublisher?(envelope) ?? Self.publishEnvelopeToKVSWithResult(envelope, keyValueStore: kvs, cleanupPolicy: cleanupPolicy)
    }

    private func kvsFailureSummary(_ result: KVSPublishResult) -> String {
        switch result {
        case .delivered: return ""
        case .payloadTooLarge(let b, let limit): return "单条密文超 KVS 上限(\(Self.formatBytes(b))/\(Self.formatBytes(limit)))"
        case .encodingFailed: return "KVS 编码失败"
        case .synchronizeFailed(let b): return "KVS 写入同步失败(\(Self.formatBytes(b)))"
        }
    }

    public func send(_ envelope: SyncEnvelope) async throws { try await send(envelope, kvsFallback: nil) }

    public func send(_ envelope: SyncEnvelope, kvsFallback: SyncEnvelope?) async throws {
        guard isStarted else {
            lastUploadTime = Date(); lastUploadResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }
        let full = publishToKVS(envelope)
        let (kvsResult, usedFallback): (KVSPublishResult, Bool) = if case .payloadTooLarge = full, let fb = kvsFallback {
            { let r = publishToKVS(fb); return (r, r.isDelivered) }()
        } else { (full, false) }
        if usedFallback, let fb = kvsFallback { seenMessageIDs.insert(fb.messageID) }
        let kvsOK = kvsResult.isDelivered
        seenMessageIDs.insert(envelope.messageID)
        let kvsTag: String = if case .delivered(let b) = kvsResult { usedFallback ? "压缩图 \(Self.formatBytes(b))" : Self.formatBytes(b) } else { "" }

        if !cloudKitAvailable { await refreshAccountStatusIfNeeded(force: false) }
        ensureSyncEngineConfiguredIfNeeded()

        func finishOrFail(kvsNote: String, failMsg: String, asNotConnected: Bool = false) throws {
            lastUploadTime = Date()
            if kvsOK { lastUploadResult = "已通过 iCloud KVS 同步（\(kvsTag)\(kvsNote)）"; return }
            let detail = kvsFailureSummary(kvsResult)
            lastUploadResult = detail.isEmpty ? failMsg : "失败：\(detail) · \(failMsg)"
            throw asNotConnected ? SyncTransportError.notConnected : SyncTransportError.sendFailed(lastUploadResult)
        }

        guard cloudKitAvailable, let engine = syncEngine else {
            try finishOrFail(kvsNote: "", failMsg: "失败：CloudKit 未就绪（\(accountStatusText)）", asNotConnected: true); return
        }
        if isCloudKitCircuitCurrentlyOpen(forceRetry: false) {
            try finishOrFail(kvsNote: " · CloudKit 冷却中", failMsg: "失败：CloudKit 容器暂不可用（熔断冷却中）"); return
        }

        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: Self.customZoneID)
        pendingOutgoingEnvelopes[recordID] = envelope; knownRecordTimestamps[recordID] = envelope.sentAt
        lastSendErrorByRecordID.removeValue(forKey: recordID)
        if !customZoneEnsured { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))]) }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])

        do {
            try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
        } catch {
            if Self.isServerRejected(error) {
                if !skipSettingsReconcileForTesting, await Self.publishEnvelopeToCloudKit(envelope, containerIdentifier: containerIdentifier) {
                    cloudKitCircuitOpenedAt = nil; customZoneEnsured = true
                    pendingOutgoingEnvelopes.removeValue(forKey: recordID); cleanupPendingAsset(for: recordID)
                    lastUploadTime = Date(); lastUploadResult = "CloudKit 直传成功(\(Self.formatBytes(envelope.ciphertext.count)))"; return
                }
                cloudKitCircuitOpenedAt = Date()
                if kvsOK { lastUploadTime = Date(); lastUploadResult = "已通过 iCloud KVS 同步（\(kvsTag) · CloudKit 生产 Schema 待部署）"; return }
            }
            let desc = Self.shortError(error)
            lastUploadTime = Date()
            lastUploadResult = kvsOK ? "已通过 iCloud KVS 同步（\(kvsTag) · CloudKit: \(desc)）" : "CKSyncEngine 上传失败(\(desc))"
            iCloudLogger.warning("CKSyncEngine sendChanges failed: \(error.localizedDescription, privacy: .public)")
            if kvsOK { return }
            throw SyncTransportError.sendFailed(lastUploadResult)
        }
        if let sendError = lastSendErrorByRecordID.removeValue(forKey: recordID) {
            if kvsOK { lastUploadTime = Date(); lastUploadResult = "已通过 iCloud KVS 同步（\(kvsTag) · CloudKit 降级）"; return }
            throw SyncTransportError.sendFailed(sendError)
        }
    }

    public func pullRecentWithReport(limit: Int = 8, userInitiated: Bool = false) async throws -> ICloudPullReport {
        guard isStarted else {
            lastPullTime = Date(); lastPullResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }
        if let existing = inFlightPullTask { return try await existing.value }
        let task = Task<ICloudPullReport, Error> { [weak self] in
            guard let self else { throw SyncTransportError.notConnected }
            return try await self.performPullRecentWithReport(limit: limit, userInitiated: userInitiated)
        }
        inFlightPullTask = task; defer { inFlightPullTask = nil }
        return try await task.value
    }

    private func performPullRecentWithReport(limit: Int, userInitiated: Bool) async throws -> ICloudPullReport {
        guard isStarted else {
            lastPullTime = Date(); lastPullResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }
        let kvsSyncOK = synchronizeKVS()
        if !skipSettingsReconcileForTesting { _ = await syncCleanupPolicyFromICloud(); _ = await syncRelayURLFromICloud() }
        let effectiveLimit = max(0, limit)
        let kvsEnvelopes = readKVSEnvelopes(limit: min(effectiveLimit, Self.maxKVSEnvelopes))
        let newKVSCount = deliverKVSEnvelopes(kvsEnvelopes, emitAll: false)
        if !cloudKitAvailable { await refreshAccountStatusIfNeeded(force: userInitiated, kvsSynced: kvsSyncOK) }
        ensureSyncEngineConfiguredIfNeeded()

        var fetchedCount = 0, ckErrorText: String? = nil, ckServerRejected = false
        if cloudKitAvailable, !isCloudKitCircuitCurrentlyOpen(forceRetry: userInitiated), let engine = syncEngine {
            isCapturingPull = true; activePullFetchedIDs.removeAll(keepingCapacity: true); activePullFetchError = nil
            defer { isCapturingPull = false; activePullFetchedIDs.removeAll(keepingCapacity: true) }
            do {
                try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .all))
                cloudKitCircuitOpenedAt = nil; fetchedCount = activePullFetchedIDs.count; ckErrorText = activePullFetchError
            } catch {
                if Self.isServerRejected(error), !skipSettingsReconcileForTesting {
                    do { fetchedCount = try await fetchZoneChangesDirectly(limit: effectiveLimit); cloudKitCircuitOpenedAt = nil; ckErrorText = nil }
                    catch {
                        if Self.isServerRejected(error) { cloudKitCircuitOpenedAt = Date(); ckServerRejected = true }
                        ckErrorText = Self.shortError(error)
                    }
                } else {
                    if Self.isServerRejected(error) { cloudKitCircuitOpenedAt = Date(); ckServerRejected = true }
                    ckErrorText = Self.shortError(error)
                }
            }
            if !ckServerRejected, (!engine.state.pendingRecordZoneChanges.isEmpty || !engine.state.pendingDatabaseChanges.isEmpty) {
                try? await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
            }
        } else if !cloudKitAvailable { ckErrorText = accountStatusText }

        let result = fetchedEnvelopesByID.values.filter { !streamedMessageIDs.contains($0.messageID) }
            .sorted { $0.sentAt > $1.sentAt }.prefix(effectiveLimit).sorted { $0.sentAt < $1.sentAt }
            .map { var e = $0; e.isBackfill = true; return e }
        let effectiveCKError: String? = (ckServerRejected && kvsSyncOK) ? nil : ckErrorText
        let deliveredCount = max(result.count, newKVSCount + fetchedCount)
        lastPullTime = Date()
        if let effectiveCKError { lastPullResult = "KVS \(kvsEnvelopes.count) 条 · CKSyncEngine 失败(\(effectiveCKError))" }
        else if ckServerRejected { lastPullResult = "iCloud KVS \(kvsEnvelopes.count) 条（CloudKit 生产 Schema 待部署）" }
        else if fetchedCount > 0 || !kvsEnvelopes.isEmpty { lastPullResult = "iCloud 拉取 \(deliveredCount) 条（KVS \(kvsEnvelopes.count) / CK \(fetchedCount)）" }
        else { lastPullResult = "iCloud 已最新" }
        scheduleAutoCleanupIfNeeded(force: false)
        return ICloudPullReport(envelopes: result, kvsCount: kvsEnvelopes.count, newKVSCount: newKVSCount,
                                cloudKitCount: fetchedCount, kvsSyncOK: kvsSyncOK, cloudKitError: effectiveCKError)
    }

    @discardableResult
    public func runCleanupNow(now: Date = Date()) async -> ICloudCleanupReport {
        let policy = cleanupPolicy
        guard policy.isEnabled else { lastCleanupResult = "已关闭"; return ICloudCleanupReport(policy: policy, deletedKVSCount: 0, deletedCloudKitCount: 0) }
        guard !isCleanupRunning else { return ICloudCleanupReport(policy: policy, deletedKVSCount: 0, deletedCloudKitCount: 0) }
        isCleanupRunning = true; defer { isCleanupRunning = false }
        lastCloudKitAutoCleanupAttempt = now; sendsSinceLastCleanup = 0
        var deletedCK = 0, ckErrorText: String? = nil
        if isStarted, cloudKitAvailable { ensureSyncEngineConfiguredIfNeeded() }
        if isStarted, cloudKitAvailable, !isCloudKitCircuitCurrentlyOpen(forceRetry: false), let engine = syncEngine {
            do {
                if !hasListedZoneForCleanup, !skipSettingsReconcileForTesting { try await listZoneRecordTimestampsForCleanup() }
                if knownRecordTimestamps.isEmpty { try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .all)) }
                let toDelete = policy.recordIDsToDelete(from: knownRecordTimestamps.map { ($0.key, $0.value) }, now: now)
                if !toDelete.isEmpty {
                    engine.state.add(pendingRecordZoneChanges: toDelete.map { .deleteRecord($0) })
                    try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
                    for id in toDelete {
                        knownRecordTimestamps.removeValue(forKey: id)
                        if let uuid = UUID(uuidString: id.recordName) { fetchedEnvelopesByID.removeValue(forKey: uuid) }
                    }
                    deletedCK = toDelete.count
                }
            } catch {
                if Self.isServerRejected(error) { cloudKitCircuitOpenedAt = Date() } else { ckErrorText = Self.shortError(error) }
            }
        }
        lastCleanupTime = Date()
        lastCleanupResult = ckErrorText.map { "CK 清理失败(\($0))" } ?? (deletedCK > 0 ? "已清理 CK \(deletedCK) 条" : "无需清理（\(policy.summaryText)）")
        return ICloudCleanupReport(policy: policy, deletedKVSCount: 0, deletedCloudKitCount: deletedCK, errorDescription: ckErrorText)
    }

    private func listZoneRecordTimestampsForCleanup() async throws {
        let db = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        var cursor: CKServerChangeToken?
        do {
            while true {
                let batch = try await db.recordZoneChanges(inZoneWith: Self.customZoneID, since: cursor, desiredKeys: ["sentAt"], resultsLimit: 200)
                for (id, res) in batch.modificationResultsByID {
                    if case .success(let mod) = res, mod.record.recordType == Self.recordType, let sentAt = mod.record["sentAt"] as? Date {
                        knownRecordTimestamps[id] = sentAt
                    }
                }
                for del in batch.deletions { knownRecordTimestamps.removeValue(forKey: del.recordID) }
                cursor = batch.changeToken
                guard batch.moreComing else { break }
            }
        } catch { guard Self.isZoneNotFound(error) else { throw error } }
        hasListedZoneForCleanup = true
    }

    @discardableResult
    public func pullRecent(limit: Int = 8, userInitiated: Bool = false) async throws -> [SyncEnvelope] {
        try await pullRecentWithReport(limit: limit, userInitiated: userInitiated).envelopes
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream(); hasIncomingStreamConsumer = true; return stream!
    }

    // MARK: - CKSyncEngine & Direct Fallback

    private func ensureSyncEngineConfiguredIfNeeded() {
        guard cloudKitAvailable, syncEngine == nil else { return }
        let savedState = Self.loadStateSerialization(containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
        if let configurator = testSyncEngineConfigurator {
            guard !testSyncEngineConfigured else { return }
            testSyncEngineConfigured = true; configurator(savedState); return
        }
        configureSyncEngine(stateSerialization: savedState)
    }

    private func fetchZoneChangesDirectly(limit: Int) async throws -> Int {
        let db = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        var newlyFetched: [SyncEnvelope] = [], cursor = directZoneChangeToken
        for _ in 0..<4 {
            do {
                let batch = try await db.recordZoneChanges(inZoneWith: Self.customZoneID, since: cursor, desiredKeys: nil, resultsLimit: max(20, limit * 2))
                for (_, res) in batch.modificationResultsByID {
                    guard case .success(let mod) = res, mod.record.recordType == Self.recordType,
                          var env = Self.decodeEnvelope(from: mod.record) else { continue }
                    env.isBackfill = true; knownRecordTimestamps[mod.record.recordID] = env.sentAt
                    cacheFetchedEnvelope(env); newlyFetched.append(env)
                }
                for del in batch.deletions { removeDeletedRecord(del.recordID) }
                cursor = batch.changeToken; directZoneChangeToken = cursor; customZoneEnsured = true
                if !batch.moreComing { break }
            } catch {
                if Self.isZoneNotFound(error) { customZoneEnsured = false; directZoneChangeToken = nil; return 0 }
                if (error as? CKError)?.code == .changeTokenExpired, cursor != nil { cursor = nil; directZoneChangeToken = nil; continue }
                throw error
            }
        }
        var delivered = 0
        for env in newlyFetched.sorted(by: { $0.sentAt < $1.sentAt }) where seenMessageIDs.insert(env.messageID).inserted {
            delivered += 1
            if hasIncomingStreamConsumer { continuation?.yield(env); streamedMessageIDs.insert(env.messageID) }
        }
        return delivered
    }

    private func configureSyncEngine(stateSerialization: CKSyncEngine.State.Serialization?) {
        let bridge = SyncEngineDelegateBridge(transport: self)
        var config = CKSyncEngine.Configuration(database: CKContainer(identifier: containerIdentifier).privateCloudDatabase,
                                                stateSerialization: stateSerialization, delegate: bridge)
        config.automaticallySync = true
        let engine = CKSyncEngine(config)
        if stateSerialization == nil { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))]) }
        delegateBridge = bridge; syncEngine = engine
    }

    fileprivate func handleSyncEngineEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let u): Self.saveStateSerialization(u.stateSerialization, containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
        case .accountChange(let c): handleAccountChange(c, syncEngine: syncEngine)
        case .fetchedDatabaseChanges(let c):
            if c.deletions.contains(where: { $0.zoneID == Self.customZoneID }) {
                clearZoneCache()
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
            }
        case .fetchedRecordZoneChanges(let c): handleFetchedRecordZoneChanges(c)
        case .sentDatabaseChanges(let s):
            if s.savedZones.contains(where: { $0.zoneID == Self.customZoneID }) { customZoneEnsured = true; cloudKitCircuitOpenedAt = nil }
            for f in s.failedZoneSaves where f.zone.zoneID == Self.customZoneID && Self.isServerRejected(f.error) { cloudKitCircuitOpenedAt = Date() }
        case .sentRecordZoneChanges(let s): handleSentRecordZoneChanges(s, syncEngine: syncEngine)
        case .didFetchRecordZoneChanges(let d):
            if let error = d.error {
                if Self.isZoneNotFound(error) {
                    customZoneEnsured = false
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
                } else if Self.isServerRejected(error) { cloudKitCircuitOpenedAt = Date() }
                if isCapturingPull { activePullFetchError = Self.shortError(error) }
            }
        case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchChanges, .willSendChanges, .didSendChanges: break
        @unknown default: break
        }
    }

    fileprivate func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        var toSave: [CKRecord] = [], toDelete: [CKRecord.ID] = [], stale: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in pending {
            switch change {
            case .saveRecord(let id):
                guard let env = pendingOutgoingEnvelopes[id] else { stale.append(change); continue }
                do {
                    let built = try Self.makeRecord(for: env, baseRecord: serverRecordOverrides.removeValue(forKey: id), assetDirectory: assetTempDirectory)
                    if let url = built.tempAssetURL { cleanupPendingAsset(for: id); pendingAssetURLs[id] = url }
                    toSave.append(built.record)
                } catch {
                    lastSendErrorByRecordID[id] = Self.shortError(error)
                    pendingOutgoingEnvelopes.removeValue(forKey: id); stale.append(change)
                }
            case .deleteRecord(let id): toDelete.append(id)
            @unknown default: break
            }
        }
        if !stale.isEmpty { syncEngine.state.remove(pendingRecordZoneChanges: stale) }
        guard !toSave.isEmpty || !toDelete.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: toSave, recordIDsToDelete: toDelete, atomicByZone: false)
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange, syncEngine: CKSyncEngine) {
        switch change.changeType {
        case .signIn:
            cloudKitAvailable = true; cloudKitCircuitOpenedAt = nil; accountStatusText = "CloudKit 可用 · CKSyncEngine"
            ensureSyncEngineConfiguredIfNeeded()
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
        case .signOut:
            cloudKitAvailable = false; clearZoneCache(includePending: true); accountStatusText = "未登录 iCloud"
        case .switchAccounts:
            cloudKitAvailable = true; cloudKitCircuitOpenedAt = nil; clearZoneCache(includePending: true)
            Self.clearStoredChangeToken(containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
            ensureSyncEngineConfiguredIfNeeded()
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
            accountStatusText = "CloudKit 账户已切换"
        @unknown default: break
        }
    }

    private func handleFetchedRecordZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var newlyFetched: [SyncEnvelope] = []
        for mod in changes.modifications where mod.record.recordType == Self.recordType {
            if var env = Self.decodeEnvelope(from: mod.record) {
                env.isBackfill = true; knownRecordTimestamps[mod.record.recordID] = env.sentAt
                cacheFetchedEnvelope(env); newlyFetched.append(env)
                if isCapturingPull { activePullFetchedIDs.insert(env.messageID) }
            }
        }
        for del in changes.deletions { removeDeletedRecord(del.recordID) }
        let ordered = newlyFetched.sorted { $0.sentAt < $1.sentAt }
        for env in ordered where seenMessageIDs.insert(env.messageID).inserted && hasIncomingStreamConsumer {
            continuation?.yield(env); streamedMessageIDs.insert(env.messageID)
        }
        if !ordered.isEmpty { lastPullTime = Date(); lastPullResult = "CKSyncEngine 收到 \(ordered.count) 条变更" }
    }

    private func removeDeletedRecord(_ id: CKRecord.ID) {
        knownRecordTimestamps.removeValue(forKey: id)
        if let uuid = UUID(uuidString: id.recordName) {
            fetchedEnvelopesByID.removeValue(forKey: uuid); seenMessageIDs.remove(uuid); streamedMessageIDs.remove(uuid)
        }
    }

    private func handleSentRecordZoneChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, syncEngine: CKSyncEngine) {
        if !sent.savedRecords.isEmpty {
            cloudKitCircuitOpenedAt = nil; customZoneEnsured = true
            var totalBytes = 0
            for r in sent.savedRecords {
                if let env = pendingOutgoingEnvelopes.removeValue(forKey: r.recordID) {
                    totalBytes += env.ciphertext.count; knownRecordTimestamps[r.recordID] = env.sentAt
                }
                cleanupPendingAsset(for: r.recordID); lastSendErrorByRecordID.removeValue(forKey: r.recordID)
            }
            lastUploadTime = Date()
            lastUploadResult = "CKSyncEngine 成功(\(sent.savedRecords.count) 条 · \(Self.formatBytes(totalBytes)))"
            sendsSinceLastCleanup += sent.savedRecords.count; scheduleAutoCleanupIfNeeded(force: false)
        }
        for id in sent.deletedRecordIDs {
            knownRecordTimestamps.removeValue(forKey: id)
            if let uuid = UUID(uuidString: id.recordName) { fetchedEnvelopesByID.removeValue(forKey: uuid) }
        }
        var retries: [CKSyncEngine.PendingRecordZoneChange] = [], needsZone = false
        for failure in sent.failedRecordSaves {
            let id = failure.record.recordID, err = failure.error
            lastUploadTime = Date()
            switch err.code {
            case .zoneNotFound, .userDeletedZone:
                customZoneEnsured = false; needsZone = true
                if pendingOutgoingEnvelopes[id] != nil { retries.append(.saveRecord(id)) }
                lastUploadResult = "CKSyncEngine 重建 Zone 重试中"
            case .serverRecordChanged:
                if let srv = err.serverRecord, pendingOutgoingEnvelopes[id] != nil {
                    serverRecordOverrides[id] = srv; retries.append(.saveRecord(id))
                } else { pendingOutgoingEnvelopes.removeValue(forKey: id); cleanupPendingAsset(for: id) }
                lastUploadResult = "CKSyncEngine 合并冲突重试中"
            case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy:
                lastUploadResult = "CKSyncEngine 暂缓重试(\(Self.shortError(err)))"
            default:
                if err.code == .serverRejectedRequest { cloudKitCircuitOpenedAt = Date() }
                let label = err.code == .serverRejectedRequest ? "拒绝" : "失败"
                lastUploadResult = "CKSyncEngine \(label)(\(Self.shortError(err)))"
                lastSendErrorByRecordID[id] = lastUploadResult
                pendingOutgoingEnvelopes.removeValue(forKey: id); cleanupPendingAsset(for: id)
            }
        }
        if needsZone { syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))]) }
        if !retries.isEmpty { syncEngine.state.add(pendingRecordZoneChanges: retries) }
    }

    private func handleKVSSettingsExternalChange(reason: Int?, changedKeys: [String]) async {
        let settingsKeys: Set<String> = [ICloudCleanupPolicy.iCloudKVSKey, ICloudRelayURLSync.iCloudKVSKey]
        if reason == NSUbiquitousKeyValueStoreAccountChange { await refreshAccountStatusIfNeeded(force: true) }
        if changedKeys.isEmpty || changedKeys.contains(where: { settingsKeys.contains($0) }) {
            _ = await syncCleanupPolicyFromICloud(); _ = await syncRelayURLFromICloud()
        }
        if changedKeys.isEmpty || changedKeys.contains(where: { $0.hasPrefix(Self.kvsKeyPrefix) }) {
            ingestKVSEnvelopes(emitAll: false)
        }
    }

    // MARK: - Records, State Serialization & Utilities

    internal static func makeRecord(for envelope: SyncEnvelope, baseRecord: CKRecord? = nil, assetDirectory: URL? = nil) throws -> (record: CKRecord, tempAssetURL: URL?) {
        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: customZoneID)
        let record = baseRecord ?? CKRecord(recordType: recordType, recordID: recordID)
        record["version"] = envelope.version as CKRecordValue
        record["roomID"] = envelope.roomID as CKRecordValue
        record["senderDeviceID"] = envelope.senderDeviceID as CKRecordValue
        record["sentAt"] = envelope.sentAt as CKRecordValue
        if envelope.ciphertext.count <= inlineCiphertextLimitBytes {
            record["ciphertext"] = envelope.ciphertext as CKRecordValue; record["ciphertextAsset"] = nil
            return (record, nil)
        }
        let dir = assetDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-ck-assets", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("\(envelope.messageID.uuidString.lowercased()).bin")
        try envelope.ciphertext.write(to: fileURL, options: .atomic)
        record["ciphertext"] = Data() as CKRecordValue; record["ciphertextAsset"] = CKAsset(fileURL: fileURL)
        return (record, fileURL)
    }

    internal static func decodeEnvelope(from record: CKRecord) -> SyncEnvelope? {
        guard record.recordType == recordType,
              let version = record["version"] as? Int, let roomID = record["roomID"] as? String,
              let senderDeviceID = record["senderDeviceID"] as? String, let sentAt = record["sentAt"] as? Date,
              let messageID = UUID(uuidString: record.recordID.recordName) else { return nil }
        let ciphertext: Data
        if let url = (record["ciphertextAsset"] as? CKAsset)?.fileURL, let data = try? Data(contentsOf: url), !data.isEmpty {
            ciphertext = data
        } else if let inline = record["ciphertext"] as? Data { ciphertext = inline }
        else { return nil }
        return SyncEnvelope(version: version, messageID: messageID, roomID: roomID, senderDeviceID: senderDeviceID, sentAt: sentAt, ciphertext: ciphertext)
    }

    internal static func syncEngineStateKey(for containerIdentifier: String) -> String { "\(syncEngineStateKeyPrefix)\(containerIdentifier).\(customZoneID.zoneName)" }
    private static func legacyZoneChangeTokenKey(for containerIdentifier: String) -> String { "\(legacyZoneChangeTokenKeyPrefix)\(containerIdentifier).\(customZoneID.zoneName)" }

    internal static func loadStateSerialization(containerIdentifier: String, defaults: UserDefaults) -> CKSyncEngine.State.Serialization? {
        defaults.data(forKey: syncEngineStateKey(for: containerIdentifier)).flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
    }

    internal static func saveStateSerialization(_ serialization: CKSyncEngine.State.Serialization?, containerIdentifier: String, defaults: UserDefaults) {
        let key = syncEngineStateKey(for: containerIdentifier)
        guard let serialization else { defaults.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(serialization) { defaults.set(data, forKey: key) }
    }

    private func cacheFetchedEnvelope(_ envelope: SyncEnvelope) {
        fetchedEnvelopesByID[envelope.messageID] = envelope
        if fetchedEnvelopesByID.count > Self.maxCachedEnvelopes {
            let oldest = fetchedEnvelopesByID.values.sorted { $0.sentAt < $1.sentAt }.prefix(fetchedEnvelopesByID.count - Self.maxCachedEnvelopes)
            for e in oldest { fetchedEnvelopesByID.removeValue(forKey: e.messageID) }
        }
    }

    private func cleanupPendingAsset(for recordID: CKRecord.ID) {
        if let url = pendingAssetURLs.removeValue(forKey: recordID) { try? FileManager.default.removeItem(at: url) }
    }

    private func cleanupAllPendingAssets() {
        for url in pendingAssetURLs.values { try? FileManager.default.removeItem(at: url) }
        pendingAssetURLs.removeAll()
    }

    private func scheduleAutoCleanupIfNeeded(force: Bool) {
        guard isStarted, cleanupPolicy.isEnabled, !isCleanupRunning else { return }
        let now = Date()
        let due = lastCloudKitAutoCleanupAttempt.map { now.timeIntervalSince($0) >= Self.autoCleanupInterval } ?? true
        guard force || due || sendsSinceLastCleanup >= Self.sendsBeforeAutoCleanup else { return }
        lastCloudKitAutoCleanupAttempt = now; autoCleanupTask?.cancel()
        autoCleanupTask = Task { [weak self] in _ = await self?.runCleanupNow(now: now) }
    }

    private func refreshAccountStatusIfNeeded(force: Bool, kvsSynced: Bool? = nil) async {
        let now = Date()
        if !force {
            if cloudKitAvailable { if isStarted { ensureSyncEngineConfiguredIfNeeded() }; return }
            if let last = lastAccountCheckTime, now.timeIntervalSince(last) < Self.accountRecheckInterval { return }
        }
        lastAccountCheckTime = now
        let kvsOK = kvsSynced ?? synchronizeKVS()
        var ckOK = false, label = ""
        do {
            let status: CKAccountStatus = if let provider = accountStatusProvider { try await provider() }
            else { try await CKContainer(identifier: containerIdentifier).accountStatus() }
            switch status {
            case .available: ckOK = true; label = "CloudKit 可用 (CKSyncEngine)"
            case .noAccount: label = "未登录 iCloud"
            case .restricted: label = "iCloud 受限"
            case .temporarilyUnavailable: label = "iCloud 暂时不可用"
            case .couldNotDetermine: label = "iCloud 状态未知"
            @unknown default: label = "iCloud 状态(\(status.rawValue))"
            }
        } catch { label = "CloudKit 检测失败(\(Self.shortError(error)))" }
        cloudKitAvailable = ckOK
        accountStatusText = "\(label) · 设置同步 \(kvsOK ? "就绪" : "未同步")"
        if isStarted { ensureSyncEngineConfiguredIfNeeded() }
    }

    private func isCloudKitCircuitCurrentlyOpen(forceRetry: Bool, now: Date = Date()) -> Bool {
        if forceRetry { cloudKitCircuitOpenedAt = nil; return false }
        let open = Self.isCircuitOpen(openedAt: cloudKitCircuitOpenedAt, now: now, cooldown: Self.circuitCooldownInterval, forceRetry: false)
        if !open && cloudKitCircuitOpenedAt != nil { cloudKitCircuitOpenedAt = nil }
        return open
    }

    internal static func isCircuitOpen(openedAt: Date?, now: Date = Date(), cooldown: TimeInterval = CloudKitTransport.circuitCooldownInterval, forceRetry: Bool = false) -> Bool {
        guard !forceRetry, let openedAt else { return false }
        return now.timeIntervalSince(openedAt) < cooldown
    }

    internal static func selectLatestRecordIDs(from timestamps: [(id: CKRecord.ID, sentAt: Date)], limit: Int) -> [CKRecord.ID] {
        guard limit > 0 else { return [] }
        return timestamps.sorted { $0.sentAt > $1.sentAt }.prefix(limit).map(\.id)
    }

    private func ensureStream() {
        if stream == nil { let (s, c) = AsyncStream<SyncEnvelope>.makeStream(); stream = s; continuation = c }
    }

    private static func isServerRejected(_ error: Error) -> Bool { (error as? CKError)?.code == .serverRejectedRequest }
    private static func isZoneNotFound(_ error: Error) -> Bool {
        guard let code = (error as? CKError)?.code else { return false }
        return code == .zoneNotFound || code == .userDeletedZone
    }

    private static func shortError(_ error: Error) -> String {
        guard let ck = error as? CKError else { return error.localizedDescription }
        let detail = (ck.userInfo["ServerErrorDescription"] as? String)
            ?? (ck.userInfo[NSLocalizedFailureReasonErrorKey] as? String)
            ?? (ck.userInfo[NSDebugDescriptionErrorKey] as? String)
        return "CKError.\(ck.code.rawValue): \(detail?.isEmpty == false ? detail! : ck.localizedDescription)"
    }

    private static func formatBytes(_ count: Int) -> String {
        count >= 1024 ? String(format: "%.1fKB", Double(count) / 1024.0) : "\(count)B"
    }
}
