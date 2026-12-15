import Foundation

public enum SyncDiagnosticEvent: Equatable, Sendable {
    case decryptionFailed(senderDeviceID: String, channel: SyncChannelKind)
    case mediaReady(itemID: UUID, localFileName: String)
    case mediaTransferFailed(itemID: UUID, reason: String)
}

public struct SyncRuntimeStatus: Equatable, Sendable {
    public let lanConnected: Bool
    public let relayConnected: Bool
    public let cloudKitAvailable: Bool

    public init(lanConnected: Bool, relayConnected: Bool, cloudKitAvailable: Bool) {
        self.lanConnected = lanConnected
        self.relayConnected = relayConnected
        self.cloudKitAvailable = cloudKitAvailable
    }
}

public struct SyncDeliveryReport: Equatable, Sendable {
    public let item: ClipItem
    public let realtimeChannelUsed: SyncChannelKind?
    public let realtimeChannelsUsed: Set<SyncChannelKind>
    public let archivedToCloudKit: Bool

    public init(
        item: ClipItem,
        realtimeChannelUsed: SyncChannelKind?,
        realtimeChannelsUsed: Set<SyncChannelKind>? = nil,
        archivedToCloudKit: Bool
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
    }
}

/// Orchestrates local persistence, E2EE encryption, multi-transport routing (LAN + Relay + CloudKit + Encrypted Media Blobs),
/// and UUID-based deduplication across all devices.
public actor SyncCoordinator {
    /// Payloads larger than 2 MiB are offloaded to encrypted Relay blob storage instead of inline WebSocket JSON.
    public static let inlineRelayThresholdBytes = 2 * 1024 * 1024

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
        let relayUp = if let relayTransport { await relayTransport.isAvailable() } else { false }
        let cloudUp = if let cloudKitTransport { await cloudKitTransport.isAvailable() } else { false }
        return SyncRuntimeStatus(lanConnected: lanUp, relayConnected: relayUp, cloudKitAvailable: cloudUp)
    }

    public func start() async {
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
        for task in listenerTasks {
            task.cancel()
        }
        listenerTasks.removeAll()
        let allTransports: [any SyncTransport] = [lanTransport, relayTransport, cloudKitTransport].compactMap { $0 }
        for transport in allTransports {
            await transport.stop()
        }
    }

    /// Captures a new local text item, saves it locally, and routes it through available transports.
    public func captureLocalText(_ text: String, expiresAt: Date? = nil) async throws -> SyncDeliveryReport {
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
        let ext = MediaFileStore.fileExtension(for: kind, mimeType: mimeType, fileName: fileName)
        let savedLocalName = try mediaStore.save(data: data, id: itemID, fileExtension: ext)
        let resolvedName = fileName ?? savedLocalName
        let hash = ClipItem.computeHash(kind: kind, text: nil, payloadData: data)

        // Store metadata-only item locally (raw binary lives in AppGroup/Media/ for speed & low RAM).
        let storedItem = ClipItem(
            id: itemID,
            kind: kind,
            payloadData: nil,
            thumbnailData: thumbnailData,
            mediaFileName: resolvedName,
            mediaMimeType: mimeType,
            mediaByteSize: data.count,
            localMediaFileName: savedLocalName,
            contentHash: hash,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: tags,
            expiresAt: expiresAt
        )

        let outcome = try await store.upsert(storedItem)
        if case .ignoredDuplicate(let existing) = outcome {
            mediaStore.delete(fileName: savedLocalName)
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        var channelsUsed: Set<SyncChannelKind> = []

        // 1. LAN direct: embed full media bytes directly (up to 100 MiB over local Wi-Fi).
        if let lan = lanTransport, await lan.isAvailable() {
            var lanItem = storedItem
            lanItem.payloadData = data
            lanItem.localMediaFileName = nil
            if let lanEnvelope = try? crypto.seal(item: lanItem, senderDeviceID: deviceID) {
                do {
                    try await lan.send(lanEnvelope)
                    channelsUsed.insert(.lan)
                } catch {
                    // Continue to relay below.
                }
            }
        }

        // 2. Relay: inline if <= 2 MiB; otherwise upload E2EE ciphertext blob & send lightweight thumbnail pointer.
        if let relay = relayTransport, await relay.isAvailable() {
            do {
                var relayItem = storedItem
                relayItem.localMediaFileName = nil

                if data.count <= Self.inlineRelayThresholdBytes {
                    relayItem.payloadData = data
                } else if let blobClient {
                    let roomID = try crypto.deriveRoomID()
                    let blobID = itemID.uuidString.lowercased()
                    let encryptedBlob = try crypto.sealBlob(data)
                    try await blobClient.uploadEncryptedBlob(encryptedBlob, roomID: roomID, blobID: blobID)
                    relayItem.payloadData = nil
                    relayItem.remoteBlobID = blobID
                } else {
                    throw SyncTransportError.sendFailed("Relay blob client not configured for large media")
                }

                let relayEnvelope = try crypto.seal(item: relayItem, senderDeviceID: deviceID)
                try await relay.send(relayEnvelope)
                channelsUsed.insert(.relay)
            } catch {
                await onDiagnosticEvent?(.mediaTransferFailed(itemID: itemID, reason: error.localizedDescription))
            }
        }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        return SyncDeliveryReport(
            item: storedItem,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: false
        )
    }

    public func captureLocalItem(_ item: ClipItem) async throws -> SyncDeliveryReport {
        let outcome = try await store.upsert(item)
        if case .ignoredDuplicate(let existing) = outcome {
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        let envelope = try crypto.seal(item: item, senderDeviceID: deviceID)
        var channelsUsed: Set<SyncChannelKind> = []

        if let lan = lanTransport, await lan.isAvailable() {
            do {
                try await lan.send(envelope)
                channelsUsed.insert(.lan)
            } catch {
                // Continue to relay below.
            }
        }

        if let relay = relayTransport, await relay.isAvailable() {
            do {
                try await relay.send(envelope)
                channelsUsed.insert(.relay)
            } catch {
                // Non-fatal if LAN succeeded or offline.
            }
        }

        let primaryRealtime: SyncChannelKind? = channelsUsed.contains(.lan)
            ? .lan
            : (channelsUsed.contains(.relay) ? .relay : nil)

        var archived = false
        if let cloud = cloudKitTransport, await cloud.isAvailable() {
            do {
                try await cloud.send(envelope)
                archived = true
            } catch {
                archived = false
            }
        }

        return SyncDeliveryReport(
            item: item,
            realtimeChannelUsed: primaryRealtime,
            realtimeChannelsUsed: channelsUsed,
            archivedToCloudKit: archived
        )
    }

    public func handleIncoming(envelope: SyncEnvelope, via channel: SyncChannelKind) async {
        // Ignore self-originated echoes.
        guard envelope.senderDeviceID != deviceID else { return }

        guard var item = try? crypto.open(envelope: envelope) else {
            await onDiagnosticEvent?(.decryptionFailed(senderDeviceID: envelope.senderDeviceID, channel: channel))
            return
        }
        guard item.originDeviceID != deviceID else { return }

        // Persist inline binary payloads into MediaFileStore so clips-v1.json stays lightweight.
        if let rawData = item.payloadData, (item.kind == .image || item.kind == .video || item.kind == .file) {
            let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
            if let savedName = try? mediaStore.save(data: rawData, id: item.id, fileExtension: ext) {
                item.localMediaFileName = savedName
                item.mediaByteSize = item.mediaByteSize ?? rawData.count
                item.payloadData = nil
            }
        }

        guard let outcome = try? await store.upsert(item) else {
            return
        }

        if case .inserted(let saved) = outcome {
            await onRemoteItemReceived?(saved, channel)
            // If full media lives in remote encrypted blob storage, eagerly download & decrypt in background.
            if saved.localMediaFileName == nil, let blobID = saved.remoteBlobID {
                Task { [weak self] in
                    await self?.downloadAndAttachBlob(for: saved, blobID: blobID)
                }
            }
        }
    }

    public func ensureLocalMediaURL(for item: ClipItem) async -> URL? {
        if let localName = item.localMediaFileName, mediaStore.exists(fileName: localName) {
            return mediaStore.fileURL(for: localName)
        }
        if let rawData = item.payloadData {
            let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
            if let savedName = try? mediaStore.save(data: rawData, id: item.id, fileExtension: ext) {
                return mediaStore.fileURL(for: savedName)
            }
        }
        if let blobID = item.remoteBlobID {
            return await downloadAndAttachBlob(for: item, blobID: blobID)
        }
        return nil
    }

    @discardableResult
    private func downloadAndAttachBlob(for item: ClipItem, blobID: String) async -> URL? {
        guard let blobClient, let roomID = try? crypto.deriveRoomID() else { return nil }
        do {
            let encrypted = try await blobClient.downloadEncryptedBlob(roomID: roomID, blobID: blobID)
            let plaintext = try crypto.openBlob(encrypted)
            let ext = MediaFileStore.fileExtension(for: item.kind, mimeType: item.mediaMimeType, fileName: item.mediaFileName)
            let savedName = try mediaStore.save(data: plaintext, id: item.id, fileExtension: ext)

            var updated = item
            updated.localMediaFileName = savedName
            updated.mediaByteSize = plaintext.count
            updated.updatedAt = Date()
            _ = try? await store.upsert(updated)
            await onDiagnosticEvent?(.mediaReady(itemID: item.id, localFileName: savedName))
            return mediaStore.fileURL(for: savedName)
        } catch {
            await onDiagnosticEvent?(.mediaTransferFailed(itemID: item.id, reason: error.localizedDescription))
            return nil
        }
    }

    public func recentItems(limit: Int = 50, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        try await store.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }
}
