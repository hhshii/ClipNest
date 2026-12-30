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
    private var copyClock: HybridLogicalClock
    private var lanDeliveryCounter = 0
    private var automaticPull: Task<Void, Never>?
    private let automaticHistorySync: Bool
    private var requests: [UUID: AsyncStream<LANReply>.Continuation] = [:]
    private var mediaParts = LANMediaParts()
    private var onLatestRequest: (@Sendable () async -> String?)?
    private var appliedCopy: String?
    private var retryingHandoffs = false
    private var activeRoomID: String?
    private var excludeHistoryThrough: String?
    private var lanActivityCounter = 0, lastLANActivityInstant: ContinuousClock.Instant?
    private var lastLANPullReplyByPeer: [String: ContinuousClock.Instant] = [:]
    private struct PendingLANCopy {
        let id: UUID
        let order: String
        let roomID: String
        let queuedAt: ContinuousClock.Instant
    }
    private var pendingLANCopies: [PendingLANCopy] = []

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
        automaticHistorySync: Bool = true,
        onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) {
        self.deviceID = deviceID; self.deviceName = deviceName; self.store = store; self.mediaStore = mediaStore
        self.crypto = crypto; self.lanTransport = lanTransport; self.relayTransport = relayTransport
        self.cloudKitTransport = cloudKitTransport; self.blobClient = blobClient
        self.automaticHistorySync = automaticHistorySync
        self.onRemoteItemReceived = onRemoteItemReceived
        self.hlcClock = HybridLogicalClock(deviceID: deviceID)
        self.copyClock = HybridLogicalClock(deviceID: deviceID)
        // Open the shared store alongside transport setup and UI initialization.
        if let sqlite = store as? SQLiteClipStore, lanTransport != nil || relayTransport != nil || cloudKitTransport != nil {
            storePreparation = Task { try? await sqlite.prepareForSync() }
        }
    }

    public func setOnRemoteItemReceived(_ handler: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?) { onRemoteItemReceived = handler }
    public func setOnRemoteItemReceivedWithSource(_ handler: (@Sendable (ClipItem, SyncChannelKind, SyncReceiveSource) async -> Void)?) { onRemoteItemReceivedWithSource = handler }
    public func setOnDiagnosticEvent(_ handler: (@Sendable (SyncDiagnosticEvent) async -> Void)?) { onDiagnosticEvent = handler }
    public func setOnLatestRequest(_ handler: @escaping @Sendable () async -> String?) { onLatestRequest = handler }
    public func didApplyCopy(_ item: ClipItem) { appliedCopy = item.copyTimestamp }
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
        if let sqlite = store as? SQLiteClipStore, automaticHistorySync, let room = try? crypto.deriveRoomID() {
            activeRoomID = room
            do { excludeHistoryThrough = try await sqlite.activateRoom(room) }
            catch { excludeHistoryThrough = HybridLogicalClock.makeTimestamp(date: Date(), deviceID: deviceID) }
        }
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
        for request in requests.values { request.finish() }
        requests.removeAll()
        appliedCopy = nil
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
        pendingLANCopies.removeAll(keepingCapacity: true)
        mediaParts = LANMediaParts()
        for t in allTransports { await t.stop() }
    }

    // MARK: - Local Capture & Delivery

    public typealias LocalSaveHandler = @Sendable (ClipItem) async -> Void

    private func nextCopyTimestamp() async throws -> String {
        if let sqlite = store as? SQLiteClipStore {
            return try await sqlite.reserveCopyTimestamp(deviceID: deviceID)
        }
        return copyClock.tick()
    }

    private func existingCopy(_ item: ClipItem, payload: Data?) async -> ClipItem? {
        let echo = await lookupSuppressedEcho(contentHash: item.contentHash, text: item.text, rawPayload: payload)
        // Only an exact re-copy after another gesture can supersede the echo guard.
        if echo.suppressed {
            guard let previous = echo.existing else { return item }
            if !ClipConflictResolver.contentHashesEqual(previous.contentHash, item.contentHash) { return previous }
        }
        let latest = try? await store.newestItems(limit: 1).first
        if let latest, latest.id != item.id, ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) { return latest }
        if let previous = echo.existing, latest?.copiedByDeviceID != deviceID { return previous }
        return nil
    }

    public func captureLocalText(_ text: String, expiresAt: Date? = nil, forceBroadcast: Bool = false,
                                 onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport {
        if ClipItem.isExcludedSecretText(text) {
            return SyncDeliveryReport(item: ClipItem(kind: .text, text: nil, originDeviceID: deviceID, originDeviceName: deviceName, expiresAt: expiresAt),
                                      realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let c = ContentClassifier.classify(text: text)
        return try await captureLocalItem(ClipItem(kind: c.kind, text: text, originDeviceID: deviceID, originDeviceName: deviceName, tags: c.tags, expiresAt: expiresAt),
                                          forceBroadcast: forceBroadcast, onStored: onStored)
    }

    public func captureLocalImage(_ imageData: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String = "image/jpeg", expiresAt: Date? = nil, forceBroadcast: Bool = false,
                                 onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(kind: .image, data: imageData, thumbnailData: thumbnailData, fileName: fileName,
                                    mimeType: mimeType, tags: ["image"], expiresAt: expiresAt, forceBroadcast: forceBroadcast, onStored: onStored)
    }

    public func captureLocalVideo(_ videoData: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String = "video/mp4", expiresAt: Date? = nil, forceBroadcast: Bool = false,
                                 onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(kind: .video, data: videoData, thumbnailData: thumbnailData, fileName: fileName,
                                    mimeType: mimeType, tags: ["video"], expiresAt: expiresAt, forceBroadcast: forceBroadcast, onStored: onStored)
    }

    public func captureLocalMedia(kind: ClipContentKind, data: Data, thumbnailData: Data? = nil, fileName: String? = nil,
                                  mimeType: String, tags: [String] = [], expiresAt: Date? = nil, forceBroadcast: Bool = false,
                                 onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport {
        let itemID = UUID(), hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)
        var item = ClipItem(id: itemID, kind: kind, text: nil, payloadData: nil, thumbnailData: thumbnailData,
                            mediaFileName: fileName, mediaMimeType: mimeType, mediaByteSize: data.count, contentHash: hash,
                            originDeviceID: deviceID, originDeviceName: deviceName, tags: tags, expiresAt: expiresAt)
        item.copyTimestamp = try await nextCopyTimestamp()
        if !forceBroadcast, let latest = await existingCopy(item, payload: data) {
            return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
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
        guard !storedItem.isDeleted, storedItem.canUseContent(), storedItem.copyTimestamp == item.copyTimestamp else {
            return SyncDeliveryReport(item: storedItem, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        await onStored?(storedItem)
        if savedNew { startBackgroundOCR(for: storedItem, imageData: data) }
        let report = await deliverMedia(storedItem, data: data)
        await pruneOrphanMediaFiles()
        return report
    }

    /// Selecting a history row is a new gesture. Retrying an offline delivery keeps its original event.
    public func recopyStoredItem(id: UUID, onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport? {
        let stamp = try await nextCopyTimestamp()
        guard var item = try await store.item(id: id, includeDeleted: false), item.canUseContent() else { return nil }
        item.copyTimestamp = stamp
        let stored = try await store.upsert(item).item
        guard !stored.isDeleted, stored.canUseContent(), stored.copyTimestamp == stamp else { return nil }
        await onStored?(stored)
        return try await broadcast(stored)
    }

    public func broadcastStoredItem(id: UUID) async throws -> SyncDeliveryReport? {
        guard let item = try await store.item(id: id, includeDeleted: false), canShareStoredCopy(item) else { return nil }
        return try await broadcast(item)
    }

    private func canShareStoredCopy(_ item: ClipItem) -> Bool {
        guard !item.isDeleted, item.canUseContent() else { return false }
        if let activeRoomID, (try? crypto.deriveRoomID()) != activeRoomID { return false }
        return excludeHistoryThrough.map { item.copyOrder > $0 } ?? true
    }

    /// Flush only records saved for this pairing. A newer gesture for the same row supersedes the old retry.
    public func retryPendingHandoffs() async {
        guard !retryingHandoffs, !isStopped, automaticHistorySync,
              let db = store as? SQLiteClipStore, let room = try? crypto.deriveRoomID() else { return }
        retryingHandoffs = true
        defer { retryingHandoffs = false }
        guard let pending = try? await db.pendingHandoffs(roomID: room) else { return }
        for entry in pending.reversed() {
            guard !isStopped, !Task.isCancelled, (try? crypto.deriveRoomID()) == room else { return }
            let current: ClipItem?
            do { current = try await db.item(id: entry.id) } catch { continue }
            guard let item = current, entry.matches(item), item.copiedByDeviceID == deviceID, canShareStoredCopy(item) else {
                try? await db.removePendingHandoff(id: entry.id, order: entry.order, roomID: room)
                continue
            }
            guard (try? crypto.deriveRoomID()) == room, let report = try? await broadcast(item),
                  !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit else { continue }
            try? await db.removePendingHandoff(id: entry.id, order: entry.order, roomID: room)
        }
    }

    private func broadcast(_ item: ClipItem) async throws -> SyncDeliveryReport? {
        guard item.hasBinaryMedia else { return try await deliver(item) }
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
        let lanReady = await lanTransport?.isAvailable() ?? false
        if isStopped || (activeRoomID != nil && activeRoomID != (try? crypto.deriveRoomID())) {
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let inlineRelay = (relayTransport != nil || blobClient != nil) && (media?.count ?? 0) <= Self.inlineRelayThresholdBytes
        let inlineCloud = cloudKitTransport != nil && item.kind == .image && (media?.count ?? 0) <= Self.maxCloudKitImageBytes
        let outgoing = try OutgoingClip(item, media: media, crypto: crypto, senderID: deviceID,
                                        needsInline: media == nil || lanReady || inlineRelay || inlineCloud,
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
        if !lanOK, !metadataOnly, lanTransport != nil, !isStopped, canShareStoredCopy(item), let room = try? crypto.deriveRoomID() {
            enqueuePendingLANCopy(PendingLANCopy(id: item.id, order: item.copyOrder, roomID: room, queuedAt: .now))
        }
        if media != nil, let reason = relay.error, item.canUseContent() { await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: reason)) }
        var channels: Set<SyncChannelKind> = []
        if lanOK { channels.insert(.lan) }
        if relay.sent { channels.insert(.relay) }
        return SyncDeliveryReport(item: item, realtimeChannelUsed: lanOK ? .lan : channels.first,
                                  realtimeChannelsUsed: channels, archivedToCloudKit: cloud.sent, cloudError: cloud.error)
    }

    public func captureLocalItem(_ item: ClipItem, forceBroadcast: Bool = false,
                                 onStored: LocalSaveHandler? = nil) async throws -> SyncDeliveryReport {
        guard !item.isDeleted, item.canUseContent() else { return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false) }
        var stamped = item
        stamped.copyTimestamp = try await nextCopyTimestamp()
        if !forceBroadcast, let latest = await existingCopy(item, payload: item.payloadData) {
            return SyncDeliveryReport(item: latest, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let ts = max(Date(), stamped.updatedAt)
        if let existingHLC = stamped.hlcTimestamp { _ = hlcClock.receive(existingHLC, now: ts) }
        stamped.hlcTimestamp = hlcClock.tick(now: ts)
        let outcome = try await store.upsert(stamped), saved = outcome.item
        guard !saved.isDeleted, saved.canUseContent(), saved.copyTimestamp == stamped.copyTimestamp else {
            return SyncDeliveryReport(item: saved, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        await onStored?(saved)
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
        guard canShareStoredCopy(persisted) else { return persisted }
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
        if let existing, !existing.isDeleted, !canShareStoredCopy(existing) { return }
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
        if envelope.lanMedia == .attached {
            guard channel == .lan, envelope.lanOperation == .push || envelope.lanOperation == .latestItem,
                  item.kind == .image, !item.isDeleted, item.payloadData == nil,
                  let bytes = mediaParts.take(for: envelope, expectedSize: item.mediaByteSize) else { return nil }
            item.payloadData = bytes
        }
        let maxAllowed = Date().addingTimeInterval(Self.maxFutureClockSkewSeconds)
        if item.createdAt > maxAllowed { item.createdAt = maxAllowed }
        if let raw = item.copyTimestamp {
            guard let stamp = HLCTimestamp(rawValue: raw), stamp.rawValue == raw,
                  stamp.deviceID.utf8.count <= 256, item.copiedAt <= maxAllowed else { return nil }
            _ = copyClock.receive(raw)
        }
        if let remoteHLC = item.hlcTimestamp { _ = hlcClock.receive(remoteHLC) }
        if item.isDeleted {
            item.localMediaFileName = nil; item.payloadData = nil; item.thumbnailData = nil; item.isPinned = false
            let prev = (try? await store.item(id: item.id, includeDeleted: false))?.localMediaFileName
            return PreparedIncoming(messageID: envelope.messageID, item: item, freshlySavedFileName: nil, previousLocalMediaFileName: prev, rawPayloadHash: nil)
        }
        // An item originally created here can be explicitly copied again on another device.
        // Repeated pulls of that gesture still need a correlated response.
        if item.originDeviceID == deviceID && item.copiedByDeviceID != envelope.senderDeviceID {
            guard item.canUseContent(), let existing = try? await store.item(id: item.id, includeDeleted: false),
                  ClipConflictResolver.mergedUpdate(item, existing: existing) != nil else { return nil }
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
            if let temporary = entry.freshlySavedFileName, saved.localMediaFileName != temporary {
                mediaStore.delete(fileName: temporary)
            }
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
        if channel == .lan {
            switch envelope.lanOperation {
            case .mediaPart:
                if let request = envelope.replyTo, requests[request] == nil { return nil }
                guard automaticHistorySync || envelope.replyTo != nil else { return nil }
                if mediaParts.append(envelope, crypto: crypto) {
                    if let request = envelope.replyTo { requests[request]?.yield(.receivingMedia) }
                    Task { [weak self] in
                        try? await Task.sleep(for: LANMediaParts.lifetime)
                        await self?.discardExpiredParts()
                    }
                }
                return nil
            case .latest:
                if envelope.ciphertext.isEmpty, automaticHistorySync { await replyWithLatest(to: envelope) }
                return nil
            case .copied, .received, .empty:
                mediaParts.discard(envelope.messageID)
                if let request = envelope.replyTo, envelope.ciphertext.isEmpty {
                    requests[request]?.yield(envelope.lanOperation == .empty ? .empty : .receipt(envelope.lanOperation == .copied))
                }
                return nil
            case .latestItem:
                guard let request = envelope.replyTo, requests[request] != nil, envelope.isBackfill == true else { return nil }
            case .push, nil:
                if envelope.isLANPullRequest {
                    if automaticHistorySync { await replyToLANPullRequest(toPeerDeviceID: envelope.senderDeviceID) }
                    return nil
                }
                // A transient extension should not ingest unsolicited broadcasts.
                // A legacy peer may reply with uncorrelated backfill during a pull.
                if !automaticHistorySync && (envelope.isBackfill != true || requests.isEmpty) { return nil }
            }
        }
        if channel == .lan { lanActivityCounter += 1; lastLANActivityInstant = ContinuousClock.now }
        guard inFlightMessageIDs.insert(envelope.messageID).inserted else { return nil }
        defer { inFlightMessageIDs.remove(envelope.messageID) }
        guard let entry = await prepareIncoming(envelope, expectedRoomLower: expected, via: channel) else {
            if channel == .lan, envelope.lanOperation == .latestItem, let id = envelope.replyTo {
                requests[id]?.yield(.empty)
            }
            return nil
        }
        guard let outcome = try? await store.upsert(entry.item) else {
            if let f = entry.freshlySavedFileName { mediaStore.delete(fileName: f) }; return nil
        }
        let fin = await finalizeIncoming(entry: entry, outcome: outcome, via: channel, downloadRemoteMedia: downloadRemoteMedia, returnDuplicate: true)
        if fin.shouldNotify, let saved = fin.item {
            await notifyRemoteItemReceived(saved, channel: channel, source: source ?? (envelope.isBackfill == true ? .backfill : .realtime))
        }
        if channel == .lan, let saved = fin.item, !saved.isDeleted, saved.canUseContent() {
            if envelope.lanOperation == .latestItem, let id = envelope.replyTo {
                let matches = saved.copiedByDeviceID == envelope.senderDeviceID && saved.copyOrder == entry.item.copyOrder
                requests[id]?.yield(matches ? .item(saved) : .empty)
            } else if !automaticHistorySync, envelope.lanOperation == nil, envelope.isBackfill == true,
                      saved.copiedByDeviceID == envelope.senderDeviceID, saved.copyOrder == entry.item.copyOrder {
                // Older devices answer a latest request with their regular history, without a request ID.
                for request in requests.values { request.yield(.legacyItem(saved)) }
            } else if envelope.lanOperation == .push, let stamp = entry.item.copyTimestamp,
                      stamp == saved.copyTimestamp, saved.copiedByDeviceID == envelope.senderDeviceID {
                await respond(to: envelope, operation: appliedCopy == stamp ? .copied : .received)
            }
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
                    else if newestActive == nil || ClipItem.copiedEarlier(newestActive!, item) { newestActive = item }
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

    private func discardExpiredParts() { mediaParts.discardExpired() }

    private enum LANReply: Sendable {
        case sent
        case receivingMedia
        case item(ClipItem)
        case legacyItem(ClipItem)
        case empty
        case receipt(Bool)
    }

    public enum PushReceipt: Equatable, Sendable {
        case unavailable, sent, received, copied
    }

    private func waitForPeer(_ timeout: Duration) async -> Bool {
        guard let lanTransport else { return false }
        let start = ContinuousClock.now
        let deadline = start + timeout
        var offered = false
        while !isStopped && !Task.isCancelled {
            if await lanTransport.isAvailable() {
                let grace = await (lanTransport as? LANTransport)?.macDiscoveryGrace ?? .zero
                if ContinuousClock.now - start >= grace || ContinuousClock.now >= deadline { return true }
            }
            guard ContinuousClock.now < deadline else { break }
            if !offered, !automaticHistorySync, ContinuousClock.now - start >= .milliseconds(350) {
                await (lanTransport as? LANTransport)?.offerReturnPath()
                offered = true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    public enum LatestLANResult: Equatable, Sendable {
        case unavailable
        case empty
        case item(ClipItem)
    }

    /// An explicit empty reply also covers protected content. Never replace it with an older cloud record.
    public func requestLatestFromLAN(discoveryWait: Duration = .milliseconds(2400),
                                     responseTimeout: Duration = .seconds(3),
                                     newerThanCopy: String? = nil) async -> LatestLANResult {
        guard let room = try? crypto.deriveRoomID(), await waitForPeer(discoveryWait) else { return .unavailable }
        var request = SyncEnvelope.lanPullRequest(roomID: room, senderDeviceID: deviceID)
        request.lanOperation = .latest
        request.lanMedia = .supported
        request.newerThanCopy = newerThanCopy
        request.requestsOnly = automaticHistorySync ? nil : true
        let route = await (lanTransport as? LANTransport)?.handoffRoute()
        switch await exchange(request, route: route, timeout: responseTimeout) {
        case .item(let item): return .item(item)
        case .empty: return .empty
        default: return .unavailable
        }
    }

    public func pullLatestFromLAN(discoveryWait: Duration = .milliseconds(2400),
                                  responseTimeout: Duration = .seconds(3)) async -> ClipItem? {
        let response = await requestLatestFromLAN(discoveryWait: discoveryWait, responseTimeout: responseTimeout)
        if case .item(let item) = response { return item }
        return nil
    }

    func sendForHandoff(_ item: ClipItem, media: Data?, room: String,
                        discoveryWait: Duration = .milliseconds(2400)) async throws -> PushReceipt {
        guard await waitForPeer(discoveryWait) else { return .unavailable }
        let route = await (lanTransport as? LANTransport)?.handoffRoute()
        var request = try handoffEnvelope(for: item, media: media, supportsParts: route?.supportsMediaParts == true)
        guard request.roomID == room else { throw HandoffError.roomChanged }
        request.lanOperation = .push
        request.requestsOnly = automaticHistorySync ? nil : true
        let large = request.lanMedia == .attached || request.ciphertext.count > LANMediaParts.partSize
        switch await exchange(request, media: media, route: route, timeout: large ? .seconds(10) : .milliseconds(900)) {
        case .receipt(let applied): return applied ? .copied : .received
        case .sent: return .sent
        default: return .unavailable
        }
    }

    private func handoffEnvelope(for item: ClipItem, media: Data?, supportsParts: Bool, backfill: Bool = false) throws -> SyncEnvelope {
        var wire = item
        wire.localMediaFileName = nil
        let bytes = media ?? item.payloadData
        let size = bytes?.count ?? 0
        let split = supportsParts && item.kind == .image && size > LANMediaParts.partSize && size <= ClipImageEncoding.maxImageBytes
        if let bytes {
            wire.remoteBlobID = nil
            wire.mediaByteSize = size
            wire.payloadData = split ? nil : bytes
        }
        var envelope = try crypto.seal(item: wire, senderDeviceID: deviceID, isBackfill: backfill)
        envelope.lanMedia = split ? .attached : .supported
        return envelope
    }

    private func sendHandoffMessage(_ message: SyncEnvelope, media: Data?, route: LANTransport.HandoffRoute?,
                                    latest: ClipItem? = nil) async throws {
        guard let lanTransport, !isStopped, !Task.isCancelled else { throw SyncTransportError.notConnected }
        if let lan = lanTransport as? LANTransport, let route {
            if message.lanMedia == .attached {
                guard let media else { throw SyncTransportError.encodingFailed }
                try await LANMediaParts.send(media, for: message, crypto: crypto, over: lan, route: route)
                // Only the final envelope permits storage and paste. A newer Mac copy
                // while the image was in transit invalidates the entire response.
                if let latest {
                    let current = await currentLocalCopy()
                    if current?.representsSameCopy(as: latest) != true || !canShareStoredCopy(latest) {
                        var empty = SyncEnvelope(messageID: message.messageID, roomID: message.roomID,
                                                 senderDeviceID: deviceID, ciphertext: Data())
                        empty.lanOperation = .empty
                        empty.replyTo = message.replyTo
                        try await lan.send(empty, using: route)
                        return
                    }
                }
            }
            try Task.checkCancellation()
            try await lan.send(message, using: route)
        } else {
            try await lanTransport.send(message)
        }
    }

    private func exchange(_ request: SyncEnvelope, media: Data? = nil, route: LANTransport.HandoffRoute?,
                          timeout: Duration) async -> LANReply? {
        guard !Task.isCancelled, !isStopped else { return nil }
        let targets = route?.count ?? 1
        guard targets > 0 else { return nil }
        let (stream, sink) = AsyncStream<LANReply>.makeStream()
        requests[request.messageID] = sink
        func finishAfter(_ duration: Duration) -> Task<Void, Never> {
            Task {
                do { try await Task.sleep(for: duration) } catch { return }
                sink.finish()
            }
        }
        var expiry = finishAfter(timeout)
        var receivingMedia = false
        // Network.framework can keep a send pending if a peer goes to sleep mid-frame.
        let sending = Task {
            do {
                try await sendHandoffMessage(request, media: media, route: route)
                sink.yield(.sent)
            } catch { sink.finish() }
        }
        defer {
            expiry.cancel()
            sending.cancel()
            sink.finish()
            requests.removeValue(forKey: request.messageID)
        }
        var candidate: ClipItem?
        var responses = 0
        var didSend = false
        var legacy: ClipItem?
        for await reply in stream {
            switch (request.lanOperation, reply) {
            case (.latest, .receivingMedia):
                if !receivingMedia {
                    receivingMedia = true
                    expiry.cancel()
                    expiry = finishAfter(LANMediaParts.lifetime)
                }
                continue
            case (_, .sent):
                didSend = true
                continue
            case (.latest, .legacyItem(let item)):
                if legacy.map({ ClipItem.copiedEarlier($0, item) }) ?? true { legacy = item }
                continue
            case (.latest, .item(let item)):
                if candidate.map({ ClipItem.copiedEarlier($0, item) }) ?? true { candidate = item }
            case (.latest, .empty), (.push, .receipt(false)): break
            case (.push, .receipt(true)): return reply
            default: continue
            }
            responses += 1
            if responses >= targets { break }
        }
        guard !Task.isCancelled, !isStopped else { return nil }
        if request.lanOperation == .push {
            if responses > 0 { return .receipt(false) }
            return didSend ? .sent : nil
        }
        if let candidate { return .item(candidate) }
        if responses > 0 { return .empty }
        if let legacy, legacy.canApplyRemoteCopy(deviceID: deviceID, lastLocalCopy: nil, lastApplied: nil) {
            return .item(legacy)
        }
        return nil
    }

    private func respond(to request: SyncEnvelope, operation: SyncEnvelope.LANOperation,
                         payload: SyncEnvelope? = nil, media: Data? = nil, latest: ClipItem? = nil) async {
        guard !isStopped, let lanTransport else { return }
        var response = payload ?? SyncEnvelope.lanPullRequest(roomID: request.roomID, senderDeviceID: deviceID)
        response.lanOperation = operation
        if response.lanMedia == nil { response.lanMedia = .supported }
        response.replyTo = request.messageID
        do {
            let route = try await (lanTransport as? LANTransport)?.responseRoute(to: request.messageID)
            try await sendHandoffMessage(response, media: media, route: route, latest: latest)
        } catch { return }
    }

    private func currentLocalCopy() async -> ClipItem? {
        // A newer history-only delivery can coexist with a still-current Mac pasteboard.
        if let onLatestRequest {
            guard let stamp = await onLatestRequest() else { return nil }
            return try? await store.item(copyOrder: stamp)
        }
        return try? await store.newestItems(limit: 1).first
    }

    private func replyWithLatest(to request: SyncEnvelope) async {
        guard let item = await currentLocalCopy(),
              request.newerThanCopy.map({ item.copyOrder > $0 }) ?? true,
              item.copiedByDeviceID == deviceID, canShareStoredCopy(item) else {
            await respond(to: request, operation: .empty)
            return
        }
        let media = item.payloadData ?? item.localMediaFileName.flatMap(mediaStore.loadData(fileName:))
        let parts = request.lanMedia == .supported && lanTransport is LANTransport
        guard let envelope = try? handoffEnvelope(for: item, media: media, supportsParts: parts, backfill: true),
              envelope.roomID == request.roomID else {
            await respond(to: request, operation: .empty)
            return
        }
        await respond(to: request, operation: .latestItem, payload: envelope, media: media, latest: item)
    }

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

    private func enqueuePendingLANCopy(_ copy: PendingLANCopy) {
        // Keep an event reference, never a second copy of each encrypted video in memory.
        if pendingLANCopies.contains(where: { $0.id == copy.id && $0.order >= copy.order }) { return }
        pendingLANCopies.removeAll {
            $0.id == copy.id || ContinuousClock.now - $0.queuedAt > Self.pendingLANEnvelopeTTL
        }
        pendingLANCopies.append(copy)
        pendingLANCopies.sort { $0.order > $1.order }
        if pendingLANCopies.count > Self.maxPendingLANEnvelopes { pendingLANCopies.removeLast() }
    }

    private func handleLANPeerReady() async {
        guard !isStopped, automaticHistorySync, let lan = lanTransport, await lan.isAvailable() else { return }
        // Allow a short-lived action to identify its socket before sending a backlog.
        if !pendingLANCopies.isEmpty {
            try? await Task.sleep(for: .milliseconds(60))
            guard !isStopped, !Task.isCancelled, await lan.isAvailable() else { return }
        }
        let queued = pendingLANCopies
        pendingLANCopies.removeAll(keepingCapacity: true)
        for entry in queued {
            guard !isStopped else { return }
            guard ContinuousClock.now - entry.queuedAt <= Self.pendingLANEnvelopeTTL,
                  let item = try? await store.item(id: entry.id, includeDeleted: false),
                  item.copyOrder == entry.order, canShareStoredCopy(item),
                  let envelope = backfillEnvelope(for: item, isBackfill: false), envelope.roomID == entry.roomID else { continue }
            do { try await lan.send(envelope) }
            catch { enqueuePendingLANCopy(entry) }
        }
        // One broadcast covers peers discovered together. Flush real-time envelopes first.
        automaticPull?.cancel()
        automaticPull = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            await self?.sendLANPullRequestIfReady()
            await self?.retryPendingHandoffs()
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
        for item in newest.sorted(by: ClipItem.copiedEarlier) where canShareStoredCopy(item) {
            guard !isStopped else { return }
            guard let env = backfillEnvelope(for: item) else { continue }
            if let concrete, let peerID, !peerID.isEmpty { try? await concrete.send(env, toPeerDeviceID: peerID) }
            else { try? await lan.send(env) }
        }
    }

    private func backfillEnvelope(for item: ClipItem, isBackfill: Bool = true) -> SyncEnvelope? {
        var wire = item
        wire.localMediaFileName = nil
        if item.hasBinaryMedia, item.payloadData == nil, let name = item.localMediaFileName,
           let data = mediaStore.loadData(fileName: name), data.count <= LANFrameCodec.maxFrameSize - 65_536 {
            wire.payloadData = data
        }
        return try? crypto.seal(item: wire, senderDeviceID: deviceID, isBackfill: isBackfill)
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

    public nonisolated func isCurrentCopy(_ item: ClipItem, previousOrder: String? = nil) async -> Bool {
        guard let newest = try? await store.newestItems(limit: 1).first else { return false }
        if newest.representsSameCopy(as: item) { return newest.canUseContent() && !newest.isDeleted }
        // A deliberate pull can request older live content. Reject any new
        // event that arrived after the request started, including during I/O.
        guard newest.copyOrder == previousOrder,
              let saved = try? await store.item(id: item.id, includeDeleted: false) else { return false }
        return saved.representsSameCopy(as: item) && saved.canUseContent() && !saved.isDeleted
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
        let archived = await CloudKitTransport.boundedHandoffRequest(published ? .milliseconds(600) : .seconds(4), fallback: false) {
            await CloudKitTransport.publishEnvelopeToCloudKit(full)
        }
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
    private let lan: SyncCoordinator?

    public init(store: any ClipStore, mediaStore: MediaFileStore, crypto: E2EECrypto,
                client: RelayBlobClient?, cloudPolicy: ICloudCleanupPolicy?, lan: SyncCoordinator? = nil) {
        self.store = store
        self.mediaStore = mediaStore
        self.crypto = crypto
        self.client = client
        self.cloudPolicy = cloudPolicy
        self.lan = lan
    }

    public func saveAndPublish(_ item: ClipItem, media: Data? = nil, cloudImage: Data? = nil,
                               compactImage: Data? = nil, manual: Bool = false) async throws -> [SyncChannelKind]? {
        try await publish(item, media: media, cloudImage: cloudImage, compactImage: compactImage,
                          manual: manual)?.channels
    }

    func publish(_ item: ClipItem, media: Data? = nil, cloudImage: Data? = nil, compactImage: Data? = nil,
                 manual: Bool, owner: UUID? = nil, expectedRoom: String? = nil,
                 alreadyDiscovered: Bool = false) async throws -> HandoffDelivery? {
        guard !item.isDeleted, item.canUseContent() else { return nil }
        let sqlite = store as? SQLiteClipStore
        let canSend = lan != nil || client != nil || cloudPolicy != nil
        let room = canSend ? try crypto.deriveRoomID() : nil
        if let expectedRoom, room != expectedRoom { throw HandoffError.roomChanged }
        var local = item
        local.copyTimestamp = try await sqlite?.reserveCopyTimestamp(deviceID: item.originDeviceID)
            ?? HybridLogicalClock.makeTimestamp(date: Date(), deviceID: item.originDeviceID)
        local.hlcTimestamp = local.copyTimestamp
        if let media {
            let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
            local.localMediaFileName = try mediaStore.save(data: media, id: UUID(), fileExtension: ext)
            local.contentHash = ClipItem.computeHash(kind: item.kind, text: item.text, payloadData: media)
            local.mediaByteSize = media.count
            local.payloadData = nil
        }
        let outcome: UpsertOutcome
        do {
            try Task.checkCancellation()
            if let sqlite, let room { outcome = try await sqlite.saveForHandoff(local, roomID: room, owner: owner) }
            else { outcome = try await store.upsert(local) }
        } catch {
            if media != nil, let name = local.localMediaFileName { mediaStore.delete(fileName: name) }
            throw error
        }
        let saved = outcome.item
        if media != nil, let name = local.localMediaFileName, saved.localMediaFileName != name || !outcome.changed {
            mediaStore.delete(fileName: name)
        }
        guard (manual || outcome.changed), !saved.isDeleted, saved.canUseContent(),
              saved.copyTimestamp == local.copyTimestamp else { return nil }
        guard let room else { return HandoffDelivery(item: saved, channels: [], receipt: .unavailable) }
        let delivery = try await send(saved, senderID: item.originDeviceID, media: media, cloudImage: cloudImage,
                                      compactImage: compactImage, room: room, preferLAN: owner != nil,
                                      alreadyDiscovered: alreadyDiscovered)
        if !delivery.channels.isEmpty {
            try? await sqlite?.removePendingHandoff(id: saved.id, order: saved.copyOrder, roomID: room)
        }
        return delivery
    }

    func send(_ item: ClipItem, senderID: String, media: Data?, cloudImage: Data? = nil, compactImage: Data? = nil,
              room: String, preferLAN: Bool, alreadyDiscovered: Bool) async throws -> HandoffDelivery {
        try Task.checkCancellation()
        guard try crypto.deriveRoomID() == room else { throw HandoffError.roomChanged }
        var channels: [SyncChannelKind] = []
        var receipt = SyncCoordinator.PushReceipt.unavailable
        if let lan, item.canUseContent() {
            let discovery: Duration = client == nil && cloudPolicy == nil ? .milliseconds(2000) : .milliseconds(650)
            receipt = try await lan.sendForHandoff(item, media: media, room: room,
                                                   discoveryWait: alreadyDiscovered ? .zero : discovery)
            if receipt != .unavailable { channels.append(.lan) }
            if preferLAN && (receipt == .copied || receipt == .received) {
                return HandoffDelivery(item: item, channels: channels, receipt: receipt)
            }
        }
        try Task.checkCancellation()
        guard try crypto.deriveRoomID() == room else { throw HandoffError.roomChanged }
        let inlineRelay = client != nil && (media?.count ?? 0) <= SyncCoordinator.inlineRelayThresholdBytes
        let inlineCloud = cloudPolicy != nil && (media == nil || (item.kind == .image && (media?.count ?? 0) <= SyncCoordinator.maxCloudKitImageBytes))
        let outgoing = try OutgoingClip(item, media: media, crypto: crypto, senderID: senderID,
                                        needsInline: inlineRelay || inlineCloud)
        async let relay = outgoing.sendRelay(nil, client: client)
        async let cloud = outgoing.publishCloudOnce(policy: cloudPolicy, cloudImage: cloudImage, compactImage: compactImage)
        if await relay.sent { channels.append(.relay) }
        if await cloud { channels.append(.cloudKit) }
        return HandoffDelivery(item: item, channels: channels, receipt: receipt)
    }
}
