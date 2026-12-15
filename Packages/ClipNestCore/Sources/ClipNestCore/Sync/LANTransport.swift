import Foundation
import Network

/// Phase 1 transport: local-network peer-to-peer sync via Bonjour (`_clipnest._tcp`) and TCP length-prefixed framing.
/// Achieves 10-50ms transfers on the same Wi-Fi without touching any server or Bluetooth/AWDL handoff.
public actor LANTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .lan

    private struct PeerConnectionEntry {
        let connection: NWConnection
        let peerIdentity: String
        var isReady: Bool = false
        var hasStartedReceiving: Bool = false
        var readinessWaiters: [CheckedContinuation<Void, any Error>] = []
    }

    private static let maxConnections = 16

    private let serviceType: String
    private let deviceID: String
    private let roomTag: String?
    private let expectedRoomID: String?
    private let enableBonjour: Bool
    private let queue = DispatchQueue(label: "com.clipnest.lan-transport")

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var boundPort: UInt16?
    private var startWaiters: [CheckedContinuation<UInt16, any Error>] = []

    private var connections: [ObjectIdentifier: PeerConnectionEntry] = [:]
    private var peerKeyToConnectionID: [String: ObjectIdentifier] = [:]

    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    public init(
        deviceID: String,
        roomTag: String? = nil,
        expectedRoomID: String? = nil,
        serviceType: String = AppGroupConfig.bonjourServiceType,
        enableBonjour: Bool = true
    ) {
        self.deviceID = deviceID
        self.roomTag = roomTag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.expectedRoomID = expectedRoomID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.serviceType = serviceType
        self.enableBonjour = enableBonjour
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

    public func start() async throws {
        ensureStream()
        if listener != nil, boundPort != nil {
            return
        }

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = enableBonjour

        let newListener = try NWListener(using: parameters)
        if enableBonjour {
            if let roomTag {
                newListener.service = NWListener.Service(
                    name: localServiceName,
                    type: serviceType,
                    txtRecord: NWTXTRecord(["r": roomTag])
                )
            } else {
                newListener.service = NWListener.Service(name: localServiceName, type: serviceType)
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            Task { await self?.acceptIncomingConnection(connection) }
        }
        newListener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state, listener: newListener) }
        }

        self.listener = newListener
        self.boundPort = nil
        newListener.start(queue: queue)

        let readyPort = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            if let existingPort = self.boundPort, self.listener === newListener {
                continuation.resume(returning: existingPort)
            } else if self.listener !== newListener {
                continuation.resume(throwing: SyncTransportError.notConnected)
            } else {
                self.startWaiters.append(continuation)
            }
        }
        self.boundPort = readyPort

        if enableBonjour {
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: nil)
            let browseParameters = NWParameters.tcp
            browseParameters.includePeerToPeer = true
            let newBrowser = NWBrowser(for: descriptor, using: browseParameters)
            newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { await self?.handleBrowseResults(results) }
            }
            newBrowser.start(queue: queue)
            self.browser = newBrowser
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

        let allEntries = Array(connections.values)
        connections.removeAll()
        peerKeyToConnectionID.removeAll()
        for entry in allEntries {
            for waiter in entry.readinessWaiters {
                waiter.resume(throwing: SyncTransportError.notConnected)
            }
            entry.connection.forceCancel()
        }

        continuation?.finish()
        continuation = nil
        stream = nil
    }

    /// Explicitly connects to a peer over TCP (e.g. `127.0.0.1` loopback for deterministic testing
    /// or direct LAN IP fallback) and awaits until the connection reaches `.ready`.
    public func connect(host: String, port: UInt16) async throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransportError.invalidEndpoint
        }

        ensureStream()

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmedHost), port: nwPort)
        let peerID = Self.peerIdentity(for: endpoint)

        let key: ObjectIdentifier
        if let existingKey = peerKeyToConnectionID[peerID], let existing = connections[existingKey] {
            if existing.isReady {
                return
            }
            key = existingKey
        } else {
            let parameters = NWParameters.tcp
            let connection = NWConnection(to: endpoint, using: parameters)
            key = registerConnection(connection, peerIdentity: peerID)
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
        guard !readyConnections.isEmpty else {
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

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            if let port = listener.port?.rawValue, port > 0 {
                boundPort = port
                resumeStartWaiters(with: .success(port))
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

    private func resumeStartWaiters(with result: Result<UInt16, any Error>) {
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard browser != nil else { return }
        let localName = localServiceName
        for result in results {
            if case .service(let name, _, _, _) = result.endpoint, name == localName {
                continue
            }
            // Isolate rooms on shared Wi-Fi networks (cafes/offices) using Bonjour TXT room tag.
            if let expectedRoomTag = roomTag {
                guard case .bonjour(let txtRecord) = result.metadata,
                      let peerRoomTag = txtRecord["r"]?.lowercased(),
                      peerRoomTag == expectedRoomTag else {
                    continue
                }
            }
            let peerID = Self.peerIdentity(for: result.endpoint)
            guard peerKeyToConnectionID[peerID] == nil else {
                continue
            }
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let connection = NWConnection(to: result.endpoint, using: parameters)
            _ = registerConnection(connection, peerIdentity: peerID)
        }
    }

    private func acceptIncomingConnection(_ connection: NWConnection) {
        guard listener != nil else {
            connection.forceCancel()
            return
        }
        guard connections.count < Self.maxConnections else {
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

    @discardableResult
    private func registerConnection(_ connection: NWConnection, peerIdentity: String) -> ObjectIdentifier {
        let key = ObjectIdentifier(connection)
        if connections[key] != nil {
            return key
        }
        connections[key] = PeerConnectionEntry(connection: connection, peerIdentity: peerIdentity)
        peerKeyToConnectionID[peerIdentity] = key

        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleConnectionState(state, key: key) }
        }
        connection.viabilityUpdateHandler = { [weak self] isViable in
            Task { await self?.handleConnectionViability(isViable, key: key) }
        }
        connection.start(queue: queue)
        return key
    }

    private func handleConnectionViability(_ isViable: Bool, key: ObjectIdentifier) {
        guard var entry = connections[key] else { return }
        if !isViable {
            entry.isReady = false
            connections[key] = entry
        } else if entry.connection.state == .ready {
            entry.isReady = true
            connections[key] = entry
        }
    }

    private func handleConnectionState(_ state: NWConnection.State, key: ObjectIdentifier) {
        guard var entry = connections[key] else { return }

        switch state {
        case .ready:
            entry.isReady = true
            let shouldStartReceive = !entry.hasStartedReceiving
            entry.hasStartedReceiving = true
            let waiters = entry.readinessWaiters
            entry.readinessWaiters.removeAll()
            connections[key] = entry

            for waiter in waiters {
                waiter.resume()
            }
            if shouldStartReceive {
                receiveNextFrame(from: entry.connection, key: key)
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

    private func removeConnection(key: ObjectIdentifier, error: (any Error)?) {
        guard let entry = connections.removeValue(forKey: key) else { return }
        if peerKeyToConnectionID[entry.peerIdentity] == key {
            peerKeyToConnectionID.removeValue(forKey: entry.peerIdentity)
        }
        for waiter in entry.readinessWaiters {
            waiter.resume(throwing: error ?? SyncTransportError.notConnected)
        }
        entry.connection.cancel()
    }

    private func receiveNextFrame(from connection: NWConnection, key: ObjectIdentifier) {
        guard connections[key] != nil else { return }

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
                let expectedRoom = self.expectedRoomID
                Task {
                    if let envelope {
                        if let expected = expectedRoom,
                           envelope.roomID.lowercased() != expected {
                            // Disconnect unauthorized/foreign-room inbound peers immediately.
                            await self.removeConnection(key: key, error: nil)
                            return
                        }
                        await self.yield(envelope)
                    } else {
                        await self.removeConnection(key: key, error: nil)
                        return
                    }
                    if payloadComplete {
                        await self.removeConnection(key: key, error: nil)
                    } else {
                        await self.receiveNextFrame(from: connection, key: key)
                    }
                }
            }
        }
    }

    private func yield(_ envelope: SyncEnvelope) {
        continuation?.yield(envelope)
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
