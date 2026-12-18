import Foundation

public enum SyncDiagnosticEvent: Equatable, Sendable {
    case decryptionFailed(senderDeviceID: String, channel: SyncChannelKind)
    case mediaReady(itemID: UUID, localFileName: String)
    case mediaTransferFailed(itemID: UUID, reason: String)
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
    private var onDiagnosticEvent: (@Sendable (SyncDiagnosticEvent) async -> Void)?

    private var listenerTasks: [Task<Void, Never>] = []
    private var inFlightBlobDownloads: [UUID: (token: UUID, contentHash: String, blobID: String, task: Task<URL?, Never>)] = [:]
    private var hlcClock: HybridLogicalClock
    private var isStopped = false
    private var lanDeliveryCounter: Int = 0
    private var lastLANDeliveryInstant: ContinuousClock.Instant?
    private var lanActivityCounter: Int = 0
    private var lastLANActivityInstant: ContinuousClock.Instant?
    private var lastLANPullReplyInstant: ContinuousClock.Instant?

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

    public func setOnDiagnosticEvent(_ handler: (@Sendable (SyncDiagnosticEvent) async -> Void)?) {
        self.onDiagnosticEvent = handler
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
                await self?.sendLANPullRequestIfReady()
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
        completedMessageIDs.removeAll(keepingCapacity: true)
        completedMessageOrder.removeAll(keepingCapacity: true)
        lastLANPullReplyInstant = nil
        let allTransports: [any SyncTransport] = [lanTransport, relayTransport, cloudKitTransport].compactMap { $0 }
        for transport in allTransports {
            await transport.stop()
        }
    }

    /// Captures a new local text item, saves it locally, and routes it through available transports.
    public func captureLocalText(_ text: String, expiresAt: Date? = nil) async throws -> SyncDeliveryReport {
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
        return try await captureLocalItem(item)
    }

    public func captureLocalImage(
        _ imageData: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String = "image/jpeg",
        expiresAt: Date? = nil
    ) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(
            kind: .image,
            data: imageData,
            thumbnailData: thumbnailData,
            fileName: fileName,
            mimeType: mimeType,
            tags: ["image"],
            expiresAt: expiresAt
        )
    }

    public func captureLocalVideo(
        _ videoData: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String = "video/mp4",
        expiresAt: Date? = nil
    ) async throws -> SyncDeliveryReport {
        try await captureLocalMedia(
            kind: .video,
            data: videoData,
            thumbnailData: thumbnailData,
            fileName: fileName,
            mimeType: mimeType,
            tags: ["video"],
            expiresAt: expiresAt
        )
    }

    public func captureLocalMedia(
        kind: ClipContentKind,
        data: Data,
        thumbnailData: Data? = nil,
        fileName: String? = nil,
        mimeType: String,
        tags: [String] = [],
        expiresAt: Date? = nil
    ) async throws -> SyncDeliveryReport {
        let itemID = UUID()
        let recognizedText: String?
        if kind == .image {
            let rawOCR = await ImageOCRService.recognizeText(from: data)
            recognizedText = rawOCR.flatMap { ClipItem.isExcludedSecretText($0) ? nil : $0 }
        } else {
            recognizedText = nil
        }
        let hash = ClipItem.computeHash(kind: kind, text: recognizedText, payloadData: data)

        // Store metadata-only item locally (raw binary lives in AppGroup/Media/ for speed & low RAM).
        var item = ClipItem(
            id: itemID,
            kind: kind,
            text: recognizedText,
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

        guard item.canUseContent() else {
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        let ext = MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName)
        let savedLocalName = try mediaStore.save(data: data, id: itemID, fileExtension: ext)
        item.localMediaFileName = savedLocalName
        item.mediaFileName = fileName ?? savedLocalName
        item.hlcTimestamp = hlcClock.tick(now: item.updatedAt)
        let storedItem = item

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
        if case .ignoredDuplicate(let existing) = outcome {
            mediaStore.delete(fileName: savedLocalName)
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        // Dispatch LAN, Relay, and iCloud concurrently so a slow peer on one transport never blocks another.
        let lan = lanTransport
        let relay = relayTransport
        let cloud = cloudKitTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let senderID = deviceID

        async let lanSucceeded: Bool = {
            guard let lan, await lan.isAvailable(), storedItem.canUseContent() else { return false }
            var lanItem = storedItem
            lanItem.payloadData = data
            lanItem.localMediaFileName = nil
            guard let lanEnvelope = try? activeCrypto.seal(item: lanItem, senderDeviceID: senderID) else {
                return false
            }
            do {
                try await lan.send(lanEnvelope)
                return true
            } catch {
                return false
            }
        }()

        async let relayResult: (Bool, String?) = {
            let wsAvailable = if let relay { await relay.isAvailable() } else { false }
            guard wsAvailable || activeBlobClient != nil, storedItem.canUseContent() else { return (false, nil) }
            do {
                var relayItem = storedItem
                relayItem.localMediaFileName = nil
                let creds = try activeCrypto.sessionCredentials()

                if data.count <= Self.inlineRelayThresholdBytes {
                    relayItem.payloadData = data
                } else if let activeBlobClient {
                    let blobID = itemID.uuidString.lowercased()
                    let aad = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: blobID)
                    let encryptedBlob = try activeCrypto.sealBlob(data, authenticating: aad)
                    guard storedItem.canUseContent() else { return (false, nil) }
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
                guard storedItem.canUseContent() else { return (false, nil) }
                if let relay, wsAvailable {
                    do {
                        try await relay.send(relayEnvelope)
                        return (true, nil)
                    } catch {
                        // Fall through to HTTPS /publish below if WebSocket failed mid-flight.
                    }
                }
                if let activeBlobClient, storedItem.canUseContent() {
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
            guard await cloud.isAvailable(), storedItem.canUseContent() else {
                return (false, "iCloud 未就绪")
            }
            // Sync images up to 10 MiB via CloudKit CKAsset (small images <= 420 KiB also use KVS fast path).
            guard kind == .image else { return (false, "视频暂不走 iCloud") }
            guard data.count <= Self.maxCloudKitImageBytes else {
                return (false, "图片超 10MB 暂不走 iCloud")
            }
            var cloudItem = storedItem
            cloudItem.payloadData = data
            cloudItem.localMediaFileName = nil
            guard let cloudEnvelope = try? activeCrypto.seal(item: cloudItem, senderDeviceID: senderID) else {
                return (false, "加密失败")
            }
            do {
                try await cloud.send(cloudEnvelope)
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }()

        let (didLAN, (didRelay, relayErrorReason), (didCloud, cloudErrorReason)) = await (lanSucceeded, relayResult, cloudResult)
        var channelsUsed: Set<SyncChannelKind> = []
        if didLAN { channelsUsed.insert(.lan) }
        if didRelay { channelsUsed.insert(.relay) }
        if !didRelay, let relayErrorReason, storedItem.canUseContent() {
            await onDiagnosticEvent?(.mediaTransferFailed(itemID: itemID, reason: relayErrorReason))
        }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        await pruneOrphanMediaFiles()

        return SyncDeliveryReport(
            item: storedItem,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: didCloud,
            cloudError: cloudErrorReason
        )
    }

    public func captureLocalItem(_ item: ClipItem) async throws -> SyncDeliveryReport {
        guard item.canUseContent() else {
            return SyncDeliveryReport(item: item, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }
        var stampedItem = item
        if let existingHLC = stampedItem.hlcTimestamp {
            _ = hlcClock.receive(existingHLC, now: max(Date(), stampedItem.updatedAt))
        }
        stampedItem.hlcTimestamp = hlcClock.tick(now: max(Date(), stampedItem.updatedAt))
        let persistedItem = stampedItem

        let outcome = try await store.upsert(persistedItem)
        if case .ignoredDuplicate(let existing) = outcome {
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        var wireItem = persistedItem
        wireItem.localMediaFileName = nil
        let envelope = try crypto.seal(item: wireItem, senderDeviceID: deviceID)

        let lan = lanTransport
        let relay = relayTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let cloud = cloudKitTransport

        async let didLAN: Bool = {
            guard let lan, await lan.isAvailable(), persistedItem.canUseContent() else { return false }
            do {
                try await lan.send(envelope)
                return true
            } catch {
                return false
            }
        }()

        async let didRelay: Bool = {
            if let relay, await relay.isAvailable(), persistedItem.canUseContent() {
                do {
                    try await relay.send(envelope)
                    return true
                } catch {
                    // Fall back to HTTPS POST /publish if WebSocket send fails or is half-open.
                }
            }
            if let activeBlobClient, persistedItem.canUseContent() {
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
            guard await cloud.isAvailable(), persistedItem.canUseContent() else {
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
        var channelsUsed: Set<SyncChannelKind> = []
        if lanOK { channelsUsed.insert(.lan) }
        if relayOK { channelsUsed.insert(.relay) }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        return SyncDeliveryReport(
            item: persistedItem,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: archived,
            cloudError: cloudErr
        )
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
        if let localMedia = existing?.localMediaFileName {
            mediaStore.delete(fileName: localMedia)
        }

        _ = try await store.upsert(tombstone)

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
                previousLocalMediaFileName: previousMedia
            )
        }

        guard item.originDeviceID != deviceID, item.canUseContent() else { return nil }
        item.localMediaFileName = nil

        var freshlySavedFileName: String?
        if item.hasBinaryMedia, let rawData = item.payloadData {
            guard item.matchesMediaHash(rawData), item.canUseContent() else { return nil }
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
            previousLocalMediaFileName: nil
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
            if channel == .lan {
                lanDeliveryCounter += 1
                lastLANDeliveryInstant = ContinuousClock.now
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
        downloadRemoteMedia: Bool = true
    ) async -> ClipItem? {
        guard !isStopped, envelope.senderDeviceID != deviceID,
              let expectedRoomID = try? crypto.deriveRoomID() else { return nil }
        let expectedLower = expectedRoomID.lowercased()
        guard envelope.roomID.lowercased() == expectedLower else { return nil }

        if channel == .lan && envelope.isLANPullRequest {
            await replyToLANPullRequest()
            return nil
        }
        if channel == .lan {
            lanActivityCounter += 1
            lastLANActivityInstant = ContinuousClock.now
        }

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
            await onRemoteItemReceived?(saved, channel)
        }
        return finalized.item
    }

    /// Processes a batch of remote envelopes inside a single `store.upsertBatch` transaction.
    @discardableResult
    public func handleIncomingBatch(
        _ envelopes: [SyncEnvelope],
        via channel: SyncChannelKind,
        downloadRemoteMedia: Bool = true
    ) async -> [ClipItem] {
        guard !isStopped, !envelopes.isEmpty,
              let expectedRoomLower = (try? crypto.deriveRoomID())?.lowercased() else { return [] }

        var prepared: [PreparedIncoming] = []
        prepared.reserveCapacity(envelopes.count)
        var seenInBatch: Set<UUID> = []

        for envelope in envelopes {
            guard !isStopped else { return [] }
            guard !(channel == .lan && envelope.isLANPullRequest),
                  seenInBatch.insert(envelope.messageID).inserted,
                  let entry = await prepareIncoming(envelope, expectedRoomLower: expectedRoomLower, via: channel) else {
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
        var newestNotified: ClipItem?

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
                if finalized.shouldNotify && (newestNotified == nil || item.createdAt > newestNotified!.createdAt) {
                    newestNotified = item
                }
            }
        }
        if let newestNotified, !isStopped {
            await onRemoteItemReceived?(newestNotified, channel)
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

    private func replyToLANPullRequest() async {
        guard !isStopped,
              let lan = lanTransport,
              await lan.isAvailable() else {
            return
        }
        let nowInstant = ContinuousClock.now
        if let last = lastLANPullReplyInstant, nowInstant - last < .milliseconds(200) {
            return
        }
        lastLANPullReplyInstant = nowInstant

        let now = Date()
        let recent = ((try? await store.list(limit: 12, query: nil, pinnedOnly: false)) ?? [])
            .filter { $0.canUseContent(at: now) }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(8)

        let activeMediaStore = mediaStore
        let activeCrypto = crypto
        let sender = deviceID
        var envelopes: [SyncEnvelope] = []
        envelopes.reserveCapacity(recent.count)
        for item in recent {
            guard !isStopped else { return }
            var wireItem = item
            wireItem.localMediaFileName = nil
            if wireItem.hasBinaryMedia, wireItem.payloadData == nil, let localName = item.localMediaFileName {
                if let rawData = activeMediaStore.loadData(fileName: localName),
                   rawData.count <= LANFrameCodec.maxFrameSize - 65_536 {
                    wireItem.payloadData = rawData
                }
            }
            if let envelope = try? activeCrypto.seal(item: wireItem, senderDeviceID: sender) {
                envelopes.append(envelope)
            }
        }
        for envelope in envelopes {
            guard !isStopped else { return }
            try? await lan.send(envelope)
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
        guard let items = try? await store.list(limit: nil, query: nil, pinnedOnly: false) else {
            return
        }
        let referenced = Set(items.compactMap(\.localMediaFileName))
        mediaStore.pruneOrphans(keeping: referenced)
    }

    public func recentItems(limit: Int = 50, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        try await store.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }
}
