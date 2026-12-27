import CryptoKit
import Foundation

public enum SyncDiagnosticEvent: Equatable, Sendable {
    case decryptionFailed(senderDeviceID: String, channel: SyncChannelKind)
    case mediaReady(itemID: UUID, localFileName: String)
    case mediaTransferFailed(itemID: UUID, reason: String)
    case ocrCompleted(itemID: UUID)
}

public enum LANLinkKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case wifi, wired, peerToPeer, loopback, other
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
    public let readyPeerCount: Int, activeLinks: Set<LANLinkKind>, interfaceNames: [String], preferPeerToPeer: Bool

    public init(readyPeerCount: Int = 0, activeLinks: Set<LANLinkKind> = [], interfaceNames: [String] = [], preferPeerToPeer: Bool = false) {
        self.readyPeerCount = readyPeerCount; self.activeLinks = activeLinks
        self.interfaceNames = interfaceNames; self.preferPeerToPeer = preferPeerToPeer
    }

    public var isConnected: Bool { readyPeerCount > 0 }
    public var usesPeerToPeer: Bool { activeLinks.contains(.peerToPeer) }
    public var usesLocalNetwork: Bool { activeLinks.contains(.wifi) || activeLinks.contains(.wired) || activeLinks.contains(.other) }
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
        guard isConnected else { return preferPeerToPeer ? "等待近距离 P2P 设备（不尝试 Wi-Fi）" : "等待同房间设备" }
        if usesPeerToPeer && usesLocalNetwork { return "Wi-Fi + P2P 双链路 (AWDL)" }
        if usesPeerToPeer { return "P2P 点对点直连 (AWDL)" }
        if activeLinks.contains(.wired) && !activeLinks.contains(.wifi) { return "有线局域网直连" }
        if activeLinks.contains(.wifi) { return "Wi-Fi 局域网直连" }
        if activeLinks.contains(.loopback) { return "本机回环直连" }
        return "局域网直连"
    }
}

public struct SyncRuntimeStatus: Equatable, Sendable {
    public let lanConnected: Bool, lanDetails: LANConnectionDetails, relayConnected: Bool, cloudKitAvailable: Bool
    public init(lanConnected: Bool, lanDetails: LANConnectionDetails = LANConnectionDetails(), relayConnected: Bool, cloudKitAvailable: Bool) {
        self.lanConnected = lanConnected; self.lanDetails = lanDetails
        self.relayConnected = relayConnected; self.cloudKitAvailable = cloudKitAvailable
    }
}

public struct SyncDeliveryReport: Equatable, Sendable {
    public let item: ClipItem, realtimeChannelUsed: SyncChannelKind?, realtimeChannelsUsed: Set<SyncChannelKind>
    public let archivedToCloudKit: Bool, cloudError: String?

    public init(item: ClipItem, realtimeChannelUsed: SyncChannelKind?, realtimeChannelsUsed: Set<SyncChannelKind>? = nil,
                archivedToCloudKit: Bool, cloudError: String? = nil) {
        self.item = item; self.realtimeChannelUsed = realtimeChannelUsed
        self.realtimeChannelsUsed = realtimeChannelsUsed ?? (realtimeChannelUsed.map { [$0] } ?? [])
        self.archivedToCloudKit = archivedToCloudKit; self.cloudError = cloudError
    }
}

/// Orchestrates local persistence, E2EE encryption, multi-transport routing, and UUID deduplication across devices.
public actor SyncCoordinator {
    public static let inlineRelayThresholdBytes = 384 * 1024
    public static let maxCloudKitImageBytes = 10 * 1024 * 1024

    public let deviceID: String, deviceName: String
    private let store: any ClipStore, mediaStore: MediaFileStore, crypto: E2EECrypto
    private let lanTransport: (any SyncTransport)?, relayTransport: (any SyncTransport)?, cloudKitTransport: (any SyncTransport)?
    private let blobClient: RelayBlobClient?
    private var onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?
    private var onRemoteItemReceivedWithSource: (@Sendable (ClipItem, SyncChannelKind, SyncReceiveSource) async -> Void)?
    private var onDiagnosticEvent: (@Sendable (SyncDiagnosticEvent) async -> Void)?

    private var lifecycle: Task<Void, Never>?, listenerTasks: [Task<Void, Never>] = []
    private var storePreparation: Task<Void, Never>?
    private var inFlightBlobDownloads: [UUID: (token: UUID, contentHash: String, blobID: String, task: Task<URL?, Never>)] = [:]
    private var inFlightOCRTasks: [UUID: Task<Void, Never>] = [:]
    private var ocrRecognizer: @Sendable (Data) async -> String? = { await ImageOCRService.recognizeText(from: $0) }
    private var inFlightMessageIDs: Set<UUID> = [], hlcClock: HybridLogicalClock, isStopped = false
    private var lanDeliveryCounter = 0
    private var automaticPull: Task<Void, Never>?
    private var lanActivityCounter = 0, lastLANActivityInstant: ContinuousClock.Instant?
    private var lastLANPullReplyByPeer: [String: ContinuousClock.Instant] = [:]
    private var pendingLANEnvelopes: [(envelope: SyncEnvelope, queuedAt: ContinuousClock.Instant, expiresAt: Date?)] = []

    private static let defaultEchoSuppressionTTL: TimeInterval = 30
    private static let maxEchoSuppressionEntries = 128, maxLANPullReplyItems = 5, maxPendingLANEnvelopes = 5, maxCompletedMessageIDs = 512
    private static let pendingLANEnvelopeTTL: Duration = .seconds(15), maxFutureClockSkewSeconds: TimeInterval = 5.0

    private struct EchoSuppressionRecord { let keys: [String]; let itemID: UUID?; let expiresAt: Date }
    private var echoSuppressionRecords: [EchoSuppressionRecord] = []
    private var echoSuppressionIndex: [String: (expiresAt: Date, itemID: UUID?)] = [:]
    private var completedMessageIDs: [UUID: Date] = [:], completedMessageOrder: [UUID] = []

    public init(
        deviceID: String, deviceName: String, store: any ClipStore, mediaStore: MediaFileStore = MediaFileStore(),
        crypto: E2EECrypto, lanTransport: (any SyncTransport)? = nil, relayTransport: (any SyncTransport)? = nil,
        cloudKitTransport: (any SyncTransport)? = nil, blobClient: RelayBlobClient? = nil,
        onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) {
        self.deviceID = deviceID; self.deviceName = deviceName; self.store = store; self.mediaStore = mediaStore
        self.crypto = crypto; self.lanTransport = lanTransport; self.relayTransport = relayTransport
        self.cloudKitTransport = cloudKitTransport; self.blobClient = blobClient
        self.onRemoteItemReceived = onRemoteItemReceived
        self.hlcClock = HybridLogicalClock(deviceID: deviceID)
        // Open the shared store alongside transport setup and UI initialization.
        if let sqlite = store as? SQLiteClipStore, lanTransport != nil || relayTransport != nil || cloudKitTransport != nil {
            storePreparation = Task { try? await sqlite.prepareForSync() }
        }
    }

    public func setOnRemoteItemReceived(_ handler: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?) { onRemoteItemReceived = handler }
    public func setOnRemoteItemReceivedWithSource(_ handler: (@Sendable (ClipItem, SyncChannelKind, SyncReceiveSource) async -> Void)?) { onRemoteItemReceivedWithSource = handler }
    public func setOnDiagnosticEvent(_ handler: (@Sendable (SyncDiagnosticEvent) async -> Void)?) { onDiagnosticEvent = handler }
    func setOCRRecognizer(_ recognizer: @escaping @Sendable (Data) async -> String?) { ocrRecognizer = recognizer }
    var inFlightOCRTaskCount: Int { inFlightOCRTasks.count }

    private func notifyRemoteItemReceived(_ item: ClipItem, channel: SyncChannelKind, source: SyncReceiveSource) async {
        if let onRemoteItemReceivedWithSource { await onRemoteItemReceivedWithSource(item, channel, source) }
        if let onRemoteItemReceived { await onRemoteItemReceived(item, channel) }
    }

    // MARK: - Echo Suppression

    public func suppressLocalEcho(for item: ClipItem, ttl: TimeInterval = 30) {
        let rawData = item.payloadData ?? (item.hasBinaryMedia ? item.localMediaFileName.flatMap(mediaStore.loadData(fileName:)) : nil)
        recordEchoSuppression(contentHash: item.contentHash, text: item.text, rawPayloadHash: rawData.map(Self.sha256Hex), itemID: item.id, ttl: ttl)
    }

    public func suppressLocalEcho(contentHash: String, normalizedText: String? = nil, rawPayloadHash: String? = nil, ttl: TimeInterval = 30) {
        recordEchoSuppression(contentHash: contentHash, text: normalizedText, rawPayloadHash: rawPayloadHash, itemID: nil, ttl: ttl)
    }

    private static func sha256Hex(_ data: Data) -> String { ClipItem.hexString(from: SHA256.hash(data: data)) }

    private static func normalizedTextKey(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = trimmed.utf8.contains(13) ? trimmed.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : trimmed
        return norm.isEmpty ? nil : "nt:\(sha256Hex(Data(norm.utf8)))"
    }

    private static func hashKey(_ prefix: String, _ value: String?, lowercase: Bool = false) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return "\(prefix):\(lowercase ? value.lowercased() : value)"
    }

    private func rebuildEchoSuppressionIndex() {
        echoSuppressionIndex.removeAll(keepingCapacity: true)
        for rec in echoSuppressionRecords {
            for k in rec.keys where (echoSuppressionIndex[k]?.expiresAt ?? .distantPast) <= rec.expiresAt {
                echoSuppressionIndex[k] = (rec.expiresAt, rec.itemID)
            }
        }
    }

    private func recordEchoSuppression(contentHash: String?, text: String?, rawPayloadHash: String?, itemID: UUID?, ttl: TimeInterval) {
        guard ttl > 0 else { return }
        let keys = [Self.hashKey("ch", contentHash), Self.normalizedTextKey(text), Self.hashKey("raw", rawPayloadHash, lowercase: true)].compactMap { $0 }
        guard !keys.isEmpty else { return }
        let now = Date()
        if echoSuppressionRecords.count >= Self.maxEchoSuppressionEntries {
            let before = echoSuppressionRecords.count
            echoSuppressionRecords.removeAll { $0.expiresAt <= now }
            if echoSuppressionRecords.count != before { rebuildEchoSuppressionIndex() }
        }
        let exp = now.addingTimeInterval(ttl)
        echoSuppressionRecords.append(EchoSuppressionRecord(keys: keys, itemID: itemID, expiresAt: exp))
        for k in keys where (echoSuppressionIndex[k]?.expiresAt ?? .distantPast) <= exp { echoSuppressionIndex[k] = (exp, itemID) }
        if echoSuppressionRecords.count > Self.maxEchoSuppressionEntries {
            echoSuppressionRecords.removeFirst(echoSuppressionRecords.count - Self.maxEchoSuppressionEntries)
            rebuildEchoSuppressionIndex()
        }
    }

    private func lookupSuppressedEcho(contentHash: String?, text: String?, rawPayload: Data?) async -> (suppressed: Bool, existing: ClipItem?) {
        guard !echoSuppressionIndex.isEmpty else { return (false, nil) }
        let now = Date()
        func hit(_ key: String?) -> (expiresAt: Date, itemID: UUID?)? {
            guard let key, let e = echoSuppressionIndex[key], e.expiresAt > now else { return nil }; return e
        }
        guard let match = hit(Self.hashKey("ch", contentHash)) ?? hit(Self.normalizedTextKey(text)) ?? hit(Self.hashKey("raw", rawPayload.map(Self.sha256Hex), lowercase: true)) else {
            return (false, nil)
        }
        guard let id = match.itemID else { return (true, nil) }
        return (true, try? await store.item(id: id, includeDeleted: false))
    }

    // MARK: - Lifecycle & Status

    public func runtimeStatus() async -> SyncRuntimeStatus {
        let lanUp = await lanTransport?.isAvailable() ?? false
        let details: LANConnectionDetails = if let lan = lanTransport as? LANTransport { await lan.connectionDetails() }
            else if lanUp { LANConnectionDetails(readyPeerCount: 1, activeLinks: [.other]) }
            else { LANConnectionDetails() }
        return SyncRuntimeStatus(lanConnected: lanUp, lanDetails: details,
                                 relayConnected: await relayTransport?.isAvailable() ?? false,
                                 cloudKitAvailable: await cloudKitTransport?.isAvailable() ?? false)
    }

    private var allTransports: [any SyncTransport] { [lanTransport, relayTransport, cloudKitTransport].compactMap { $0 } }

    public func start() async { await runLifecycle { await self.startListeners() } }
    public func stop() async { await runLifecycle { await self.stopListeners() } }

    private func runLifecycle(_ work: @escaping @Sendable () async -> Void) async {
        let prev = lifecycle
        let task = Task { await prev?.value; await work() }
        lifecycle = task; await task.value
    }

    private func startListeners() async {
        guard listenerTasks.isEmpty else { return }
        isStopped = false
        if let lan = lanTransport as? LANTransport {
            await lan.setOnPeerReady { [weak self] in await self?.handleLANPeerReady() }
        }
        for transport in allTransports {
            let stream = await transport.incomingStream(), channel = transport.channel
            listenerTasks.append(Task { [weak self] in for await env in stream { await self?.handleIncoming(envelope: env, via: channel) } })
        }
        await withTaskGroup(of: Void.self) { group in
            for transport in allTransports { group.addTask { try? await transport.start() } }
            await storePreparation?.value
            storePreparation = nil
        }
    }

    private func stopListeners() async {
        isStopped = true
        storePreparation?.cancel()
        storePreparation = nil
        automaticPull?.cancel()
        automaticPull = nil
        if let lan = lanTransport as? LANTransport { await lan.setOnPeerReady(nil) }
        listenerTasks.forEach { $0.cancel() }; listenerTasks.removeAll()
        inFlightBlobDownloads.values.forEach { $0.task.cancel() }; inFlightBlobDownloads.removeAll()
        inFlightOCRTasks.values.forEach { $0.cancel() }; inFlightOCRTasks.removeAll()
        completedMessageIDs.removeAll(keepingCapacity: true); completedMessageOrder.removeAll(keepingCapacity: true)
        inFlightMessageIDs.removeAll(keepingCapacity: true); echoSuppressionRecords.removeAll(keepingCapacity: true)
        echoSuppressionIndex.removeAll(keepingCapacity: true); lastLANPullReplyByPeer.removeAll(keepingCapacity: true)
        pendingLANEnvelopes.removeAll(keepingCapacity: true)
        for t in allTransports { await t.stop() }
    }

    // MARK: - Local Capture & Delivery

    public func captureLocalText(_ text: String, expiresAt: Date? = nil, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        if ClipItem.isExcludedSecretText(text) {
            return SyncDeliveryReport(item: ClipItem(kind: .text, text: nil, originDeviceID: deviceID, originDeviceName: deviceName, expiresAt: expiresAt),
                                      realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let c = ContentClassifier.classify(text: text)
        return try await captureLocalItem(ClipItem(kind: c.kind, text: text, originDeviceID: deviceID, originDeviceName: deviceName, tags: c.tags, expiresAt: expiresAt),
                                          forceBroadcast: forceBroadcast)
    }

    public func captureLocalImage(_ imageData: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String = "image/jpeg", expiresAt: Date? = nil, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(kind: .image, data: imageData, thumbnailData: thumbnailData, fileName: fileName,
                                    mimeType: mimeType, tags: ["image"], expiresAt: expiresAt, forceBroadcast: forceBroadcast)
    }

    public func captureLocalVideo(_ videoData: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String = "video/mp4", expiresAt: Date? = nil, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(kind: .video, data: videoData, thumbnailData: thumbnailData, fileName: fileName,
                                    mimeType: mimeType, tags: ["video"], expiresAt: expiresAt, forceBroadcast: forceBroadcast)
    }

    public func captureLocalMedia(kind: ClipContentKind, data: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String, tags: [String] = [], expiresAt: Date? = nil, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        let itemID = UUID(), hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)
        var item = ClipItem(id: itemID, kind: kind, text: nil, payloadData: nil, thumbnailData: thumbnailData,
                            mediaFileName: fileName, mediaMimeType: mimeType, mediaByteSize: data.count, contentHash: hash,
                            originDeviceID: deviceID, originDeviceName: deviceName, tags: tags, expiresAt: expiresAt)
        if !forceBroadcast {
            let echo = await lookupSuppressedEcho(contentHash: hash, text: nil, rawPayload: data)
            if echo.suppressed { return SyncDeliveryReport(item: echo.existing ?? item, realtimeChannelUsed: nil, archivedToCloudKit: false) }
            if let latest = try? await store.newestItems(limit: 1).first, ClipConflictResolver.contentHashesEqual(latest.contentHash, hash) {
                return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
        }
        guard item.canUseContent() else { return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false) }
        let savedLocalName = try mediaStore.save(data: data, id: itemID, fileExtension: MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName))
        item.localMediaFileName = savedLocalName; item.mediaFileName = fileName ?? savedLocalName
        item.hlcTimestamp = hlcClock.tick(now: item.updatedAt)
        let outcome: UpsertOutcome
        do { outcome = try await store.upsert(item) } catch { mediaStore.delete(fileName: savedLocalName); throw error }
        let storedItem = outcome.item
        if !outcome.changed || storedItem.localMediaFileName != savedLocalName { mediaStore.delete(fileName: savedLocalName) }
        let savedNew = outcome.changed && storedItem.id == item.id
        guard !storedItem.isDeleted, storedItem.canUseContent(), savedNew || forceBroadcast else {
            return SyncDeliveryReport(item: storedItem, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        if savedNew { startBackgroundOCR(for: storedItem, imageData: data) }
        let report = await deliverMedia(storedItem, data: data)
        await pruneOrphanMediaFiles()
        return report
    }

    public func broadcastStoredItem(id: UUID) async throws -> SyncDeliveryReport? {
        guard let item = try await store.item(id: id, includeDeleted: false), item.canUseContent() else { return nil }
        guard item.hasBinaryMedia else { return try await captureLocalItem(item, forceBroadcast: true) }
        guard let data = item.localMediaFileName.flatMap(mediaStore.loadData(fileName:)) else { return nil }
        return await deliverMedia(item, data: data)
    }

    private func deliverMedia(_ item: ClipItem, data: Data) async -> SyncDeliveryReport {
        do { return try await deliver(item, media: data) }
        catch {
            await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: "加密失败"))
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false, cloudError: cloudKitTransport == nil ? nil : "加密失败")
        }
    }

    private func deliver(_ item: ClipItem, media: Data? = nil, metadataOnly: Bool = false) async throws -> SyncDeliveryReport {
        let inlineRelay = (relayTransport != nil || blobClient != nil) && (media?.count ?? 0) <= Self.inlineRelayThresholdBytes
        let inlineCloud = cloudKitTransport != nil && item.kind == .image && (media?.count ?? 0) <= Self.maxCloudKitImageBytes
        let outgoing = try OutgoingClip(item, media: media, crypto: crypto, senderID: deviceID,
                                        needsInline: media == nil || lanTransport != nil || inlineRelay || inlineCloud,
                                        isBackfill: metadataOnly && !item.isDeleted)
        let lanOK: Bool, relay: (sent: Bool, error: String?), cloud: (sent: Bool, error: String?)
        if relayTransport == nil, blobClient == nil, cloudKitTransport == nil {
            lanOK = await outgoing.sendLAN(lanTransport); relay = (false, nil); cloud = (false, nil)
        } else {
            async let l = outgoing.sendLAN(lanTransport)
            async let r = outgoing.sendRelay(relayTransport, client: blobClient)
            async let c = outgoing.sendCloud(cloudKitTransport)
            (lanOK, relay, cloud) = await (l, r, c)
        }
        if !lanOK, !metadataOnly, lanTransport != nil, let env = outgoing.envelope, item.canUseContent() { enqueuePendingLANEnvelope(env, expiresAt: item.expiresAt) }
        if media != nil, let reason = relay.error, item.canUseContent() { await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: reason)) }
        var channels: Set<SyncChannelKind> = []
        if lanOK { channels.insert(.lan) }
        if relay.sent { channels.insert(.relay) }
        return SyncDeliveryReport(item: item, realtimeChannelUsed: lanOK ? .lan : channels.first,
                                  realtimeChannelsUsed: channels, archivedToCloudKit: cloud.sent, cloudError: cloud.error)
    }

    public func captureLocalItem(_ item: ClipItem, forceBroadcast: Bool = false) async throws -> SyncDeliveryReport {
        guard item.canUseContent() else { return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false) }
        if !forceBroadcast {
            let echo = await lookupSuppressedEcho(contentHash: item.contentHash, text: item.text, rawPayload: item.payloadData)
            if echo.suppressed { return SyncDeliveryReport(item: echo.existing ?? item, realtimeChannelUsed: nil, archivedToCloudKit: false) }
            if let latest = try? await store.newestItems(limit: 1).first, latest.id != item.id,
               ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
                return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
            }
        }
        var stamped = item
        let ts = max(Date(), stamped.updatedAt)
        if let existingHLC = stamped.hlcTimestamp { _ = hlcClock.receive(existingHLC, now: ts) }
        stamped.hlcTimestamp = hlcClock.tick(now: ts)
        let outcome = try await store.upsert(stamped), saved = outcome.item
        guard !saved.isDeleted, saved.canUseContent(), forceBroadcast || (outcome.changed && saved.id == item.id) else {
            return SyncDeliveryReport(item: saved, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        return try await deliver(saved)
    }

    @discardableResult
    public func togglePinAndSync(id: UUID) async throws -> ClipItem? {
        let now = Date()
        guard let existing = try await store.item(id: id, includeDeleted: false), existing.canUseContent(at: now) else { return nil }
        if let hlc = existing.hlcTimestamp { _ = hlcClock.receive(hlc, now: now) }
        var updated = existing
        updated.isPinned.toggle()
        updated.updatedAt = max(now, existing.updatedAt.addingTimeInterval(0.001))
        updated.hlcTimestamp = hlcClock.tick(now: now)
        let persisted = try await store.upsert(updated).item
        var metadata = persisted; metadata.payloadData = nil
        _ = try await deliver(metadata, metadataOnly: true)
        return persisted
    }

    public func deleteAndSync(id: UUID) async throws {
        let now = Date(), existing = try await store.item(id: id, includeDeleted: true)
        let original = existing ?? ClipItem(id: id, kind: .text, originDeviceID: deviceID, originDeviceName: deviceName, createdAt: now)
        let tombstone = ClipConflictResolver.makeTombstone(from: original, now: now, clock: &hlcClock)
        guard try await store.upsert(tombstone).changed else { return }
        cancelMediaDownload(for: id); cancelBackgroundOCR(for: id)
        if let localMedia = existing?.localMediaFileName { mediaStore.delete(fileName: localMedia) }
        _ = try await deliver(tombstone, metadataOnly: true)
    }

    // MARK: - Incoming Processing

    private struct PreparedIncoming {
        let messageID: UUID, item: ClipItem, freshlySavedFileName: String?, previousLocalMediaFileName: String?, rawPayloadHash: String?
    }

    private func prepareIncoming(_ envelope: SyncEnvelope, expectedRoomLower: String, via channel: SyncChannelKind) async -> PreparedIncoming? {
        guard !isStopped, envelope.senderDeviceID != deviceID, envelope.roomID.lowercased() == expectedRoomLower,
              !isCompletedMessageID(envelope.messageID) else { return nil }
        guard var item = try? crypto.open(envelope: envelope) else {
            await onDiagnosticEvent?(.decryptionFailed(senderDeviceID: envelope.senderDeviceID, channel: channel)); return nil
        }
        let maxAllowed = Date().addingTimeInterval(Self.maxFutureClockSkewSeconds)
        if item.createdAt > maxAllowed { item.createdAt = maxAllowed }
        if let remoteHLC = item.hlcTimestamp { _ = hlcClock.receive(remoteHLC) }
        if item.isDeleted {
            item.localMediaFileName = nil; item.payloadData = nil; item.thumbnailData = nil; item.isPinned = false
            let prev = (try? await store.item(id: item.id, includeDeleted: false))?.localMediaFileName
            return PreparedIncoming(messageID: envelope.messageID, item: item, freshlySavedFileName: nil, previousLocalMediaFileName: prev, rawPayloadHash: nil)
        }
        if item.originDeviceID == deviceID {
            guard item.canUseContent(), let existing = try? await store.item(id: item.id, includeDeleted: false),
                  ClipConflictResolver.isNewer(item, than: existing) else { return nil }
        } else { guard item.canUseContent() else { return nil } }
        item.localMediaFileName = nil
        var savedFile: String?, rawHash: String?
        if item.hasBinaryMedia, let rawData = item.payloadData {
            guard item.matchesMediaHash(rawData), item.canUseContent() else { return nil }
            rawHash = Self.sha256Hex(rawData)
            if let savedName = try? saveDetachedMedia(rawData, for: item) {
                item.localMediaFileName = savedName; item.mediaByteSize = rawData.count; item.payloadData = nil; savedFile = savedName
            }
        }
        guard item.canUseContent() else { if let f = savedFile { mediaStore.delete(fileName: f) }; return nil }
        return PreparedIncoming(messageID: envelope.messageID, item: item, freshlySavedFileName: savedFile, previousLocalMediaFileName: nil, rawPayloadHash: rawHash)
    }

    private func finalizeIncoming(entry: PreparedIncoming, outcome: UpsertOutcome, via channel: SyncChannelKind,
                                  downloadRemoteMedia: Bool, returnDuplicate: Bool) async -> (item: ClipItem?, shouldNotify: Bool) {
        switch outcome {
        case .ignoredDuplicate(let existing):
            let same = existing.kind == entry.item.kind && existing.contentHash == entry.item.contentHash
            if let savedName = entry.freshlySavedFileName {
                if !existing.isDeleted, same, existing.canUseContent(), entry.item.canUseContent(),
                   existing.localMediaFileName == nil, let size = entry.item.mediaByteSize,
                   let updated = try? await store.attachLocalMedia(matching: existing, localMediaFileName: savedName, mediaByteSize: size) {
                    cancelMediaDownload(for: existing.id)
                    guard updated.canUseContent(), !isStopped else { return (nil, false) }
                    recordCompletedMessageIfReady(entry.messageID, item: updated)
                    await onDiagnosticEvent?(.mediaReady(itemID: updated.id, localFileName: savedName))
                    return (updated.canUseContent() ? updated : nil, false)
                }
                mediaStore.delete(fileName: savedName)
            }
            if same || (existing.isDeleted && entry.item.isDeleted) { recordCompletedMessageIfReady(entry.messageID, item: existing) }
            let ok = returnDuplicate && !existing.isDeleted && same && entry.item.canUseContent() && existing.canUseContent() && !isStopped
            return (ok ? existing : nil, false)
        case .inserted(let saved), .updated(let saved):
            guard !isStopped else { return (nil, false) }
            if saved.isDeleted {
                cancelMediaDownload(for: saved.id); cancelBackgroundOCR(for: saved.id)
                if let prev = entry.previousLocalMediaFileName { mediaStore.delete(fileName: prev) }
                recordCompletedMessageIfReady(entry.messageID, item: saved)
                if channel == .lan { lanDeliveryCounter += 1 }
                return (saved, true)
            }
            guard saved.canUseContent() else { return (nil, false) }
            recordCompletedMessageIfReady(entry.messageID, item: saved)
            recordEchoSuppression(contentHash: saved.contentHash, text: saved.text, rawPayloadHash: entry.rawPayloadHash, itemID: saved.id, ttl: Self.defaultEchoSuppressionTTL)
            if channel == .lan { lanDeliveryCounter += 1 }
            if saved.localMediaFileName != nil { cancelMediaDownload(for: saved.id) }
            if downloadRemoteMedia, saved.hasBinaryMedia, saved.localMediaFileName == nil, let blobID = saved.remoteBlobID {
                startCoalescedBlobDownload(for: saved, blobID: blobID)
            }
            return (saved.canUseContent() && !isStopped ? saved : nil, true)
        }
    }

    @discardableResult
    public func handleIncoming(envelope: SyncEnvelope, via channel: SyncChannelKind, downloadRemoteMedia: Bool = true, source: SyncReceiveSource? = nil) async -> ClipItem? {
        guard !isStopped, envelope.senderDeviceID != deviceID, let expected = (try? crypto.deriveRoomID())?.lowercased(),
              envelope.roomID.lowercased() == expected else { return nil }
        if channel == .lan && envelope.isLANPullRequest { await replyToLANPullRequest(toPeerDeviceID: envelope.senderDeviceID); return nil }
        if channel == .lan { lanActivityCounter += 1; lastLANActivityInstant = ContinuousClock.now }
        guard inFlightMessageIDs.insert(envelope.messageID).inserted else { return nil }
        defer { inFlightMessageIDs.remove(envelope.messageID) }
        guard let entry = await prepareIncoming(envelope, expectedRoomLower: expected, via: channel) else { return nil }
        guard let outcome = try? await store.upsert(entry.item) else {
            if let f = entry.freshlySavedFileName { mediaStore.delete(fileName: f) }; return nil
        }
        let fin = await finalizeIncoming(entry: entry, outcome: outcome, via: channel, downloadRemoteMedia: downloadRemoteMedia, returnDuplicate: true)
        if fin.shouldNotify, let saved = fin.item {
            await notifyRemoteItemReceived(saved, channel: channel, source: source ?? (envelope.isBackfill == true ? .backfill : .realtime))
        }
        return fin.item
    }

    @discardableResult
    public func handleIncomingBatch(_ envelopes: [SyncEnvelope], via channel: SyncChannelKind, downloadRemoteMedia: Bool = true, source: SyncReceiveSource = .backfill) async -> [ClipItem] {
        guard !isStopped, !envelopes.isEmpty, let expected = (try? crypto.deriveRoomID())?.lowercased() else { return [] }
        var claimed: [UUID] = [], deduped: [SyncEnvelope] = []
        for env in envelopes where !(channel == .lan && env.isLANPullRequest) && inFlightMessageIDs.insert(env.messageID).inserted {
            claimed.append(env.messageID); deduped.append(env)
        }
        defer { for id in claimed { inFlightMessageIDs.remove(id) } }
        var prepared: [PreparedIncoming] = []
        for env in deduped {
            guard !isStopped else { return [] }
            if let e = await prepareIncoming(env, expectedRoomLower: expected, via: channel) { prepared.append(e) }
        }
        guard !prepared.isEmpty, !isStopped else { return [] }
        guard let outcomes = try? await store.upsertBatch(prepared.map(\.item)), outcomes.count == prepared.count else {
            for e in prepared { if let f = e.freshlySavedFileName { mediaStore.delete(fileName: f) } }; return []
        }
        var imported: [ClipItem] = [], newestActive: ClipItem?, newestDeleted: ClipItem?
        for (entry, outcome) in zip(prepared, outcomes) {
            let fin = await finalizeIncoming(entry: entry, outcome: outcome, via: channel, downloadRemoteMedia: downloadRemoteMedia, returnDuplicate: false)
            if let item = fin.item {
                imported.append(item)
                if fin.shouldNotify {
                    if item.isDeleted { if newestDeleted == nil || item.createdAt > newestDeleted!.createdAt { newestDeleted = item } }
                    else if newestActive == nil || item.createdAt > newestActive!.createdAt { newestActive = item }
                }
            }
        }
        if let notify = newestActive ?? newestDeleted, !isStopped { await notifyRemoteItemReceived(notify, channel: channel, source: source) }
        return imported
    }

    private func isCompletedMessageID(_ id: UUID) -> Bool { completedMessageIDs[id].map { $0 > Date() } ?? false }

    private func recordCompletedMessageIfReady(_ id: UUID, item: ClipItem) {
        if !item.isDeleted && item.hasBinaryMedia && item.localMediaFileName == nil { return }
        if completedMessageIDs[id] == nil {
            completedMessageOrder.append(id)
            if completedMessageOrder.count > Self.maxCompletedMessageIDs { completedMessageIDs.removeValue(forKey: completedMessageOrder.removeFirst()) }
        }
        completedMessageIDs[id] = item.expiresAt ?? .distantFuture
    }

    // MARK: - LAN Pull, Backfill, OCR & Blob Downloads

    @discardableResult
    public func pullFromLANPeers(discoveryWait: Duration = .milliseconds(350), responseTimeout: Duration = .milliseconds(400)) async -> Int {
        guard !isStopped, let lan = lanTransport else { return 0 }
        if !(await lan.isAvailable()) {
            if let concrete = lan as? LANTransport { await concrete.refreshDiscovery() }
            let deadline = ContinuousClock.now + discoveryWait
            while !(await lan.isAvailable()), ContinuousClock.now < deadline, !isStopped, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        }
        guard !isStopped, await lan.isAvailable() else { return 0 }
        automaticPull?.cancel()
        let beforeDelivered = lanDeliveryCounter, beforeActivity = lanActivityCounter
        await sendLANPullRequestIfReady()
        let deadline = ContinuousClock.now + responseTimeout
        while ContinuousClock.now < deadline, !isStopped, !Task.isCancelled {
            if lanActivityCounter > beforeActivity, let last = lastLANActivityInstant, ContinuousClock.now - last >= .milliseconds(60) { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return max(0, lanDeliveryCounter - beforeDelivered)
    }

    private func enqueuePendingLANEnvelope(_ envelope: SyncEnvelope, expiresAt: Date?) {
        guard !isStopped, envelope.ciphertext.count <= LANFrameCodec.maxFrameSize - 65_536 else { return }
        let now = ContinuousClock.now
        pendingLANEnvelopes.removeAll { now - $0.queuedAt > Self.pendingLANEnvelopeTTL }
        pendingLANEnvelopes.append((envelope, now, expiresAt))
        if pendingLANEnvelopes.count > Self.maxPendingLANEnvelopes { pendingLANEnvelopes.removeFirst(pendingLANEnvelopes.count - Self.maxPendingLANEnvelopes) }
    }

    private func handleLANPeerReady() async {
        guard !isStopped, let lan = lanTransport, await lan.isAvailable() else { return }
        let now = ContinuousClock.now
        let queued = pendingLANEnvelopes.filter { now - $0.queuedAt <= Self.pendingLANEnvelopeTTL }
        pendingLANEnvelopes.removeAll(keepingCapacity: true)
        for entry in queued {
            guard !isStopped else { return }
            if let exp = entry.expiresAt, exp <= Date() { continue }
            do { try await lan.send(entry.envelope) }
            catch {
                pendingLANEnvelopes.append(entry)
                if pendingLANEnvelopes.count > Self.maxPendingLANEnvelopes { pendingLANEnvelopes.removeFirst() }
            }
        }
        // One broadcast covers peers discovered together. Flush real-time envelopes first.
        automaticPull?.cancel()
        automaticPull = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            await self?.sendLANPullRequestIfReady()
        }
    }

    private func sendLANPullRequestIfReady() async {
        guard !isStopped, let lan = lanTransport, await lan.isAvailable(), !Task.isCancelled,
              let roomID = try? crypto.deriveRoomID() else { return }
        try? await lan.send(SyncEnvelope.lanPullRequest(roomID: roomID, senderDeviceID: deviceID))
    }

    private func replyToLANPullRequest(toPeerDeviceID peerID: String? = nil) async {
        guard !isStopped, let lan = lanTransport, await lan.isAvailable() else { return }
        let peerKey = peerID ?? "", now = ContinuousClock.now
        if let last = lastLANPullReplyByPeer[peerKey], now - last < .milliseconds(200) { return }
        lastLANPullReplyByPeer[peerKey] = now
        guard let newest = try? await store.newestItems(limit: Self.maxLANPullReplyItems) else { return }
        let concrete = lan as? LANTransport
        for item in newest.sorted(by: { $0.createdAt < $1.createdAt }) where item.canUseContent() {
            guard !isStopped else { return }
            var wire = item; wire.localMediaFileName = nil
            if item.hasBinaryMedia, item.payloadData == nil, let name = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: name), data.count <= LANFrameCodec.maxFrameSize - 65_536 { wire.payloadData = data }
            guard let env = try? crypto.seal(item: wire, senderDeviceID: deviceID, isBackfill: true) else { continue }
            if let concrete, let peerID, !peerID.isEmpty { try? await concrete.send(env, toPeerDeviceID: peerID) }
            else { try? await lan.send(env) }
        }
    }

    public func ensureLocalMediaURL(for item: ClipItem) async -> URL? {
        guard !item.isDeleted, item.canUseContent(), item.hasBinaryMedia else { return nil }
        if let name = item.localMediaFileName, mediaStore.exists(fileName: name) { return mediaStore.fileURL(for: name) }
        if let raw = item.payloadData, item.matchesMediaHash(raw), item.canUseContent(), let saved = try? saveDetachedMedia(raw, for: item) {
            return mediaStore.fileURL(for: saved)
        }
        if let blobID = item.remoteBlobID {
            let url = await startCoalescedBlobDownload(for: item, blobID: blobID).value
            return item.canUseContent() ? url : nil
        }
        return nil
    }

    public func cancelMediaDownload(for itemID: UUID) { inFlightBlobDownloads.removeValue(forKey: itemID)?.task.cancel() }
    private func cancelBackgroundOCR(for itemID: UUID) { inFlightOCRTasks.removeValue(forKey: itemID)?.cancel() }

    private func startBackgroundOCR(for item: ClipItem, imageData: Data) {
        guard item.kind == .image, !isStopped, item.canUseContent() else { return }
        let id = item.id, hash = item.contentHash, recognizer = ocrRecognizer
        inFlightOCRTasks[id]?.cancel()
        inFlightOCRTasks[id] = Task<Void, Never> { [weak self] in
            let text = await recognizer(imageData)
            await self?.completeBackgroundOCR(item: item, expectedContentHash: hash, recognizedText: text)
        }
    }

    private func completeBackgroundOCR(item: ClipItem, expectedContentHash: String, recognizedText rawOCR: String?) async {
        defer { inFlightOCRTasks.removeValue(forKey: item.id) }
        guard !isStopped, !Task.isCancelled, item.canUseContent(), let rawOCR,
              !rawOCR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !ClipItem.isExcludedSecretText(rawOCR),
              let updated = try? await store.attachLocalOCRText(id: item.id, expectedContentHash: expectedContentHash, recognizedText: rawOCR) else { return }
        inFlightOCRTasks.removeValue(forKey: item.id)
        guard !isStopped, !Task.isCancelled, updated.canUseContent() else { return }
        await onDiagnosticEvent?(.ocrCompleted(itemID: item.id))
    }

    @discardableResult
    private func startCoalescedBlobDownload(for item: ClipItem, blobID: String) -> Task<URL?, Never> {
        if let existing = inFlightBlobDownloads[item.id], existing.contentHash == item.contentHash, existing.blobID == blobID { return existing.task }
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
        if inFlightBlobDownloads[itemID]?.token == token { inFlightBlobDownloads.removeValue(forKey: itemID) }
    }

    private func saveDetachedMedia(_ data: Data, for item: ClipItem) throws -> String {
        try mediaStore.save(data: data, id: UUID(), fileExtension: MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName))
    }

    @discardableResult
    private func downloadAndAttachBlob(for item: ClipItem, blobID: String) async -> URL? {
        guard !isStopped, !Task.isCancelled, !item.isDeleted, item.canUseContent(), item.hasBinaryMedia, let blobClient,
              let current = try? await store.item(id: item.id, includeDeleted: false), current.canUseContent(),
              current.kind == item.kind, current.contentHash == item.contentHash, current.remoteBlobID == blobID,
              !isStopped, !Task.isCancelled, item.canUseContent(), let creds = try? crypto.sessionCredentials() else { return nil }
        if let local = current.localMediaFileName { return mediaStore.exists(fileName: local) ? mediaStore.fileURL(for: local) : nil }
        do {
            let encrypted = try await blobClient.downloadEncryptedBlob(roomID: creds.roomID, blobID: blobID, roomAuthToken: creds.roomAuthToken)
            guard !isStopped, !Task.isCancelled, item.canUseContent() else { return nil }
            let plaintext = try crypto.openBlob(encrypted, authenticating: E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID))
            guard item.matchesMediaHash(plaintext) else {
                await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: "媒体哈希校验失败，已拒绝写入")); return nil
            }
            guard item.canUseContent(), current.canUseContent() else { return nil }
            let savedName = try saveDetachedMedia(plaintext, for: item)
            guard let updated = try? await store.attachLocalMedia(matching: item, localMediaFileName: savedName, mediaByteSize: plaintext.count) else {
                mediaStore.delete(fileName: savedName); return nil
            }
            guard !isStopped, !Task.isCancelled, item.canUseContent(), updated.canUseContent() else { return nil }
            recordEchoSuppression(contentHash: updated.contentHash, text: updated.text, rawPayloadHash: Self.sha256Hex(plaintext), itemID: updated.id, ttl: Self.defaultEchoSuppressionTTL)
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
        guard let referenced = try? await store.referencedMediaFiles() else { return }
        mediaStore.pruneOrphans(keeping: referenced)
    }

    public nonisolated func recentItems(limit: Int = 50, query: String? = nil, pinnedOnly: Bool = false, originDeviceID: String? = nil) async throws -> [ClipItem] {
        try await store.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID)
    }

    public nonisolated func knownDevices() async throws -> [ClipDeviceSummary] {
        try await store.listDevices()
    }
}

private struct OutgoingClip: Sendable {
    let item: ClipItem, media: Data?, crypto: E2EECrypto, senderID: String, envelope: SyncEnvelope?

    init(_ item: ClipItem, media: Data?, crypto: E2EECrypto, senderID: String, needsInline: Bool, isBackfill: Bool = false) throws {
        self.item = item; self.media = media; self.crypto = crypto; self.senderID = senderID
        var wire = item; wire.localMediaFileName = nil
        if let media { wire.payloadData = media; wire.remoteBlobID = nil }
        envelope = needsInline ? try crypto.seal(item: wire, senderDeviceID: senderID, isBackfill: isBackfill) : nil
    }

    func sendLAN(_ lan: (any SyncTransport)?) async -> Bool {
        guard let lan, let envelope, await lan.isAvailable(), item.canUseContent() else { return false }
        return (try? await lan.send(envelope)) != nil
    }

    func sendRelay(_ relay: (any SyncTransport)?, client: RelayBlobClient?) async -> (sent: Bool, error: String?) {
        let connected = await relay?.isAvailable() ?? false
        guard connected || client != nil, item.canUseContent() else { return (false, nil) }
        do {
            let message: SyncEnvelope
            if let media, media.count > SyncCoordinator.inlineRelayThresholdBytes {
                guard let client else { return (false, "Relay blob client not configured for large media") }
                let creds = try crypto.sessionCredentials(), blobID = item.id.uuidString.lowercased()
                let encrypted = try crypto.sealBlob(media, authenticating: E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID))
                guard item.canUseContent() else { return (false, nil) }
                try await client.uploadEncryptedBlob(encrypted, roomID: creds.roomID, blobID: blobID, roomAuthToken: creds.roomAuthToken)
                var ptr = item; ptr.localMediaFileName = nil; ptr.payloadData = nil; ptr.remoteBlobID = blobID
                message = try crypto.seal(item: ptr, senderDeviceID: senderID)
                guard message.roomID == creds.roomID else { throw SyncTransportError.notConnected }
            } else if let envelope { message = envelope }
            else { return (false, "加密失败") }
            guard item.canUseContent() else { return (false, nil) }
            if connected, let relay, (try? await relay.send(message)) != nil { return (true, nil) }
            guard let client, item.canUseContent() else { return (false, "Relay 未连接") }
            let creds = try crypto.sessionCredentials()
            guard creds.roomID == message.roomID else { throw SyncTransportError.notConnected }
            try await client.publishEnvelope(message, roomAuthToken: creds.roomAuthToken)
            return (true, nil)
        } catch RelayBlobError.httpStatus(413) { return (false, "媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传") }
        catch RelayBlobError.httpStatus(429) { return (false, "同步过于频繁，请稍后再试") }
        catch { return (false, error.localizedDescription) }
    }

    func sendCloud(_ cloud: (any SyncTransport)?) async -> (sent: Bool, error: String?) {
        guard let cloud else { return (false, nil) }
        guard await cloud.isAvailable(), item.canUseContent() else { return (false, "iCloud 未就绪") }
        if let media {
            guard item.kind == .image else { return (false, "视频暂不走 iCloud") }
            guard media.count <= SyncCoordinator.maxCloudKitImageBytes else { return (false, "图片超 10MB 暂不走 iCloud") }
        }
        guard let envelope else { return (false, "加密失败") }
        do {
            if let concrete = cloud as? CloudKitTransport, let media {
                let compact = compactEnvelope(full: envelope, image: media)
                guard item.canUseContent() else { return (false, nil) }
                try await concrete.send(envelope, kvsFallback: compact)
            } else { try await cloud.send(envelope) }
            return (true, nil)
        } catch { return (false, error.localizedDescription) }
    }

    func publishCloudOnce(policy: ICloudCleanupPolicy?, cloudImage: Data?, compactImage: Data?) async -> Bool {
        guard let policy, item.canUseContent() else { return false }
        let full: SyncEnvelope?, kvs: SyncEnvelope?
        if let media {
            guard item.kind == .image else { return false }
            if media.count <= SyncCoordinator.maxCloudKitImageBytes { full = envelope }
            else if let cloudImage, cloudImage.count <= SyncCoordinator.maxCloudKitImageBytes { full = imageEnvelope(cloudImage, omitThumbnail: false) }
            else { full = nil }
            kvs = compactEnvelope(full: full, image: compactImage ?? cloudImage ?? media) ?? full
        } else { full = envelope; kvs = full }
        guard item.canUseContent() else { return false }
        let published = kvs.map { CloudKitTransport.publishEnvelopeToKVS($0, cleanupPolicy: policy) } ?? false
        guard let full, item.canUseContent() else { return published }
        let archived = await CloudKitTransport.publishEnvelopeToCloudKit(full)
        return published || archived
    }

    private func imageEnvelope(_ data: Data, omitThumbnail: Bool) -> SyncEnvelope? {
        var img = item; img.localMediaFileName = nil; img.remoteBlobID = nil; img.payloadData = data; img.mediaByteSize = data.count
        if omitThumbnail { img.thumbnailData = nil }
        if data != media { img.mediaMimeType = "image/jpeg"; img.contentHash = ClipItem.computeHash(kind: .image, text: item.text, payloadData: data) }
        return try? crypto.seal(item: img, senderDeviceID: senderID)
    }

    private func compactEnvelope(full: SyncEnvelope?, image: Data) -> SyncEnvelope? {
        if let full, CloudKitTransport.fitsKVS(full) { return nil }
        for budget in [CloudKitTransport.maxKVSRawImageBytes, 180 * 1024, 150 * 1024, 110 * 1024] {
            guard let data = CloudKitTransport.compactImageDataForKVS(from: image, maxBytes: budget),
                  let candidate = imageEnvelope(data, omitThumbnail: true), CloudKitTransport.fitsKVS(candidate) else { continue }
            return candidate
        }
        return nil
    }
}

public struct ExtensionClipPublisher: Sendable {
    private let store: any ClipStore, mediaStore: MediaFileStore, crypto: E2EECrypto
    private let client: RelayBlobClient?, cloudPolicy: ICloudCleanupPolicy?

    public init(store: any ClipStore, mediaStore: MediaFileStore, crypto: E2EECrypto,
                client: RelayBlobClient?, cloudPolicy: ICloudCleanupPolicy?) {
        self.store = store; self.mediaStore = mediaStore; self.crypto = crypto
        self.client = client; self.cloudPolicy = cloudPolicy
    }

    public func saveAndPublish(_ item: ClipItem, media: Data? = nil, cloudImage: Data? = nil,
                               compactImage: Data? = nil, manual: Bool = false) async throws -> [SyncChannelKind]? {
        guard item.canUseContent() else { return nil }
        var local = item
        if let media {
            let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
            local.localMediaFileName = try mediaStore.save(data: media, id: item.id, fileExtension: ext)
            local.contentHash = ClipItem.computeHash(kind: item.kind, text: item.text, payloadData: media)
            local.mediaByteSize = media.count; local.payloadData = nil
        }
        let outcome: UpsertOutcome
        do { outcome = try await store.upsert(local) }
        catch { if media != nil, let name = local.localMediaFileName { mediaStore.delete(fileName: name) }; throw error }
        let saved = outcome.item
        if media != nil, let name = local.localMediaFileName, saved.localMediaFileName != name || !outcome.changed { mediaStore.delete(fileName: name) }
        guard (manual || outcome.changed), !saved.isDeleted, saved.canUseContent() else { return nil }
        let pending = manual ? nil : PendingBroadcastQueue()
        pending?.enqueue(saved.id)
        let inlineRelay = client != nil && (media?.count ?? 0) <= SyncCoordinator.inlineRelayThresholdBytes
        let inlineCloud = cloudPolicy != nil && (media == nil || (saved.kind == .image && (media?.count ?? 0) <= SyncCoordinator.maxCloudKitImageBytes))
        guard let outgoing = try? OutgoingClip(saved, media: media, crypto: crypto, senderID: item.originDeviceID, needsInline: inlineRelay || inlineCloud) else { return [] }
        async let relay = outgoing.sendRelay(nil, client: client)
        async let cloud = outgoing.publishCloudOnce(policy: cloudPolicy, cloudImage: cloudImage, compactImage: compactImage)
        var channels: [SyncChannelKind] = []
        if await relay.sent { channels.append(.relay) }
        if await cloud { channels.append(.cloudKit) }
        if !channels.isEmpty { pending?.remove(saved.id) }
        return channels
    }
}
