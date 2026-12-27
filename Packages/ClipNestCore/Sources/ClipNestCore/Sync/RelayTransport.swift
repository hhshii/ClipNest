import Foundation

/// Lightweight E2EE WebSocket relay transport for 100-300ms cross-network delivery.
public actor RelayTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .relay
    public static let pingFrameText = #"{"type":"ping"}"#
    public static let defaultReconnectReplayLimit = 5

    public enum IncomingFrame: Equatable, Sendable { case envelope(SyncEnvelope), pong, ignored }
    private struct ControlFrame: Decodable { let type: String }

    private let baseURL: URL, roomID: String, deviceID: String, roomAuthToken: String?, session: URLSession
    private let pingInterval: Duration, initialReconnectDelay: Duration, maxReconnectDelay: Duration
    private var webSocketTask: URLSessionWebSocketTask?, connectionTask: Task<Void, Never>?, pingTask: Task<Void, Never>?
    private var isRunning = false, connected = false, reconnectAttempt = 0, totalReconnects = 0
    private var receivedPongCount = 0, lastPongDate: Date?, unansweredPingCount = 0
    private var lastSeenSentAtByRoom: [String: Date] = [:]
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?, stream: AsyncStream<SyncEnvelope>?

    public init(
        baseURL: URL, roomID: String, deviceID: String, roomAuthToken: String? = nil, session: URLSession = .shared,
        pingInterval: Duration = .seconds(25), initialReconnectDelay: Duration = .seconds(1), maxReconnectDelay: Duration = .seconds(30)
    ) {
        self.baseURL = baseURL; self.roomID = roomID; self.deviceID = deviceID; self.roomAuthToken = roomAuthToken
        self.session = session; self.pingInterval = pingInterval
        self.initialReconnectDelay = initialReconnectDelay; self.maxReconnectDelay = maxReconnectDelay
    }

    public var pongCount: Int { receivedPongCount }
    public var lastPongAt: Date? { lastPongDate }
    public var reconnectCount: Int { totalReconnects }
    public var lastSeenSentAt: Date? { lastSeenSentAtByRoom[roomID.lowercased()] }
    public func isAvailable() async -> Bool { connected && webSocketTask != nil }

    public func start() async throws {
        guard session.configuration.identifier == nil else { throw SyncTransportError.invalidEndpoint }
        let req = Self.makeWebSocketRequest(wsURL: try currentWebSocketURL(), roomAuthToken: roomAuthToken)
        ensureStream()
        guard !isRunning else { return }
        isRunning = true; reconnectAttempt = 0; totalReconnects = 0; receivedPongCount = 0; lastPongDate = nil; unansweredPingCount = 0
        let initialTask = openSocket(req)
        connectionTask = Task { [weak self] in await self?.runConnectionSupervisor(initialTask: initialTask, initialConnectedAt: Date()) }
    }

    public func stop() async {
        isRunning = false; connected = false; reconnectAttempt = 0
        pingTask?.cancel(); pingTask = nil; connectionTask?.cancel(); connectionTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil); webSocketTask = nil
        continuation?.finish(); continuation = nil; stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        guard connected, let task = webSocketTask else { throw SyncTransportError.notConnected }
        let data = try SyncJSON.encoder.encode(envelope)
        do {
            try await task.send(.data(data))
            reconnectAttempt = 0; recordLastSeenSentAt(envelope.sentAt)
        } catch {
            if webSocketTask === task { connected = false }
            task.cancel(with: .abnormalClosure, reason: nil); throw error
        }
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> { ensureStream(); return stream! }

    public static func makeWebSocketURL(baseURL: URL, roomID: String, deviceID: String, since: Date? = nil, replayLimit: Int? = nil) throws -> URL {
        let room = roomID.trimmingCharacters(in: .whitespacesAndNewlines), device = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !room.isEmpty, !device.isEmpty, var c = RelayEndpoint.validatedComponents(for: baseURL) else { throw SyncTransportError.invalidEndpoint }
        switch c.scheme?.lowercased() {
        case "ws", "wss": break
        case "http": c.scheme = "ws"
        case "https": c.scheme = "wss"
        default: throw SyncTransportError.invalidEndpoint
        }
        c.path = "/ws"; c.fragment = nil
        var q = [URLQueryItem(name: "room", value: room), URLQueryItem(name: "device", value: device)]
        if let since, case let ms = Int64((since.timeIntervalSince1970 * 1000.0).rounded()), ms > 0 { q.append(URLQueryItem(name: "since", value: String(ms))) }
        if let replayLimit, replayLimit > 0 { q.append(URLQueryItem(name: "replay_limit", value: String(replayLimit))) }
        c.queryItems = q
        guard let url = c.url else { throw SyncTransportError.invalidEndpoint }
        return url
    }

    public static func makeWebSocketRequest(wsURL: URL, roomAuthToken: String? = nil) -> URLRequest {
        var req = URLRequest(url: wsURL)
        if let scheme = RelayEndpoint.validatedComponents(for: wsURL)?.scheme, (scheme == "wss" || scheme == "ws"),
           let token = roomAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-ClipNest-Room-Auth")
        }
        return req
    }

    public static func reconnectDelay(attempt: Int, initial: Duration = .seconds(1), max maxDelay: Duration = .seconds(30)) -> Duration {
        func secs(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
        let lo = Swift.max(0.0, secs(initial)), hi = Swift.max(lo, secs(maxDelay))
        return .seconds(Swift.min(lo * Double(1 << Swift.max(0, Swift.min(attempt, 16))), hi))
    }

    public static func parseIncomingMessage(_ message: URLSessionWebSocketTask.Message) -> IncomingFrame {
        switch message {
        case .data(let d): return parseIncomingData(d)
        case .string(let s): return parseIncomingText(s)
        @unknown default: return .ignored
        }
    }

    public static func parseIncomingText(_ text: String) -> IncomingFrame {
        text.data(using: .utf8).map(parseIncomingData) ?? .ignored
    }

    public static func parseIncomingData(_ data: Data) -> IncomingFrame {
        if data.count < 64, (try? JSONDecoder().decode(ControlFrame.self, from: data))?.type == "pong" { return .pong }
        return (try? SyncJSON.decoder.decode(SyncEnvelope.self, from: data)).map(IncomingFrame.envelope) ?? .ignored
    }

    private func currentWebSocketURL() throws -> URL {
        try Self.makeWebSocketURL(baseURL: baseURL, roomID: roomID, deviceID: deviceID,
                                  since: lastSeenSentAtByRoom[roomID.lowercased()], replayLimit: Self.defaultReconnectReplayLimit)
    }

    private func openSocket(_ request: URLRequest) -> URLSessionWebSocketTask {
        let task = session.webSocketTask(with: request)
        task.delegate = RelayRedirectDelegate.shared; task.resume()
        webSocketTask = task; connected = true
        return task
    }

    private func ensureStream() {
        if stream == nil { let (s, c) = AsyncStream<SyncEnvelope>.makeStream(); stream = s; continuation = c }
    }

    private func recordLastSeenSentAt(_ peerSentAt: Date) {
        let sentAt = min(peerSentAt, Date()), key = roomID.lowercased()
        if let existing = lastSeenSentAtByRoom[key], sentAt <= existing { return }
        lastSeenSentAtByRoom[key] = sentAt
    }

    private func runConnectionSupervisor(initialTask: URLSessionWebSocketTask, initialConnectedAt: Date) async {
        var currentTask = initialTask, currentConnectedAt = initialConnectedAt
        while isRunning && !Task.isCancelled {
            pingTask?.cancel(); unansweredPingCount = 0
            if pingInterval > .zero {
                let active = currentTask, interval = pingInterval
                pingTask = Task { [weak self] in await self?.runPingLoop(for: active, interval: interval) }
            } else { pingTask = nil }
            await receiveLoop(task: currentTask, connectedAt: currentConnectedAt)
            pingTask?.cancel(); pingTask = nil
            if webSocketTask === currentTask { connected = false; webSocketTask = nil }
            currentTask.cancel(with: .abnormalClosure, reason: nil)
            guard isRunning && !Task.isCancelled else { break }
            let delay = Self.reconnectDelay(attempt: reconnectAttempt, initial: initialReconnectDelay, max: maxReconnectDelay)
            reconnectAttempt += 1
            guard (try? await Task.sleep(for: delay)) != nil, isRunning && !Task.isCancelled,
                  let url = try? currentWebSocketURL() else { break }
            totalReconnects += 1; currentConnectedAt = Date()
            currentTask = openSocket(Self.makeWebSocketRequest(wsURL: url, roomAuthToken: roomAuthToken))
        }
    }

    private func recordPingAndCheckAlive(for task: URLSessionWebSocketTask) -> Bool {
        guard webSocketTask === task, isRunning else { return false }
        if unansweredPingCount >= 2 { connected = false; return false }
        unansweredPingCount += 1; return true
    }

    private func runPingLoop(for task: URLSessionWebSocketTask, interval: Duration) async {
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: interval)) != nil, !Task.isCancelled else { return }
            guard recordPingAndCheckAlive(for: task), (try? await task.send(.string(Self.pingFrameText))) != nil else {
                task.cancel(with: .abnormalClosure, reason: nil); return
            }
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask, connectedAt: Date) async {
        let replayCutoff = connectedAt.addingTimeInterval(-2.0)
        while isRunning && !Task.isCancelled {
            do {
                let message = try await task.receive()
                unansweredPingCount = 0
                switch Self.parseIncomingMessage(message) {
                case .envelope(var env):
                    reconnectAttempt = 0; recordLastSeenSentAt(env.sentAt)
                    if env.isBackfill != true && env.sentAt < replayCutoff { env.isBackfill = true }
                    continuation?.yield(env)
                case .pong:
                    reconnectAttempt = 0; receivedPongCount += 1; lastPongDate = Date()
                case .ignored: break
                }
            } catch {
                if webSocketTask === task { connected = false }
                break
            }
        }
    }
}
