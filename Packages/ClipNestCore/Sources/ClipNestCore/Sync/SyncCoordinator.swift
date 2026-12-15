import Foundation

public enum SyncDiagnosticEvent: Equatable, Sendable {
    case decryptionFailed(senderDeviceID: String, channel: SyncChannelKind)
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

/// Orchestrates local persistence, E2EE encryption, multi-transport routing,
/// and UUID-based deduplication across LAN, Relay, and CloudKit.
public actor SyncCoordinator {
    public let deviceID: String
    public let deviceName: String

    private let store: any ClipStore
    private let crypto: E2EECrypto
    private let lanTransport: (any SyncTransport)?
    private let relayTransport: (any SyncTransport)?
    private let cloudKitTransport: (any SyncTransport)?
    private var onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)?
    private var onDiagnosticEvent: (@Sendable (SyncDiagnosticEvent) async -> Void)?

    private var listenerTasks: [Task<Void, Never>] = []

    public init(
        deviceID: String,
        deviceName: String,
        store: any ClipStore,
        crypto: E2EECrypto,
        lanTransport: (any SyncTransport)? = nil,
        relayTransport: (any SyncTransport)? = nil,
        cloudKitTransport: (any SyncTransport)? = nil,
        onRemoteItemReceived: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.store = store
        self.crypto = crypto
        self.lanTransport = lanTransport
        self.relayTransport = relayTransport
        self.cloudKitTransport = cloudKitTransport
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

    public func captureLocalImage(_ imageData: Data, expiresAt: Date? = nil) async throws -> SyncDeliveryReport {
        let item = ClipItem(
            kind: .image,
            payloadData: imageData,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: ["image"],
            expiresAt: expiresAt
        )
        return try await captureLocalItem(item)
    }

    public func captureLocalItem(_ item: ClipItem) async throws -> SyncDeliveryReport {
        let outcome = try await store.upsert(item)
        if case .ignoredDuplicate(let existing) = outcome {
            return SyncDeliveryReport(item: existing, realtimeChannelUsed: nil, archivedToCloudKit: false)
        }

        let envelope = try crypto.seal(item: item, senderDeviceID: deviceID)
        var channelsUsed: Set<SyncChannelKind> = []

        // 1. Send over LAN direct (10-50ms) to all reachable peers on the same Wi-Fi.
        if let lan = lanTransport, await lan.isAvailable() {
            do {
                try await lan.send(envelope)
                channelsUsed.insert(.lan)
            } catch {
                // Continue to relay below.
            }
        }

        // 2. Also fan out over E2EE Relay (100-300ms) when available so remote devices
        //    on other networks (e.g., 2 Macs on LAN + 1 iPhone on 5G) still get instant push.
        //    Peers that already received the LAN copy deduplicate cleanly by ClipItem UUID.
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

        // 3. Archive to CloudKit for long-term history & zero-config fallback.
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

        guard let item = try? crypto.open(envelope: envelope) else {
            await onDiagnosticEvent?(.decryptionFailed(senderDeviceID: envelope.senderDeviceID, channel: channel))
            return
        }
        guard item.originDeviceID != deviceID else { return }

        guard let outcome = try? await store.upsert(item) else {
            return
        }

        if case .inserted(let saved) = outcome {
            await onRemoteItemReceived?(saved, channel)
        }
    }

    public func recentItems(limit: Int = 50, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        try await store.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }
}
