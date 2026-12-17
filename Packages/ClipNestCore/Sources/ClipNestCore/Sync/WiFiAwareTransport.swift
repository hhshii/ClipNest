import CryptoKit
import Foundation
import Network
import OSLog

#if os(iOS) && canImport(WiFiAware)
import WiFiAware
#endif

private let wifiAwareLogger = Logger(subsystem: "app.fawen.clipnest", category: "wifi-aware")

/// Runtime availability snapshot for Apple Wi-Fi Aware (NAN) direct peer-to-peer sync.
public struct WiFiAwareStatus: Equatable, Sendable {
    public let isSupportedOnPlatform: Bool
    public let isHardwareSupported: Bool
    public let isServiceDeclared: Bool
    public let maximumConnectableDevices: Int
    public let maximumPublishableServices: Int
    public let maximumSubscribableServices: Int
    public let serviceName: String
    public let reason: String?

    public var isReadyForUse: Bool {
        isSupportedOnPlatform && isHardwareSupported && isServiceDeclared
    }

    public init(
        isSupportedOnPlatform: Bool,
        isHardwareSupported: Bool,
        isServiceDeclared: Bool,
        maximumConnectableDevices: Int = 0,
        maximumPublishableServices: Int = 0,
        maximumSubscribableServices: Int = 0,
        serviceName: String = WiFiAwareAvailability.defaultServiceName,
        reason: String? = nil
    ) {
        self.isSupportedOnPlatform = isSupportedOnPlatform
        self.isHardwareSupported = isHardwareSupported
        self.isServiceDeclared = isServiceDeclared
        self.maximumConnectableDevices = maximumConnectableDevices
        self.maximumPublishableServices = maximumPublishableServices
        self.maximumSubscribableServices = maximumSubscribableServices
        self.serviceName = serviceName
        self.reason = reason
    }
}

/// Checks platform, OS version, hardware capability, and Info.plist service declaration for Wi-Fi Aware.
/// Safe to call from any platform (macOS, iOS < 26, and iOS 26+).
public enum WiFiAwareAvailability {
    public static let defaultServiceName = AppGroupConfig.bonjourServiceType

    public static var isSupported: Bool {
        status().isHardwareSupported
    }

    public static func isServiceDeclared(_ serviceName: String = defaultServiceName) -> Bool {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *) {
            return WAPublishableService.allServices[serviceName] != nil
                || WASubscribableService.allServices[serviceName] != nil
        }
        #endif
        return false
    }

    public static func status(serviceName: String = defaultServiceName) -> WiFiAwareStatus {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *) {
            let hwSupported = WACapabilities.supportedFeatures.contains(.wifiAware)
            let declared = WAPublishableService.allServices[serviceName] != nil
                || WASubscribableService.allServices[serviceName] != nil
            let reason: String?
            if !hwSupported {
                reason = "当前设备硬件不支持 Wi-Fi Aware"
            } else if !declared {
                reason = "Info.plist 尚未声明 Wi-Fi Aware 服务 \(serviceName)"
            } else {
                reason = nil
            }
            return WiFiAwareStatus(
                isSupportedOnPlatform: true,
                isHardwareSupported: hwSupported,
                isServiceDeclared: declared,
                maximumConnectableDevices: WACapabilities.maximumConnectableDevices,
                maximumPublishableServices: WACapabilities.maximumPublishableServices,
                maximumSubscribableServices: WACapabilities.maximumSubscribableServices,
                serviceName: serviceName,
                reason: reason
            )
        }
        return WiFiAwareStatus(
            isSupportedOnPlatform: false,
            isHardwareSupported: false,
            isServiceDeclared: false,
            serviceName: serviceName,
            reason: "需要 iOS 26 或更高版本"
        )
        #else
        return WiFiAwareStatus(
            isSupportedOnPlatform: false,
            isHardwareSupported: false,
            isServiceDeclared: false,
            serviceName: serviceName,
            reason: "当前平台不支持 Wi-Fi Aware（仅 iOS 26+）"
        )
        #endif
    }
}

/// Shared `CNL2` (1-RTT P-256 ECDH + HMAC-SHA256 PSK + AES-256-GCM) framing codec used by
/// `WiFiAwareTransport` so wire format and room-ID verification are platform-independent and testable.
public enum WiFiAwareFraming {
    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    public static func encodeEnvelope(
        _ envelope: SyncEnvelope,
        expectedRoomID: String,
        using session: LANv2Session
    ) throws -> Data {
        guard envelope.roomID.lowercased() == expectedRoomID.lowercased() else {
            throw SyncTransportError.notConnected
        }
        let json: Data
        do {
            json = try makeEncoder().encode(envelope)
        } catch {
            throw SyncTransportError.encodingFailed
        }
        return try session.sealFramedRecord(json)
    }

    public static func decodeFrameBodyLength(from header: Data) throws -> Int {
        try LANFrameCodec.decodeHeader(header, maxFrameSize: LANv2Protocol.maxCiphertextFrameSize)
    }

    public static func decodeEnvelope(
        fromEncryptedBody body: Data,
        expectedRoomID: String,
        using session: LANv2Session
    ) throws -> SyncEnvelope {
        let plaintext = try session.openRecordBody(body)
        let envelope = try LANFrameCodec.decodePayload(plaintext)
        guard envelope.roomID.lowercased() == expectedRoomID.lowercased() else {
            throw LANv2Error.authenticationFailed
        }
        return envelope
    }
}

#if os(iOS) && canImport(WiFiAware)

/// iOS 26+ Wi-Fi Aware (NAN) direct peer-to-peer transport.
/// Publishes and subscribes to `_clipnest._tcp` over Apple's native `WiFiAware` framework,
/// authenticates every peer with `LANv2Cipher` (`CNL2` 1-RTT ECDH+PSK), and streams `SyncEnvelope`s.
@available(iOS 26.0, *)
public actor WiFiAwareTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan

    private struct PeerSession {
        let id: UUID
        let peerKey: String
        let connection: NetworkConnection<TCP>
        let session: LANv2Session
        let receiveTask: Task<Void, Never>
    }

    private static let maxConnections = 8
    private static let handshakeTimeout: Duration = .seconds(5)

    private let deviceID: String
    private let credentials: LANSessionCredentials
    private let serviceName: String
    private let performanceMode: WAPerformanceMode

    private var isStarted = false
    private var listenerTask: Task<Void, Never>?
    private var browserTask: Task<Void, Never>?
    private var pendingPeerTasks: [String: Task<Void, Never>] = [:]
    private var peers: [UUID: PeerSession] = [:]
    private var peerKeyToID: [String: UUID] = [:]

    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?
    private var onPeerReady: (@Sendable () async -> Void)?

    public init(
        deviceID: String,
        credentials: LANSessionCredentials,
        serviceName: String = WiFiAwareAvailability.defaultServiceName,
        performanceMode: WAPerformanceMode = .realtime
    ) {
        self.deviceID = deviceID
        self.credentials = credentials
        self.serviceName = serviceName
        self.performanceMode = performanceMode
    }

    public func setOnPeerReady(_ handler: (@Sendable () async -> Void)?) {
        onPeerReady = handler
    }

    public var readyConnectionCount: Int {
        peers.count
    }

    public func isAvailable() async -> Bool {
        isStarted && !peers.isEmpty
    }

    public func start() async throws {
        ensureStream()
        if isStarted { return }

        guard WACapabilities.supportedFeatures.contains(.wifiAware) else {
            throw SyncTransportError.notConnected
        }

        let publishable = WAPublishableService.allServices[serviceName]
        let subscribable = WASubscribableService.allServices[serviceName]
        guard publishable != nil || subscribable != nil else {
            wifiAwareLogger.warning("Wi-Fi Aware service \(self.serviceName, privacy: .public) is not declared in Info.plist")
            throw SyncTransportError.invalidEndpoint
        }

        isStarted = true

        if let publishable {
            let datapath: WAPublisherListener.DatapathParameters = performanceMode == .realtime ? .realtime : .defaults
            let listener = try NetworkListener(
                for: .wifiAware(.connecting(to: publishable, from: .allPairedDevices, datapath: datapath))
            ) {
                TCP()
                    .noDelay(true)
                    .keepalive(idleTimeInSeconds: 15, count: 3, intervalInSeconds: 5)
            }
            listenerTask = Task {
                do {
                    try await listener.run { [weak self] connection in
                        guard let self else { return }
                        await self.handleIncomingConnection(connection)
                    }
                } catch is CancellationError {
                    // Normal shutdown
                } catch {
                    wifiAwareLogger.warning("Wi-Fi Aware listener stopped: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        if let subscribable {
            let browser = NetworkBrowser(
                for: .wifiAware(.connecting(to: .allPairedDevices, from: subscribable))
            )
            browserTask = Task {
                do {
                    try await browser.run { [weak self] endpoints in
                        guard let self else { return }
                        await self.handleDiscoveredEndpoints(endpoints)
                    }
                } catch is CancellationError {
                    // Normal shutdown
                } catch {
                    wifiAwareLogger.warning("Wi-Fi Aware browser stopped: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        wifiAwareLogger.info("Wi-Fi Aware transport started for service \(self.serviceName, privacy: .public)")
    }

    public func stop() async {
        isStarted = false

        listenerTask?.cancel()
        listenerTask = nil
        browserTask?.cancel()
        browserTask = nil

        for task in pendingPeerTasks.values {
            task.cancel()
        }
        pendingPeerTasks.removeAll()

        for peer in peers.values {
            peer.receiveTask.cancel()
        }
        peers.removeAll()
        peerKeyToID.removeAll()

        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        let targets = Array(peers.values)
        guard isStarted, !targets.isEmpty, envelope.roomID.lowercased() == credentials.roomID.lowercased() else {
            throw SyncTransportError.notConnected
        }

        let roomID = credentials.roomID
        var deliveredCount = 0
        var lastErrorDescription: String?

        await withTaskGroup(of: Result<Void, Error>.self) { group in
            for peer in targets {
                group.addTask {
                    do {
                        let wireBytes = try WiFiAwareFraming.encodeEnvelope(
                            envelope,
                            expectedRoomID: roomID,
                            using: peer.session
                        )
                        try await peer.connection.send(wireBytes)
                        return .success(())
                    } catch {
                        return .failure(error)
                    }
                }
            }

            for await result in group {
                switch result {
                case .success:
                    deliveredCount += 1
                case .failure(let error):
                    lastErrorDescription = error.localizedDescription
                }
            }
        }

        if deliveredCount == 0 {
            throw SyncTransportError.sendFailed(
                lastErrorDescription ?? "Failed to deliver Wi-Fi Aware frame to any ready peer"
            )
        }
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    // MARK: - Peer Connection Management

    private func handleDiscoveredEndpoints(_ endpoints: [WAEndpoint]) {
        guard isStarted else { return }
        for endpoint in endpoints {
            guard peers.count + pendingPeerTasks.count < Self.maxConnections else { break }
            let peerKey = "wa-out:\(endpoint.device.id)"
            guard peerKeyToID[peerKey] == nil, pendingPeerTasks[peerKey] == nil else { continue }

            let psk = credentials.preSharedKey
            let connection = NetworkConnection(to: endpoint) {
                TCP()
                    .noDelay(true)
                    .keepalive(idleTimeInSeconds: 15, count: 3, intervalInSeconds: 5)
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.authenticateAndRegister(
                    connection: connection,
                    peerKey: peerKey,
                    isClient: true,
                    psk: psk
                )
            }
            pendingPeerTasks[peerKey] = task
        }
    }

    private func handleIncomingConnection(_ connection: NetworkConnection<TCP>) {
        guard isStarted else { return }
        guard peers.count + pendingPeerTasks.count < Self.maxConnections else { return }

        let peerKey = "wa-in:\(connection.id)"
        guard peerKeyToID[peerKey] == nil, pendingPeerTasks[peerKey] == nil else { return }

        let psk = credentials.preSharedKey
        let task = Task { [weak self] in
            guard let self else { return }
            await self.authenticateAndRegister(
                connection: connection,
                peerKey: peerKey,
                isClient: false,
                psk: psk
            )
        }
        pendingPeerTasks[peerKey] = task
    }

    private func authenticateAndRegister(
        connection: NetworkConnection<TCP>,
        peerKey: String,
        isClient: Bool,
        psk: SymmetricKey
    ) async {
        defer { pendingPeerTasks.removeValue(forKey: peerKey) }

        do {
            let session = try await performHandshakeWithTimeout(
                connection: connection,
                isClient: isClient,
                psk: psk
            )
            guard isStarted, !Task.isCancelled else { return }

            let peerID = UUID()
            let roomID = credentials.roomID
            let receiveTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.receiveLoop(
                    connection: connection,
                    session: session,
                    peerID: peerID,
                    expectedRoomID: roomID
                )
            }

            peers[peerID] = PeerSession(
                id: peerID,
                peerKey: peerKey,
                connection: connection,
                session: session,
                receiveTask: receiveTask
            )
            peerKeyToID[peerKey] = peerID

            wifiAwareLogger.info("Wi-Fi Aware peer authenticated: \(peerKey, privacy: .public)")
            if let onPeerReady {
                Task { await onPeerReady() }
            }
        } catch {
            wifiAwareLogger.warning("Wi-Fi Aware CNL2 handshake failed (\(peerKey, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func performHandshakeWithTimeout(
        connection: NetworkConnection<TCP>,
        isClient: Bool,
        psk: SymmetricKey
    ) async throws -> LANv2Session {
        try await withThrowingTaskGroup(of: LANv2Session.self) { group in
            group.addTask {
                if isClient {
                    let state = try LANv2Protocol.makeClientHello(psk: psk)
                    try await connection.send(state.wireMessage)
                    let serverHello = try await connection.receive(exactly: LANv2Protocol.helloByteCount).content
                    return try LANv2Protocol.finishClientHandshake(
                        clientState: state,
                        serverHelloWire: serverHello,
                        psk: psk
                    )
                } else {
                    let clientHello = try await connection.receive(exactly: LANv2Protocol.helloByteCount).content
                    let result = try LANv2Protocol.processClientHello(clientHello, psk: psk)
                    try await connection.send(result.serverHelloWire)
                    return result.session
                }
            }
            group.addTask {
                try await Task.sleep(for: Self.handshakeTimeout)
                throw SyncTransportError.sendFailed("Wi-Fi Aware CNL2 handshake timed out")
            }
            guard let session = try await group.next() else {
                throw SyncTransportError.notConnected
            }
            group.cancelAll()
            return session
        }
    }

    private func receiveLoop(
        connection: NetworkConnection<TCP>,
        session: LANv2Session,
        peerID: UUID,
        expectedRoomID: String
    ) async {
        defer { removePeer(id: peerID) }

        while !Task.isCancelled {
            do {
                let headerMsg = try await connection.receive(exactly: LANFrameCodec.headerByteCount)
                let bodyLength = try WiFiAwareFraming.decodeFrameBodyLength(from: headerMsg.content)
                let bodyMsg = try await connection.receive(exactly: bodyLength)
                let envelope = try WiFiAwareFraming.decodeEnvelope(
                    fromEncryptedBody: bodyMsg.content,
                    expectedRoomID: expectedRoomID,
                    using: session
                )
                continuation?.yield(envelope)
                if bodyMsg.metadata.endOfStream {
                    break
                }
            } catch {
                break
            }
        }
    }

    private func removePeer(id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        if peerKeyToID[peer.peerKey] == id {
            peerKeyToID.removeValue(forKey: peer.peerKey)
        }
        peer.receiveTask.cancel()
    }

    private func ensureStream() {
        if stream == nil {
            let (newStream, newContinuation) = AsyncStream<SyncEnvelope>.makeStream()
            stream = newStream
            continuation = newContinuation
        }
    }
}

#endif
