import Foundation
import Network

public actor LANTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan

    private struct PeerConnectionEntry {
        let connection: NWConnection
        let peerIdentity: String
        let handshakeDeadline: ContinuousClock.Instant
        let handshakeTimer: Task<Void, Never>
        var isReady: Bool = false
        var isAuthenticated: Bool = false
        var linkKind: LANLinkKind?
        var interfaceName: String?
        var readinessWaiters: [CheckedContinuation<Void, any Error>] = []
    }

    private static let maxConnections = 16
    private static let maxPendingConnections = 8
    private static let handshakeTimeout: Duration = .seconds(5)

    private let serviceType: String
    private let deviceID: String
    private let credentials: LANSessionCredentials
    private let enableBonjour: Bool
    private let preferPeerToPeer: Bool
    private let queue = DispatchQueue(label: "com.clipnest.lan-transport")

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var boundPort: UInt16?
    private var prohibitedNonP2PInterfaces: [NWInterface] = []
    private var startWaiters: [CheckedContinuation<Void, any Error>] = []

    private var connections: [UUID: PeerConnectionEntry] = [:]
    private var peerKeyToConnectionID: [String: UUID] = [:]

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
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        startBrowsing()
    }

    /// Bound TCP listener port once `start()` completes.
    public var listeningPort: UInt16? {
        boundPort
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

        let parameters = try connectionParameters()
        if !enableBonjour {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }

        let newListener = try NWListener(using: parameters)
        if enableBonjour {
            newListener.service = NWListener.Service(
                name: localServiceName,
                type: serviceType,
                txtRecord: NWTXTRecord(["r": credentials.roomTag])
            )
        }
        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            guard let self, let newListener else {
                connection.forceCancel()
                return
            }
            Task { await self.acceptIncomingConnection(connection, listener: newListener) }
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let newListener else { return }
            Task { await self?.handleListenerState(state, listener: newListener) }
        }

        listener = newListener
        newListener.start(queue: queue)
        try await waitForListener()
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

        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil

        for key in Array(connections.keys) {
            removeConnection(key: key, error: nil)
        }

        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func connect(host: String, port: UInt16) async throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, enableBonjour || trimmedHost == "127.0.0.1",
              port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransportError.invalidEndpoint
        }

        ensureStream()

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmedHost), port: nwPort)
        let peerID = Self.peerIdentity(for: endpoint)

        let key: UUID
        if let existingKey = peerKeyToConnectionID[peerID], let existing = connections[existingKey] {
            if existing.isReady {
                return
            }
            key = existingKey
        } else {
            let connection = NWConnection(to: endpoint, using: try connectionParameters())
            guard let registeredKey = registerConnection(connection, peerIdentity: peerID) else {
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
        let readyConnections = connections.values.filter(\.isReady).map(\.connection)
        guard !readyConnections.isEmpty, envelope.roomID.lowercased() == credentials.roomID else {
            throw SyncTransportError.notConnected
        }

        let framed: Data
        do {
            framed = try LANFrameCodec.encode(envelope)
        } catch {
            throw SyncTransportError.encodingFailed
        }

        var deliveredCount = 0
        var lastErrorDescription: String?

        await withTaskGroup(of: Result<Void, Error>.self) { group in
            for connection in readyConnections {
                group.addTask {
                    do {
                        try await Self.sendFramed(framed, over: connection)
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
        let parameters = try LANTLS.parameters(preSharedKey: credentials.preSharedKey)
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
            guard peerKeyToConnectionID[peerID] == nil,
                  let parameters = try? connectionParameters(requiredInterface: p2pInterface) else {
                continue
            }
            let connection = NWConnection(to: result.endpoint, using: parameters)
            _ = registerConnection(connection, peerIdentity: peerID)
        }
    }

    private func acceptIncomingConnection(_ connection: NWConnection, listener: NWListener) {
        guard self.listener === listener else {
            connection.forceCancel()
            return
        }
        let peerID = "inbound:\(Self.peerIdentity(for: connection.endpoint))"
        if let existingKey = peerKeyToConnectionID[peerID], connections[existingKey] != nil {
            connection.cancel()
            return
        }
        _ = registerConnection(connection, peerIdentity: peerID)
    }

    private var canRegisterConnection: Bool {
        connections.count < Self.maxConnections
            && connections.values.lazy.filter { !$0.isAuthenticated }.count < Self.maxPendingConnections
    }

    private func registerConnection(_ connection: NWConnection, peerIdentity: String) -> UUID? {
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
            guard LANTLS.isAuthenticated(entry.connection) else {
                removeConnection(key: key, error: SyncTransportError.notConnected)
                return
            }
            let shouldStartReceive = !entry.isAuthenticated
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
            entry.handshakeTimer.cancel()
            entry.isAuthenticated = true
            entry.isReady = true
            let waiters = entry.readinessWaiters
            entry.readinessWaiters.removeAll()
            connections[key] = entry

            for waiter in waiters {
                waiter.resume()
            }
            if shouldStartReceive {
                receiveNextFrame(from: entry.connection, key: key)
                if let onPeerReady {
                    Task { await onPeerReady() }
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
        for waiter in entry.readinessWaiters {
            waiter.resume(throwing: error ?? SyncTransportError.notConnected)
        }
        entry.connection.forceCancel()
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
        continuation?.yield(envelope)
        if isComplete {
            removeConnection(key: key, error: nil)
        } else {
            receiveNextFrame(from: entry.connection, key: key)
        }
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

    static func peerIdentity(for endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service(let name, let type, let domain, _):
            return "service:\(name)|\(type)|\(domain)"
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
