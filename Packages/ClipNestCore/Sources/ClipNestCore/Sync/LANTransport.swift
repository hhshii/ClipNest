import CryptoKit
import Foundation
import Network

public actor LANTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan

    private enum PeerTransportMode: Sendable {
        case tlsPSK
        case cnl2Server
        case cnl2Client
    }

    private struct PeerConnectionEntry {
        let connection: NWConnection
        let peerIdentity: String
        let mode: PeerTransportMode
        let handshakeDeadline: ContinuousClock.Instant
        let handshakeTimer: Task<Void, Never>
        var v2HandshakeStarted: Bool = false
        var v2Session: LANv2Session?
        var isReady: Bool = false
        var isAuthenticated: Bool = false
        var linkKind: LANLinkKind?
        var interfaceName: String?
        var readinessWaiters: [CheckedContinuation<Void, any Error>] = []
    }

    private static let maxConnections = 16
    private static let maxPendingConnections = 8
    private static let handshakeTimeout: Duration = .seconds(5)
    private static let redialInitialDelay: Duration = .seconds(2)
    private static let redialMaxDelay: Duration = .seconds(60)

    private let serviceType: String
    private let deviceID: String
    private let credentials: LANSessionCredentials
    private let enableBonjour: Bool
    private let preferPeerToPeer: Bool
    private let queue = DispatchQueue(label: "com.clipnest.lan-transport")
    private let jsonEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    private var listener: NWListener?
    private var v2Listener: NWListener?
    private var browser: NWBrowser?
    private var boundPort: UInt16?
    private var boundV2Port: UInt16?
    private var prohibitedNonP2PInterfaces: [NWInterface] = []
    private var startWaiters: [CheckedContinuation<Void, any Error>] = []
    private var v2StartWaiters: [CheckedContinuation<UInt16, any Error>] = []

    private var connections: [UUID: PeerConnectionEntry] = [:]
    private var peerKeyToConnectionID: [String: UUID] = [:]
    private var deviceIDToConnectionKey: [String: UUID] = [:]

    private var redialTask: Task<Void, Never>?
    private var redialAttempt = 0

    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?
    private var onPeerReady: (@Sendable () async -> Void)?

    public init(
        deviceID: String,
        credentials: LANSessionCredentials,
        serviceType: String = AppGroupConfig.bonjourServiceType,
        enableBonjour: Bool = true,
        preferPeerToPeer: Bool = false
    ) {
        self.deviceID = deviceID
        self.credentials = credentials
        self.serviceType = serviceType
        self.enableBonjour = enableBonjour
        self.preferPeerToPeer = preferPeerToPeer
    }

    public func setOnPeerReady(_ handler: (@Sendable () async -> Void)?) {
        onPeerReady = handler
    }

    /// Restarts Bonjour discovery when enabled so a freshly foregrounded iOS/iPadOS device
    /// immediately rediscovers LAN peers without dropping any already-ready connections.
    public func refreshDiscovery() {
        guard enableBonjour, listener != nil else { return }
        redialTask?.cancel()
        redialTask = nil
        redialAttempt = 0
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        startBrowsing()
    }

    /// Bound TCP listener port (TLS-PSK v1) once `start()` completes.
    public var listeningPort: UInt16? {
        boundPort
    }

    /// Bound cross-platform `CNL2` authenticated encrypted TCP listener port once `start()` completes.
    public var listeningV2Port: UInt16? {
        boundV2Port
    }

    /// Number of peer connections currently in the `.ready` state.
    public var readyConnectionCount: Int {
        connections.values.reduce(0) { $0 + ($1.isReady ? 1 : 0) }
    }

    /// Total tracked peer connections (including connecting and ready peers).
    public var totalConnectionCount: Int {
        connections.count
    }

    public func isAvailable() async -> Bool {
        connections.values.contains(where: \.isReady)
    }

    public func connectionDetails() -> LANConnectionDetails {
        let readyEntries = connections.values.filter(\.isReady)
        guard !readyEntries.isEmpty else {
            return LANConnectionDetails(preferPeerToPeer: preferPeerToPeer)
        }
        var links = Set<LANLinkKind>()
        var interfaces = Set<String>()
        for entry in readyEntries {
            let resolved: (LANLinkKind?, String?) = if let kind = entry.linkKind {
                (kind, entry.interfaceName)
            } else {
                Self.inspectPath(entry.connection.currentPath)
            }
            if let kind = resolved.0 {
                links.insert(kind)
            } else {
                links.insert(.other)
            }
            if let name = resolved.1, !name.isEmpty {
                interfaces.insert(name)
            }
        }
        return LANConnectionDetails(
            readyPeerCount: readyEntries.count,
            activeLinks: links,
            interfaceNames: interfaces.sorted(),
            preferPeerToPeer: preferPeerToPeer
        )
    }

    public func start() async throws {
        ensureStream()
        if listener != nil {
            try await waitForListener()
            return
        }

        if enableBonjour && preferPeerToPeer {
            prohibitedNonP2PInterfaces = await Self.snapshotNonP2PInterfaces(queue: queue)
        } else {
            prohibitedNonP2PInterfaces = []
        }

        // Start cross-platform CNL2 listener first so its bound port can be advertised in Bonjour TXT (`x=<port>`).
        let v2Port = try? await startV2Listener()

        let parameters = try connectionParameters()
        if !enableBonjour {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }

        let newListener = try NWListener(using: parameters)
        if enableBonjour {
            var txtDict: [String: String] = ["r": credentials.roomTag]
            if let v2Port, v2Port > 0 {
                txtDict["x"] = String(v2Port)
            }
            newListener.service = NWListener.Service(
                name: localServiceName,
                type: serviceType,
                txtRecord: NWTXTRecord(txtDict)
            )
        }
        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            guard let self, let newListener else {
                connection.forceCancel()
                return
            }
            Task { await self.acceptIncomingConnection(connection, listener: newListener, mode: .tlsPSK) }
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let newListener else { return }
            Task { await self?.handleListenerState(state, listener: newListener) }
        }

        listener = newListener
        newListener.start(queue: queue)
        try await waitForListener()
    }

    private func startV2Listener() async throws -> UInt16 {
        if let existing = boundV2Port, v2Listener != nil {
            return existing
        }
        let params = v2ConnectionParameters()
        if !enableBonjour {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }
        let newV2Listener = try NWListener(using: params)
        newV2Listener.newConnectionHandler = { [weak self, weak newV2Listener] connection in
            guard let self, let newV2Listener else {
                connection.forceCancel()
                return
            }
            Task { await self.acceptIncomingConnection(connection, listener: newV2Listener, mode: .cnl2Server) }
        }
        newV2Listener.stateUpdateHandler = { [weak self, weak newV2Listener] state in
            guard let newV2Listener else { return }
            Task { await self?.handleV2ListenerState(state, listener: newV2Listener) }
        }
        v2Listener = newV2Listener
        newV2Listener.start(queue: queue)
        return try await withCheckedThrowingContinuation { continuation in
            if let port = boundV2Port {
                continuation.resume(returning: port)
            } else {
                v2StartWaiters.append(continuation)
            }
        }
    }

    private func handleV2ListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.v2Listener === listener else { return }
        switch state {
        case .ready:
            if let port = listener.port?.rawValue, port > 0 {
                boundV2Port = port
                resumeV2StartWaiters(with: .success(port))
            } else {
                boundV2Port = nil
                resumeV2StartWaiters(with: .failure(SyncTransportError.invalidEndpoint))
            }
        case .failed(let error):
            boundV2Port = nil
            self.v2Listener = nil
            resumeV2StartWaiters(with: .failure(SyncTransportError.sendFailed(error.localizedDescription)))
        case .cancelled:
            boundV2Port = nil
            self.v2Listener = nil
            resumeV2StartWaiters(with: .failure(SyncTransportError.notConnected))
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func resumeV2StartWaiters(with result: Result<UInt16, any Error>) {
        let waiters = v2StartWaiters
        v2StartWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func waitForListener() async throws {
        if boundPort == nil {
            try await withCheckedThrowingContinuation { startWaiters.append($0) }
        }
    }

    public func stop() async {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil
        resumeStartWaiters(with: .failure(SyncTransportError.notConnected))

        v2Listener?.stateUpdateHandler = nil
        v2Listener?.cancel()
        v2Listener = nil
        boundV2Port = nil
        resumeV2StartWaiters(with: .failure(SyncTransportError.notConnected))

        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        redialTask?.cancel()
        redialTask = nil
        redialAttempt = 0

        for key in Array(connections.keys) {
            removeConnection(key: key, error: nil)
        }
        deviceIDToConnectionKey.removeAll()

        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func connect(host: String, port: UInt16) async throws {
        try await connectInternal(host: host, port: port, mode: .tlsPSK)
    }

    /// Connects directly to a cross-platform `CNL2` peer (Android, Windows, HarmonyOS, or Apple v2 port).
    public func connectV2(host: String, port: UInt16) async throws {
        try await connectInternal(host: host, port: port, mode: .cnl2Client)
    }

    private func connectInternal(host: String, port: UInt16, mode: PeerTransportMode) async throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, enableBonjour || trimmedHost == "127.0.0.1",
              port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransportError.invalidEndpoint
        }

        ensureStream()

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmedHost), port: nwPort)
        let modeTag = mode == .tlsPSK ? "v1" : "v2"
        let peerID = "\(modeTag):\(Self.peerIdentity(for: endpoint))"

        let key: UUID
        if let existingKey = peerKeyToConnectionID[peerID], let existing = connections[existingKey] {
            if existing.isReady {
                return
            }
            key = existingKey
        } else {
            let params: NWParameters = switch mode {
            case .tlsPSK: try connectionParameters()
            case .cnl2Client, .cnl2Server: v2ConnectionParameters()
            }
            let connection = NWConnection(to: endpoint, using: params)
            guard let registeredKey = registerConnection(connection, peerIdentity: peerID, mode: mode) else {
                throw SyncTransportError.notConnected
            }
            key = registeredKey
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if self.connections[key]?.isReady == true {
                continuation.resume()
            } else if self.connections[key] == nil {
                continuation.resume(throwing: SyncTransportError.notConnected)
            } else {
                self.connections[key]?.readinessWaiters.append(continuation)
            }
        }
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        let readyTargets: [(connection: NWConnection, v2Session: LANv2Session?)] = connections.values
            .filter(\.isReady)
            .map { ($0.connection, $0.v2Session) }
        try await send(envelope, to: readyTargets)
    }

    /// Sends an envelope directly to the ready connection associated with `targetDeviceID` when known,
    /// avoiding unnecessary broadcasts on pull replies; falls back to broadcasting if the peer mapping is unavailable.
    public func send(_ envelope: SyncEnvelope, toPeerDeviceID targetDeviceID: String) async throws {
        if let key = deviceIDToConnectionKey[targetDeviceID],
           let entry = connections[key],
           entry.isReady {
            try await send(envelope, to: [(entry.connection, entry.v2Session)])
            return
        }
        try await send(envelope)
    }

    private func send(
        _ envelope: SyncEnvelope,
        to readyTargets: [(connection: NWConnection, v2Session: LANv2Session?)]
    ) async throws {
        guard !readyTargets.isEmpty, envelope.roomID.lowercased() == credentials.roomID else {
            throw SyncTransportError.notConnected
        }

        let jsonPayload: Data
        let v1Framed: Data
        do {
            jsonPayload = try jsonEncoder.encode(envelope)
            v1Framed = try LANFrameCodec.encodePayload(jsonPayload)
        } catch {
            throw SyncTransportError.encodingFailed
        }

        var deliveredCount = 0
        var lastErrorDescription: String?

        await withTaskGroup(of: Result<Void, Error>.self) { group in
            for target in readyTargets {
                group.addTask {
                    do {
                        let wireBytes: Data
                        if let session = target.v2Session {
                            wireBytes = try session.sealFramedRecord(jsonPayload)
                        } else {
                            wireBytes = v1Framed
                        }
                        try await Self.sendFramed(wireBytes, over: target.connection)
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
            throw SyncTransportError.sendFailed(lastErrorDescription ?? "Failed to deliver frame to any ready peer")
        }
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    private var localServiceName: String {
        "clipnest-\(deviceID.prefix(8))"
    }

    private func connectionParameters(requiredInterface: NWInterface? = nil) throws -> NWParameters {
        applyInterfacePolicy(to: try LANTLS.parameters(preSharedKey: credentials.preSharedKey), requiredInterface: requiredInterface)
    }

    private func v2ConnectionParameters(requiredInterface: NWInterface? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .responsiveData
        return applyInterfacePolicy(to: parameters, requiredInterface: requiredInterface)
    }

    private func applyInterfacePolicy(to parameters: NWParameters, requiredInterface: NWInterface?) -> NWParameters {
        if enableBonjour {
            parameters.includePeerToPeer = true
            if let requiredInterface {
                parameters.requiredInterface = requiredInterface
            } else if preferPeerToPeer {
                parameters.prohibitedInterfaceTypes = [.wiredEthernet, .cellular]
                if !prohibitedNonP2PInterfaces.isEmpty {
                    parameters.prohibitedInterfaces = prohibitedNonP2PInterfaces
                }
            }
        } else {
            parameters.requiredInterfaceType = .loopback
        }
        return parameters
    }

    private func ensureStream() {
        if stream == nil {
            let (newStream, newContinuation) = AsyncStream<SyncEnvelope>.makeStream()
            stream = newStream
            continuation = newContinuation
        }
    }

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            if let port = listener.port?.rawValue, port > 0 {
                boundPort = port
                if enableBonjour, browser == nil {
                    startBrowsing()
                }
                resumeStartWaiters(with: .success(()))
            } else {
                boundPort = nil
                resumeStartWaiters(with: .failure(SyncTransportError.invalidEndpoint))
            }
        case .failed(let error):
            boundPort = nil
            self.listener = nil
            resumeStartWaiters(with: .failure(SyncTransportError.sendFailed(error.localizedDescription)))
        case .cancelled:
            boundPort = nil
            self.listener = nil
            resumeStartWaiters(with: .failure(SyncTransportError.notConnected))
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func resumeStartWaiters(with result: Result<Void, any Error>) {
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func startBrowsing() {
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: nil)
        let browseParameters = NWParameters.tcp
        browseParameters.includePeerToPeer = true
        if preferPeerToPeer {
            browseParameters.prohibitedInterfaceTypes = [.wiredEthernet, .cellular]
            if !prohibitedNonP2PInterfaces.isEmpty {
                browseParameters.prohibitedInterfaces = prohibitedNonP2PInterfaces
            }
        }
        let newBrowser = NWBrowser(for: descriptor, using: browseParameters)
        newBrowser.browseResultsChangedHandler = { [weak self, weak newBrowser] results, _ in
            guard let newBrowser else { return }
            Task { await self?.handleBrowseResults(results, browser: newBrowser) }
        }
        browser = newBrowser
        newBrowser.start(queue: queue)
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, browser: NWBrowser) {
        guard self.browser === browser, listener != nil else { return }
        let localName = localServiceName
        for result in results {
            guard canRegisterConnection else { break }
            if case .service(let name, _, _, _) = result.endpoint, name == localName {
                continue
            }
            guard case .bonjour(let txtRecord) = result.metadata,
                  txtRecord["r"]?.lowercased() == credentials.roomTag else { continue }

            let interfaceNames = result.interfaces.map(\.name)
            guard Self.shouldDialDiscoveredInterfaces(interfaceNames: interfaceNames, preferPeerToPeer: preferPeerToPeer) else {
                continue
            }
            let p2pInterface: NWInterface? = preferPeerToPeer
                ? result.interfaces.first(where: { Self.isPeerToPeerInterfaceName($0.name) })
                : nil

            let peerID = Self.peerIdentity(for: result.endpoint)
            guard peerKeyToConnectionID[peerID] == nil else {
                continue
            }

            // Cross-platform peers (Android / Windows / HarmonyOS) advertise `v=2` on their primary port
            // and speak CNL2 authenticated forward-secret encryption directly; Apple peers speak TLS-PSK
            // on their primary port (and advertise `x=<v2Port>` for non-Apple peers to dial).
            let usesV2Primary = txtRecord["v"] == "2"
            if usesV2Primary {
                let params = v2ConnectionParameters(requiredInterface: p2pInterface)
                let connection = NWConnection(to: result.endpoint, using: params)
                _ = registerConnection(connection, peerIdentity: peerID, mode: .cnl2Client)
            } else if let parameters = try? connectionParameters(requiredInterface: p2pInterface) {
                let connection = NWConnection(to: result.endpoint, using: parameters)
                _ = registerConnection(connection, peerIdentity: peerID, mode: .tlsPSK)
            }
        }
    }

    private func acceptIncomingConnection(
        _ connection: NWConnection,
        listener: NWListener,
        mode: PeerTransportMode
    ) {
        let expectedListener = (mode == .tlsPSK) ? self.listener : self.v2Listener
        guard expectedListener === listener else {
            connection.forceCancel()
            return
        }
        let modeTag = (mode == .tlsPSK) ? "v1" : "v2"
        let peerID = "inbound:\(modeTag):\(Self.peerIdentity(for: connection.endpoint))"
        if let existingKey = peerKeyToConnectionID[peerID], connections[existingKey] != nil {
            connection.cancel()
            return
        }
        _ = registerConnection(connection, peerIdentity: peerID, mode: mode)
    }

    private var canRegisterConnection: Bool {
        connections.count < Self.maxConnections
            && connections.values.lazy.filter { !$0.isAuthenticated }.count < Self.maxPendingConnections
    }

    private func registerConnection(
        _ connection: NWConnection,
        peerIdentity: String,
        mode: PeerTransportMode
    ) -> UUID? {
        guard canRegisterConnection else {
            connection.forceCancel()
            return nil
        }
        let key = UUID()
        let deadline = ContinuousClock.now + Self.handshakeTimeout
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                return
            }
            await self?.expirePendingConnection(key: key)
        }
        connections[key] = PeerConnectionEntry(
            connection: connection,
            peerIdentity: peerIdentity,
            mode: mode,
            handshakeDeadline: deadline,
            handshakeTimer: timer
        )
        peerKeyToConnectionID[peerIdentity] = key

        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleConnectionState(state, key: key) }
        }
        connection.viabilityUpdateHandler = { [weak self] isViable in
            Task { await self?.handleConnectionViability(isViable, key: key) }
        }
        connection.pathUpdateHandler = { [weak self] path in
            let inspected = Self.inspectPath(path)
            Task { await self?.handleConnectionPathUpdate(linkKind: inspected.0, interfaceName: inspected.1, key: key) }
        }
        connection.start(queue: queue)
        return key
    }

    private func expirePendingConnection(key: UUID) {
        guard connections[key]?.isAuthenticated == false else { return }
        removeConnection(key: key, error: SyncTransportError.sendFailed("LAN authentication timed out"))
    }

    private func handleConnectionViability(_ isViable: Bool, key: UUID) {
        guard var entry = connections[key], entry.isAuthenticated else { return }
        entry.isReady = isViable && entry.connection.state == .ready
        connections[key] = entry
    }

    private func handleConnectionPathUpdate(linkKind: LANLinkKind?, interfaceName: String?, key: UUID) {
        guard var entry = connections[key] else { return }
        if enableBonjour && preferPeerToPeer, let linkKind, linkKind != .peerToPeer {
            removeConnection(key: key, error: SyncTransportError.notConnected)
            return
        }
        if let linkKind {
            entry.linkKind = linkKind
        }
        if let interfaceName, !interfaceName.isEmpty {
            entry.interfaceName = interfaceName
        }
        connections[key] = entry
    }

    private func handleConnectionState(_ state: NWConnection.State, key: UUID) {
        guard var entry = connections[key] else { return }

        switch state {
        case .ready:
            guard entry.connection.state == .ready else { return }
            guard entry.isAuthenticated || ContinuousClock.now < entry.handshakeDeadline else {
                expirePendingConnection(key: key)
                return
            }
            let inspected = Self.inspectPath(entry.connection.currentPath)
            let resolvedKind = inspected.0 ?? entry.linkKind
            if enableBonjour && preferPeerToPeer, resolvedKind != .peerToPeer {
                removeConnection(key: key, error: SyncTransportError.notConnected)
                return
            }
            if let kind = inspected.0 {
                entry.linkKind = kind
            }
            if let iface = inspected.1, !iface.isEmpty {
                entry.interfaceName = iface
            }

            switch entry.mode {
            case .tlsPSK:
                guard LANTLS.isAuthenticated(entry.connection) else {
                    removeConnection(key: key, error: SyncTransportError.notConnected)
                    return
                }
                connections[key] = entry
                completeAuthentication(key: key, session: nil)

            case .cnl2Server, .cnl2Client:
                if entry.isAuthenticated {
                    entry.isReady = true
                    connections[key] = entry
                    return
                }
                guard !entry.v2HandshakeStarted else {
                    connections[key] = entry
                    return
                }
                entry.v2HandshakeStarted = true
                connections[key] = entry
                let conn = entry.connection
                let isClient = (entry.mode == .cnl2Client)
                let psk = credentials.preSharedKey
                Task { [weak self] in
                    await self?.runCNL2Handshake(connection: conn, key: key, isClient: isClient, psk: psk)
                }
            }

        case .waiting(let error):
            entry.isReady = false
            let hasDirectWaiters = !entry.readinessWaiters.isEmpty
            connections[key] = entry
            if hasDirectWaiters {
                removeConnection(
                    key: key,
                    error: SyncTransportError.sendFailed(error.localizedDescription)
                )
            }

        case .failed(let error):
            removeConnection(
                key: key,
                error: SyncTransportError.sendFailed(error.localizedDescription)
            )

        case .cancelled:
            removeConnection(key: key, error: SyncTransportError.notConnected)

        case .setup, .preparing:
            entry.isReady = false
            connections[key] = entry

        @unknown default:
            entry.isReady = false
            connections[key] = entry
        }
    }

    private func removeConnection(key: UUID, error: (any Error)?) {
        guard let entry = connections.removeValue(forKey: key) else { return }
        entry.handshakeTimer.cancel()
        if peerKeyToConnectionID[entry.peerIdentity] == key {
            peerKeyToConnectionID.removeValue(forKey: entry.peerIdentity)
        }
        deviceIDToConnectionKey = deviceIDToConnectionKey.filter { $0.value != key }
        for waiter in entry.readinessWaiters {
            waiter.resume(throwing: error ?? SyncTransportError.notConnected)
        }
        entry.connection.forceCancel()
        if entry.peerIdentity.hasPrefix(Self.discoveredPeerPrefix) {
            scheduleRedialOfDiscoveredPeers()
        }
    }

    /// `NWBrowser` only reports *changes*, so when a dialed connection drops while the peer keeps
    /// advertising (Wi-Fi blip, peer waking up, handshake timeout) nothing would ever dial it again.
    /// Re-evaluates the current browse results after a 2 s → 60 s backoff.
    private func scheduleRedialOfDiscoveredPeers() {
        guard enableBonjour, listener != nil, browser != nil, redialTask == nil else { return }
        let delay = Self.redialDelay(attempt: redialAttempt)
        redialAttempt += 1
        redialTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.redialDiscoveredPeers()
        }
    }

    private func redialDiscoveredPeers() {
        redialTask = nil
        guard let browser else { return }
        handleBrowseResults(browser.browseResults, browser: browser)
    }

    static func redialDelay(attempt: Int) -> Duration {
        min(redialInitialDelay * (1 << min(max(attempt, 0), 5)), redialMaxDelay)
    }

    private func receiveNextFrame(from connection: NWConnection, key: UUID) {
        connection.receive(
            minimumIncompleteLength: LANFrameCodec.headerByteCount,
            maximumLength: LANFrameCodec.headerByteCount
        ) { [weak self] lengthData, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let lengthData, lengthData.count == LANFrameCodec.headerByteCount else {
                Task { await self.removeConnection(key: key, error: nil) }
                return
            }
            guard let bodyLength = try? LANFrameCodec.decodeHeader(lengthData) else {
                Task { await self.removeConnection(key: key, error: nil) }
                return
            }
            if isComplete {
                Task { await self.removeConnection(key: key, error: nil) }
                return
            }

            connection.receive(
                minimumIncompleteLength: bodyLength,
                maximumLength: bodyLength
            ) { [weak self] payload, _, payloadComplete, payloadError in
                guard let self else { return }
                guard payloadError == nil, let payload, payload.count == bodyLength else {
                    Task { await self.removeConnection(key: key, error: nil) }
                    return
                }

                let envelope = try? LANFrameCodec.decodePayload(payload)
                Task {
                    await self.handleReceivedEnvelope(envelope, isComplete: payloadComplete, key: key)
                }
            }
        }
    }

    private func handleReceivedEnvelope(_ envelope: SyncEnvelope?, isComplete: Bool, key: UUID) {
        guard let entry = connections[key], entry.isAuthenticated else { return }
        guard let envelope, envelope.roomID.lowercased() == credentials.roomID else {
            removeConnection(key: key, error: nil)
            return
        }
        if !envelope.senderDeviceID.isEmpty {
            deviceIDToConnectionKey[envelope.senderDeviceID] = key
        }
        continuation?.yield(envelope)
        if isComplete {
            removeConnection(key: key, error: nil)
        } else if let session = entry.v2Session {
            let conn = entry.connection
            Task { [weak self] in
                await self?.receiveNextV2Frame(from: conn, session: session, key: key)
            }
        } else {
            receiveNextFrame(from: entry.connection, key: key)
        }
    }

    private func completeAuthentication(key: UUID, session: LANv2Session?) {
        guard var entry = connections[key], entry.connection.state == .ready else { return }
        let shouldStartReceive = !entry.isAuthenticated
        entry.handshakeTimer.cancel()
        if let session { entry.v2Session = session }
        entry.isAuthenticated = true
        entry.isReady = true
        if entry.peerIdentity.hasPrefix(Self.discoveredPeerPrefix) { redialAttempt = 0 }
        let waiters = entry.readinessWaiters
        entry.readinessWaiters.removeAll()
        connections[key] = entry

        for waiter in waiters { waiter.resume() }
        guard shouldStartReceive else { return }
        if let onPeerReady { Task { await onPeerReady() } }
        if let session = entry.v2Session {
            let conn = entry.connection
            Task { [weak self] in await self?.receiveNextV2Frame(from: conn, session: session, key: key) }
        } else {
            receiveNextFrame(from: entry.connection, key: key)
        }
    }

    private func runCNL2Handshake(connection: NWConnection, key: UUID, isClient: Bool, psk: SymmetricKey) async {
        do {
            let session: LANv2Session
            if isClient {
                let state = try LANv2Protocol.makeClientHello(psk: psk)
                try await Self.sendFramed(state.wireMessage, over: connection)
                let serverHello = try await Self.receiveExact(LANv2Protocol.helloByteCount, from: connection)
                session = try LANv2Protocol.finishClientHandshake(clientState: state, serverHelloWire: serverHello, psk: psk)
            } else {
                let clientHello = try await Self.receiveExact(LANv2Protocol.helloByteCount, from: connection)
                let result = try LANv2Protocol.processClientHello(clientHello, psk: psk)
                try await Self.sendFramed(result.serverHelloWire, over: connection)
                session = result.session
            }
            guard connections[key]?.connection === connection else { return }
            completeAuthentication(key: key, session: session)
        } catch {
            removeConnection(key: key, error: SyncTransportError.sendFailed("CNL2 handshake failed: \(error.localizedDescription)"))
        }
    }

    private func receiveNextV2Frame(from connection: NWConnection, session: LANv2Session, key: UUID) async {
        do {
            let header = try await Self.receiveExact(LANFrameCodec.headerByteCount, from: connection)
            let bodyLength = try LANFrameCodec.decodeHeader(header, maxFrameSize: LANv2Protocol.maxCiphertextFrameSize)
            let plaintext = try session.openRecordBody(try await Self.receiveExact(bodyLength, from: connection))
            handleReceivedEnvelope(try LANFrameCodec.decodePayload(plaintext), isComplete: false, key: key)
        } catch {
            removeConnection(key: key, error: nil)
        }
    }

    private static func receiveExact(_ length: Int, from connection: NWConnection) async throws -> Data {
        guard length > 0 else { return Data() }
        var collected = Data(capacity: length)
        while collected.count < length {
            let remaining = length - collected.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, _, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else { cont.resume(throwing: SyncTransportError.notConnected) }
                }
            }
            collected.append(chunk)
        }
        return collected
    }

    private static func sendFramed(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: SyncTransportError.sendFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    static func isPeerToPeerInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("awdl") || lower.hasPrefix("llw")
    }

    static func shouldDialDiscoveredInterfaces(interfaceNames: [String], preferPeerToPeer: Bool) -> Bool {
        guard preferPeerToPeer else { return true }
        guard !interfaceNames.isEmpty else { return true }
        return interfaceNames.contains(where: isPeerToPeerInterfaceName)
    }

    static func classifyInterface(name: String, type: NWInterface.InterfaceType) -> LANLinkKind {
        if isPeerToPeerInterfaceName(name) {
            return .peerToPeer
        }
        switch type {
        case .wifi:
            return .wifi
        case .wiredEthernet:
            return .wired
        case .loopback:
            return .loopback
        case .cellular, .other:
            return .other
        @unknown default:
            return .other
        }
    }

    private final class OneShotContinuationBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Never>?

        init(_ continuation: CheckedContinuation<Value, Never>) {
            self.continuation = continuation
        }

        func finish(with value: Value) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: value)
        }
    }

    private static func snapshotNonP2PInterfaces(queue: DispatchQueue) async -> [NWInterface] {
        await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox(continuation)
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let nonP2P = path.availableInterfaces.filter { !isPeerToPeerInterfaceName($0.name) }
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                box.finish(with: nonP2P)
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                box.finish(with: [])
            }
        }
    }

    private static func inspectPath(_ path: NWPath?) -> (LANLinkKind?, String?) {
        guard let path else { return (nil, nil) }

        if case .hostPort(let host, _) = path.localEndpoint {
            switch host {
            case .ipv6(let addr):
                if let iface = addr.interface {
                    return (classifyInterface(name: iface.name, type: iface.type), iface.name)
                }
            case .ipv4(let addr):
                if let iface = addr.interface {
                    return (classifyInterface(name: iface.name, type: iface.type), iface.name)
                }
            case .name:
                break
            @unknown default:
                break
            }
        }

        if let p2pInterface = path.availableInterfaces.first(where: {
            let lower = $0.name.lowercased()
            return lower.hasPrefix("awdl") || lower.hasPrefix("llw")
        }) {
            return (.peerToPeer, p2pInterface.name)
        }

        if let primary = path.availableInterfaces.first {
            return (classifyInterface(name: primary.name, type: primary.type), primary.name)
        }

        if path.usesInterfaceType(.loopback) { return (.loopback, nil) }
        if path.usesInterfaceType(.wiredEthernet) { return (.wired, nil) }
        if path.usesInterfaceType(.wifi) { return (.wifi, nil) }
        return (nil, nil)
    }

    /// Identity prefix of peers dialed from Bonjour results (inbound and manual peers use others).
    private static let discoveredPeerPrefix = "service:"

    static func peerIdentity(for endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service(let name, let type, let domain, _):
            return "\(discoveredPeerPrefix)\(name)|\(type)|\(domain)"
        case .hostPort(let host, let port):
            return "hostPort:\(host):\(port.rawValue)"
        case .unix(let path):
            return "unix:\(path)"
        case .url(let url):
            return "url:\(url.absoluteString)"
        case .opaque:
            return "opaque:\(String(describing: endpoint))"
        @unknown default:
            return "unknown:\(String(describing: endpoint))"
        }
    }
}
