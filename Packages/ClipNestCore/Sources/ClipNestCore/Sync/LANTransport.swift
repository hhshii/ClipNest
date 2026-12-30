import CryptoKit
import Foundation
import Network

public actor LANTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan
    private enum PeerTransportMode: Sendable { case tlsPSK, cnl2Server, cnl2Client }

    private struct PeerConnectionEntry {
        let connection: NWConnection, peerIdentity: String, mode: PeerTransportMode
        let handshakeDeadline: ContinuousClock.Instant, handshakeTimer: Task<Void, Never>
        var v2HandshakeStarted = false, v2Session: LANv2Session?
        var requestsOnly = false
        var isMac = false
        var supportsMediaParts = false
        var isReady = false, isAuthenticated = false, linkKind: LANLinkKind?, interfaceName: String?
        var readinessWaiters: [CheckedContinuation<Void, any Error>] = []
    }

    private static let maxConnections = 16, maxPendingConnections = 8
    private static let handshakeTimeout: Duration = .seconds(5), redialInitialDelay: Duration = .seconds(2), redialMaxDelay: Duration = .seconds(60)
    private static let discoveredPeerPrefix = "service:"

    private let serviceType: String, deviceID: String, credentials: LANSessionCredentials, enableBonjour: Bool, preferPeerToPeer: Bool
    private let handoffClient: Bool
    private let queue = DispatchQueue(label: "com.clipnest.lan-transport")
    private var listener: NWListener?, v2Listener: NWListener?, browser: NWBrowser?
    private var boundPort: UInt16?, boundV2Port: UInt16?, prohibitedNonP2PInterfaces: [NWInterface] = []
    private var startWaiters: [CheckedContinuation<Void, any Error>] = [], v2StartWaiters: [CheckedContinuation<UInt16, any Error>] = []
    private var connections: [UUID: PeerConnectionEntry] = [:], peerKeyToConnectionID: [String: UUID] = [:], deviceIDToConnectionKey: [String: UUID] = [:]
    private var requestConnections: [UUID: UUID] = [:]
    private var redialTask: Task<Void, Never>?, redialAttempt = 0
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?, stream: AsyncStream<SyncEnvelope>?, onPeerReady: (@Sendable () async -> Void)?

    public init(deviceID: String, credentials: LANSessionCredentials, serviceType: String = AppGroupConfig.bonjourServiceType,
                enableBonjour: Bool = true, preferPeerToPeer: Bool = false, handoffClient: Bool = false) {
        self.deviceID = deviceID; self.credentials = credentials; self.serviceType = serviceType
        self.enableBonjour = enableBonjour; self.preferPeerToPeer = preferPeerToPeer
        self.handoffClient = handoffClient
    }

    public func setOnPeerReady(_ handler: (@Sendable () async -> Void)?) { onPeerReady = handler }
    public var listeningPort: UInt16? { boundPort }
    public var listeningV2Port: UInt16? { boundV2Port }
    public var readyConnectionCount: Int { connections.values.filter(\.isReady).count }
    public var totalConnectionCount: Int { connections.count }
    public func isAvailable() async -> Bool { connections.values.contains { $0.isReady && !$0.requestsOnly } }
    public func incomingStream() async -> AsyncStream<SyncEnvelope> { ensureStream(); return stream! }

    public func refreshDiscovery() {
        guard enableBonjour, listener != nil || handoffClient else { return }
        redialTask?.cancel(); redialTask = nil; redialAttempt = 0
        browser?.browseResultsChangedHandler = nil; browser?.cancel(); browser = nil
        startBrowsing()
    }

    public func connectionDetails() -> LANConnectionDetails {
        let ready = connections.values.filter(\.isReady)
        guard !ready.isEmpty else { return LANConnectionDetails(preferPeerToPeer: preferPeerToPeer) }
        var links = Set<LANLinkKind>(), ifaces = Set<String>()
        for e in ready {
            let resolved = e.linkKind.map { ($0 as LANLinkKind?, e.interfaceName) } ?? Self.inspectPath(e.connection.currentPath)
            links.insert(resolved.0 ?? .other)
            if let name = resolved.1, !name.isEmpty { ifaces.insert(name) }
        }
        return LANConnectionDetails(readyPeerCount: ready.count, activeLinks: links, interfaceNames: ifaces.sorted(), preferPeerToPeer: preferPeerToPeer)
    }

    public func start() async throws {
        ensureStream()
        if handoffClient {
            // Dial first. Only advertise a temporary return path if the peer cannot be reached.
            if preferPeerToPeer, enableBonjour, browser == nil {
                prohibitedNonP2PInterfaces = await Self.snapshotNonP2PInterfaces(queue: queue)
            }
            if enableBonjour, browser == nil { startBrowsing() }
            return
        }
        if listener != nil { if boundPort == nil { try await withCheckedThrowingContinuation { startWaiters.append($0) } }; return }
        prohibitedNonP2PInterfaces = (enableBonjour && preferPeerToPeer) ? await Self.snapshotNonP2PInterfaces(queue: queue) : []
        let v2Port = try? await startV2Listener()
        try startTLSListener(v2Port: v2Port)
        if boundPort == nil { try await withCheckedThrowingContinuation { startWaiters.append($0) } }
    }

    /// A local network can permit connections in only one direction. The desktop can
    /// dial this short-lived TLS service while the shortcut is waiting to send its request.
    func offerReturnPath() {
        guard handoffClient, enableBonjour, browser != nil, listener == nil else { return }
        try? startTLSListener(v2Port: nil)
    }

    private func startTLSListener(v2Port: UInt16?) throws {
        let params = try connectionParameters()
        if !enableBonjour { params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any) }
        let newListener = try NWListener(using: params)
        if enableBonjour {
            var txt: [String: String] = ["r": credentials.roomTag, "m": "1"]
            #if os(macOS)
            txt["os"] = "mac"
            #endif
            if let v2Port, v2Port > 0 { txt["x"] = String(v2Port) }
            var name = localServiceName
            if handoffClient {
                name += "-action-\(UUID().uuidString.prefix(8))"
                txt["h"] = "1"
            }
            newListener.service = NWListener.Service(name: name, type: serviceType, txtRecord: NWTXTRecord(txt))
        }
        newListener.newConnectionHandler = { [weak self, weak newListener] conn in
            guard let self, let newListener else { conn.forceCancel(); return }
            Task { await self.acceptIncomingConnection(conn, listener: newListener, mode: .tlsPSK) }
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let newListener else { return }
            Task { await self?.handleListenerState(state, listener: newListener, isV2: false) }
        }
        listener = newListener; newListener.start(queue: queue)
    }

    private func startV2Listener() async throws -> UInt16 {
        if let existing = boundV2Port, v2Listener != nil { return existing }
        let params = v2ConnectionParameters()
        if !enableBonjour { params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any) }
        let newV2 = try NWListener(using: params)
        newV2.newConnectionHandler = { [weak self, weak newV2] conn in
            guard let self, let newV2 else { conn.forceCancel(); return }
            Task { await self.acceptIncomingConnection(conn, listener: newV2, mode: .cnl2Server) }
        }
        newV2.stateUpdateHandler = { [weak self, weak newV2] state in
            guard let newV2 else { return }
            Task { await self?.handleListenerState(state, listener: newV2, isV2: true) }
        }
        v2Listener = newV2; newV2.start(queue: queue)
        return try await withCheckedThrowingContinuation { cont in
            if let port = boundV2Port { cont.resume(returning: port) } else { v2StartWaiters.append(cont) }
        }
    }

    private func handleListenerState(_ state: NWListener.State, listener target: NWListener, isV2: Bool) {
        guard (isV2 ? v2Listener : listener) === target else { return }
        switch state {
        case .ready:
            if let port = target.port?.rawValue, port > 0 {
                if isV2 { boundV2Port = port; resumeWaiters(&v2StartWaiters, with: .success(port)) }
                else { boundPort = port; if enableBonjour, browser == nil { startBrowsing() }; resumeWaiters(&startWaiters, with: .success(())) }
            } else {
                if isV2 { boundV2Port = nil; resumeWaiters(&v2StartWaiters, with: .failure(SyncTransportError.invalidEndpoint)) }
                else { boundPort = nil; resumeWaiters(&startWaiters, with: .failure(SyncTransportError.invalidEndpoint)) }
            }
        case .failed(let err):
            let e = SyncTransportError.sendFailed(err.localizedDescription)
            if isV2 { boundV2Port = nil; v2Listener = nil; resumeWaiters(&v2StartWaiters, with: .failure(e)) }
            else { boundPort = nil; listener = nil; resumeWaiters(&startWaiters, with: .failure(e)) }
        case .cancelled:
            if isV2 { boundV2Port = nil; v2Listener = nil; resumeWaiters(&v2StartWaiters, with: .failure(SyncTransportError.notConnected)) }
            else { boundPort = nil; listener = nil; resumeWaiters(&startWaiters, with: .failure(SyncTransportError.notConnected)) }
        case .setup, .waiting: break
        @unknown default: break
        }
    }

    private func resumeWaiters<T: Sendable>(_ waiters: inout [CheckedContinuation<T, any Error>], with result: Result<T, any Error>) {
        let copy = waiters; waiters.removeAll()
        for w in copy { w.resume(with: result) }
    }

    public func stop() async {
        listener?.stateUpdateHandler = nil; listener?.cancel(); listener = nil; boundPort = nil
        resumeWaiters(&startWaiters, with: .failure(SyncTransportError.notConnected))
        v2Listener?.stateUpdateHandler = nil; v2Listener?.cancel(); v2Listener = nil; boundV2Port = nil
        resumeWaiters(&v2StartWaiters, with: .failure(SyncTransportError.notConnected))
        browser?.browseResultsChangedHandler = nil; browser?.cancel(); browser = nil
        redialTask?.cancel(); redialTask = nil; redialAttempt = 0
        for key in Array(connections.keys) { removeConnection(key: key, error: nil) }
        deviceIDToConnectionKey.removeAll()
        requestConnections.removeAll()
        continuation?.finish(); continuation = nil; stream = nil
    }

    public func connect(host: String, port: UInt16) async throws { try await connectInternal(host: host, port: port, mode: .tlsPSK) }
    public func connectV2(host: String, port: UInt16) async throws { try await connectInternal(host: host, port: port, mode: .cnl2Client) }

    private func connectInternal(host: String, port: UInt16, mode: PeerTransportMode) async throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, enableBonjour || trimmed == "127.0.0.1", port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransportError.invalidEndpoint
        }
        ensureStream()
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
        let peerID = "\(mode == .tlsPSK ? "v1" : "v2"):\(Self.peerIdentity(for: endpoint))"
        let key: UUID
        if let existingKey = peerKeyToConnectionID[peerID], let existing = connections[existingKey] {
            if existing.isReady { return }
            key = existingKey
        } else {
            let params: NWParameters = mode == .tlsPSK ? try connectionParameters() : v2ConnectionParameters()
            guard let registered = registerConnection(NWConnection(to: endpoint, using: params), peerIdentity: peerID, mode: mode) else {
                throw SyncTransportError.notConnected
            }
            key = registered
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            if connections[key]?.isReady == true { cont.resume() }
            else if connections[key] == nil { cont.resume(throwing: SyncTransportError.notConnected) }
            else { connections[key]?.readinessWaiters.append(cont) }
        }
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        try await send(envelope, to: connections.values.filter { $0.isReady && !$0.requestsOnly }.map { ($0.connection, $0.v2Session) })
    }

    public func send(_ envelope: SyncEnvelope, toPeerDeviceID targetDeviceID: String) async throws {
        if let key = deviceIDToConnectionKey[targetDeviceID], let entry = connections[key], entry.isReady {
            try await send(envelope, to: [(entry.connection, entry.v2Session)]); return
        }
        try await send(envelope)
    }

    /// Keep a request, all its media parts and its expected receipt count on the same sockets.
    struct HandoffRoute: Sendable {
        fileprivate let keys: Set<UUID>
        let supportsMediaParts: Bool
        var count: Int { keys.count }
    }

    var macDiscoveryGrace: Duration {
        guard handoffClient, enableBonjour, !connections.values.contains(where: { $0.isMac && $0.isReady }) else {
            return .zero
        }
        // Discovery callbacks can deliver another device just before the Mac.
        return connections.values.contains(where: \.isMac) ? .milliseconds(350) : .milliseconds(150)
    }

    func handoffRoute() -> HandoffRoute {
        let ready = connections.filter { $0.value.isReady && !$0.value.requestsOnly }
        let macs = ready.filter { $0.value.isMac }
        let targets = handoffClient && !macs.isEmpty ? macs : ready
        return HandoffRoute(keys: Set(targets.keys), supportsMediaParts: targets.values.allSatisfy(\.supportsMediaParts))
    }

    /// A shortcut and the containing app can have the same device ID. Answer the requesting socket.
    func responseRoute(to requestID: UUID) throws -> HandoffRoute {
        guard let key = requestConnections.removeValue(forKey: requestID),
              let peer = connections[key], peer.isReady else { throw SyncTransportError.notConnected }
        return HandoffRoute(keys: [key], supportsMediaParts: peer.supportsMediaParts)
    }

    func send(_ envelope: SyncEnvelope, using route: HandoffRoute) async throws {
        let peers = route.keys.compactMap { connections[$0] }.filter(\.isReady)
        try await send(envelope, to: peers.map { ($0.connection, $0.v2Session) })
    }

    private func send(_ envelope: SyncEnvelope, to targets: [(connection: NWConnection, v2Session: LANv2Session?)]) async throws {
        guard !targets.isEmpty, envelope.roomID.lowercased() == credentials.roomID else { throw SyncTransportError.notConnected }
        let payload: Data, tlsFrame: Data
        do {
            payload = try SyncJSON.encoder.encode(envelope)
            guard payload.count <= LANFrameCodec.maxFrameSize else { throw SyncTransportError.encodingFailed }
            tlsFrame = targets.contains { $0.v2Session == nil } ? try LANFrameCodec.encodePayload(payload) : payload
        } catch { throw SyncTransportError.encodingFailed }
        if targets.count == 1, let t = targets.first {
            try await sendFramed(t.v2Session == nil ? tlsFrame : payload, over: t.connection, session: t.v2Session); return
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for t in targets { group.addTask { try await self.sendFramed(t.v2Session == nil ? tlsFrame : payload, over: t.connection, session: t.v2Session) } }
            var delivered = false, lastError: Error?
            while let res = await group.nextResult() {
                switch res { case .success: delivered = true; case .failure(let e): lastError = e }
            }
            if !delivered, let lastError { throw lastError }
        }
    }

    private var localServiceName: String { "clipnest-\(deviceID.prefix(8))" }
    private func connectionParameters(requiredInterface: NWInterface? = nil) throws -> NWParameters {
        applyInterfacePolicy(to: try LANTLS.parameters(preSharedKey: credentials.preSharedKey), requiredInterface: requiredInterface)
    }

    private func v2ConnectionParameters(requiredInterface: NWInterface? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true; tcp.enableKeepalive = true; tcp.keepaliveIdle = 15; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp); params.serviceClass = .responsiveData
        return applyInterfacePolicy(to: params, requiredInterface: requiredInterface)
    }

    private func applyInterfacePolicy(to params: NWParameters, requiredInterface: NWInterface?) -> NWParameters {
        if enableBonjour {
            params.includePeerToPeer = true
            if let requiredInterface { params.requiredInterface = requiredInterface }
            else if preferPeerToPeer {
                params.prohibitedInterfaceTypes = [.wiredEthernet, .cellular]
                if !prohibitedNonP2PInterfaces.isEmpty { params.prohibitedInterfaces = prohibitedNonP2PInterfaces }
            }
        } else { params.requiredInterfaceType = .loopback }
        return params
    }

    private func ensureStream() {
        if stream == nil { let (s, c) = AsyncStream<SyncEnvelope>.makeStream(); stream = s; continuation = c }
    }

    private func startBrowsing() {
        let params = NWParameters.tcp; params.includePeerToPeer = true
        if preferPeerToPeer {
            params.prohibitedInterfaceTypes = [.wiredEthernet, .cellular]
            if !prohibitedNonP2PInterfaces.isEmpty { params.prohibitedInterfaces = prohibitedNonP2PInterfaces }
        }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let b else { return }
            Task { await self?.handleBrowseResults(results, browser: b) }
        }
        browser = b; b.start(queue: queue)
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, browser b: NWBrowser) {
        guard self.browser === b, listener != nil || handoffClient else { return }
        let localName = localServiceName
        for result in results {
            guard canRegisterConnection else { break }
            if case .service(let name, _, _, _) = result.endpoint,
               name == localName || name.hasPrefix(localName + "-action-") { continue }
            guard case .bonjour(let txt) = result.metadata, txt["r"]?.lowercased() == credentials.roomTag,
                  Self.shouldDialDiscoveredInterfaces(interfaceNames: result.interfaces.map(\.name), preferPeerToPeer: preferPeerToPeer) else { continue }
            let returnPath = txt["h"] == "1"
            if returnPath && handoffClient { continue }
            let peerID = Self.peerIdentity(for: result.endpoint)
            guard peerKeyToConnectionID[peerID] == nil else { continue }
            let p2pIface = preferPeerToPeer ? result.interfaces.first { Self.isPeerToPeerInterfaceName($0.name) } : nil
            let key: UUID?
            if txt["v"] == "2" {
                key = registerConnection(NWConnection(to: result.endpoint, using: v2ConnectionParameters(requiredInterface: p2pIface)), peerIdentity: peerID, mode: .cnl2Client)
            } else if let params = try? connectionParameters(requiredInterface: p2pIface) {
                key = registerConnection(NWConnection(to: result.endpoint, using: params), peerIdentity: peerID, mode: .tlsPSK)
            } else { continue }
            if let key {
                connections[key]?.requestsOnly = returnPath
                connections[key]?.supportsMediaParts = txt["m"] == "1"
                connections[key]?.isMac = txt["os"] == "mac"
            }
        }
    }

    private func acceptIncomingConnection(_ connection: NWConnection, listener target: NWListener, mode: PeerTransportMode) {
        guard (mode == .tlsPSK ? self.listener : self.v2Listener) === target else { connection.forceCancel(); return }
        let peerID = "inbound:\(mode == .tlsPSK ? "v1" : "v2"):\(Self.peerIdentity(for: connection.endpoint))"
        if let existingKey = peerKeyToConnectionID[peerID], connections[existingKey] != nil { connection.cancel(); return }
        _ = registerConnection(connection, peerIdentity: peerID, mode: mode)
    }

    private var canRegisterConnection: Bool {
        connections.count < Self.maxConnections && connections.values.lazy.filter { !$0.isAuthenticated }.count < Self.maxPendingConnections
    }

    private func registerConnection(_ connection: NWConnection, peerIdentity: String, mode: PeerTransportMode) -> UUID? {
        guard canRegisterConnection else { connection.forceCancel(); return nil }
        let key = UUID(), deadline = ContinuousClock.now + Self.handshakeTimeout
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
            await self?.expirePendingConnection(key: key)
        }
        connections[key] = PeerConnectionEntry(connection: connection, peerIdentity: peerIdentity, mode: mode, handshakeDeadline: deadline, handshakeTimer: timer)
        peerKeyToConnectionID[peerIdentity] = key
        connection.stateUpdateHandler = { [weak self] s in Task { await self?.handleConnectionState(s, key: key) } }
        connection.viabilityUpdateHandler = { [weak self] v in Task { await self?.handleConnectionViability(v, key: key) } }
        connection.pathUpdateHandler = { [weak self] p in
            let info = Self.inspectPath(p)
            Task { await self?.handleConnectionPathUpdate(linkKind: info.0, interfaceName: info.1, key: key) }
        }
        connection.start(queue: queue)
        return key
    }

    private func expirePendingConnection(key: UUID) {
        guard connections[key]?.isAuthenticated == false else { return }
        removeConnection(key: key, error: SyncTransportError.sendFailed("LAN authentication timed out"))
    }

    private func handleConnectionViability(_ isViable: Bool, key: UUID) {
        guard var e = connections[key], e.isAuthenticated else { return }
        e.isReady = isViable && e.connection.state == .ready; connections[key] = e
    }

    private func handleConnectionPathUpdate(linkKind: LANLinkKind?, interfaceName: String?, key: UUID) {
        guard var e = connections[key] else { return }
        if enableBonjour && preferPeerToPeer, let linkKind, linkKind != .peerToPeer { removeConnection(key: key, error: SyncTransportError.notConnected); return }
        if let linkKind { e.linkKind = linkKind }
        if let interfaceName, !interfaceName.isEmpty { e.interfaceName = interfaceName }
        connections[key] = e
    }

    private func handleConnectionState(_ state: NWConnection.State, key: UUID) {
        guard var e = connections[key] else { return }
        switch state {
        case .ready:
            guard e.connection.state == .ready else { return }
            guard e.isAuthenticated || ContinuousClock.now < e.handshakeDeadline else { expirePendingConnection(key: key); return }
            let inspected = Self.inspectPath(e.connection.currentPath)
            if enableBonjour && preferPeerToPeer, (inspected.0 ?? e.linkKind) != .peerToPeer { removeConnection(key: key, error: SyncTransportError.notConnected); return }
            if let k = inspected.0 { e.linkKind = k }
            if let iface = inspected.1, !iface.isEmpty { e.interfaceName = iface }
            if e.mode == .tlsPSK {
                guard LANTLS.isAuthenticated(e.connection) else { removeConnection(key: key, error: SyncTransportError.notConnected); return }
                connections[key] = e; completeAuthentication(key: key, session: nil)
            } else {
                if e.isAuthenticated { e.isReady = true; connections[key] = e; return }
                guard !e.v2HandshakeStarted else { connections[key] = e; return }
                e.v2HandshakeStarted = true; connections[key] = e
                let conn = e.connection, isClient = e.mode == .cnl2Client, psk = credentials.preSharedKey
                Task { [weak self] in await self?.runCNL2Handshake(connection: conn, key: key, isClient: isClient, psk: psk) }
            }
        case .waiting(let err):
            e.isReady = false; let hasWaiters = !e.readinessWaiters.isEmpty; connections[key] = e
            if hasWaiters { removeConnection(key: key, error: SyncTransportError.sendFailed(err.localizedDescription)) }
        case .failed(let err): removeConnection(key: key, error: SyncTransportError.sendFailed(err.localizedDescription))
        case .cancelled: removeConnection(key: key, error: SyncTransportError.notConnected)
        case .setup, .preparing: e.isReady = false; connections[key] = e
        @unknown default: e.isReady = false; connections[key] = e
        }
    }

    private func removeConnection(key: UUID, error: (any Error)?) {
        guard let e = connections.removeValue(forKey: key) else { return }
        e.handshakeTimer.cancel()
        if peerKeyToConnectionID[e.peerIdentity] == key { peerKeyToConnectionID.removeValue(forKey: e.peerIdentity) }
        deviceIDToConnectionKey = deviceIDToConnectionKey.filter { $0.value != key }
        requestConnections = requestConnections.filter { $0.value != key }
        for w in e.readinessWaiters { w.resume(throwing: error ?? SyncTransportError.notConnected) }
        e.connection.forceCancel()
        if e.peerIdentity.hasPrefix(Self.discoveredPeerPrefix) { scheduleRedialOfDiscoveredPeers() }
    }

    private func scheduleRedialOfDiscoveredPeers() {
        guard enableBonjour, listener != nil || handoffClient, browser != nil, redialTask == nil else { return }
        let delay = Self.redialDelay(attempt: redialAttempt); redialAttempt += 1
        redialTask = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            await self?.redialDiscoveredPeers()
        }
    }

    private func redialDiscoveredPeers() {
        redialTask = nil
        if let b = browser { handleBrowseResults(b.browseResults, browser: b) }
    }

    static func redialDelay(attempt: Int) -> Duration { min(redialInitialDelay * (1 << min(max(attempt, 0), 5)), redialMaxDelay) }

    private func receiveNextFrame(from connection: NWConnection, key: UUID) {
        connection.receive(minimumIncompleteLength: LANFrameCodec.headerByteCount, maximumLength: LANFrameCodec.headerByteCount) { [weak self] lenData, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let lenData, lenData.count == LANFrameCodec.headerByteCount,
                  let bodyLen = try? LANFrameCodec.decodeHeader(lenData), !isComplete else {
                Task { await self.removeConnection(key: key, error: nil) }; return
            }
            connection.receive(minimumIncompleteLength: bodyLen, maximumLength: bodyLen) { [weak self] payload, _, done, pErr in
                guard let self else { return }
                guard pErr == nil, let payload, payload.count == bodyLen else { Task { await self.removeConnection(key: key, error: nil) }; return }
                let env = try? LANFrameCodec.decodePayload(payload)
                Task { await self.handleReceivedEnvelope(env, isComplete: done, key: key) }
            }
        }
    }

    private func handleReceivedEnvelope(_ envelope: SyncEnvelope?, isComplete: Bool, key: UUID) {
        guard let e = connections[key], e.isAuthenticated else { return }
        guard let envelope, envelope.roomID.lowercased() == credentials.roomID else { removeConnection(key: key, error: nil); return }
        if envelope.lanMedia != nil { connections[key]?.supportsMediaParts = true }
        if envelope.requestsOnly == true { connections[key]?.requestsOnly = true }
        if envelope.lanOperation == .latest || envelope.lanOperation == .push {
            if requestConnections.count >= 128, let first = requestConnections.keys.first {
                requestConnections.removeValue(forKey: first)
            }
            requestConnections[envelope.messageID] = key
        } else if !e.requestsOnly, envelope.requestsOnly != true, !envelope.senderDeviceID.isEmpty {
            deviceIDToConnectionKey[envelope.senderDeviceID] = key
        }
        continuation?.yield(envelope)
        if isComplete { removeConnection(key: key, error: nil) }
        else if let session = e.v2Session { let conn = e.connection; Task { [weak self] in await self?.receiveNextV2Frame(from: conn, session: session, key: key) } }
        else { receiveNextFrame(from: e.connection, key: key) }
    }

    private func completeAuthentication(key: UUID, session: LANv2Session?) {
        guard var e = connections[key], e.connection.state == .ready else { return }
        let startReceive = !e.isAuthenticated
        e.handshakeTimer.cancel()
        if let session { e.v2Session = session }
        e.isAuthenticated = true; e.isReady = true
        if e.peerIdentity.hasPrefix(Self.discoveredPeerPrefix) { redialAttempt = 0 }
        let waiters = e.readinessWaiters; e.readinessWaiters.removeAll()
        connections[key] = e
        for w in waiters { w.resume() }
        guard startReceive else { return }
        if !e.requestsOnly, let onPeerReady { Task { await onPeerReady() } }
        if let session = e.v2Session { let conn = e.connection; Task { [weak self] in await self?.receiveNextV2Frame(from: conn, session: session, key: key) } }
        else { receiveNextFrame(from: e.connection, key: key) }
    }

    private func runCNL2Handshake(connection: NWConnection, key: UUID, isClient: Bool, psk: SymmetricKey) async {
        do {
            let session: LANv2Session
            if isClient {
                let state = try LANv2Protocol.makeClientHello(psk: psk)
                try await sendFramed(state.wireMessage, over: connection)
                session = try LANv2Protocol.finishClientHandshake(clientState: state, serverHelloWire: try await Self.receiveExact(LANv2Protocol.helloByteCount, from: connection), psk: psk)
            } else {
                let result = try LANv2Protocol.processClientHello(try await Self.receiveExact(LANv2Protocol.helloByteCount, from: connection), psk: psk)
                try await sendFramed(result.serverHelloWire, over: connection)
                session = result.session
            }
            guard connections[key]?.connection === connection else { return }
            completeAuthentication(key: key, session: session)
        } catch { removeConnection(key: key, error: SyncTransportError.sendFailed("CNL2 handshake failed: \(error.localizedDescription)")) }
    }

    private func receiveNextV2Frame(from connection: NWConnection, session: LANv2Session, key: UUID) async {
        do {
            let header = try await Self.receiveExact(LANFrameCodec.headerByteCount, from: connection)
            let bodyLen = try LANFrameCodec.decodeHeader(header, maxFrameSize: LANv2Protocol.maxCiphertextFrameSize)
            let plaintext = try session.openRecordBody(try await Self.receiveExact(bodyLen, from: connection))
            handleReceivedEnvelope(try LANFrameCodec.decodePayload(plaintext), isComplete: false, key: key)
        } catch { removeConnection(key: key, error: nil) }
    }

    private static func receiveExact(_ length: Int, from connection: NWConnection) async throws -> Data {
        guard length > 0 else { return Data() }
        var collected = Data(capacity: length)
        while collected.count < length {
            let remaining = length - collected.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, _, err in
                    if let err { cont.resume(throwing: err) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else { cont.resume(throwing: SyncTransportError.notConnected) }
                }
            }
            collected.append(chunk)
        }
        return collected
    }

    private func sendFramed(_ data: Data, over connection: NWConnection, session: LANv2Session? = nil) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            do {
                let frame = try session?.sealFramedRecord(data) ?? data
                connection.send(content: frame, completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: SyncTransportError.sendFailed(err.localizedDescription)) }
                    else { cont.resume() }
                })
            } catch { cont.resume(throwing: SyncTransportError.sendFailed(error.localizedDescription)) }
        }
    }

    static func isPeerToPeerInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased(); return lower.hasPrefix("awdl") || lower.hasPrefix("llw")
    }

    static func shouldDialDiscoveredInterfaces(interfaceNames: [String], preferPeerToPeer: Bool) -> Bool {
        !preferPeerToPeer || interfaceNames.isEmpty || interfaceNames.contains(where: isPeerToPeerInterfaceName)
    }

    static func classifyInterface(name: String, type: NWInterface.InterfaceType) -> LANLinkKind {
        if isPeerToPeerInterfaceName(name) { return .peerToPeer }
        switch type { case .wifi: return .wifi; case .wiredEthernet: return .wired; case .loopback: return .loopback; default: return .other }
    }

    private final class OneShotBox<V: Sendable>: @unchecked Sendable {
        private let lock = NSLock(); private var cont: CheckedContinuation<V, Never>?
        init(_ c: CheckedContinuation<V, Never>) { cont = c }
        func finish(_ value: V) { lock.withLock { let c = cont; cont = nil; return c }?.resume(returning: value) }
    }

    private static func snapshotNonP2PInterfaces(queue: DispatchQueue) async -> [NWInterface] {
        await withCheckedContinuation { cont in
            let box = OneShotBox(cont), monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.pathUpdateHandler = nil; monitor.cancel()
                box.finish(path.availableInterfaces.filter { !isPeerToPeerInterfaceName($0.name) })
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { monitor.pathUpdateHandler = nil; monitor.cancel(); box.finish([]) }
        }
    }

    private static func inspectPath(_ path: NWPath?) -> (LANLinkKind?, String?) {
        guard let path else { return (nil, nil) }
        if case .hostPort(let host, _) = path.localEndpoint {
            let iface: NWInterface? = switch host { case .ipv6(let a): a.interface; case .ipv4(let a): a.interface; default: nil }
            if let iface { return (classifyInterface(name: iface.name, type: iface.type), iface.name) }
        }
        if let p2p = path.availableInterfaces.first(where: { isPeerToPeerInterfaceName($0.name) }) { return (.peerToPeer, p2p.name) }
        if let primary = path.availableInterfaces.first { return (classifyInterface(name: primary.name, type: primary.type), primary.name) }
        if path.usesInterfaceType(.loopback) { return (.loopback, nil) }
        if path.usesInterfaceType(.wiredEthernet) { return (.wired, nil) }
        if path.usesInterfaceType(.wifi) { return (.wifi, nil) }
        return (nil, nil)
    }

    static func peerIdentity(for endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service(let n, let t, let d, _): return "\(discoveredPeerPrefix)\(n)|\(t)|\(d)"
        case .hostPort(let h, let p): return "hostPort:\(h):\(p.rawValue)"
        case .unix(let p): return "unix:\(p)"
        case .url(let u): return "url:\(u.absoluteString)"
        case .opaque: return "opaque:\(String(describing: endpoint))"
        @unknown default: return "unknown:\(String(describing: endpoint))"
        }
    }
}
