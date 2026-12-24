import Foundation
import Network
import Testing
@testable import ClipNestCore

/// Minimal local RFC 6455 WebSocket server built with Network.framework's `NWProtocolWebSocket`
/// for deterministic testing of `RelayTransport` ping/pong keepalive and reconnect behavior.
private actor LocalTestWebSocketServer {
    private let queue = DispatchQueue(label: "com.clipnest.test-ws-server")
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var startWaiters: [CheckedContinuation<UInt16, any Error>] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var connectionCount = 0
    private var pingCount = 0
    private var onConnect: (@Sendable (Int, NWConnection) async -> Void)?

    var acceptedConnectionCount: Int { connectionCount }
    var receivedPingCount: Int { pingCount }

    func setOnConnect(_ handler: (@Sendable (Int, NWConnection) async -> Void)?) {
        self.onConnect = handler
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let newListener = try NWListener(using: parameters)
        newListener.newConnectionHandler = { [weak self] connection in
            Task { await self?.handleNewConnection(connection) }
        }
        newListener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state, listener: newListener) }
        }
        self.listener = newListener
        newListener.start(queue: queue)

        return try await withCheckedThrowingContinuation { continuation in
            if let port = self.boundPort {
                continuation.resume(returning: port)
            } else {
                self.startWaiters.append(continuation)
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for conn in connections.values {
            conn.cancel()
        }
        connections.removeAll()
        let waiters = startWaiters
        startWaiters.removeAll()
        for w in waiters {
            w.resume(throwing: CancellationError())
        }
    }

    func sendText(_ text: String, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    }

    func sendData(_ data: Data, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    func closeAllClients() {
        let current = Array(connections.values)
        connections.removeAll()
        for conn in current {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
            conn.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            if let port = listener.port?.rawValue {
                boundPort = port
                let waiters = startWaiters
                startWaiters.removeAll()
                for w in waiters { w.resume(returning: port) }
            }
        case .failed(let error):
            let waiters = startWaiters
            startWaiters.removeAll()
            for w in waiters { w.resume(throwing: error) }
        default:
            break
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connectionCount += 1
        let ordinal = connectionCount

        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                Task { await self?.onConnectionReady(connection: connection, ordinal: ordinal) }
            } else if case .failed = state {
                Task { await self?.removeConnection(key: key) }
            } else if case .cancelled = state {
                Task { await self?.removeConnection(key: key) }
            }
        }
        connection.start(queue: queue)
    }

    private func onConnectionReady(connection: NWConnection, ordinal: Int) async {
        receiveLoop(on: connection, key: ObjectIdentifier(connection))
        if let onConnect {
            await onConnect(ordinal, connection)
        }
    }

    private func removeConnection(key: ObjectIdentifier) {
        connections.removeValue(forKey: key)?.cancel()
    }

    private func receiveLoop(on connection: NWConnection, key: ObjectIdentifier) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            guard error == nil else {
                Task { await self.removeConnection(key: key) }
                return
            }
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               metadata.opcode == .close {
                Task { await self.removeConnection(key: key) }
                return
            }
            if let content, let text = String(data: content, encoding: .utf8), text.contains("\"ping\"") {
                Task {
                    await self.recordPingAndReplyPong(on: connection)
                    await self.receiveLoop(on: connection, key: key)
                }
            } else {
                Task {
                    await self.receiveLoop(on: connection, key: key)
                }
            }
        }
    }

    private func recordPingAndReplyPong(on connection: NWConnection) {
        pingCount += 1
        sendText(#"{"type":"pong"}"#, on: connection)
    }
}

@Suite("RelayTransport Tests")
struct RelayTransportTests {
    @Test("Builds WebSocket URLs and normalizes http/https schemes")
    func buildsWebSocketURLs() throws {
        let wss = try RelayTransport.makeWebSocketURL(
            baseURL: URL(string: "https://relay.example.com")!,
            roomID: "0123456789abcdef",
            deviceID: "mac-1"
        )
        #expect(wss.scheme == "wss")
        #expect(wss.path == "/ws")
        #expect(wss.query?.contains("room=0123456789abcdef") == true)
        #expect(wss.query?.contains("device=mac-1") == true)

        let ws = try RelayTransport.makeWebSocketURL(
            baseURL: URL(string: "http://127.0.0.1:8787")!,
            roomID: "0123456789abcdef",
            deviceID: "ios-1"
        )
        #expect(ws.scheme == "ws")
        #expect(ws.port == 8787)

        #expect(throws: SyncTransportError.self) {
            _ = try RelayTransport.makeWebSocketURL(
                baseURL: URL(string: "ftp://relay.example.com")!,
                roomID: "0123456789abcdef",
                deviceID: "mac-1"
            )
        }
    }

    @Test("Computes capped exponential backoff reconnect delays")
    func exponentialBackoffCurve() {
        #expect(RelayTransport.reconnectDelay(attempt: 0, initial: .seconds(1), max: .seconds(30)) == .seconds(1))
        #expect(RelayTransport.reconnectDelay(attempt: 1, initial: .seconds(1), max: .seconds(30)) == .seconds(2))
        #expect(RelayTransport.reconnectDelay(attempt: 2, initial: .seconds(1), max: .seconds(30)) == .seconds(4))
        #expect(RelayTransport.reconnectDelay(attempt: 3, initial: .seconds(1), max: .seconds(30)) == .seconds(8))
        #expect(RelayTransport.reconnectDelay(attempt: 4, initial: .seconds(1), max: .seconds(30)) == .seconds(16))
        #expect(RelayTransport.reconnectDelay(attempt: 5, initial: .seconds(1), max: .seconds(30)) == .seconds(30))
        #expect(RelayTransport.reconnectDelay(attempt: 12, initial: .seconds(1), max: .seconds(30)) == .seconds(30))
    }

    @Test("Parses pong frames separately from SyncEnvelope payloads")
    func parsesPongAndEnvelopeFrames() throws {
        #expect(RelayTransport.parseIncomingText(#"{"type":"pong"}"#) == .pong)
        #expect(RelayTransport.parseIncomingText(#"{ "type": "pong" }"#) == .pong)
        #expect(RelayTransport.parseIncomingText(#"{"type":"unknown"}"#) == .ignored)
        #expect(RelayTransport.parseIncomingText("not-json") == .ignored)

        let envelope = SyncEnvelope(
            roomID: "0123456789abcdef",
            senderDeviceID: "mac-1",
            sentAt: Date(timeIntervalSince1970: 1_750_000_000),
            ciphertext: Data([10, 20, 30])
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        #expect(RelayTransport.parseIncomingData(data) == .envelope(envelope))
    }

    @Test("Sends periodic ping keepalives, handles pong without yielding, and auto-reconnects after disconnect")
    func keepaliveAndAutoReconnectIntegration() async throws {
        let server = LocalTestWebSocketServer()
        let baseNow = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let firstEnvelope = SyncEnvelope(
            roomID: "0123456789abcdef0123456789abcdef",
            senderDeviceID: "peer-1",
            sentAt: baseNow,
            ciphertext: Data("first".utf8)
        )
        let secondEnvelope = SyncEnvelope(
            roomID: "0123456789abcdef0123456789abcdef",
            senderDeviceID: "peer-1",
            sentAt: baseNow.addingTimeInterval(5),
            ciphertext: Data("after-reconnect".utf8)
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let firstBytes = try encoder.encode(firstEnvelope)
        let secondBytes = try encoder.encode(secondEnvelope)

        await server.setOnConnect { ordinal, connection in
            if ordinal == 1 {
                await server.sendText(#"{"type":"pong"}"#, on: connection)
                await server.sendData(firstBytes, on: connection)
            } else if ordinal == 2 {
                await server.sendData(secondBytes, on: connection)
            }
        }

        let port = try await server.start()
        defer {
            Task { await server.stop() }
        }

        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        let relay = RelayTransport(
            baseURL: URL(string: "ws://127.0.0.1:\(port)")!,
            roomID: "0123456789abcdef0123456789abcdef",
            deviceID: "client-1",
            session: session,
            pingInterval: .milliseconds(80),
            initialReconnectDelay: .milliseconds(50),
            maxReconnectDelay: .milliseconds(200)
        )

        let stream = await relay.incomingStream()
        try await relay.start()

        actor Collector {
            var envelopes: [SyncEnvelope] = []
            func append(_ env: SyncEnvelope) { envelopes.append(env) }
        }
        let collector = Collector()
        let readerTask = Task {
            for await env in stream {
                await collector.append(env)
            }
        }

        // Wait for first envelope and at least one periodic ping/pong exchange.
        var gotFirstAndPing = false
        for _ in 0..<60 {
            let received = await collector.envelopes
            let pongs = await relay.pongCount
            let serverPings = await server.receivedPingCount
            if received.count >= 1 && pongs >= 2 && serverPings >= 1 {
                gotFirstAndPing = true
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(gotFirstAndPing == true)
        #expect(await collector.envelopes == [firstEnvelope])

        // Force disconnect from server and verify automatic reconnect + delivery of second envelope.
        await server.closeAllClients()

        var reconnectedAndReceived = false
        for _ in 0..<80 {
            let received = await collector.envelopes
            let reconnects = await relay.reconnectCount
            if received.count >= 2 && reconnects >= 1 {
                reconnectedAndReceived = true
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(reconnectedAndReceived == true)
        #expect(await collector.envelopes == [firstEnvelope, secondEnvelope])

        // Verify stop() cleanly stops reconnects and terminates the stream.
        await relay.stop()
        let countBeforeWait = await server.acceptedConnectionCount
        try await Task.sleep(for: .milliseconds(150))
        #expect(await server.acceptedConnectionCount == countBeforeWait)
        #expect(await relay.isAvailable() == false)

        await readerTask.value
        session.invalidateAndCancel()
        await server.stop()
    }

    @Test("Tags replayed historical WS envelopes as backfill and tracks per-room lastSeenSentAt high-water mark")
    func tagsReplayedEnvelopesAsBackfillAndTracksHighWaterMark() async throws {
        let server = LocalTestWebSocketServer()
        let historicalTime = Date(timeIntervalSince1970: 1_750_000_000)
        let replayedEnvelope = SyncEnvelope(
            roomID: "0123456789abcdef0123456789abcdef",
            senderDeviceID: "peer-1",
            sentAt: historicalTime,
            ciphertext: Data("historical-replay".utf8)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let replayedBytes = try encoder.encode(replayedEnvelope)

        await server.setOnConnect { ordinal, connection in
            if ordinal == 1 {
                await server.sendData(replayedBytes, on: connection)
            }
        }

        let port = try await server.start()
        defer {
            Task { await server.stop() }
        }

        let session = URLSession(configuration: .ephemeral)
        let relay = RelayTransport(
            baseURL: URL(string: "ws://127.0.0.1:\(port)")!,
            roomID: "0123456789abcdef0123456789abcdef",
            deviceID: "client-replay",
            session: session,
            pingInterval: .seconds(10)
        )

        let stream = await relay.incomingStream()
        try await relay.start()

        actor Box {
            var items: [SyncEnvelope] = []
            func append(_ env: SyncEnvelope) { items.append(env) }
        }
        let box = Box()
        let readerTask = Task {
            for await env in stream {
                await box.append(env)
            }
        }

        for _ in 0..<50 {
            if await box.items.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let received = await box.items
        #expect(received.count == 1)
        #expect(received.first?.messageID == replayedEnvelope.messageID)
        #expect(received.first?.isBackfill == true)
        #expect(await relay.lastSeenSentAt == historicalTime)

        await relay.stop()
        await readerTask.value
        session.invalidateAndCancel()
        await server.stop()
    }

    @Test("A peer whose clock runs ahead cannot push the replay cursor into the future")
    func clampsReplayCursorToLocalClock() async throws {
        let server = LocalTestWebSocketServer()
        let roomID = "0123456789abcdef0123456789abcdef"
        let envelope = SyncEnvelope(
            roomID: roomID,
            senderDeviceID: "peer-fast-clock",
            sentAt: Date().addingTimeInterval(3_600),
            ciphertext: Data("from-the-future".utf8)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(envelope)
        await server.setOnConnect { ordinal, connection in
            if ordinal == 1 { await server.sendData(bytes, on: connection) }
        }

        let port = try await server.start()
        let session = URLSession(configuration: .ephemeral)
        let relay = RelayTransport(
            baseURL: URL(string: "ws://127.0.0.1:\(port)")!,
            roomID: roomID,
            deviceID: "client-cursor",
            session: session,
            pingInterval: .seconds(10)
        )
        try await relay.start()

        for _ in 0..<100 {
            if await relay.lastSeenSentAt != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let cursor = try #require(await relay.lastSeenSentAt)
        #expect(cursor <= Date())

        await relay.stop()
        session.invalidateAndCancel()
        await server.stop()
    }
}
