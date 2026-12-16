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
    private var isStopped = false
    private var lanDeliveryCounter: Int = 0
    private var lastLANDeliveryInstant: ContinuousClock.Instant?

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
            try? await transport.start()
            let stream = await transport.incomingStream()
            let channel = transport.channel
            let task = Task { [weak self] in
                for await envelope in stream {
                    await self?.handleIncoming(envelope: envelope, via: channel)
                }
            }
            listenerTasks.append(task)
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
        let hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)

        // Store metadata-only item locally (raw binary lives in AppGroup/Media/ for speed & low RAM).
        var item = ClipItem(
            id: itemID,
            kind: kind,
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
            // Inline images <= 280 KiB directly for iCloud-only mode so small screenshots sync cleanly.
            guard kind == .image else { return (false, "视频暂不走 iCloud") }
            guard data.count <= 280 * 1024 else {
                return (false, "图片超 280KB 暂不走 iCloud")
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
        let outcome = try await store.upsert(item)
        if case .ignoredDuplicate(let existing) = outcome {
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        var wireItem = item
        wireItem.localMediaFileName = nil
        let envelope = try crypto.seal(item: wireItem, senderDeviceID: deviceID)

        let lan = lanTransport
        let relay = relayTransport
        let activeBlobClient = blobClient
        let activeCrypto = crypto
        let cloud = cloudKitTransport

        async let didLAN: Bool = {
            guard let lan, await lan.isAvailable(), item.canUseContent() else { return false }
            do {
                try await lan.send(envelope)
                return true
            } catch {
                return false
            }
        }()

        async let didRelay: Bool = {
            if let relay, await relay.isAvailable(), item.canUseContent() {
                do {
                    try await relay.send(envelope)
                    return true
                } catch {
                    // Fall back to HTTPS POST /publish if WebSocket send fails or is half-open.
                }
            }
            if let activeBlobClient, item.canUseContent() {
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
            guard await cloud.isAvailable(), item.canUseContent() else {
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
            item: item,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: archived,
            cloudError: cloudErr
        )
    }

    @discardableResult
    public func handleIncoming(
        envelope: SyncEnvelope,
        via channel: SyncChannelKind,
        downloadRemoteMedia: Bool = true
    ) async -> ClipItem? {
        // Ignore self-originated echoes.
        guard !isStopped, envelope.senderDeviceID != deviceID else { return nil }

        // Silently ignore envelopes destined for another room (e.g., strangers on shared Wi-Fi).
        guard let expectedRoomID = try? crypto.deriveRoomID(),
              envelope.roomID.lowercased() == expectedRoomID.lowercased() else {
            return nil
        }

        // Handle LAN peer pull-request control envelopes without attempting AES-GCM decryption.
        if channel == .lan && envelope.isLANPullRequest {
            await replyToLANPullRequest()
            return nil
        }

        guard var item = try? crypto.open(envelope: envelope) else {
            await onDiagnosticEvent?(.decryptionFailed(senderDeviceID: envelope.senderDeviceID, channel: channel))
            return nil
        }
        guard item.originDeviceID != deviceID, item.canUseContent() else { return nil }

        // Strip local-only filesystem references supplied by remote peers to prevent local path injection.
        item.localMediaFileName = nil

        // Persist inline binary payloads into MediaFileStore so clips-v1.json stays lightweight.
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

        guard item.canUseContent(), let outcome = try? await store.upsert(item) else {
            if let savedName = freshlySavedFileName {
                mediaStore.delete(fileName: savedName)
            }
            return nil
        }

        switch outcome {
        case .ignoredDuplicate(let existing):
            // If Relay pointer arrived first (without local file) and LAN arrived second with the full payload,
            // attach the LAN-delivered file immediately instead of discarding it!
            let sameContent = existing.kind == item.kind && existing.contentHash == item.contentHash
            if let savedName = freshlySavedFileName {
                if sameContent, existing.canUseContent(), item.canUseContent(),
                   existing.localMediaFileName == nil,
                   let byteSize = item.mediaByteSize,
                   let updated = try? await store.attachLocalMedia(
                    matching: existing,
                    localMediaFileName: savedName,
                    mediaByteSize: byteSize
                   ) {
                    cancelMediaDownload(for: existing.id)
                    guard updated.canUseContent(), !isStopped else { return nil }
                    await onDiagnosticEvent?(.mediaReady(itemID: updated.id, localFileName: savedName))
                    return updated.canUseContent() ? updated : nil
                }
                mediaStore.delete(fileName: savedName)
            }
            return sameContent && item.canUseContent() && existing.canUseContent() && !isStopped ? existing : nil
        case .inserted(let saved):
            guard saved.canUseContent(), !isStopped else { return nil }
            if channel == .lan {
                lanDeliveryCounter += 1
                lastLANDeliveryInstant = ContinuousClock.now
            }
            await onRemoteItemReceived?(saved, channel)
            // If full media lives in remote encrypted blob storage, eagerly download & decrypt in background.
            if downloadRemoteMedia, saved.canUseContent(), !isStopped, saved.hasBinaryMedia,
               saved.localMediaFileName == nil, let blobID = saved.remoteBlobID {
                startCoalescedBlobDownload(for: saved, blobID: blobID)
            }
            return saved.canUseContent() && !isStopped ? saved : nil
        case .updated(let saved):
            guard saved.canUseContent(), !isStopped else { return nil }
            if channel == .lan {
                lanDeliveryCounter += 1
                lastLANDeliveryInstant = ContinuousClock.now
            }
            await onRemoteItemReceived?(saved, channel)
            if downloadRemoteMedia, saved.canUseContent(), !isStopped, saved.hasBinaryMedia,
               saved.localMediaFileName == nil, let blobID = saved.remoteBlobID {
                startCoalescedBlobDownload(for: saved, blobID: blobID)
            }
            return saved.canUseContent() && !isStopped ? saved : nil
        }
    }

    /// Actively pulls the latest items from connected LAN peers (and refreshes Bonjour discovery
    /// if no peer is currently ready). Returns the number of items newly inserted or updated over LAN.
    @discardableResult
    public func pullFromLANPeers(
        discoveryWait: Duration = .milliseconds(700),
        responseTimeout: Duration = .milliseconds(900)
    ) async -> Int {
        guard !isStopped, let lan = lanTransport else { return 0 }

        if !(await lan.isAvailable()) {
            if let concreteLAN = lan as? LANTransport {
                await concreteLAN.refreshDiscovery()
            }
            let discoveryDeadline = ContinuousClock.now + discoveryWait
            while !(await lan.isAvailable()), ContinuousClock.now < discoveryDeadline, !isStopped, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
            }
        }

        guard !isStopped, await lan.isAvailable() else { return 0 }

        let beforeCount = lanDeliveryCounter
        await sendLANPullRequestIfReady()

        let deadline = ContinuousClock.now + responseTimeout
        while ContinuousClock.now < deadline, !isStopped, !Task.isCancelled {
            if lanDeliveryCounter > beforeCount,
               let last = lastLANDeliveryInstant,
               ContinuousClock.now - last >= .milliseconds(160) {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return max(0, lanDeliveryCounter - beforeCount)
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
        let now = Date()
        let recent = ((try? await store.list(limit: 12, query: nil, pinnedOnly: false)) ?? [])
            .filter { $0.canUseContent(at: now) }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(8)

        for item in recent {
            guard !isStopped else { return }
            var wireItem = item
            wireItem.localMediaFileName = nil
            if wireItem.hasBinaryMedia, wireItem.payloadData == nil, let localName = item.localMediaFileName {
                if let rawData = mediaStore.loadData(fileName: localName),
                   rawData.count <= LANFrameCodec.maxFrameSize - 65_536 {
                    wireItem.payloadData = rawData
                }
            }
            guard let envelope = try? crypto.seal(item: wireItem, senderDeviceID: deviceID) else {
                continue
            }
            try? await lan.send(envelope)
        }
    }

    public func ensureLocalMediaURL(for item: ClipItem) async -> URL? {
        guard item.canUseContent(), item.hasBinaryMedia else { return nil }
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
        guard !isStopped, !Task.isCancelled, item.canUseContent(), item.hasBinaryMedia else { return nil }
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
