import CloudKit
import Foundation
#if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import ImageIO
import UniformTypeIdentifiers
#endif
import OSLog

private let iCloudLogger = Logger(subsystem: "app.fawen.clipnest", category: "icloud-sync")

public enum KVSPublishResult: Equatable, Sendable {
    case delivered(encodedBytes: Int)
    case payloadTooLarge(encodedBytes: Int, limit: Int)
    case encodingFailed
    case synchronizeFailed(encodedBytes: Int)

    public var isDelivered: Bool {
        if case .delivered = self { return true }
        return false
    }
}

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
    public let newKVSCount: Int
    public let cloudKitCount: Int
    public let kvsSyncOK: Bool
    public let cloudKitError: String?

    public init(
        envelopes: [SyncEnvelope],
        kvsCount: Int,
        newKVSCount: Int = 0,
        cloudKitCount: Int,
        kvsSyncOK: Bool,
        cloudKitError: String?
    ) {
        self.envelopes = envelopes
        self.kvsCount = kvsCount
        self.newKVSCount = newKVSCount
        self.cloudKitCount = cloudKitCount
        self.kvsSyncOK = kvsSyncOK
        self.cloudKitError = cloudKitError
    }
}

/// Bridges `CKSyncEngineDelegate` callbacks onto the `CloudKitTransport` actor.
private final class SyncEngineDelegateBridge: CKSyncEngineDelegate, @unchecked Sendable {
    private weak var transport: CloudKitTransport?

    init(transport: CloudKitTransport) {
        self.transport = transport
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await transport?.handleSyncEngineEvent(event, syncEngine: syncEngine)
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await transport?.nextRecordZoneChangeBatch(context, syncEngine: syncEngine)
    }
}

/// Apple iCloud sync transport powered by native `CKSyncEngine` on a private custom zone
/// (`ClipNestSyncZone`) with inline + `CKAsset` encrypted payload support.
/// `NSUbiquitousKeyValueStore` is used strictly for lightweight settings sync (`cleanupPolicy`, `relayURL`)
/// and never stores clipboard envelopes.
public actor CloudKitTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .cloudKit

    private static let kvsKeyPrefix = "clipnest.env.v1."
    private static let maxKVSEnvelopes = 14
    public static let maxSingleEnvelopeBytes = 420 * 1024
    /// Maximum raw JPEG size that fits safely inside `maxSingleEnvelopeBytes` (420 KiB) after
    /// double Base64 encoding (`ClipItem` JSON -> AES-256-GCM -> `SyncEnvelope` JSON).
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

    private var isStarted = false
    private var cloudKitAvailable = false
    private var lastAccountCheckTime: Date?
    private var cloudKitCircuitOpenedAt: Date?
    private var directZoneChangeToken: CKServerChangeToken?
    private var customZoneEnsured = false
    private var testSyncEngineConfigured = false
    private var seenMessageIDs: Set<UUID> = []
    private var streamedMessageIDs: Set<UUID> = []
    private var hasIncomingStreamConsumer = false
    private var kvsObserver: NSObjectProtocol?
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?
    private var inFlightPullTask: Task<ICloudPullReport, Error>?

    private var syncEngine: CKSyncEngine?
    private var delegateBridge: SyncEngineDelegateBridge?

    // Outgoing & fetched caches managed by CKSyncEngine callbacks
    private var pendingOutgoingEnvelopes: [CKRecord.ID: SyncEnvelope] = [:]
    private var serverRecordOverrides: [CKRecord.ID: CKRecord] = [:]
    private var pendingAssetURLs: [CKRecord.ID: URL] = [:]
    private var lastSendErrorByRecordID: [CKRecord.ID: String] = [:]
    private var fetchedEnvelopesByID: [UUID: SyncEnvelope] = [:]
    private var knownRecordTimestamps: [CKRecord.ID: Date] = [:]
    /// `CKSyncEngine` resumes from its saved state, so after a relaunch `knownRecordTimestamps` only
    /// covers records touched this session until the whole zone has been listed once.
    private var hasListedZoneForCleanup = false
    private var activePullFetchedIDs: Set<UUID> = []
    private var activePullFetchError: String?
    private var isCapturingPull = false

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
        self.assetTempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-ck-assets", isDirectory: true)
        self.kvsEnvelopeReader = nil
        self.kvsSynchronizer = nil
        self.kvsPublisher = nil
        self.accountStatusProvider = nil
        self.testSyncEngineConfigurator = nil
        self.skipSettingsReconcileForTesting = false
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
        self.containerIdentifier = containerIdentifier
        self.kvs = keyValueStore
        self.changeTokenDefaults = changeTokenDefaults
        self.cleanupPolicy = cleanupPolicy
        self.lastCleanupResult = cleanupPolicy.isEnabled ? "等待执行" : "已关闭"
        self.assetTempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-ck-assets", isDirectory: true)
        self.kvsEnvelopeReader = kvsEnvelopeReader
        self.kvsSynchronizer = kvsSynchronizer
        self.kvsPublisher = kvsPublisher
        self.accountStatusProvider = accountStatusProvider
        self.testSyncEngineConfigurator = testSyncEngineConfigurator
        self.skipSettingsReconcileForTesting = skipSettingsReconcileForTesting
    }

    public static func clearStoredChangeToken(
        containerIdentifier: String = AppGroupConfig.iCloudContainerID,
        defaults: UserDefaults = .standard
    ) {
        defaults.removeObject(forKey: Self.syncEngineStateKey(for: containerIdentifier))
        defaults.removeObject(forKey: Self.legacyZoneChangeTokenKey(for: containerIdentifier))
    }

    public func resetChangeToken() async {
        Self.clearStoredChangeToken(containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
        seenMessageIDs.removeAll()
        streamedMessageIDs.removeAll()
        fetchedEnvelopesByID.removeAll()
        knownRecordTimestamps.removeAll()
        hasListedZoneForCleanup = false
        serverRecordOverrides.removeAll()
        directZoneChangeToken = nil
        customZoneEnsured = false

        if isStarted, cloudKitAvailable {
            await syncEngine?.cancelOperations()
            syncEngine = nil
            delegateBridge = nil
            testSyncEngineConfigured = false
            if let configurator = testSyncEngineConfigurator {
                testSyncEngineConfigured = true
                configurator(nil)
            } else {
                configureSyncEngine(stateSerialization: nil)
            }
        }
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
        guard isStarted else { return }
        if triggerImmediateCleanup {
            _ = await runCleanupNow()
        } else {
            scheduleAutoCleanupIfNeeded(force: true)
        }
    }

    public func diagnostics() async -> ICloudDiagnostics {
        let kvsCount = kvs.dictionaryRepresentation.keys.reduce(into: 0) { count, key in
            if key.hasPrefix(Self.kvsKeyPrefix) { count += 1 }
        }
        return ICloudDiagnostics(
            accountStatus: accountStatusText,
            kvsKeyCount: kvsCount,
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
                let changedKeys = (notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]) ?? []
                Task {
                    await self?.handleKVSSettingsExternalChange(reason: reason, changedKeys: changedKeys)
                }
            }
        }

        let kvsSynced = synchronizeKVS()
        let hasUbiquityToken = FileManager.default.ubiquityIdentityToken != nil
        await refreshAccountStatusIfNeeded(force: true, kvsSynced: kvsSynced)

        guard cloudKitAvailable || hasUbiquityToken || kvsSynced else {
            isStarted = false
            throw SyncTransportError.notConnected
        }

        isStarted = true
        ensureSyncEngineConfiguredIfNeeded()
        iCloudLogger.info("iCloud hybrid transport started (KVS + CKSyncEngine): \(self.accountStatusText, privacy: .public)")

        if !skipSettingsReconcileForTesting {
            _ = await syncCleanupPolicyFromICloud()
            _ = await syncRelayURLFromICloud()
        }
        ingestKVSEnvelopes(emitAll: false)
        scheduleAutoCleanupIfNeeded(force: false)
    }

    public func stop() async {
        isStarted = false
        cloudKitAvailable = false
        lastAccountCheckTime = nil
        cloudKitCircuitOpenedAt = nil
        directZoneChangeToken = nil
        customZoneEnsured = false
        testSyncEngineConfigured = false
        accountStatusText = "已关闭"

        inFlightPullTask?.cancel()
        inFlightPullTask = nil
        autoCleanupTask?.cancel()
        autoCleanupTask = nil

        await syncEngine?.cancelOperations()
        syncEngine = nil
        delegateBridge = nil

        cleanupAllPendingAssets()
        pendingOutgoingEnvelopes.removeAll()
        serverRecordOverrides.removeAll()
        lastSendErrorByRecordID.removeAll()

        if let observer = kvsObserver {
            NotificationCenter.default.removeObserver(observer)
            kvsObserver = nil
        }
        hasIncomingStreamConsumer = false
        streamedMessageIDs.removeAll()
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

    /// Returns the exact JSON-encoded byte size of `envelope` as stored in `NSUbiquitousKeyValueStore`.
    public nonisolated static func encodedEnvelopeByteCount(_ envelope: SyncEnvelope) -> Int? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(envelope))?.count
    }

    /// Re-encodes and progressively downscales an image using ImageIO so the raw JPEG stays within
    /// `maxBytes` (default `maxKVSRawImageBytes`, guaranteeing the double-Base64 KVS envelope fits
    /// below `maxSingleEnvelopeBytes`).
    public nonisolated static func compactImageDataForKVS(
        from imageData: Data,
        maxBytes: Int = maxKVSRawImageBytes
    ) -> Data? {
        guard !imageData.isEmpty, maxBytes > 0 else { return nil }
        if imageData.count <= maxBytes {
            return imageData
        }
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value

        if let fullImage = CGImageSourceCreateImageAtIndex(source, 0, sourceOptions as CFDictionary) {
            let opaqueImage = ClipImageEncoding.flattenedOntoWhite(fullImage)
            for quality in [0.78, 0.65, 0.50, 0.35] {
                if let jpeg = ClipImageEncoding.jpegData(from: opaqueImage, quality: quality, orientation: orientation),
                   jpeg.count <= maxBytes {
                    return jpeg
                }
            }
        }

        for maxPixelSize in [1440, 1080, 800, 640, 480] {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                continue
            }
            let opaqueScaled = ClipImageEncoding.flattenedOntoWhite(scaled)
            for quality in [0.72, 0.55, 0.40, 0.28] {
                if let jpeg = ClipImageEncoding.jpegData(from: opaqueScaled, quality: quality),
                   jpeg.count <= maxBytes {
                    return jpeg
                }
            }
        }
        #endif
        return nil
    }

    /// Zero-schema instant push via `NSUbiquitousKeyValueStore` (works in TestFlight/Production
    /// even before CloudKit Dashboard Production schema is deployed, and for App Intents/Extensions).
    /// Prunes obsolete keys BEFORE writing the new key so we never transiently exceed Apple's 1 MiB KVS quota.
    @discardableResult
    public static func publishEnvelopeToKVSWithResult(
        _ envelope: SyncEnvelope,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        now: Date = Date()
    ) -> KVSPublishResult {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let encoded = try? enc.encode(envelope) else {
            return .encodingFailed
        }
        guard encoded.count <= maxSingleEnvelopeBytes else {
            return .payloadTooLarge(encodedBytes: encoded.count, limit: maxSingleEnvelopeBytes)
        }

        let key = kvsKeyPrefix + envelope.messageID.uuidString.lowercased()
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let dict = keyValueStore.dictionaryRepresentation
        var entries: [(key: String, sentAt: Date, size: Int)] = []
        for (k, value) in dict where k.hasPrefix(kvsKeyPrefix) && k != key {
            guard let data = value as? Data else {
                keyValueStore.removeObject(forKey: k)
                continue
            }
            let sentAt = (try? dec.decode(SyncEnvelope.self, from: data))?.sentAt ?? .distantPast
            entries.append((key: k, sentAt: sentAt, size: data.count))
        }
        entries.append((key: key, sentAt: envelope.sentAt, size: encoded.count))

        let keysToDelete = keysToPruneFromKVS(entries: entries, policy: cleanupPolicy, now: now)
        for obsoleteKey in keysToDelete where obsoleteKey != key {
            keyValueStore.removeObject(forKey: obsoleteKey)
        }

        keyValueStore.set(encoded, forKey: key)
        return keyValueStore.synchronize()
            ? .delivered(encodedBytes: encoded.count)
            : .synchronizeFailed(encodedBytes: encoded.count)
    }

    /// Zero-schema instant push via `NSUbiquitousKeyValueStore` (works in TestFlight/Production
    /// even before CloudKit Dashboard Production schema is deployed, and for App Intents/Extensions).
    @discardableResult
    public static func publishEnvelopeToKVS(
        _ envelope: SyncEnvelope,
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        cleanupPolicy: ICloudCleanupPolicy = .disabled,
        now: Date = Date()
    ) -> Bool {
        publishEnvelopeToKVSWithResult(
            envelope,
            keyValueStore: keyValueStore,
            cleanupPolicy: cleanupPolicy,
            now: now
        ).isDelivered
    }

    /// Zero-schema instant pull via `NSUbiquitousKeyValueStore`.
    /// Selects up to `limit` newest envelopes and returns them oldest-first marked as backfill.
    public static func readEnvelopesFromKVS(
        limit: Int = 8,
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> [SyncEnvelope] {
        _ = keyValueStore.synchronize()
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let dict = keyValueStore.dictionaryRepresentation
        var envelopes: [SyncEnvelope] = []
        for (key, value) in dict where key.hasPrefix(kvsKeyPrefix) {
            guard let data = value as? Data,
                  var env = try? dec.decode(SyncEnvelope.self, from: data) else {
                continue
            }
            env.isBackfill = true
            envelopes.append(env)
        }
        let newestBounded = envelopes
            .sorted { $0.sentAt > $1.sentAt }
            .prefix(max(0, limit))
        return newestBounded.sorted { $0.sentAt < $1.sentAt }
    }

    /// Returns `true` when `userInfo` contains a valid CloudKit remote notification payload.
    public nonisolated static func isCloudKitRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo) != nil
    }

    /// Direct one-shot CloudKit private-zone publish for short-lived processes
    /// (`SaveClipboardIntent`, `ShareViewController`) that cannot host a long-lived `CKSyncEngine`.
    @discardableResult
    public static func publishEnvelopeToCloudKit(
        _ envelope: SyncEnvelope,
        containerIdentifier: String = AppGroupConfig.iCloudContainerID
    ) async -> Bool {
        let container = CKContainer(identifier: containerIdentifier)
        do {
            let status = try await container.accountStatus()
            guard status == .available else { return false }
        } catch {
            iCloudLogger.warning("Direct CloudKit accountStatus failed: \(error.localizedDescription, privacy: .public)")
            return false
        }

        let built: (record: CKRecord, tempAssetURL: URL?)
        do {
            built = try Self.makeRecord(for: envelope)
        } catch {
            iCloudLogger.warning("Direct CloudKit makeRecord failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        defer {
            if let tempAssetURL = built.tempAssetURL {
                try? FileManager.default.removeItem(at: tempAssetURL)
            }
        }

        let database = container.privateCloudDatabase
        do {
            _ = try await database.save(built.record)
            return true
        } catch {
            guard Self.isZoneNotFound(error) else {
                iCloudLogger.warning("Direct CloudKit save failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
            do {
                _ = try await database.save(CKRecordZone(zoneID: customZoneID))
                _ = try await database.save(built.record)
                return true
            } catch {
                iCloudLogger.warning("Direct CloudKit zone/save retry failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
    }

    /// Handles a CloudKit remote notification by pulling recent changes and returning `true`
    /// if any new unseen envelopes arrived from either CloudKit or KVS.
    @discardableResult
    public func handleRemoteNotification() async -> Bool {
        guard isStarted else { return false }
        do {
            let report = try await pullRecentWithReport(limit: 8, userInitiated: false)
            return report.cloudKitCount > 0 || report.newKVSCount > 0
        } catch {
            iCloudLogger.warning("Remote notification pull failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func synchronizeKVS() -> Bool {
        if let synchronizer = kvsSynchronizer {
            return synchronizer()
        }
        return kvs.synchronize()
    }

    private func readKVSEnvelopes(limit: Int) -> [SyncEnvelope] {
        if let reader = kvsEnvelopeReader {
            let newestBounded = reader(limit)
                .sorted { $0.sentAt > $1.sentAt }
                .prefix(max(0, limit))
            return newestBounded
                .sorted { $0.sentAt < $1.sentAt }
                .map { envelope in
                    var tagged = envelope
                    tagged.isBackfill = true
                    return tagged
                }
        }
        return Self.readEnvelopesFromKVS(limit: limit, keyValueStore: kvs)
    }

    @discardableResult
    private func deliverKVSEnvelopes(_ envelopes: [SyncEnvelope], emitAll: Bool) -> Int {
        var newCount = 0
        for var env in envelopes.sorted(by: { $0.sentAt < $1.sentAt }) {
            env.isBackfill = true
            cacheFetchedEnvelope(env)
            if emitAll {
                seenMessageIDs.insert(env.messageID)
                if hasIncomingStreamConsumer {
                    continuation?.yield(env)
                    streamedMessageIDs.insert(env.messageID)
                }
                newCount += 1
            } else if seenMessageIDs.insert(env.messageID).inserted {
                if hasIncomingStreamConsumer {
                    continuation?.yield(env)
                    streamedMessageIDs.insert(env.messageID)
                }
                newCount += 1
            }
        }
        return newCount
    }

    private func ingestKVSEnvelopes(emitAll: Bool) {
        let envelopes = readKVSEnvelopes(limit: Self.maxKVSEnvelopes)
        _ = deliverKVSEnvelopes(envelopes, emitAll: emitAll)
    }

    private func publishToKVS(_ envelope: SyncEnvelope) -> KVSPublishResult {
        if let publisher = kvsPublisher {
            return publisher(envelope)
        }
        return Self.publishEnvelopeToKVSWithResult(
            envelope,
            keyValueStore: kvs,
            cleanupPolicy: cleanupPolicy
        )
    }

    private func kvsFailureSummary(_ result: KVSPublishResult) -> String {
        switch result {
        case .delivered:
            return ""
        case .payloadTooLarge(let encodedBytes, let limit):
            return "单条密文超 KVS 上限(\(Self.formatBytes(encodedBytes))/\(Self.formatBytes(limit)))"
        case .encodingFailed:
            return "KVS 编码失败"
        case .synchronizeFailed(let encodedBytes):
            return "KVS 写入同步失败(\(Self.formatBytes(encodedBytes)))"
        }
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        try await send(envelope, kvsFallback: nil)
    }

    /// Sends `envelope` via iCloud KVS (fast zero-schema path) and CloudKit (`CKSyncEngine` + direct fallback).
    /// When `envelope` exceeds the KVS single-record limit (e.g. high-res images > 420 KiB), `kvsFallback`
    /// (a compact re-encoded image envelope) is published to KVS while the full `envelope` uploads to CloudKit.
    public func send(_ envelope: SyncEnvelope, kvsFallback: SyncEnvelope?) async throws {
        guard isStarted else {
            lastUploadTime = Date()
            lastUploadResult = "失败：iCloud 通道未启动（\(accountStatusText)）"
            throw SyncTransportError.notConnected
        }

        // Fast zero-schema path: publish bounded envelopes to iCloud KVS so TestFlight/Production
        // syncs instantaneously even if CloudKit Production schema has not been deployed yet.
        var kvsResult = publishToKVS(envelope)
        var usedKVSFallback = false
        if case .payloadTooLarge = kvsResult, let kvsFallback {
            let fallbackResult = publishToKVS(kvsFallback)
            kvsResult = fallbackResult
            if fallbackResult.isDelivered {
                usedKVSFallback = true
                seenMessageIDs.insert(kvsFallback.messageID)
            }
        }
        let kvsDelivered = kvsResult.isDelivered
        seenMessageIDs.insert(envelope.messageID)

        let kvsDeliveredTag: String = if case .delivered(let bytes) = kvsResult {
            usedKVSFallback ? "压缩图 \(Self.formatBytes(bytes))" : Self.formatBytes(bytes)
        } else {
            ""
        }

        if !cloudKitAvailable {
            await refreshAccountStatusIfNeeded(force: false)
        }
        ensureSyncEngineConfiguredIfNeeded()

        guard cloudKitAvailable, let engine = syncEngine else {
            if kvsDelivered {
                lastUploadTime = Date()
                lastUploadResult = "已通过 iCloud KVS 同步（\(kvsDeliveredTag)）"
                return
            }
            let detail = kvsFailureSummary(kvsResult)
            lastUploadTime = Date()
            lastUploadResult = detail.isEmpty
                ? "失败：CloudKit 未就绪（\(accountStatusText)）"
                : "失败：\(detail) · CloudKit 未就绪"
            throw SyncTransportError.notConnected
        }
        if isCloudKitCircuitCurrentlyOpen(forceRetry: false) {
            if kvsDelivered {
                lastUploadTime = Date()
                lastUploadResult = "已通过 iCloud KVS 同步（\(kvsDeliveredTag) · CloudKit 冷却中）"
                return
            }
            let detail = kvsFailureSummary(kvsResult)
            lastUploadTime = Date()
            lastUploadResult = detail.isEmpty
                ? "失败：CloudKit 容器暂不可用（熔断冷却中）"
                : "失败：\(detail) · CloudKit 冷却中"
            throw SyncTransportError.sendFailed(lastUploadResult)
        }

        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: Self.customZoneID)
        pendingOutgoingEnvelopes[recordID] = envelope
        knownRecordTimestamps[recordID] = envelope.sentAt
        lastSendErrorByRecordID.removeValue(forKey: recordID)

        if !customZoneEnsured {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
        }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])

        do {
            try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
        } catch {
            if Self.isServerRejected(error) {
                // CKSyncEngine can fail with CKError 15 on database subscription setup even when
                // direct private-zone record saves succeed. Attempt direct save before circuit-breaking.
                if !skipSettingsReconcileForTesting,
                   await Self.publishEnvelopeToCloudKit(envelope, containerIdentifier: containerIdentifier) {
                    cloudKitCircuitOpenedAt = nil
                    customZoneEnsured = true
                    pendingOutgoingEnvelopes.removeValue(forKey: recordID)
                    cleanupPendingAsset(for: recordID)
                    lastUploadTime = Date()
                    lastUploadResult = "CloudKit 直传成功(\(Self.formatBytes(envelope.ciphertext.count)))"
                    return
                }
                cloudKitCircuitOpenedAt = Date()
                if kvsDelivered {
                    lastUploadTime = Date()
                    lastUploadResult = "已通过 iCloud KVS 同步（\(kvsDeliveredTag) · CloudKit 生产 Schema 待部署）"
                    return
                }
            }
            let desc = Self.shortError(error)
            lastUploadTime = Date()
            lastUploadResult = kvsDelivered
                ? "已通过 iCloud KVS 同步（\(kvsDeliveredTag) · CloudKit: \(desc)）"
                : "CKSyncEngine 上传失败(\(desc))"
            iCloudLogger.warning("CKSyncEngine sendChanges failed: \(error.localizedDescription, privacy: .public)")
            if kvsDelivered { return }
            throw SyncTransportError.sendFailed(lastUploadResult)
        }

        if let sendError = lastSendErrorByRecordID.removeValue(forKey: recordID) {
            if kvsDelivered {
                lastUploadTime = Date()
                lastUploadResult = "已通过 iCloud KVS 同步（\(kvsDeliveredTag) · CloudKit 降级）"
                return
            }
            throw SyncTransportError.sendFailed(sendError)
        }
    }

    /// Actively pulls recent changes via `CKSyncEngine.fetchChanges()` and flushes any pending sends.
    /// Concurrent pull requests are coalesced so periodic polling and user-triggered pulls never stampede CloudKit.
    public func pullRecentWithReport(limit: Int = 8, userInitiated: Bool = false) async throws -> ICloudPullReport {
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

        let kvsSyncOK = synchronizeKVS()
        if !skipSettingsReconcileForTesting {
            _ = await syncCleanupPolicyFromICloud()
            _ = await syncRelayURLFromICloud()
        }

        // Always pull zero-schema iCloud KVS envelopes first so TestFlight/Production works
        // even if CloudKit Production schema has not been deployed yet.
        let effectiveLimit = max(0, limit)
        let kvsEnvelopes = readKVSEnvelopes(limit: min(effectiveLimit, Self.maxKVSEnvelopes))
        let newKVSCount = deliverKVSEnvelopes(kvsEnvelopes, emitAll: false)

        if !cloudKitAvailable {
            await refreshAccountStatusIfNeeded(force: userInitiated, kvsSynced: kvsSyncOK)
        }
        ensureSyncEngineConfiguredIfNeeded()

        var fetchedCount = 0
        var ckErrorText: String?
        var ckServerRejected = false
        let circuitOpen = isCloudKitCircuitCurrentlyOpen(forceRetry: userInitiated)

        if cloudKitAvailable, !circuitOpen, let engine = syncEngine {
            isCapturingPull = true
            activePullFetchedIDs.removeAll(keepingCapacity: true)
            activePullFetchError = nil
            defer {
                isCapturingPull = false
                activePullFetchedIDs.removeAll(keepingCapacity: true)
            }

            do {
                try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .all))
                cloudKitCircuitOpenedAt = nil
                fetchedCount = activePullFetchedIDs.count
                ckErrorText = activePullFetchError
            } catch {
                if Self.isServerRejected(error), !skipSettingsReconcileForTesting {
                    // CKSyncEngine often throws CKError 15 when saving its automatic database subscription
                    // (CKModifySubscriptionsOperation) even though direct zone fetches work normally.
                    do {
                        let directFetched = try await fetchZoneChangesDirectly(limit: effectiveLimit)
                        cloudKitCircuitOpenedAt = nil
                        fetchedCount = directFetched
                        ckErrorText = nil
                    } catch {
                        if Self.isServerRejected(error) {
                            cloudKitCircuitOpenedAt = Date()
                            ckServerRejected = true
                        }
                        ckErrorText = Self.shortError(error)
                        iCloudLogger.warning("Direct CloudKit zone fetch fallback failed: \(error.localizedDescription, privacy: .public)")
                    }
                } else {
                    if Self.isServerRejected(error) {
                        cloudKitCircuitOpenedAt = Date()
                        ckServerRejected = true
                    }
                    ckErrorText = Self.shortError(error)
                    iCloudLogger.warning("CKSyncEngine fetchChanges failed: \(error.localizedDescription, privacy: .public)")
                }
            }

            // Opportunistically flush any pending outgoing records or zone saves.
            if !ckServerRejected, (!engine.state.pendingRecordZoneChanges.isEmpty || !engine.state.pendingDatabaseChanges.isEmpty) {
                try? await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
            }
        } else if !cloudKitAvailable {
            ckErrorText = accountStatusText
        }

        // Exclude envelopes already yielded to `incomingStream` so callers passing `report.envelopes`
        // to `handleIncomingBatch` never double-process records already delivered via the stream.
        let result = fetchedEnvelopesByID.values
            .filter { !streamedMessageIDs.contains($0.messageID) }
            .sorted { $0.sentAt > $1.sentAt }
            .prefix(effectiveLimit)
            .sorted { $0.sentAt < $1.sentAt }
            .map { envelope in
                var tagged = envelope
                tagged.isBackfill = true
                return tagged
            }

        // When CloudKit Production rejects schema creation (CKError 15) but KVS is active,
        // treat KVS as healthy primary sync and suppress scary CKError 15 banner.
        let effectiveCloudKitError: String? = (ckServerRejected && kvsSyncOK) ? nil : ckErrorText
        let deliveredCount = max(result.count, newKVSCount + fetchedCount)

        lastPullTime = Date()
        if let effectiveCloudKitError {
            lastPullResult = "KVS \(kvsEnvelopes.count) 条 · CKSyncEngine 失败(\(effectiveCloudKitError))"
        } else if ckServerRejected {
            lastPullResult = "iCloud KVS \(kvsEnvelopes.count) 条（CloudKit 生产 Schema 待部署）"
        } else if fetchedCount > 0 || !kvsEnvelopes.isEmpty {
            lastPullResult = "iCloud 拉取 \(deliveredCount) 条（KVS \(kvsEnvelopes.count) / CK \(fetchedCount)）"
        } else {
            lastPullResult = "iCloud 已最新"
        }
        iCloudLogger.info("iCloud pull result: \(self.lastPullResult, privacy: .public)")

        scheduleAutoCleanupIfNeeded(force: false)

        return ICloudPullReport(
            envelopes: result,
            kvsCount: kvsEnvelopes.count,
            newKVSCount: newKVSCount,
            cloudKitCount: fetchedCount,
            kvsSyncOK: kvsSyncOK,
            cloudKitError: effectiveCloudKitError
        )
    }

    /// Runs cleanup immediately according to the active `cleanupPolicy`, pruning old records in
    /// the CloudKit private custom zone (`ClipNestSyncZone`) via `CKSyncEngine`.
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

        var deletedCK = 0
        var ckErrorText: String?
        if isStarted, cloudKitAvailable {
            ensureSyncEngineConfiguredIfNeeded()
        }
        if isStarted, cloudKitAvailable, !isCloudKitCircuitCurrentlyOpen(forceRetry: false), let engine = syncEngine {
            do {
                if !hasListedZoneForCleanup, !skipSettingsReconcileForTesting {
                    try await listZoneRecordTimestampsForCleanup()
                }
                if knownRecordTimestamps.isEmpty {
                    try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .all))
                }
                let records = knownRecordTimestamps.map { (id: $0.key, sentAt: $0.value) }
                let toDelete = activePolicy.recordIDsToDelete(from: records, now: now)
                if !toDelete.isEmpty {
                    engine.state.add(pendingRecordZoneChanges: toDelete.map { .deleteRecord($0) })
                    try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .all))
                    for id in toDelete {
                        knownRecordTimestamps.removeValue(forKey: id)
                        if let uuid = UUID(uuidString: id.recordName) {
                            fetchedEnvelopesByID.removeValue(forKey: uuid)
                        }
                    }
                    deletedCK = toDelete.count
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
            lastCleanupResult = "CK 清理失败(\(ckErrorText))"
        } else if deletedCK > 0 {
            lastCleanupResult = "已清理 CK \(deletedCK) 条"
        } else {
            lastCleanupResult = "无需清理（\(activePolicy.summaryText)）"
        }
        iCloudLogger.info("iCloud cleanup result: \(self.lastCleanupResult, privacy: .public)")

        return ICloudCleanupReport(
            policy: activePolicy,
            deletedKVSCount: 0,
            deletedCloudKitCount: deletedCK,
            errorDescription: ckErrorText
        )
    }

    /// Lists every record's `sentAt` (no ciphertext or assets) so cleanup also sees clips uploaded
    /// before this launch or by other devices.
    private func listZoneRecordTimestampsForCleanup() async throws {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        var cursor: CKServerChangeToken?
        do {
            while true {
                let batch = try await database.recordZoneChanges(
                    inZoneWith: Self.customZoneID,
                    since: cursor,
                    desiredKeys: ["sentAt"],
                    resultsLimit: 200
                )
                for (recordID, result) in batch.modificationResultsByID {
                    guard case .success(let modification) = result,
                          modification.record.recordType == Self.recordType,
                          let sentAt = modification.record["sentAt"] as? Date else {
                        continue
                    }
                    knownRecordTimestamps[recordID] = sentAt
                }
                for deletion in batch.deletions {
                    knownRecordTimestamps.removeValue(forKey: deletion.recordID)
                }
                cursor = batch.changeToken
                guard batch.moreComing else { break }
            }
        } catch {
            guard Self.isZoneNotFound(error) else { throw error }
        }
        hasListedZoneForCleanup = true
    }

    /// Convenience wrapper returning only envelopes.
    @discardableResult
    public func pullRecent(limit: Int = 8, userInitiated: Bool = false) async throws -> [SyncEnvelope] {
        try await pullRecentWithReport(limit: limit, userInitiated: userInitiated).envelopes
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        hasIncomingStreamConsumer = true
        return stream!
    }

    // MARK: - CKSyncEngine Configuration & Delegate Handling

    private func ensureSyncEngineConfiguredIfNeeded() {
        guard cloudKitAvailable, syncEngine == nil else { return }
        if let configurator = testSyncEngineConfigurator {
            guard !testSyncEngineConfigured else { return }
            let savedState = Self.loadStateSerialization(
                containerIdentifier: containerIdentifier,
                defaults: changeTokenDefaults
            )
            testSyncEngineConfigured = true
            configurator(savedState)
            return
        }
        let savedState = Self.loadStateSerialization(
            containerIdentifier: containerIdentifier,
            defaults: changeTokenDefaults
        )
        configureSyncEngine(stateSerialization: savedState)
    }

    private func fetchZoneChangesDirectly(limit: Int) async throws -> Int {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        var newlyFetched: [SyncEnvelope] = []
        var cursor = directZoneChangeToken
        let pageLimit = max(20, limit * 2)
        var pagesFetched = 0

        while pagesFetched < 4 {
            pagesFetched += 1
            do {
                let batch = try await database.recordZoneChanges(
                    inZoneWith: Self.customZoneID,
                    since: cursor,
                    desiredKeys: nil,
                    resultsLimit: pageLimit
                )
                for (_, result) in batch.modificationResultsByID {
                    guard case .success(let modification) = result else { continue }
                    let record = modification.record
                    guard record.recordType == Self.recordType,
                          var envelope = Self.decodeEnvelope(from: record) else {
                        continue
                    }
                    envelope.isBackfill = true
                    knownRecordTimestamps[record.recordID] = envelope.sentAt
                    cacheFetchedEnvelope(envelope)
                    newlyFetched.append(envelope)
                }
                for deletion in batch.deletions {
                    knownRecordTimestamps.removeValue(forKey: deletion.recordID)
                    if let uuid = UUID(uuidString: deletion.recordID.recordName) {
                        fetchedEnvelopesByID.removeValue(forKey: uuid)
                        seenMessageIDs.remove(uuid)
                        streamedMessageIDs.remove(uuid)
                    }
                }
                cursor = batch.changeToken
                directZoneChangeToken = cursor
                customZoneEnsured = true
                if !batch.moreComing {
                    break
                }
            } catch {
                if Self.isZoneNotFound(error) {
                    customZoneEnsured = false
                    directZoneChangeToken = nil
                    return 0
                }
                if (error as? CKError)?.code == .changeTokenExpired, cursor != nil {
                    cursor = nil
                    directZoneChangeToken = nil
                    continue
                }
                throw error
            }
        }

        let ordered = newlyFetched.sorted { $0.sentAt < $1.sentAt }
        var deliveredCount = 0
        for env in ordered {
            if seenMessageIDs.insert(env.messageID).inserted {
                deliveredCount += 1
                if hasIncomingStreamConsumer {
                    continuation?.yield(env)
                    streamedMessageIDs.insert(env.messageID)
                }
            }
        }
        return deliveredCount
    }

    private func configureSyncEngine(stateSerialization: CKSyncEngine.State.Serialization?) {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        let bridge = SyncEngineDelegateBridge(transport: self)
        var configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: stateSerialization,
            delegate: bridge
        )
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        if stateSerialization == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
        }
        self.delegateBridge = bridge
        self.syncEngine = engine
    }

    fileprivate func handleSyncEngineEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let stateUpdate):
            Self.saveStateSerialization(
                stateUpdate.stateSerialization,
                containerIdentifier: containerIdentifier,
                defaults: changeTokenDefaults
            )

        case .accountChange(let accountChange):
            handleAccountChange(accountChange, syncEngine: syncEngine)

        case .fetchedDatabaseChanges(let fetchedDatabaseChanges):
            handleFetchedDatabaseChanges(fetchedDatabaseChanges, syncEngine: syncEngine)

        case .fetchedRecordZoneChanges(let fetchedZoneChanges):
            handleFetchedRecordZoneChanges(fetchedZoneChanges)

        case .sentDatabaseChanges(let sentDatabaseChanges):
            handleSentDatabaseChanges(sentDatabaseChanges)

        case .sentRecordZoneChanges(let sentZoneChanges):
            handleSentRecordZoneChanges(sentZoneChanges, syncEngine: syncEngine)

        case .didFetchRecordZoneChanges(let didFetch):
            if let error = didFetch.error {
                if Self.isZoneNotFound(error) {
                    customZoneEnsured = false
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
                } else if Self.isServerRejected(error) {
                    cloudKitCircuitOpenedAt = Date()
                }
                if isCapturingPull {
                    activePullFetchError = Self.shortError(error)
                }
                iCloudLogger.warning("CKSyncEngine zone fetch error: \(error.localizedDescription, privacy: .public)")
            }

        case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchChanges, .willSendChanges, .didSendChanges:
            break

        @unknown default:
            break
        }
    }

    fileprivate func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = context.options.scope
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pendingChanges.isEmpty else { return nil }

        var recordsToSave: [CKRecord] = []
        var recordIDsToDelete: [CKRecord.ID] = []
        var staleChangesToRemove: [CKSyncEngine.PendingRecordZoneChange] = []

        for change in pendingChanges {
            switch change {
            case .saveRecord(let recordID):
                guard let envelope = pendingOutgoingEnvelopes[recordID] else {
                    staleChangesToRemove.append(change)
                    continue
                }
                let baseRecord = serverRecordOverrides.removeValue(forKey: recordID)
                do {
                    let built = try Self.makeRecord(
                        for: envelope,
                        baseRecord: baseRecord,
                        assetDirectory: assetTempDirectory
                    )
                    if let tempURL = built.tempAssetURL {
                        cleanupPendingAsset(for: recordID)
                        pendingAssetURLs[recordID] = tempURL
                    }
                    recordsToSave.append(built.record)
                } catch {
                    iCloudLogger.warning("Failed to prepare CKRecord for \(recordID.recordName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    lastSendErrorByRecordID[recordID] = Self.shortError(error)
                    pendingOutgoingEnvelopes.removeValue(forKey: recordID)
                    staleChangesToRemove.append(change)
                }

            case .deleteRecord(let recordID):
                recordIDsToDelete.append(recordID)

            @unknown default:
                break
            }
        }

        if !staleChangesToRemove.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: staleChangesToRemove)
        }

        guard !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(
            recordsToSave: recordsToSave,
            recordIDsToDelete: recordIDsToDelete,
            atomicByZone: false
        )
    }

    private func handleAccountChange(
        _ change: CKSyncEngine.Event.AccountChange,
        syncEngine: CKSyncEngine
    ) {
        switch change.changeType {
        case .signIn:
            cloudKitAvailable = true
            cloudKitCircuitOpenedAt = nil
            accountStatusText = "CloudKit 可用 · CKSyncEngine"
            ensureSyncEngineConfiguredIfNeeded()
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
            iCloudLogger.info("CKSyncEngine account signed in")

        case .signOut:
            cloudKitAvailable = false
            customZoneEnsured = false
            directZoneChangeToken = nil
            seenMessageIDs.removeAll()
            streamedMessageIDs.removeAll()
            fetchedEnvelopesByID.removeAll()
            knownRecordTimestamps.removeAll()
            hasListedZoneForCleanup = false
            pendingOutgoingEnvelopes.removeAll()
            serverRecordOverrides.removeAll()
            cleanupAllPendingAssets()
            accountStatusText = "未登录 iCloud"
            iCloudLogger.info("CKSyncEngine account signed out")

        case .switchAccounts:
            cloudKitAvailable = true
            cloudKitCircuitOpenedAt = nil
            customZoneEnsured = false
            directZoneChangeToken = nil
            seenMessageIDs.removeAll()
            streamedMessageIDs.removeAll()
            fetchedEnvelopesByID.removeAll()
            knownRecordTimestamps.removeAll()
            hasListedZoneForCleanup = false
            pendingOutgoingEnvelopes.removeAll()
            serverRecordOverrides.removeAll()
            cleanupAllPendingAssets()
            Self.clearStoredChangeToken(containerIdentifier: containerIdentifier, defaults: changeTokenDefaults)
            ensureSyncEngineConfiguredIfNeeded()
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
            accountStatusText = "CloudKit 账户已切换"
            iCloudLogger.info("CKSyncEngine account switched")

        @unknown default:
            break
        }
    }

    private func handleFetchedDatabaseChanges(
        _ changes: CKSyncEngine.Event.FetchedDatabaseChanges,
        syncEngine: CKSyncEngine
    ) {
        for deletion in changes.deletions where deletion.zoneID == Self.customZoneID {
            customZoneEnsured = false
            directZoneChangeToken = nil
            seenMessageIDs.removeAll()
            streamedMessageIDs.removeAll()
            fetchedEnvelopesByID.removeAll()
            knownRecordTimestamps.removeAll()
            hasListedZoneForCleanup = false
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
            iCloudLogger.info("Custom CloudKit zone deleted remotely; re-scheduling zone creation")
        }
    }

    private func handleFetchedRecordZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var newlyFetched: [SyncEnvelope] = []
        for modification in changes.modifications {
            let record = modification.record
            guard record.recordType == Self.recordType else { continue }
            if var envelope = Self.decodeEnvelope(from: record) {
                envelope.isBackfill = true
                knownRecordTimestamps[record.recordID] = envelope.sentAt
                cacheFetchedEnvelope(envelope)
                newlyFetched.append(envelope)
                if isCapturingPull {
                    activePullFetchedIDs.insert(envelope.messageID)
                }
            }
        }

        for deletion in changes.deletions {
            knownRecordTimestamps.removeValue(forKey: deletion.recordID)
            if let uuid = UUID(uuidString: deletion.recordID.recordName) {
                fetchedEnvelopesByID.removeValue(forKey: uuid)
                seenMessageIDs.remove(uuid)
                streamedMessageIDs.remove(uuid)
            }
        }

        let ordered = newlyFetched.sorted { $0.sentAt < $1.sentAt }
        for env in ordered {
            if seenMessageIDs.insert(env.messageID).inserted {
                if hasIncomingStreamConsumer {
                    continuation?.yield(env)
                    streamedMessageIDs.insert(env.messageID)
                }
            }
        }

        if !ordered.isEmpty {
            lastPullTime = Date()
            lastPullResult = "CKSyncEngine 收到 \(ordered.count) 条变更"
        }
    }

    private func handleSentDatabaseChanges(_ sent: CKSyncEngine.Event.SentDatabaseChanges) {
        for zone in sent.savedZones where zone.zoneID == Self.customZoneID {
            customZoneEnsured = true
            cloudKitCircuitOpenedAt = nil
        }
        for failure in sent.failedZoneSaves where failure.zone.zoneID == Self.customZoneID {
            if Self.isServerRejected(failure.error) {
                cloudKitCircuitOpenedAt = Date()
            }
            iCloudLogger.warning("CKSyncEngine zone save failed: \(failure.error.localizedDescription, privacy: .public)")
        }
    }

    private func handleSentRecordZoneChanges(
        _ sent: CKSyncEngine.Event.SentRecordZoneChanges,
        syncEngine: CKSyncEngine
    ) {
        if !sent.savedRecords.isEmpty {
            cloudKitCircuitOpenedAt = nil
            customZoneEnsured = true
            var totalBytes = 0
            for record in sent.savedRecords {
                if let env = pendingOutgoingEnvelopes.removeValue(forKey: record.recordID) {
                    totalBytes += env.ciphertext.count
                    knownRecordTimestamps[record.recordID] = env.sentAt
                }
                cleanupPendingAsset(for: record.recordID)
                lastSendErrorByRecordID.removeValue(forKey: record.recordID)
            }
            lastUploadTime = Date()
            lastUploadResult = "CKSyncEngine 成功(\(sent.savedRecords.count) 条 · \(Self.formatBytes(totalBytes)))"
            sendsSinceLastCleanup += sent.savedRecords.count
            scheduleAutoCleanupIfNeeded(force: false)
        }

        for deletedID in sent.deletedRecordIDs {
            knownRecordTimestamps.removeValue(forKey: deletedID)
            if let uuid = UUID(uuidString: deletedID.recordName) {
                fetchedEnvelopesByID.removeValue(forKey: uuid)
            }
        }

        var retryRecordChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        var needsZoneSave = false

        for failure in sent.failedRecordSaves {
            let recordID = failure.record.recordID
            let error = failure.error
            switch error.code {
            case .zoneNotFound, .userDeletedZone:
                customZoneEnsured = false
                needsZoneSave = true
                if pendingOutgoingEnvelopes[recordID] != nil {
                    retryRecordChanges.append(.saveRecord(recordID))
                }
                lastUploadTime = Date()
                lastUploadResult = "CKSyncEngine 重建 Zone 重试中"

            case .serverRecordChanged:
                if let serverRecord = error.serverRecord, pendingOutgoingEnvelopes[recordID] != nil {
                    serverRecordOverrides[recordID] = serverRecord
                    retryRecordChanges.append(.saveRecord(recordID))
                } else {
                    pendingOutgoingEnvelopes.removeValue(forKey: recordID)
                    cleanupPendingAsset(for: recordID)
                }
                lastUploadTime = Date()
                lastUploadResult = "CKSyncEngine 合并冲突重试中"

            case .serverRejectedRequest:
                cloudKitCircuitOpenedAt = Date()
                let desc = Self.shortError(error)
                lastUploadTime = Date()
                lastUploadResult = "CKSyncEngine 拒绝(\(desc))"
                lastSendErrorByRecordID[recordID] = lastUploadResult
                pendingOutgoingEnvelopes.removeValue(forKey: recordID)
                cleanupPendingAsset(for: recordID)

            case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy:
                // CKSyncEngine automatically retries transient errors when kept in pending changes.
                let desc = Self.shortError(error)
                lastUploadTime = Date()
                lastUploadResult = "CKSyncEngine 暂缓重试(\(desc))"

            default:
                let desc = Self.shortError(error)
                lastUploadTime = Date()
                lastUploadResult = "CKSyncEngine 失败(\(desc))"
                lastSendErrorByRecordID[recordID] = lastUploadResult
                pendingOutgoingEnvelopes.removeValue(forKey: recordID)
                cleanupPendingAsset(for: recordID)
            }
            iCloudLogger.warning("CKSyncEngine record save failed (\(recordID.recordName, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }

        if needsZoneSave {
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.customZoneID))])
        }
        if !retryRecordChanges.isEmpty {
            syncEngine.state.add(pendingRecordZoneChanges: retryRecordChanges)
        }
    }

    // MARK: - Settings-Only iCloud KVS Observer

    private func handleKVSSettingsExternalChange(reason: Int?, changedKeys: [String]) async {
        let settingsKeys: Set<String> = [
            ICloudCleanupPolicy.iCloudKVSKey,
            ICloudRelayURLSync.iCloudKVSKey,
        ]
        let touchesSettings = changedKeys.isEmpty || changedKeys.contains(where: { settingsKeys.contains($0) })
        let touchesEnvelopes = changedKeys.isEmpty || changedKeys.contains(where: { $0.hasPrefix(Self.kvsKeyPrefix) })

        if reason == NSUbiquitousKeyValueStoreAccountChange {
            await refreshAccountStatusIfNeeded(force: true)
        }
        if touchesSettings {
            _ = await syncCleanupPolicyFromICloud()
            _ = await syncRelayURLFromICloud()
        }
        if touchesEnvelopes {
            ingestKVSEnvelopes(emitAll: false)
        }
    }

    // MARK: - Record Encoding / Decoding (Inline + CKAsset)

    internal static func makeRecord(
        for envelope: SyncEnvelope,
        baseRecord: CKRecord? = nil,
        assetDirectory: URL? = nil
    ) throws -> (record: CKRecord, tempAssetURL: URL?) {
        let recordID = CKRecord.ID(recordName: envelope.messageID.uuidString, zoneID: customZoneID)
        let record = baseRecord ?? CKRecord(recordType: recordType, recordID: recordID)
        record["version"] = envelope.version as CKRecordValue
        record["roomID"] = envelope.roomID as CKRecordValue
        record["senderDeviceID"] = envelope.senderDeviceID as CKRecordValue
        record["sentAt"] = envelope.sentAt as CKRecordValue

        if envelope.ciphertext.count <= inlineCiphertextLimitBytes {
            record["ciphertext"] = envelope.ciphertext as CKRecordValue
            record["ciphertextAsset"] = nil
            return (record, nil)
        } else {
            let dir = assetDirectory ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("clipnest-ck-assets", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("\(envelope.messageID.uuidString.lowercased()).bin")
            try envelope.ciphertext.write(to: fileURL, options: .atomic)
            record["ciphertext"] = Data() as CKRecordValue
            record["ciphertextAsset"] = CKAsset(fileURL: fileURL)
            return (record, fileURL)
        }
    }

    internal static func decodeEnvelope(from record: CKRecord) -> SyncEnvelope? {
        guard record.recordType == recordType,
              let version = record["version"] as? Int,
              let roomID = record["roomID"] as? String,
              let senderDeviceID = record["senderDeviceID"] as? String,
              let sentAt = record["sentAt"] as? Date,
              let messageID = UUID(uuidString: record.recordID.recordName) else {
            return nil
        }

        let ciphertext: Data
        if let asset = record["ciphertextAsset"] as? CKAsset,
           let fileURL = asset.fileURL,
           let assetData = try? Data(contentsOf: fileURL),
           !assetData.isEmpty {
            ciphertext = assetData
        } else if let inline = record["ciphertext"] as? Data {
            ciphertext = inline
        } else {
            return nil
        }

        return SyncEnvelope(
            version: version,
            messageID: messageID,
            roomID: roomID,
            senderDeviceID: senderDeviceID,
            sentAt: sentAt,
            ciphertext: ciphertext
        )
    }

    // MARK: - State Serialization Persistence

    internal static func syncEngineStateKey(for containerIdentifier: String) -> String {
        "\(syncEngineStateKeyPrefix)\(containerIdentifier).\(customZoneID.zoneName)"
    }

    private static func legacyZoneChangeTokenKey(for containerIdentifier: String) -> String {
        "\(legacyZoneChangeTokenKeyPrefix)\(containerIdentifier).\(customZoneID.zoneName)"
    }

    internal static func loadStateSerialization(
        containerIdentifier: String,
        defaults: UserDefaults
    ) -> CKSyncEngine.State.Serialization? {
        let key = syncEngineStateKey(for: containerIdentifier)
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    internal static func saveStateSerialization(
        _ serialization: CKSyncEngine.State.Serialization?,
        containerIdentifier: String,
        defaults: UserDefaults
    ) {
        let key = syncEngineStateKey(for: containerIdentifier)
        guard let serialization else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(serialization) {
            defaults.set(data, forKey: key)
        }
    }

    // MARK: - Account Status, Circuit Breaker & Cleanup Scheduling

    private func cacheFetchedEnvelope(_ envelope: SyncEnvelope) {
        fetchedEnvelopesByID[envelope.messageID] = envelope
        if fetchedEnvelopesByID.count > Self.maxCachedEnvelopes {
            let overflow = fetchedEnvelopesByID.count - Self.maxCachedEnvelopes
            let oldestIDs = fetchedEnvelopesByID.values
                .sorted { $0.sentAt < $1.sentAt }
                .prefix(overflow)
                .map(\.messageID)
            for id in oldestIDs {
                fetchedEnvelopesByID.removeValue(forKey: id)
            }
        }
    }

    private func cleanupPendingAsset(for recordID: CKRecord.ID) {
        if let url = pendingAssetURLs.removeValue(forKey: recordID) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func cleanupAllPendingAssets() {
        for url in pendingAssetURLs.values {
            try? FileManager.default.removeItem(at: url)
        }
        pendingAssetURLs.removeAll()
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

    private func refreshAccountStatusIfNeeded(
        force: Bool,
        kvsSynced: Bool? = nil
    ) async {
        let now = Date()
        if !force {
            if cloudKitAvailable {
                if isStarted {
                    ensureSyncEngineConfiguredIfNeeded()
                }
                return
            }
            if let lastCheck = lastAccountCheckTime,
               now.timeIntervalSince(lastCheck) < Self.accountRecheckInterval {
                return
            }
        }
        lastAccountCheckTime = now

        let effectiveKVSSynced = kvsSynced ?? synchronizeKVS()

        var ckOK = false
        var ckStatusLabel = ""
        do {
            let status: CKAccountStatus
            if let provider = accountStatusProvider {
                status = try await provider()
            } else {
                let container = CKContainer(identifier: containerIdentifier)
                status = try await container.accountStatus()
            }
            switch status {
            case .available:
                ckOK = true
                ckStatusLabel = "CloudKit 可用 (CKSyncEngine)"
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
        accountStatusText = "\(ckStatusLabel) · 设置同步 \(effectiveKVSSynced ? "就绪" : "未同步")"
        if isStarted {
            ensureSyncEngineConfiguredIfNeeded()
        }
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
