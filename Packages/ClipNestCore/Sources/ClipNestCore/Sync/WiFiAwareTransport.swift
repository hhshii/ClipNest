import CryptoKit
import Foundation
import Network
import OSLog

#if os(iOS) && canImport(WiFiAware)
import WiFiAware
#endif

private let wifiAwareLogger = Logger(subsystem: "app.fawen.clipnest", category: "wifi-aware")

public struct WiFiAwareStatus: Equatable, Sendable {
    public let isSupportedOnPlatform: Bool, isHardwareSupported: Bool, isServiceDeclared: Bool
    public let maximumConnectableDevices: Int, maximumPublishableServices: Int, maximumSubscribableServices: Int
    public let serviceName: String, reason: String?
    public var isReadyForUse: Bool { isSupportedOnPlatform && isHardwareSupported && isServiceDeclared }

    public init(
        isSupportedOnPlatform: Bool, isHardwareSupported: Bool, isServiceDeclared: Bool,
        maximumConnectableDevices: Int = 0, maximumPublishableServices: Int = 0, maximumSubscribableServices: Int = 0,
        serviceName: String = WiFiAwareAvailability.defaultServiceName, reason: String? = nil
    ) {
        self.isSupportedOnPlatform = isSupportedOnPlatform; self.isHardwareSupported = isHardwareSupported
        self.isServiceDeclared = isServiceDeclared; self.maximumConnectableDevices = maximumConnectableDevices
        self.maximumPublishableServices = maximumPublishableServices; self.maximumSubscribableServices = maximumSubscribableServices
        self.serviceName = serviceName; self.reason = reason
    }
}

public enum WiFiAwareAvailability {
    public static let defaultServiceName = AppGroupConfig.bonjourServiceType
    public static var isSupported: Bool { status().isHardwareSupported }

    public static func isServiceDeclared(_ serviceName: String = defaultServiceName) -> Bool {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *) {
            return WAPublishableService.allServices[serviceName] != nil || WASubscribableService.allServices[serviceName] != nil
        }
        #endif
        return false
    }

    public static func status(serviceName: String = defaultServiceName) -> WiFiAwareStatus {
        #if os(iOS) && canImport(WiFiAware)
        if #available(iOS 26.0, *) {
            let hw = WACapabilities.supportedFeatures.contains(.wifiAware)
            let declared = isServiceDeclared(serviceName)
            let reason = !hw ? "当前设备硬件不支持 Wi-Fi Aware" : (!declared ? "Info.plist 尚未声明 Wi-Fi Aware 服务 \(serviceName)" : nil)
            return WiFiAwareStatus(
                isSupportedOnPlatform: true, isHardwareSupported: hw, isServiceDeclared: declared,
                maximumConnectableDevices: WACapabilities.maximumConnectableDevices,
                maximumPublishableServices: WACapabilities.maximumPublishableServices,
                maximumSubscribableServices: WACapabilities.maximumSubscribableServices,
                serviceName: serviceName, reason: reason
            )
        }
        return WiFiAwareStatus(isSupportedOnPlatform: false, isHardwareSupported: false, isServiceDeclared: false, serviceName: serviceName, reason: "需要 iOS 26 或更高版本")
        #else
        return WiFiAwareStatus(isSupportedOnPlatform: false, isHardwareSupported: false, isServiceDeclared: false, serviceName: serviceName, reason: "当前平台不支持 Wi-Fi Aware（仅 iOS 26+）")
        #endif
    }
}

public enum WiFiAwareFraming {
    public static func encodeEnvelope(_ envelope: SyncEnvelope, expectedRoomID: String, using session: LANv2Session) throws -> Data {
        guard envelope.roomID.lowercased() == expectedRoomID.lowercased() else { throw SyncTransportError.notConnected }
        let json: Data
        do { json = try SyncJSON.encoder.encode(envelope) } catch { throw SyncTransportError.encodingFailed }
        return try session.sealFramedRecord(json)
    }

    public static func decodeFrameBodyLength(from header: Data) throws -> Int {
        try LANFrameCodec.decodeHeader(header, maxFrameSize: LANv2Protocol.maxCiphertextFrameSize)
    }

    public static func decodeEnvelope(fromEncryptedBody body: Data, expectedRoomID: String, using session: LANv2Session) throws -> SyncEnvelope {
        let envelope = try LANFrameCodec.decodePayload(try session.openRecordBody(body))
        guard envelope.roomID.lowercased() == expectedRoomID.lowercased() else { throw LANv2Error.authenticationFailed }
        return envelope
    }
}

#if os(iOS) && canImport(WiFiAware)
@available(iOS 26.0, *)
public actor WiFiAwareTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan
    private struct PeerSession { let id: UUID; let peerKey: String; let connection: NetworkConnection<TCP>; let session: LANv2Session; let receiveTask: Task<Void, Never> }

    private static let maxConnections = 8, handshakeTimeout: Duration = .seconds(5)
    private let deviceID: String, credentials: LANSessionCredentials, serviceName: String, performanceMode: WAPerformanceMode
    private var isStarted = false, listenerTask: Task<Void, Never>?, browserTask: Task<Void, Never>?
    private var pendingPeerTasks: [String: Task<Void, Never>] = [:], peers: [UUID: PeerSession] = [:], peerKeyToID: [String: UUID] = [:]
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?, stream: AsyncStream<SyncEnvelope>?, onPeerReady: (@Sendable () async -> Void)?

    public init(deviceID: String, credentials: LANSessionCredentials, serviceName: String = WiFiAwareAvailability.defaultServiceName, performanceMode: WAPerformanceMode = .realtime) {
        self.deviceID = deviceID; self.credentials = credentials; self.serviceName = serviceName; self.performanceMode = performanceMode
    }

    public func setOnPeerReady(_ handler: (@Sendable () async -> Void)?) { onPeerReady = handler }
    public var readyConnectionCount: Int { peers.count }
    public func isAvailable() async -> Bool { isStarted && !peers.isEmpty }
    public func incomingStream() async -> AsyncStream<SyncEnvelope> { ensureStream(); return stream! }

    public func start() async throws {
        ensureStream(); if isStarted { return }
        guard WACapabilities.supportedFeatures.contains(.wifiAware) else { throw SyncTransportError.notConnected }
        let pub = WAPublishableService.allServices[serviceName], sub = WASubscribableService.allServices[serviceName]
        guard pub != nil || sub != nil else { throw SyncTransportError.invalidEndpoint }
        isStarted = true
        if let pub {
            let datapath: WAPublisherListener.DatapathParameters = performanceMode == .realtime ? .realtime : .defaults
            let listener = try NetworkListener(for: .wifiAware(.connecting(to: pub, from: .allPairedDevices, datapath: datapath))) {
                TCP().noDelay(true).keepalive(idleTimeInSeconds: 15, count: 3, intervalInSeconds: 5)
            }
            listenerTask = Task { [weak self] in
                do { try await listener.run { [weak self] conn in await self?.handleIncomingConnection(conn) } }
                catch is CancellationError {}
                catch { wifiAwareLogger.warning("Wi-Fi Aware listener stopped: \(error.localizedDescription, privacy: .public)") }
            }
        }
        if let sub {
            let browser = NetworkBrowser(for: .wifiAware(.connecting(to: .allPairedDevices, from: sub)))
            browserTask = Task { [weak self] in
                do { try await browser.run { [weak self] eps in await self?.handleDiscoveredEndpoints(eps) } }
                catch is CancellationError {}
                catch { wifiAwareLogger.warning("Wi-Fi Aware browser stopped: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    public func stop() async {
        isStarted = false; listenerTask?.cancel(); listenerTask = nil; browserTask?.cancel(); browserTask = nil
        pendingPeerTasks.values.forEach { $0.cancel() }; pendingPeerTasks.removeAll()
        peers.values.forEach { $0.receiveTask.cancel() }; peers.removeAll(); peerKeyToID.removeAll()
        continuation?.finish(); continuation = nil; stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        let targets = Array(peers.values)
        guard isStarted, !targets.isEmpty, envelope.roomID.lowercased() == credentials.roomID.lowercased() else { throw SyncTransportError.notConnected }
        let roomID = credentials.roomID
        var delivered = 0, lastError: String?
        await withTaskGroup(of: Result<Void, Error>.self) { group in
            for peer in targets {
                group.addTask {
                    do { try await peer.connection.send(try WiFiAwareFraming.encodeEnvelope(envelope, expectedRoomID: roomID, using: peer.session)); return .success(()) }
                    catch { return .failure(error) }
                }
            }
            for await res in group {
                switch res { case .success: delivered += 1; case .failure(let e): lastError = e.localizedDescription }
            }
        }
        if delivered == 0 { throw SyncTransportError.sendFailed(lastError ?? "Failed to deliver Wi-Fi Aware frame to any ready peer") }
    }

    private func handleDiscoveredEndpoints(_ endpoints: [WAEndpoint]) {
        guard isStarted else { return }
        for ep in endpoints where peers.count + pendingPeerTasks.count < Self.maxConnections {
            let key = "wa-out:\(ep.device.id)"
            guard peerKeyToID[key] == nil, pendingPeerTasks[key] == nil else { continue }
            let conn = NetworkConnection(to: ep) { TCP().noDelay(true).keepalive(idleTimeInSeconds: 15, count: 3, intervalInSeconds: 5) }
            startHandshake(conn, peerKey: key, isClient: true)
        }
    }

    private func handleIncomingConnection(_ connection: NetworkConnection<TCP>) {
        guard isStarted, peers.count + pendingPeerTasks.count < Self.maxConnections else { return }
        let key = "wa-in:\(connection.id)"
        guard peerKeyToID[key] == nil, pendingPeerTasks[key] == nil else { return }
        startHandshake(connection, peerKey: key, isClient: false)
    }

    private func startHandshake(_ connection: NetworkConnection<TCP>, peerKey: String, isClient: Bool) {
        let psk = credentials.preSharedKey
        pendingPeerTasks[peerKey] = Task { [weak self] in
            await self?.authenticateAndRegister(connection: connection, peerKey: peerKey, isClient: isClient, psk: psk)
        }
    }

    private func authenticateAndRegister(connection: NetworkConnection<TCP>, peerKey: String, isClient: Bool, psk: SymmetricKey) async {
        defer { pendingPeerTasks.removeValue(forKey: peerKey) }
        do {
            let session = try await performHandshakeWithTimeout(connection: connection, isClient: isClient, psk: psk)
            guard isStarted, !Task.isCancelled else { return }
            let peerID = UUID(), roomID = credentials.roomID
            let receiveTask = Task<Void, Never> { [weak self] in await self?.receiveLoop(connection: connection, session: session, peerID: peerID, expectedRoomID: roomID) }
            peers[peerID] = PeerSession(id: peerID, peerKey: peerKey, connection: connection, session: session, receiveTask: receiveTask)
            peerKeyToID[peerKey] = peerID
            if let onPeerReady { Task { await onPeerReady() } }
        } catch { wifiAwareLogger.warning("Wi-Fi Aware CNL2 handshake failed (\(peerKey, privacy: .public)): \(error.localizedDescription, privacy: .public)") }
    }

    private func performHandshakeWithTimeout(connection: NetworkConnection<TCP>, isClient: Bool, psk: SymmetricKey) async throws -> LANv2Session {
        try await withThrowingTaskGroup(of: LANv2Session.self) { group in
            group.addTask {
                if isClient {
                    let state = try LANv2Protocol.makeClientHello(psk: psk)
                    try await connection.send(state.wireMessage)
                    return try LANv2Protocol.finishClientHandshake(clientState: state, serverHelloWire: try await connection.receive(exactly: LANv2Protocol.helloByteCount).content, psk: psk)
                }
                let result = try LANv2Protocol.processClientHello(try await connection.receive(exactly: LANv2Protocol.helloByteCount).content, psk: psk)
                try await connection.send(result.serverHelloWire)
                return result.session
            }
            group.addTask { try await Task.sleep(for: Self.handshakeTimeout); throw SyncTransportError.sendFailed("Wi-Fi Aware CNL2 handshake timed out") }
            guard let session = try await group.next() else { throw SyncTransportError.notConnected }
            group.cancelAll()
            return session
        }
    }

    private func receiveLoop(connection: NetworkConnection<TCP>, session: LANv2Session, peerID: UUID, expectedRoomID: String) async {
        defer { removePeer(id: peerID) }
        while !Task.isCancelled {
            do {
                let header = try await connection.receive(exactly: LANFrameCodec.headerByteCount)
                let bodyLen = try WiFiAwareFraming.decodeFrameBodyLength(from: header.content)
                let body = try await connection.receive(exactly: bodyLen)
                continuation?.yield(try WiFiAwareFraming.decodeEnvelope(fromEncryptedBody: body.content, expectedRoomID: expectedRoomID, using: session))
                if body.metadata.endOfStream { break }
            } catch { break }
        }
    }

    private func removePeer(id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        if peerKeyToID[peer.peerKey] == id { peerKeyToID.removeValue(forKey: peer.peerKey) }
        peer.receiveTask.cancel()
    }

    private func ensureStream() {
        if stream == nil { let (s, c) = AsyncStream<SyncEnvelope>.makeStream(); stream = s; continuation = c }
    }
}
#endif
