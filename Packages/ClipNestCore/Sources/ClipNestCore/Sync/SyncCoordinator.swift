import CryptoKit
import Foundation

public enum SyncDiagnosticEvent: Equatable, Sendable {
    case decryptionFailed(senderDeviceID: String, channel: SyncChannelKind)
    case mediaReady(itemID: UUID, localFileName: String)
    case mediaTransferFailed(itemID: UUID, reason: String)
    case ocrCompleted(itemID: UUID)
}

public enum LANLinkKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case wifi
    case wired
    case peerToPeer
    case loopback
    case other

    public var displayName: String {
        switch self {
        case .wifi: return "Wi-Fi 局域网"
        case .wired: return "有线局域网"
        case .peerToPeer: return "P2P 直连 (AWDL)"
        case .loopback: return "本机回环"
        case .other: return "局域网直连"
        }
    }
}

public struct LANConnectionDetails: Equatable, Sendable {
    public let readyPeerCount: Int
    public let activeLinks: Set<LANLinkKind>
    public let interfaceNames: [String]
    public let preferPeerToPeer: Bool

    public init(
        readyPeerCount: Int = 0,
        activeLinks: Set<LANLinkKind> = [],
        interfaceNames: [String] = [],
        preferPeerToPeer: Bool = false
    ) {
        self.readyPeerCount = readyPeerCount
        self.activeLinks = activeLinks
        self.interfaceNames = interfaceNames
        self.preferPeerToPeer = preferPeerToPeer
    }

    public var isConnected: Bool { readyPeerCount > 0 }
    public var usesPeerToPeer: Bool { activeLinks.contains(.peerToPeer) }
    public var usesLocalNetwork: Bool {
        activeLinks.contains(.wifi) || activeLinks.contains(.wired) || activeLinks.contains(.other)
    }
    public var isPurePeerToPeer: Bool { usesPeerToPeer && !usesLocalNetwork }

    public var shortLabel: String {
        guard isConnected else { return preferPeerToPeer ? "等待 P2P" : "等待设备" }
        if usesPeerToPeer && usesLocalNetwork { return "Wi-Fi + P2P" }
        if usesPeerToPeer { return "P2P 直连" }
        if activeLinks.contains(.wired) && !activeLinks.contains(.wifi) { return "有线直连" }
        if activeLinks.contains(.wifi) { return "Wi-Fi 直连" }
        if activeLinks.contains(.loopback) { return "本机回环" }
        return "已连接"
    }

    public var detailLabel: String {
        guard isConnected else {
            return preferPeerToPeer ? "等待近距离 P2P 设备（不尝试 Wi-Fi）" : "等待同房间设备"
        }
        if usesPeerToPeer && usesLocalNetwork { return "Wi-Fi + P2P 双链路 (AWDL)" }
        if usesPeerToPeer { return "P2P 点对点直连 (AWDL)" }
        if activeLinks.contains(.wired) && !activeLinks.contains(.wifi) { return "有线局域网直连" }
        if activeLinks.contains(.wifi) { return "Wi-Fi 局域网直连" }
        if activeLinks.contains(.loopback) { return "本机回环直连" }
        return "局域网直连"
    }
}

public struct SyncRuntimeStatus: Equatable, Sendable {
    public let lanConnected: Bool
    public let lanDetails: LANConnectionDetails
    public let relayConnected: Bool
    public let cloudKitAvailable: Bool

    public init(
        lanConnected: Bool,
        lanDetails: LANConnectionDetails = LANConnectionDetails(),
        relayConnected: Bool,
        cloudKitAvailable: Bool
    ) {
        self.lanConnected = lanConnected
        self.lanDetails = lanDetails
        self.relayConnected = relayConnected
        self.cloudKitAvailable = cloudKitAvailable
    }
}

public struct SyncDeliveryReport: Equatable, Sendable {
    public let item: ClipItem
    public let realtimeChannelUsed: SyncChannelKind?
    public let realtimeChannelsUsed: Set<SyncChannelKind>
    public let archivedToCloudKit: Bool
    public let cloudError: String?

    public init(
        item: ClipItem,
        realtimeChannelUsed: SyncChannelKind?,
        realtimeChannelsUsed: Set<SyncChannelKind>? = nil,
        archivedToCloudKit: Bool,
        cloudError: String? = nil
    ) {
        self.item = item
        self.realtimeChannelUsed = realtimeChannelUsed
        if let realtimeChannelsUsed {
            self.realtimeChannelsUsed = realtimeChannelsUsed
        } else if let realtimeChannelUsed {
            self.realtimeChannelsUsed = [realtimeChannelUsed]
        } else {
            self.realtimeChannelsUsed = []
        }
        self.archivedToCloudKit = archivedToCloudKit
        self.cloudError = cloudError
    }
}

/// Orchestrates local persistence, E2EE encryption, multi-transport routing (LAN + Relay + CloudKit + Encrypted Media Blobs),
/// and UUID-based deduplication across all devices.
public actor SyncCoordinator {
    /// Payloads larger than 384 KiB are offloaded to encrypted Relay blob storage so nested Base64 + AES-GCM
    /// envelopes always stay safely below Cloudflare Workers' 1 MiB WebSocket message cap.
    public static let inlineRelayThresholdBytes = 384 * 1024

    /// Maximum image payload size synced through iCloud CloudKit (`CKAsset` offloads payloads > 256 KiB;
    /// KVS fast path automatically skips envelopes > 420 KiB).
    public static let maxCloudKitImageBytes = 10 * 1024 * 1024

    public let deviceID: String
    public let deviceName: String

    private let store: any ClipStore
    private let mediaStore: MediaFileStore
    private let crypto: E2EECrypto
    private let lanTransport: (any SyncTransport)?
    private let relayTransport: (any SyncTransport)?
    private let cloudKitTransport: (any SyncTransport)?
    private let blobClient: RelayBlobClient?
    private var onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?
    private var onRemoteItemReceivedWithSource: (@Sendable (ClipItem, SyncChannelKind, SyncReceiveSource) async -> Void)?
    private var onDiagnosticEvent: (@Sendable (SyncDiagnosticEvent) async -> Void)?

    private var listenerTasks: [Task<Void, Never>] = []
    private var inFlightBlobDownloads: [UUID: (token: UUID, contentHash: String, blobID: String, task: Task<URL?, Never>)] = [:]
    private var inFlightOCRTasks: [UUID: Task<Void, Never>] = [:]
    private var ocrRecognizer: @Sendable (Data) async -> String? = { data in
        await ImageOCRService.recognizeText(from: data)
    }
    private var inFlightMessageIDs: Set<UUID> = []
    private var hlcClock: HybridLogicalClock
    private var isStopped = false
    private var lanDeliveryCounter: Int = 0
    private var lastLANDeliveryInstant: ContinuousClock.Instant?
    private var lanActivityCounter: Int = 0
    private var lastLANActivityInstant: ContinuousClock.Instant?
    private var lastLANPullReplyByPeer: [String: ContinuousClock.Instant] = [:]
    private var pendingLANEnvelopes: [(envelope: SyncEnvelope, queuedAt: ContinuousClock.Instant)] = []

    /// Bounded TTL echo suppression cache preventing locally re-observed remote writes or user re-copies
    /// from looping back into the store or network transports.
    private static let defaultEchoSuppressionTTL: TimeInterval = 30
    private static let maxEchoSuppressionEntries = 128
    private static let maxLANPullReplyItems = 5
    private static let maxPendingLANEnvelopes = 5
    private static let pendingLANEnvelopeTTL: Duration = .seconds(15)
    private static let maxFutureClockSkewSeconds: TimeInterval = 5.0

    private struct EchoSuppressionRecord {
        let keys: [String]
        let itemID: UUID?
        let expiresAt: Date
    }

    private var echoSuppressionRecords: [EchoSuppressionRecord] = []
    private var echoSuppressionIndex: [String: (expiresAt: Date, itemID: UUID?)] = [:]

    /// Bounded fast-path deduplication cache for multi-channel fan-out (LAN + Relay + iCloud).
    /// Keyed by `SyncEnvelope.messageID` -> optional `expiresAt` so duplicate echoes arriving on
    /// slower channels short-circuit in O(1) BEFORE AES-GCM decryption, media file write, or store flock.
    private static let maxCompletedMessageIDs = 512
    private var completedMessageIDs: [UUID: Date?] = [:]
    private var completedMessageOrder: [UUID] = []

    public init(
        deviceID: String,
        deviceName: String,
        store: any ClipStore,
        mediaStore: MediaFileStore = MediaFileStore(),
        crypto: E2EECrypto,
        lanTransport: (any SyncTransport)? = nil,
        relayTransport: (any SyncTransport)? = nil,
        cloudKitTransport: (any SyncTransport)? = nil,
        blobClient: RelayBlobClient? = nil,
        onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.store = store
        self.mediaStore = mediaStore
        self.crypto = crypto
        self.lanTransport = lanTransport
        self.relayTransport = relayTransport
        self.cloudKitTransport = cloudKitTransport
        self.blobClient = blobClient
        self.onRemoteItemReceived = onRemoteItemReceived
        self.hlcClock = HybridLogicalClock(deviceID: deviceID)
    }

    public func setOnRemoteItemReceived(_ handler: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?) {
        self.onRemoteItemReceived = handler
    }

    public func setOnRemoteItemReceivedWithSource(
        _ handler: (@Sendable (ClipItem, SyncChannelKind, SyncReceiveSource) async -> Void)?
    ) {
        self.onRemoteItemReceivedWithSource = handler
    }

    public func setOnDiagnosticEvent(_ handler: (@Sendable (SyncDiagnosticEvent) async -> Void)?) {
        self.onDiagnosticEvent = handler
    }

    func setOCRRecognizer(_ recognizer: @escaping @Sendable (Data) async -> String?) {
        self.ocrRecognizer = recognizer
    }

    var inFlightOCRTaskCount: Int {
        inFlightOCRTasks.count
    }

    private func notifyRemoteItemReceived(
        _ item: ClipItem,
        channel: SyncChannelKind,
        source: SyncReceiveSource
    ) async {
        if let onRemoteItemReceivedWithSource {
            await onRemoteItemReceivedWithSource(item, channel, source)
        }
        if let onRemoteItemReceived {
            await onRemoteItemReceived(item, channel)
        }
    }

    /// Registers a `ClipItem` in the bounded echo-suppression cache so re-capturing its content from
    /// the local system pasteboard within `ttl` seconds does not duplicate or re-broadcast it.
    public func suppressLocalEcho(for item: ClipItem, ttl: TimeInterval = 30) {
        var rawHash: String?
        if let rawData = item.payloadData {
            rawHash = Self.sha256Hex(rawData)
        } else if item.hasBinaryMedia,
                  let localName = item.localMediaFileName,
                  let diskData = mediaStore.loadData(fileName: localName) {
            rawHash = Self.sha256Hex(diskData)
        }
        recordEchoSuppression(
            contentHash: item.contentHash,
            text: item.text,
            rawPayloadHash: rawHash,
            itemID: item.id,
            ttl: ttl
        )
    }

    /// Registers raw hashes / normalized text in the bounded echo-suppression cache.
    public func suppressLocalEcho(
        contentHash: String,
        normalizedText: String? = nil,
        rawPayloadHash: String? = nil,
        ttl: TimeInterval = 30
    ) {
        recordEchoSuppression(
            contentHash: contentHash,
            text: normalizedText,
            rawPayloadHash: rawPayloadHash,
            itemID: nil,
            ttl: ttl
        )
    }

    private static func sha256Hex(_ data: Data) -> String {
        ClipItem.hexString(from: SHA256.hash(data: data))
    }

    private static func normalizedTextKey(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return "nt:\(sha256Hex(Data(normalized.utf8)))"
    }

    private static func contentHashKey(_ hash: String?) -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        return "ch:\(hash)"
    }

    private static func rawPayloadKey(_ hash: String?) -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        return "raw:\(hash.lowercased())"
    }

    private func pruneExpiredEchoSuppression(now: Date) {
        guard !echoSuppressionRecords.isEmpty else { return }
        let before = echoSuppressionRecords.count
        echoSuppressionRecords.removeAll { $0.expiresAt <= now }
        if echoSuppressionRecords.count != before {
            rebuildEchoSuppressionIndex()
        }
    }

    private func rebuildEchoSuppressionIndex() {
        echoSuppressionIndex.removeAll(keepingCapacity: true)
        for record in echoSuppressionRecords {
            for key in record.keys {
                if let existing = echoSuppressionIndex[key], existing.expiresAt > record.expiresAt {
                    continue
                }
                echoSuppressionIndex[key] = (record.expiresAt, record.itemID)
            }
        }
    }

    private func recordEchoSuppression(
        contentHash: String?,
        text: String?,
        rawPayloadHash: String?,
        itemID: UUID?,
        ttl: TimeInterval
    ) {
        let clampedTTL = max(0, ttl)
        guard clampedTTL > 0 else { return }
        var keys: [String] = []
        if let ch = Self.contentHashKey(contentHash) { keys.append(ch) }
        if let nt = Self.normalizedTextKey(text) { keys.append(nt) }
        if let raw = Self.rawPayloadKey(rawPayloadHash) { keys.append(raw) }
        guard !keys.isEmpty else { return }

        let now = Date()
        if echoSuppressionRecords.count >= Self.maxEchoSuppressionEntries {
            pruneExpiredEchoSuppression(now: now)
        }
        let expiresAt = now.addingTimeInterval(clampedTTL)
        let record = EchoSuppressionRecord(keys: keys, itemID: itemID, expiresAt: expiresAt)
        echoSuppressionRecords.append(record)
        for key in keys {
            if let existing = echoSuppressionIndex[key], existing.expiresAt > expiresAt {
                continue
            }
            echoSuppressionIndex[key] = (expiresAt, itemID)
        }
        if echoSuppressionRecords.count > Self.maxEchoSuppressionEntries {
            let overflow = echoSuppressionRecords.count - Self.maxEchoSuppressionEntries
            echoSuppressionRecords.removeFirst(overflow)
            rebuildEchoSuppressionIndex()
        }
    }

    private func lookupSuppressedEcho(
        contentHash: String?,
        text: String?,
        rawPayloadHash: String?
    ) async -> (suppressed: Bool, existing: ClipItem?) {
        guard !echoSuppressionIndex.isEmpty else { return (false, nil) }
        let now = Date()
        let candidateKeys = [
            Self.contentHashKey(contentHash),
            Self.normalizedTextKey(text),
            Self.rawPayloadKey(rawPayloadHash),
        ].compactMap { $0 }

        var matchedEntry: (expiresAt: Date, itemID: UUID?)?
        var sawExpired = false
        for key in candidateKeys {
            if let entry = echoSuppressionIndex[key] {
                if entry.expiresAt > now {
                    matchedEntry = entry
                    break
                } else {
                    sawExpired = true
                }
            }
        }
        if sawExpired && matchedEntry == nil {
            pruneExpiredEchoSuppression(now: now)
        }
        guard let matchedEntry else { return (false, nil) }
        if let itemID = matchedEntry.itemID,
           let existing = try? await store.item(id: itemID, includeDeleted: false) {
            return (true, existing)
        }
        return (true, nil)
    }

    public func runtimeStatus() async -> SyncRuntimeStatus {
        let lanUp = if let lanTransport { await lanTransport.isAvailable() } else { false }
        let lanDetails: LANConnectionDetails
        if let concreteLAN = lanTransport as? LANTransport {
            lanDetails = await concreteLAN.connectionDetails()
        } else if lanUp {
            lanDetails = LANConnectionDetails(readyPeerCount: 1, activeLinks: [.other])
        } else {
            lanDetails = LANConnectionDetails()
        }
        let relayUp = if let relayTransport { await relayTransport.isAvailable() } else { false }
        let cloudUp = if let cloudKitTransport { await cloudKitTransport.isAvailable() } else { false }
        return SyncRuntimeStatus(
            lanConnected: lanUp,
            lanDetails: lanDetails,
            relayConnected: relayUp,
            cloudKitAvailable: cloudUp
        )
    }

    public func start() async {
        isStopped = false
        if let concreteLAN = lanTransport as? LANTransport {
            await concreteLAN.setOnPeerReady { [weak self] in
                await self?.handleLANPeerReady()
            }
        }
        let allTransports: [any SyncTransport] = [lanTransport, relayTransport, cloudKitTransport].compactMap { $0 }
        for transport in allTransports {
            let stream = await transport.incomingStream()
            let channel = transport.channel
            let task = Task { [weak self] in
                for await envelope in stream {
                    await self?.handleIncoming(envelope: envelope, via: channel)
                }
            }
            listenerTasks.append(task)
        }
        await withTaskGroup(of: Void.self) { group in
            for transport in allTransports {
                group.addTask {
                    try? await transport.start()
                }
            }
        }
    }

    public func stop() async {
        isStopped = true
        if let concreteLAN = lanTransport as? LANTransport {
            await concreteLAN.setOnPeerReady(nil)
        }
        for task in listenerTasks {
            task.cancel()
        }
        listenerTasks.removeAll()
        for download in inFlightBlobDownloads.values {
            download.task.cancel()
        }
        inFlightBlobDownloads.removeAll()
        for ocrTask in inFlightOCRTasks.values {
            ocrTask.cancel()
        }
        inFlightOCRTasks.removeAll()
        completedMessageIDs.removeAll(keepingCapacity: true)
        completedMessageOrder.removeAll(keepingCapacity: true)
        inFlightMessageIDs.removeAll(keepingCapacity: true)
        echoSuppressionRecords.removeAll(keepingCapacity: true)
        echoSuppressionIndex.removeAll(keepingCapacity: true)
        lastLANPullReplyByPeer.removeAll(keepingCapacity: true)
        pendingLANEnvelopes.removeAll(keepingCapacity: true)
        let allTransports: [any SyncTransport] = [lanTransport, relayTransport, cloudKitTransport].compactMap { $0 }
        for transport in allTransports {
            await transport.stop()
        }
    }

    /// Captures a new local text item, saves it locally, and routes it through available transports.
    /// Pass `forceBroadcast: true` for explicit user-triggered pushes so a retry still broadcasts
    /// even when the item is already the latest local entry.
    public func captureLocalText(
        _ text: String,
        expiresAt: Date? = nil,
        forceBroadcast: Bool = false
    ) async throws -> SyncDeliveryReport {
        if ClipItem.isExcludedSecretText(text) {
            let skipped = ClipItem(
                kind: .text,
                text: nil,
                originDeviceID: deviceID,
                originDeviceName: deviceName,
                expiresAt: expiresAt
            )
            return SyncDeliveryReport(item: skipped, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let classification = ContentClassifier.classify(text: text)
        let item = ClipItem(
            kind: classification.kind,
            text: text,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: classification.tags,
            expiresAt: expiresAt
        )
        return try await captureLocalItem(item, forceBroadcast: forceBroadcast)
    }

    public func captureLocalImage(
        _ imageData: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String = "image/jpeg",
        expiresAt: Date? = nil,
        forceBroadcast: Bool = false
    ) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(
            kind: .image,
            data: imageData,
            thumbnailData: thumbnailData,
            fileName: fileName,
            mimeType: mimeType,
            tags: ["image"],
            expiresAt: expiresAt,
            forceBroadcast: forceBroadcast
        )
    }

    public func captureLocalVideo(
        _ videoData: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String = "video/mp4",
        expiresAt: Date? = nil,
        forceBroadcast: Bool = false
    ) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(
            kind: .video,
            data: videoData,
            thumbnailData: thumbnailData,
            fileName: fileName,
            mimeType: mimeType,
            tags: ["video"],
            expiresAt: expiresAt,
            forceBroadcast: forceBroadcast
        )
    }

    public func captureLocalMedia(
        kind: ClipContentKind,
        data: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String,
        tags: [String] = [],
        expiresAt: Date? = nil,
        forceBroadcast: Bool = false
    ) async throws -> SyncDeliveryReport {
        let itemID = UUID()
        let rawPayloadHash = Self.sha256Hex(data)
        let hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)

        // Store metadata-only item locally (raw binary lives in AppGroup/Media/ for speed & low RAM).
        // OCR runs asynchronously after upsert so images are saved and pushed without waiting for Vision.
        var item = ClipItem(
            id: itemID,
            kind: kind,
            text: nil,
            payloadData: nil,
            thumbnailData: thumbnailData,
            mediaFileName: fileName,
            mediaMimeType: mimeType,
            mediaByteSize: data.count,
            contentHash: hash,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: tags,
            expiresAt: expiresAt
        )

        // Fast echo check on contentHash + raw media payload hash BEFORE touching disk.
        if !forceBroadcast {
            let echo = await lookupSuppressedEcho(contentHash: hash, text: nil, rawPayloadHash: rawPayloadHash)
            if echo.suppressed {
                return SyncDeliveryReport(item: echo.existing ?? item, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            if let latest = await latestActiveItem(),
               ClipConflictResolver.contentHashesEqual(latest.contentHash, hash) {
                return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
        }

        guard item.canUseContent() else {
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let ext = MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName)
        let savedLocalName = try mediaStore.save(data: data, id: itemID, fileExtension: ext)
        item.localMediaFileName = savedLocalName
        item.mediaFileName = fileName ?? savedLocalName
        item.hlcTimestamp = hlcClock.tick(now: item.updatedAt)
        var storedItem = item

        let outcome: UpsertOutcome
        do {
            guard storedItem.canUseContent() else {
                mediaStore.delete(fileName: savedLocalName)
                return SyncDeliveryReport(item: storedItem, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            outcome = try await store.upsert(storedItem)
        } catch {
            mediaStore.delete(fileName: savedLocalName)
            throw error
        }
        var shouldRunOCR = (kind == .image && !isStopped)
        if case .ignoredDuplicate(let existing) = outcome {
            mediaStore.delete(fileName: savedLocalName)
            guard forceBroadcast else {
                return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            storedItem = existing
            shouldRunOCR = false
        } else if case .updated(let existing) = outcome, existing.id != storedItem.id {
            if existing.localMediaFileName != savedLocalName {
                mediaStore.delete(fileName: savedLocalName)
            }
            guard forceBroadcast else {
                return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            storedItem = existing
            shouldRunOCR = false
        }

        if shouldRunOCR {
            startBackgroundOCR(for: storedItem, imageData: data)
        }

        let report = await deliverMedia(storedItem, data: data)
        await pruneOrphanMediaFiles()
        return report
    }

    /// Broadcasts an item already in the local store, e.g. one saved by the keyboard or share extension
    /// while no transport was available. Returns `nil` when the item or its media no longer exists.
    public func broadcastStoredItem(id: UUID) async throws -> SyncDeliveryReport? {
        guard let item = try await store.item(id: id, includeDeleted: false), item.canUseContent() else {
            return nil
        }
        guard item.hasBinaryMedia else {
            return try await captureLocalItem(item, forceBroadcast: true)
        }
        guard let data = item.localMediaFileName.flatMap(mediaStore.loadData(fileName:)) else { return nil }
        return await deliverMedia(item, data: data)
    }

    private func deliverMedia(_ effectiveItem: ClipItem, data: Data) async -> SyncDeliveryReport {
        let kind = effectiveItem.kind
        let effectiveBlobID = effectiveItem.id.uuidString.lowercased()

        // Dispatch LAN, Relay, and iCloud concurrently so a slow peer on one transport never blocks another.
        let lan = lanTransport
        let relay = relayTransport
        let cloud = cloudKitTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let senderID = deviceID

        var preparedLANEnvelope: SyncEnvelope?
        if lan != nil, effectiveItem.canUseContent() {
            var lanItem = effectiveItem
            lanItem.payloadData = data
            lanItem.localMediaFileName = nil
            preparedLANEnvelope = try? activeCrypto.seal(item: lanItem, senderDeviceID: senderID)
        }
        let lanEnvelopeToSend = preparedLANEnvelope

        async let lanSucceeded: Bool = {
            guard let lan, let lanEnvelopeToSend, await lan.isAvailable(), effectiveItem.canUseContent() else {
                return false
            }
            do {
                try await lan.send(lanEnvelopeToSend)
                return true
            } catch {
                return false
            }
        }()

        async let relayResult: (Bool, String?) = {
            let wsAvailable = if let relay { await relay.isAvailable() } else { false }
            guard wsAvailable || activeBlobClient != nil, effectiveItem.canUseContent() else { return (false, nil) }
            do {
                var relayItem = effectiveItem
                relayItem.localMediaFileName = nil
                let creds = try activeCrypto.sessionCredentials()

                if data.count <= Self.inlineRelayThresholdBytes {
                    relayItem.payloadData = data
                } else if let activeBlobClient {
                    let blobID = effectiveBlobID
                    let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
                    let encryptedBlob = try activeCrypto.sealBlob(data, authenticating: aad)
                    guard effectiveItem.canUseContent() else { return (false, nil) }
                    try await activeBlobClient.uploadEncryptedBlob(
                        encryptedBlob,
                        roomID: creds.roomID,
                        blobID: blobID,
                        roomAuthToken: creds.roomAuthToken
                    )
                    relayItem.payloadData = nil
                    relayItem.remoteBlobID = blobID
                } else {
                    throw SyncTransportError.sendFailed("Relay blob client not configured for large media")
                }

                let relayEnvelope = try activeCrypto.seal(item: relayItem, senderDeviceID: senderID)
                guard effectiveItem.canUseContent() else { return (false, nil) }
                if let relay, wsAvailable {
                    do {
                        try await relay.send(relayEnvelope)
                        return (true, nil)
                    } catch {
                        // Fall through to HTTPS /publish below if WebSocket failed mid-flight.
                    }
                }
                if let activeBlobClient, effectiveItem.canUseContent() {
                    try await activeBlobClient.publishEnvelope(relayEnvelope, roomAuthToken: creds.roomAuthToken)
                    return (true, nil)
                }
                return (false, "Relay 未连接")
            } catch RelayBlobError.httpStatus(413) {
                return (false, "媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传")
            } catch RelayBlobError.httpStatus(429) {
                return (false, "同步过于频繁，请稍后再试")
            } catch {
                return (false, error.localizedDescription)
            }
        }()

        async let cloudResult: (Bool, String?) = {
            guard let cloud else { return (false, nil) }
            guard await cloud.isAvailable(), effectiveItem.canUseContent() else {
                return (false, "iCloud 未就绪")
            }
            // Sync images up to 10 MiB via CloudKit CKAsset (compact images <= 420 KiB also use KVS fast path).
            guard kind == .image else { return (false, "视频暂不走 iCloud") }
            guard data.count <= Self.maxCloudKitImageBytes else {
                return (false, "图片超 10MB 暂不走 iCloud")
            }
            var cloudItem = effectiveItem
            cloudItem.payloadData = data
            cloudItem.localMediaFileName = nil
            guard let cloudEnvelope = try? activeCrypto.seal(item: cloudItem, senderDeviceID: senderID) else {
                return (false, "加密失败")
            }
            do {
                if let concreteCloud = cloud as? CloudKitTransport {
                    let kvsFallback = Self.makeCompactKVSImageEnvelopeIfNeeded(
                        fullEnvelope: cloudEnvelope,
                        baseItem: effectiveItem,
                        imageData: data,
                        crypto: activeCrypto,
                        senderDeviceID: senderID
                    )
                    try await concreteCloud.send(cloudEnvelope, kvsFallback: kvsFallback)
                } else {
                    try await cloud.send(cloudEnvelope)
                }
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }()

        let (didLAN, (didRelay, relayErrorReason), (didCloud, cloudErrorReason)) = await (lanSucceeded, relayResult, cloudResult)
        if !didLAN, let lanEnvelopeToSend, lan != nil {
            enqueuePendingLANEnvelope(lanEnvelopeToSend)
        }
        var channelsUsed: Set<SyncChannelKind> = []
        if didLAN { channelsUsed.insert(.lan) }
        if didRelay { channelsUsed.insert(.relay) }
        if !didRelay, let relayErrorReason, effectiveItem.canUseContent() {
            await onDiagnosticEvent?(.mediaTransferFailed(itemID: effectiveItem.id, reason: relayErrorReason))
        }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        return SyncDeliveryReport(
            item: effectiveItem,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: didCloud,
            cloudError: cloudErrorReason
        )
    }

    public func captureLocalItem(_ item: ClipItem, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        guard item.canUseContent() else {
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        if !forceBroadcast {
            let echo = await lookupSuppressedEcho(
                contentHash: item.contentHash,
                text: item.text,
                rawPayloadHash: item.payloadData.map(Self.sha256Hex)
            )
            if echo.suppressed {
                return SyncDeliveryReport(item: echo.existing ?? item, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            if let latest = await latestActiveItem(),
               latest.id != item.id,
               ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
                return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
        }
        var stampedItem = item
        if let existingHLC = stampedItem.hlcTimestamp {
            _ = hlcClock.receive(existingHLC, now: max(Date(), stampedItem.updatedAt))
        }
        stampedItem.hlcTimestamp = hlcClock.tick(now: max(Date(), stampedItem.updatedAt))
        var persistedItem = stampedItem

        let outcome = try await store.upsert(persistedItem)
        if case .ignoredDuplicate(let existing) = outcome {
            guard forceBroadcast else {
                return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            persistedItem = existing
        } else if case .updated(let existing) = outcome, existing.id != persistedItem.id {
            guard forceBroadcast else {
                return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
            persistedItem = existing
        }

        let itemToSend = persistedItem
        var wireItem = itemToSend
        wireItem.localMediaFileName = nil
        let envelope = try crypto.seal(item: wireItem, senderDeviceID: deviceID)

        let lan = lanTransport
        let relay = relayTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let cloud = cloudKitTransport

        async let didLAN: Bool = {
            guard let lan, await lan.isAvailable(), itemToSend.canUseContent() else { return false }
            do {
                try await lan.send(envelope)
                return true
            } catch {
                return false
            }
        }()

        async let didRelay: Bool = {
            if let relay, await relay.isAvailable(), itemToSend.canUseContent() {
                do {
                    try await relay.send(envelope)
                    return true
                } catch {
                    // Fall back to HTTPS POST /publish if WebSocket send fails or is half-open.
                }
            }
            if let activeBlobClient, itemToSend.canUseContent() {
                let roomAuth = try? activeCrypto.deriveRoomAuthToken()
                do {
                    try await activeBlobClient.publishEnvelope(envelope, roomAuthToken: roomAuth)
                    return true
                } catch {
                    return false
                }
            }
            return false
        }()

        async let didCloudResult: (Bool, String?) = {
            guard let cloud else { return (false, nil) }
            guard await cloud.isAvailable(), itemToSend.canUseContent() else {
                return (false, "iCloud 未就绪")
            }
            do {
                try await cloud.send(envelope)
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }()

        let (lanOK, relayOK, (archived, cloudErr)) = await (didLAN, didRelay, didCloudResult)
        if !lanOK, lan != nil {
            enqueuePendingLANEnvelope(envelope)
        }
        var channelsUsed: Set<SyncChannelKind> = []
        if lanOK { channelsUsed.insert(.lan) }
        if relayOK { channelsUsed.insert(.relay) }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        return SyncDeliveryReport(
            item: itemToSend,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: archived,
            cloudError: cloudErr
        )
    }

    /// Toggles the pinned status of an active item with a fresh HLC timestamp and broadcasts
    /// the metadata update across all active transports as a silent backfill envelope so peers
    /// converge pin state without overwriting their system pasteboard.
    @discardableResult
    public func togglePinAndSync(id: UUID) async throws -> ClipItem? {
        let now = Date()
        guard let existing = try await store.item(id: id, includeDeleted: false),
              existing.canUseContent(at: now) else {
            return nil
        }
        if let existingHLC = existing.hlcTimestamp {
            _ = hlcClock.receive(existingHLC, now: now)
        }
        let freshHLC = hlcClock.tick(now: now)
        var updated = existing
        updated.isPinned.toggle()
        updated.updatedAt = max(now, existing.updatedAt.addingTimeInterval(0.001))
        updated.hlcTimestamp = freshHLC

        let outcome = try await store.upsert(updated)
        let persisted: ClipItem
        switch outcome {
        case .inserted(let saved), .updated(let saved):
            persisted = saved
        case .ignoredDuplicate(let current):
            persisted = current
        }

        var wireItem = persisted
        wireItem.localMediaFileName = nil
        wireItem.payloadData = nil
        let envelope = try crypto.seal(item: wireItem, senderDeviceID: deviceID, isBackfill: true)
        await broadcastEnvelope(envelope)
        return persisted
    }

    private func latestActiveItem() async -> ClipItem? {
        guard let active = try? await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil) else {
            return nil
        }
        return active.max { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return ClipConflictResolver.isEarlierCanonical(rhs, than: lhs)
        }
    }

    private func broadcastEnvelope(_ envelope: SyncEnvelope) async {
        let lan = lanTransport
        let relay = relayTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let cloud = cloudKitTransport

        async let sendLAN: Void = {
            guard let lan, await lan.isAvailable() else { return }
            try? await lan.send(envelope)
        }()

        async let sendRelay: Void = {
            if let relay, await relay.isAvailable() {
                do {
                    try await relay.send(envelope)
                    return
                } catch {
                    // Fall through to HTTPS /publish if WebSocket failed mid-flight.
                }
            }
            if let activeBlobClient {
                let roomAuth = try? activeCrypto.deriveRoomAuthToken()
                try? await activeBlobClient.publishEnvelope(envelope, roomAuthToken: roomAuth)
            }
        }()

        async let sendCloud: Void = {
            guard let cloud, await cloud.isAvailable() else { return }
            try? await cloud.send(envelope)
        }()

        _ = await (sendLAN, sendRelay, sendCloud)
    }

    /// Marks the specified item as a tombstone with a fresh HLC timestamp in the local store,
    /// cleans up any local media file, and broadcasts the tombstone envelope across all active transports.
    public func deleteAndSync(id: UUID) async throws {
        let now = Date()
        let existing = try? await store.item(id: id, includeDeleted: true)
        if let existingHLC = existing?.hlcTimestamp {
            _ = hlcClock.receive(existingHLC, now: now)
        }
        let freshHLC = hlcClock.tick(now: now)

        var tombstone = existing ?? ClipItem(
            id: id,
            kind: .text,
            text: nil,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            createdAt: now,
            updatedAt: now
        )
        tombstone.text = nil
        tombstone.payloadData = nil
        tombstone.thumbnailData = nil
        tombstone.localMediaFileName = nil
        tombstone.remoteBlobID = nil
        tombstone.isPinned = false
        tombstone.tags = []
        tombstone.expiresAt = nil
        tombstone.deletedAt = now
        tombstone.updatedAt = max(now, (existing?.updatedAt ?? now).addingTimeInterval(0.001))
        tombstone.hlcTimestamp = freshHLC

        cancelMediaDownload(for: id)
        cancelBackgroundOCR(for: id)

        _ = try await store.upsert(tombstone)
        if let localMedia = existing?.localMediaFileName {
            mediaStore.delete(fileName: localMedia)
        }

        let envelope = try crypto.seal(item: tombstone, senderDeviceID: deviceID)
        let lan = lanTransport
        let relay = relayTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let cloud = cloudKitTransport

        async let sendLAN: Void = {
            guard let lan, await lan.isAvailable() else { return }
            try? await lan.send(envelope)
        }()

        async let sendRelay: Void = {
            if let relay, await relay.isAvailable() {
                do {
                    try await relay.send(envelope)
                    return
                } catch {
                    // Fall through to HTTPS /publish if WebSocket failed mid-flight.
                }
            }
            if let activeBlobClient {
                let roomAuth = try? activeCrypto.deriveRoomAuthToken()
                try? await activeBlobClient.publishEnvelope(envelope, roomAuthToken: roomAuth)
            }
        }()

        async let sendCloud: Void = {
            guard let cloud, await cloud.isAvailable() else { return }
            try? await cloud.send(envelope)
        }()

        _ = await (sendLAN, sendRelay, sendCloud)
    }

    private struct PreparedIncoming {
        let messageID: UUID
        let item: ClipItem
        let freshlySavedFileName: String?
        let previousLocalMediaFileName: String?
        let rawPayloadHash: String?
    }

    private func prepareIncoming(
        _ envelope: SyncEnvelope,
        expectedRoomLower: String,
        via channel: SyncChannelKind
    ) async -> PreparedIncoming? {
        guard !isStopped,
              envelope.senderDeviceID != deviceID,
              envelope.roomID.lowercased() == expectedRoomLower,
              !isCompletedMessageID(envelope.messageID) else { return nil }
        guard var item = try? crypto.open(envelope: envelope) else {
            await onDiagnosticEvent?(.decryptionFailed(senderDeviceID: envelope.senderDeviceID, channel: channel))
            return nil
        }

        // Clock-skew guard: prevent a peer with a fast clock from pinning pulled bursts above local clips.
        let now = Date()
        let maxAllowedCreatedAt = now.addingTimeInterval(Self.maxFutureClockSkewSeconds)
        if item.createdAt > maxAllowedCreatedAt {
            item.createdAt = maxAllowedCreatedAt
        }

        if let remoteHLC = item.hlcTimestamp {
            _ = hlcClock.receive(remoteHLC)
        }

        if item.isDeleted {
            item.localMediaFileName = nil
            item.payloadData = nil
            item.thumbnailData = nil
            item.isPinned = false
            let previousMedia = (try? await store.item(id: item.id, includeDeleted: false))?.localMediaFileName
            return PreparedIncoming(
                messageID: envelope.messageID,
                item: item,
                freshlySavedFileName: nil,
                previousLocalMediaFileName: previousMedia,
                rawPayloadHash: nil
            )
        }

        if item.originDeviceID == deviceID {
            // Allow newer remote metadata updates (e.g. togglePinAndSync from another device)
            // targeting an existing local active item, while still blocking stale/unknown echoes.
            guard item.canUseContent(),
                  let existing = try? await store.item(id: item.id, includeDeleted: false),
                  ClipConflictResolver.isNewer(item, than: existing) else {
                return nil
            }
        } else {
            guard item.canUseContent() else { return nil }
        }
        item.localMediaFileName = nil

        var freshlySavedFileName: String?
        var rawPayloadHash: String?
        if item.hasBinaryMedia, let rawData = item.payloadData {
            guard item.matchesMediaHash(rawData), item.canUseContent() else { return nil }
            rawPayloadHash = Self.sha256Hex(rawData)
            if let savedName = try? saveDetachedMedia(rawData, for: item) {
                item.localMediaFileName = savedName
                item.mediaByteSize = rawData.count
                item.payloadData = nil
                freshlySavedFileName = savedName
            }
        }
        guard item.canUseContent() else {
            if let savedName = freshlySavedFileName { mediaStore.delete(fileName: savedName) }
            return nil
        }
        return PreparedIncoming(
            messageID: envelope.messageID,
            item: item,
            freshlySavedFileName: freshlySavedFileName,
            previousLocalMediaFileName: nil,
            rawPayloadHash: rawPayloadHash
        )
    }

    private func finalizeIncoming(
        entry: PreparedIncoming,
        outcome: UpsertOutcome,
        via channel: SyncChannelKind,
        downloadRemoteMedia: Bool,
        returnDuplicate: Bool
    ) async -> (item: ClipItem?, shouldNotify: Bool) {
        switch outcome {
        case .ignoredDuplicate(let existing):
            let sameContent = existing.kind == entry.item.kind && existing.contentHash == entry.item.contentHash
            if let savedName = entry.freshlySavedFileName {
                if !existing.isDeleted, sameContent, existing.canUseContent(), entry.item.canUseContent(),
                   existing.localMediaFileName == nil, let byteSize = entry.item.mediaByteSize,
                   let updated = try? await store.attachLocalMedia(matching: existing, localMediaFileName: savedName, mediaByteSize: byteSize) {
                    cancelMediaDownload(for: existing.id)
                    guard updated.canUseContent(), !isStopped else { return (nil, false) }
                    recordCompletedMessageIfReady(entry.messageID, item: updated)
                    await onDiagnosticEvent?(.mediaReady(itemID: updated.id, localFileName: savedName))
                    return (updated.canUseContent() ? updated : nil, false)
                }
                mediaStore.delete(fileName: savedName)
            }
            if sameContent || (existing.isDeleted && entry.item.isDeleted) {
                recordCompletedMessageIfReady(entry.messageID, item: existing)
            }
            let result = (returnDuplicate && !existing.isDeleted && sameContent && entry.item.canUseContent() && existing.canUseContent() && !isStopped) ? existing : nil
            return (result, false)

        case .inserted(let saved), .updated(let saved):
            guard !isStopped else { return (nil, false) }
            if saved.isDeleted {
                cancelMediaDownload(for: saved.id)
                cancelBackgroundOCR(for: saved.id)
                if let previousMedia = entry.previousLocalMediaFileName {
                    mediaStore.delete(fileName: previousMedia)
                }
                recordCompletedMessageIfReady(entry.messageID, item: saved)
                if channel == .lan {
                    lanDeliveryCounter += 1
                    lastLANDeliveryInstant = ContinuousClock.now
                }
                return (saved, true)
            }
            guard saved.canUseContent() else { return (nil, false) }
            recordCompletedMessageIfReady(entry.messageID, item: saved)
            recordEchoSuppression(
                contentHash: saved.contentHash,
                text: saved.text,
                rawPayloadHash: entry.rawPayloadHash,
                itemID: saved.id,
                ttl: Self.defaultEchoSuppressionTTL
            )
            if channel == .lan {
                lanDeliveryCounter += 1
                lastLANDeliveryInstant = ContinuousClock.now
            }
            if saved.localMediaFileName != nil {
                cancelMediaDownload(for: saved.id)
            }
            if downloadRemoteMedia, saved.hasBinaryMedia, saved.localMediaFileName == nil, let blobID = saved.remoteBlobID {
                startCoalescedBlobDownload(for: saved, blobID: blobID)
            }
            return (saved.canUseContent() && !isStopped ? saved : nil, true)
        }
    }

    @discardableResult
    public func handleIncoming(
        envelope: SyncEnvelope,
        via channel: SyncChannelKind,
        downloadRemoteMedia: Bool = true,
        source: SyncReceiveSource? = nil
    ) async -> ClipItem? {
        guard !isStopped, envelope.senderDeviceID != deviceID,
              let expectedRoomID = try? crypto.deriveRoomID() else { return nil }
        let expectedLower = expectedRoomID.lowercased()
        guard envelope.roomID.lowercased() == expectedLower else { return nil }

        if channel == .lan && envelope.isLANPullRequest {
            await replyToLANPullRequest(toPeerDeviceID: envelope.senderDeviceID)
            return nil
        }
        if channel == .lan {
            lanActivityCounter += 1
            lastLANActivityInstant = ContinuousClock.now
        }

        guard inFlightMessageIDs.insert(envelope.messageID).inserted else { return nil }
        defer { inFlightMessageIDs.remove(envelope.messageID) }

        guard let entry = await prepareIncoming(envelope, expectedRoomLower: expectedLower, via: channel) else { return nil }
        guard let outcome = try? await store.upsert(entry.item) else {
            if let savedName = entry.freshlySavedFileName { mediaStore.delete(fileName: savedName) }
            return nil
        }
        let finalized = await finalizeIncoming(
            entry: entry,
            outcome: outcome,
            via: channel,
            downloadRemoteMedia: downloadRemoteMedia,
            returnDuplicate: true
        )
        if finalized.shouldNotify, let saved = finalized.item {
            let effectiveSource = source ?? (envelope.isBackfill == true ? .backfill : .realtime)
            await notifyRemoteItemReceived(saved, channel: channel, source: effectiveSource)
        }
        return finalized.item
    }

    /// Processes a batch of remote envelopes inside a single `store.upsertBatch` transaction.
    @discardableResult
    public func handleIncomingBatch(
        _ envelopes: [SyncEnvelope],
        via channel: SyncChannelKind,
        downloadRemoteMedia: Bool = true,
        source: SyncReceiveSource = .backfill
    ) async -> [ClipItem] {
        guard !isStopped, !envelopes.isEmpty,
              let expectedRoomLower = (try? crypto.deriveRoomID())?.lowercased() else { return [] }

        var claimedIDs: [UUID] = []
        claimedIDs.reserveCapacity(envelopes.count)
        var dedupedEnvelopes: [SyncEnvelope] = []
        dedupedEnvelopes.reserveCapacity(envelopes.count)
        for envelope in envelopes {
            guard !(channel == .lan && envelope.isLANPullRequest),
                  inFlightMessageIDs.insert(envelope.messageID).inserted else {
                continue
            }
            claimedIDs.append(envelope.messageID)
            dedupedEnvelopes.append(envelope)
        }
        defer {
            for id in claimedIDs {
                inFlightMessageIDs.remove(id)
            }
        }

        var prepared: [PreparedIncoming] = []
        prepared.reserveCapacity(dedupedEnvelopes.count)

        for envelope in dedupedEnvelopes {
            guard !isStopped else { return [] }
            guard let entry = await prepareIncoming(envelope, expectedRoomLower: expectedRoomLower, via: channel) else {
                continue
            }
            prepared.append(entry)
        }

        guard !prepared.isEmpty, !isStopped else { return [] }
        guard let outcomes = try? await store.upsertBatch(prepared.map(\.item)),
              outcomes.count == prepared.count else {
            for entry in prepared {
                if let savedName = entry.freshlySavedFileName { mediaStore.delete(fileName: savedName) }
            }
            return []
        }

        var imported: [ClipItem] = []
        imported.reserveCapacity(prepared.count)
        var newestActiveNotified: ClipItem?
        var newestDeletedNotified: ClipItem?

        for (entry, outcome) in zip(prepared, outcomes) {
            let finalized = await finalizeIncoming(
                entry: entry,
                outcome: outcome,
                via: channel,
                downloadRemoteMedia: downloadRemoteMedia,
                returnDuplicate: false
            )
            if let item = finalized.item {
                imported.append(item)
                if finalized.shouldNotify {
                    if item.isDeleted {
                        if newestDeletedNotified == nil || item.createdAt > newestDeletedNotified!.createdAt {
                            newestDeletedNotified = item
                        }
                    } else {
                        if newestActiveNotified == nil || item.createdAt > newestActiveNotified!.createdAt {
                            newestActiveNotified = item
                        }
                    }
                }
            }
        }
        if let toNotify = newestActiveNotified ?? newestDeletedNotified, !isStopped {
            await notifyRemoteItemReceived(toNotify, channel: channel, source: source)
        }
        return imported
    }

    private func isCompletedMessageID(_ id: UUID) -> Bool {
        guard let expiresAtOpt = completedMessageIDs[id] else { return false }
        if let expiresAt = expiresAtOpt, expiresAt <= Date() {
            completedMessageIDs.removeValue(forKey: id)
            return false
        }
        return true
    }

    private func recordCompletedMessageIfReady(_ id: UUID, item: ClipItem) {
        // Do not mark media items as fully completed while waiting for a full payload upgrade (Relay pointer -> LAN full).
        if item.hasBinaryMedia && item.localMediaFileName == nil {
            return
        }
        if completedMessageIDs[id] == nil {
            completedMessageOrder.append(id)
            if completedMessageOrder.count > Self.maxCompletedMessageIDs {
                let oldest = completedMessageOrder.removeFirst()
                completedMessageIDs.removeValue(forKey: oldest)
            }
        }
        completedMessageIDs[id] = item.expiresAt
    }

    /// Actively pulls the latest items from connected LAN peers (and refreshes Bonjour discovery
    /// if no peer is currently ready). Returns the number of items newly inserted or updated over LAN.
    @discardableResult
    public func pullFromLANPeers(
        discoveryWait: Duration = .milliseconds(350),
        responseTimeout: Duration = .milliseconds(400)
    ) async -> Int {
        guard !isStopped, let lan = lanTransport else { return 0 }

        if !(await lan.isAvailable()) {
            if let concreteLAN = lan as? LANTransport {
                await concreteLAN.refreshDiscovery()
            }
            let discoveryDeadline = ContinuousClock.now + discoveryWait
            while !(await lan.isAvailable()), ContinuousClock.now < discoveryDeadline, !isStopped, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        guard !isStopped, await lan.isAvailable() else { return 0 }

        let beforeDelivered = lanDeliveryCounter
        let beforeActivity = lanActivityCounter
        await sendLANPullRequestIfReady()

        let deadline = ContinuousClock.now + responseTimeout
        while ContinuousClock.now < deadline, !isStopped, !Task.isCancelled {
            if lanActivityCounter > beforeActivity,
               let last = lastLANActivityInstant,
               ContinuousClock.now - last >= .milliseconds(60) {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return max(0, lanDeliveryCounter - beforeDelivered)
    }

    private static func makeCompactKVSImageEnvelopeIfNeeded(
        fullEnvelope: SyncEnvelope,
        baseItem: ClipItem,
        imageData: Data,
        crypto: E2EECrypto,
        senderDeviceID: String
    ) -> SyncEnvelope? {
        if let fullSize = CloudKitTransport.encodedEnvelopeByteCount(fullEnvelope),
           fullSize <= CloudKitTransport.maxSingleEnvelopeBytes {
            return nil
        }

        // Step down target raw bytes (omitting thumbnailData on the KVS-only compact copy)
        // until the actual double-Base64 JSON SyncEnvelope fits safely inside 420 KiB.
        for rawBudget in [CloudKitTransport.maxKVSRawImageBytes, 180 * 1024, 150 * 1024, 110 * 1024] {
            guard let compactData = CloudKitTransport.compactImageDataForKVS(from: imageData, maxBytes: rawBudget) else {
                continue
            }
            var compactItem = baseItem
            compactItem.payloadData = compactData
            compactItem.thumbnailData = nil
            compactItem.localMediaFileName = nil
            compactItem.remoteBlobID = nil
            compactItem.mediaByteSize = compactData.count
            if compactData != imageData {
                compactItem.mediaMimeType = "image/jpeg"
                compactItem.contentHash = ClipItem.computeHash(kind: compactItem.kind, text: compactItem.text, payloadData: compactData)
            }
            guard let candidate = try? crypto.seal(item: compactItem, senderDeviceID: senderDeviceID),
                  let encodedSize = CloudKitTransport.encodedEnvelopeByteCount(candidate),
                  encodedSize <= CloudKitTransport.maxSingleEnvelopeBytes else {
                continue
            }
            return candidate
        }
        return nil
    }

    private func enqueuePendingLANEnvelope(_ envelope: SyncEnvelope) {
        guard !isStopped,
              envelope.ciphertext.count <= LANFrameCodec.maxFrameSize - 65_536 else {
            return
        }
        let now = ContinuousClock.now
        pendingLANEnvelopes.removeAll { now - $0.queuedAt > Self.pendingLANEnvelopeTTL }
        pendingLANEnvelopes.append((envelope: envelope, queuedAt: now))
        if pendingLANEnvelopes.count > Self.maxPendingLANEnvelopes {
            pendingLANEnvelopes.removeFirst(pendingLANEnvelopes.count - Self.maxPendingLANEnvelopes)
        }
    }

    private func handleLANPeerReady() async {
        guard !isStopped,
              let lan = lanTransport,
              await lan.isAvailable() else {
            return
        }
        let now = ContinuousClock.now
        let queued = pendingLANEnvelopes.filter { now - $0.queuedAt <= Self.pendingLANEnvelopeTTL }
        pendingLANEnvelopes.removeAll(keepingCapacity: true)
        for entry in queued {
            guard !isStopped else { return }
            do {
                try await lan.send(entry.envelope)
            } catch {
                enqueuePendingLANEnvelope(entry.envelope)
            }
        }
        await sendLANPullRequestIfReady()
    }

    private func sendLANPullRequestIfReady() async {
        guard !isStopped,
              let lan = lanTransport,
              await lan.isAvailable(),
              let roomID = try? crypto.deriveRoomID() else {
            return
        }
        let request = SyncEnvelope.lanPullRequest(roomID: roomID, senderDeviceID: deviceID)
        try? await lan.send(request)
    }

    private func replyToLANPullRequest(toPeerDeviceID requestingPeerID: String? = nil) async {
        guard !isStopped,
              let lan = lanTransport,
              await lan.isAvailable() else {
            return
        }
        let peerKey = requestingPeerID ?? ""
        let nowInstant = ContinuousClock.now
        if let last = lastLANPullReplyByPeer[peerKey], nowInstant - last < .milliseconds(200) {
            return
        }
        lastLANPullReplyByPeer[peerKey] = nowInstant

        // Fetch full active list so pinned items never starve recent unpinned clips;
        // pick top 5 newest by createdAt and send oldest-first sealed as backfill.
        let now = Date()
        let recentOldestFirst = ((try? await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil)) ?? [])
            .filter { $0.canUseContent(at: now) }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(Self.maxLANPullReplyItems)
            .sorted { $0.createdAt < $1.createdAt }

        let activeMediaStore = mediaStore
        let activeCrypto = crypto
        let sender = deviceID
        var envelopes: [SyncEnvelope] = []
        envelopes.reserveCapacity(recentOldestFirst.count)
        for item in recentOldestFirst {
            guard !isStopped else { return }
            var wireItem = item
            wireItem.localMediaFileName = nil
            if wireItem.hasBinaryMedia, wireItem.payloadData == nil, let localName = item.localMediaFileName {
                if let rawData = activeMediaStore.loadData(fileName: localName),
                   rawData.count <= LANFrameCodec.maxFrameSize - 65_536 {
                    wireItem.payloadData = rawData
                }
            }
            if let envelope = try? activeCrypto.seal(item: wireItem, senderDeviceID: sender, isBackfill: true) {
                envelopes.append(envelope)
            }
        }
        let concreteLAN = lan as? LANTransport
        for envelope in envelopes {
            guard !isStopped else { return }
            if let concreteLAN, let requestingPeerID, !requestingPeerID.isEmpty {
                try? await concreteLAN.send(envelope, toPeerDeviceID: requestingPeerID)
            } else {
                try? await lan.send(envelope)
            }
        }
    }

    public func ensureLocalMediaURL(for item: ClipItem) async -> URL? {
        guard !item.isDeleted, item.canUseContent(), item.hasBinaryMedia else { return nil }
        if let localName = item.localMediaFileName, mediaStore.exists(fileName: localName) {
            return mediaStore.fileURL(for: localName)
        }
        if let rawData = item.payloadData, item.matchesMediaHash(rawData), item.canUseContent() {
            if let savedName = try? saveDetachedMedia(rawData, for: item) {
                return mediaStore.fileURL(for: savedName)
            }
        }
        if let blobID = item.remoteBlobID {
            let task = startCoalescedBlobDownload(for: item, blobID: blobID)
            let url = await task.value
            return item.canUseContent() ? url : nil
        }
        return nil
    }

    public func cancelMediaDownload(for itemID: UUID) {
        inFlightBlobDownloads.removeValue(forKey: itemID)?.task.cancel()
    }

    private func cancelBackgroundOCR(for itemID: UUID) {
        inFlightOCRTasks.removeValue(forKey: itemID)?.cancel()
    }

    private func startBackgroundOCR(for item: ClipItem, imageData: Data) {
        guard item.kind == .image, !isStopped, item.canUseContent() else { return }
        let itemID = item.id
        let expectedHash = item.contentHash
        let recognizer = ocrRecognizer
        inFlightOCRTasks[itemID]?.cancel()
        let task = Task<Void, Never> { [weak self] in
            let rawOCR = await recognizer(imageData)
            guard let self else { return }
            await self.completeBackgroundOCR(
                item: item,
                expectedContentHash: expectedHash,
                recognizedText: rawOCR
            )
        }
        inFlightOCRTasks[itemID] = task
    }

    private func completeBackgroundOCR(
        item: ClipItem,
        expectedContentHash: String,
        recognizedText rawOCR: String?
    ) async {
        defer { inFlightOCRTasks.removeValue(forKey: item.id) }
        guard !isStopped, !Task.isCancelled, item.canUseContent() else { return }
        guard let rawOCR else { return }
        let trimmed = rawOCR.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ClipItem.isExcludedSecretText(rawOCR) else { return }
        guard let updated = try? await store.attachLocalOCRText(
            id: item.id,
            expectedContentHash: expectedContentHash,
            recognizedText: rawOCR
        ) else {
            return
        }
        inFlightOCRTasks.removeValue(forKey: item.id)
        guard !isStopped, !Task.isCancelled, updated.canUseContent() else { return }
        await onDiagnosticEvent?(.ocrCompleted(itemID: item.id))
    }

    @discardableResult
    private func startCoalescedBlobDownload(for item: ClipItem, blobID: String) -> Task<URL?, Never> {
        if let existing = inFlightBlobDownloads[item.id],
           existing.contentHash == item.contentHash, existing.blobID == blobID {
            return existing.task
        }
        cancelMediaDownload(for: item.id)
        let token = UUID()
        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            let url = await self.downloadAndAttachBlob(for: item, blobID: blobID)
            await self.clearInFlightDownload(for: item.id, token: token)
            return url
        }
        inFlightBlobDownloads[item.id] = (token, item.contentHash, blobID, task)
        return task
    }

    private func clearInFlightDownload(for itemID: UUID, token: UUID) {
        if inFlightBlobDownloads[itemID]?.token == token {
            inFlightBlobDownloads.removeValue(forKey: itemID)
        }
    }

    private func saveDetachedMedia(_ data: Data, for item: ClipItem) throws -> String {
        let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
        return try mediaStore.save(data: data, id: UUID(), fileExtension: ext)
    }

    @discardableResult
    private func downloadAndAttachBlob(for item: ClipItem, blobID: String) async -> URL? {
        guard !isStopped, !Task.isCancelled, !item.isDeleted, item.canUseContent(), item.hasBinaryMedia else { return nil }
        guard let blobClient,
              let current = try? await store.list(limit: nil, query: nil, pinnedOnly: false).first(where: { $0.id == item.id }),
              current.canUseContent(), current.kind == item.kind, current.contentHash == item.contentHash,
              current.remoteBlobID == blobID, !isStopped, !Task.isCancelled, item.canUseContent(),
              let creds = try? crypto.sessionCredentials() else {
            return nil
        }
        if let localName = current.localMediaFileName {
            return mediaStore.exists(fileName: localName) ? mediaStore.fileURL(for: localName) : nil
        }
        do {
            let encrypted = try await blobClient.downloadEncryptedBlob(
                roomID: creds.roomID,
                blobID: blobID,
                roomAuthToken: creds.roomAuthToken
            )
            guard !isStopped, !Task.isCancelled, item.canUseContent() else { return nil }

            let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
            let plaintext = try crypto.openBlob(encrypted, authenticating: aad)

            // Verify blob integrity against the authenticated ClipItem's contentHash.
            guard item.matchesMediaHash(plaintext) else {
                await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: "媒体哈希校验失败，已拒绝写入"))
                return nil
            }

            guard item.canUseContent(), current.canUseContent() else { return nil }
            let savedName = try saveDetachedMedia(plaintext, for: item)

            // Update existing record only — never resurrect an item deleted while downloading.
            guard let updated = try? await store.attachLocalMedia(
                matching: item,
                localMediaFileName: savedName,
                mediaByteSize: plaintext.count
            ) else {
                mediaStore.delete(fileName: savedName)
                return nil
            }

            guard !isStopped, !Task.isCancelled, item.canUseContent(), updated.canUseContent() else { return nil }
            recordEchoSuppression(
                contentHash: updated.contentHash,
                text: updated.text,
                rawPayloadHash: Self.sha256Hex(plaintext),
                itemID: updated.id,
                ttl: Self.defaultEchoSuppressionTTL
            )
            await onDiagnosticEvent?(.mediaReady(itemID: item.id, localFileName: savedName))
            return updated.canUseContent() ? mediaStore.fileURL(for: savedName) : nil
        } catch {
            if !Task.isCancelled && !isStopped && item.canUseContent() {
                await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: error.localizedDescription))
            }
            return nil
        }
    }

    public func pruneOrphanMediaFiles() async {
        guard let items = try? await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil) else {
            return
        }
        let referenced = Set(items.compactMap(\.localMediaFileName))
        mediaStore.pruneOrphans(keeping: referenced)
    }

    public func recentItems(
        limit: Int = 50,
        query: String? = nil,
        pinnedOnly: Bool = false,
        originDeviceID: String? = nil
    ) async throws -> [ClipItem] {
        try await store.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID)
    }

    public func knownDevices() async throws -> [ClipDeviceSummary] {
        try await store.listDevices()
    }
}
