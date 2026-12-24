import Foundation

/// Phase 2 transport: lightweight E2EE WebSocket relay (Cloudflare Workers + Durable Objects or self-hosted).
/// Provides 100-300ms cross-network delivery when devices are on different Wi-Fi/cellular networks.
public actor RelayTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .relay

    public static let pingFrameText = #"{"type":"ping"}"#
    public static let defaultReconnectReplayLimit = 5

    public enum IncomingFrame: Equatable, Sendable {
        case envelope(SyncEnvelope)
        case pong
        case ignored
    }

    private struct ControlFrame: Decodable {
        let type: String
    }

    private let baseURL: URL
    private let roomID: String
    private let deviceID: String
    private let roomAuthToken: String?
    private let session: URLSession
    private let pingInterval: Duration
    private let initialReconnectDelay: Duration
    private let maxReconnectDelay: Duration
    private let encoder: JSONEncoder

    private var webSocketTask: URLSessionWebSocketTask?
    private var connectionTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var isRunning = false
    private var connected = false
    private var reconnectAttempt = 0
    private var totalReconnects = 0
    private var receivedPongCount = 0
    private var lastPongDate: Date?
    private var unansweredPingCount = 0
    private var lastSeenSentAtByRoom: [String: Date] = [:]

    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    public init(
        baseURL: URL,
        roomID: String,
        deviceID: String,
        roomAuthToken: String? = nil,
        session: URLSession = .shared,
        pingInterval: Duration = .seconds(25),
        initialReconnectDelay: Duration = .seconds(1),
        maxReconnectDelay: Duration = .seconds(30)
    ) {
        self.baseURL = baseURL
        self.roomID = roomID
        self.deviceID = deviceID
        self.roomAuthToken = roomAuthToken
        self.session = session
        self.pingInterval = pingInterval
        self.initialReconnectDelay = initialReconnectDelay
        self.maxReconnectDelay = maxReconnectDelay
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
    }

    /// Number of keepalive `{"type":"pong"}` frames received since `start()`.
    public var pongCount: Int {
        receivedPongCount
    }

    /// Timestamp of the most recent keepalive pong frame, if any.
    public var lastPongAt: Date? {
        lastPongDate
    }

    /// Number of reconnect attempts initiated after unexpected disconnects.
    public var reconnectCount: Int {
        totalReconnects
    }

    /// High-water `sentAt` timestamp observed for the active room, passed as `since` on WebSocket reconnects.
    public var lastSeenSentAt: Date? {
        lastSeenSentAtByRoom[roomID.lowercased()]
    }

    public func isAvailable() async -> Bool {
        connected && webSocketTask != nil
    }

    public func start() async throws {
        guard session.configuration.identifier == nil else { throw SyncTransportError.invalidEndpoint }
        let wsURL = try Self.makeWebSocketURL(
            baseURL: baseURL,
            roomID: roomID,
            deviceID: deviceID,
            since: lastSeenSentAtByRoom[roomID.lowercased()],
            replayLimit: Self.defaultReconnectReplayLimit
        )
        let wsRequest = Self.makeWebSocketRequest(wsURL: wsURL, roomAuthToken: roomAuthToken)
        ensureStream()
        if isRunning {
            return
        }

        isRunning = true
        reconnectAttempt = 0
        totalReconnects = 0
        receivedPongCount = 0
        lastPongDate = nil
        unansweredPingCount = 0

        let connectedAt = Date()
        let initialTask = session.webSocketTask(with: wsRequest)
        initialTask.delegate = RelayRedirectDelegate.shared
        initialTask.resume()
        webSocketTask = initialTask
        connected = true

        connectionTask = Task { [weak self] in
            await self?.runConnectionSupervisor(initialTask: initialTask, initialConnectedAt: connectedAt)
        }
    }

    public func stop() async {
        isRunning = false
        connected = false
        reconnectAttempt = 0

        pingTask?.cancel()
        pingTask = nil

        connectionTask?.cancel()
        connectionTask = nil

        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil

        continuation?.finish()
        continuation = nil
        stream = nil
    }

    public func send(_ envelope: SyncEnvelope) async throws {
        guard connected, let task = webSocketTask else {
            throw SyncTransportError.notConnected
        }
        let data = try encoder.encode(envelope)
        do {
            try await task.send(.data(data))
            reconnectAttempt = 0
            recordLastSeenSentAt(envelope.sentAt)
        } catch {
            if webSocketTask === task {
                connected = false
            }
            task.cancel(with: .abnormalClosure, reason: nil)
            throw error
        }
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    public static func makeWebSocketURL(
        baseURL: URL,
        roomID: String,
        deviceID: String,
        since: Date? = nil,
        replayLimit: Int? = nil
    ) throws -> URL {
        let trimmedRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDevice = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoom.isEmpty,
              !trimmedDevice.isEmpty,
              var components = RelayEndpoint.validatedComponents(for: baseURL) else {
            throw SyncTransportError.invalidEndpoint
        }

        switch components.scheme?.lowercased() {
        case "ws", "wss":
            break
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        default:
            throw SyncTransportError.invalidEndpoint
        }

        components.path = "/ws"
        components.fragment = nil
        var queryItems = [
            URLQueryItem(name: "room", value: trimmedRoom),
            URLQueryItem(name: "device", value: trimmedDevice),
        ]
        if let since {
            let sinceMs = Int64((since.timeIntervalSince1970 * 1000.0).rounded())
            if sinceMs > 0 {
                queryItems.append(URLQueryItem(name: "since", value: String(sinceMs)))
            }
        }
        if let replayLimit, replayLimit > 0 {
            queryItems.append(URLQueryItem(name: "replay_limit", value: String(replayLimit)))
        }
        components.queryItems = queryItems
        guard let wsURL = components.url else {
            throw SyncTransportError.invalidEndpoint
        }
        return wsURL
    }

    public static func makeWebSocketRequest(wsURL: URL, roomAuthToken: String? = nil) -> URLRequest {
        var request = URLRequest(url: wsURL)
        if let scheme = RelayEndpoint.validatedComponents(for: wsURL)?.scheme,
           scheme == "wss" || scheme == "ws",
           let token = roomAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-ClipNest-Room-Auth")
        }
        return request
    }

    public static func reconnectDelay(
        attempt: Int,
        initial: Duration = .seconds(1),
        max maxDelay: Duration = .seconds(30)
    ) -> Duration {
        let clampedAttempt = Swift.max(0, Swift.min(attempt, 16))
        let multiplier = Double(1 << clampedAttempt)
        let initialSeconds = Swift.max(0.0, durationToSeconds(initial))
        let maxSeconds = Swift.max(initialSeconds, durationToSeconds(maxDelay))
        let delaySeconds = Swift.min(initialSeconds * multiplier, maxSeconds)
        return .seconds(delaySeconds)
    }

    public static func parseIncomingMessage(_ message: URLSessionWebSocketTask.Message) -> IncomingFrame {
        switch message {
        case .data(let data):
            return parseIncomingData(data)
        case .string(let text):
            return parseIncomingText(text)
        @unknown default:
            return .ignored
        }
    }

    public static func parseIncomingText(_ text: String) -> IncomingFrame {
        guard let data = text.data(using: .utf8) else {
            return .ignored
        }
        return parseIncomingData(data)
    }

    public static func parseIncomingData(_ data: Data) -> IncomingFrame {
        // Fast path: keepalive pong frames are tiny (~15 bytes); skip control decoding for normal envelopes.
        if data.count < 64,
           let control = try? JSONDecoder().decode(ControlFrame.self, from: data),
           control.type == "pong" {
            return .pong
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(SyncEnvelope.self, from: data) {
            return .envelope(envelope)
        }
        return .ignored
    }

    private static func durationToSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000.0)
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }

    private func recordLastSeenSentAt(_ peerSentAt: Date) {
        // `sentAt` comes from the sender's clock. A peer running fast must not push the replay
        // cursor into the future, or the relay would skip everything sent until then on reconnect.
        let sentAt = min(peerSentAt, Date())
        let roomKey = roomID.lowercased()
        if let existing = lastSeenSentAtByRoom[roomKey] {
            if sentAt > existing {
                lastSeenSentAtByRoom[roomKey] = sentAt
            }
        } else {
            lastSeenSentAtByRoom[roomKey] = sentAt
        }
    }

    private func runConnectionSupervisor(
        initialTask: URLSessionWebSocketTask,
        initialConnectedAt: Date
    ) async {
        var currentTask = initialTask
        var currentConnectedAt = initialConnectedAt

        while isRunning && !Task.isCancelled {
            pingTask?.cancel()
            unansweredPingCount = 0
            let interval = pingInterval
            if interval > .zero {
                let activeTask = currentTask
                pingTask = Task { [weak self] in
                    await self?.runPingLoop(for: activeTask, interval: interval)
                }
            } else {
                pingTask = nil
            }

            await receiveLoop(task: currentTask, connectedAt: currentConnectedAt)

            pingTask?.cancel()
            pingTask = nil

            if webSocketTask === currentTask {
                connected = false
                webSocketTask = nil
            }
            currentTask.cancel(with: .abnormalClosure, reason: nil)

            guard isRunning && !Task.isCancelled else {
                break
            }

            let delay = Self.reconnectDelay(
                attempt: reconnectAttempt,
                initial: initialReconnectDelay,
                max: maxReconnectDelay
            )
            reconnectAttempt += 1

            do {
                try await Task.sleep(for: delay)
            } catch {
                break
            }

            guard isRunning && !Task.isCancelled else {
                break
            }

            guard let reconnectURL = try? Self.makeWebSocketURL(
                baseURL: baseURL,
                roomID: roomID,
                deviceID: deviceID,
                since: lastSeenSentAtByRoom[roomID.lowercased()],
                replayLimit: Self.defaultReconnectReplayLimit
            ) else {
                break
            }
            let reconnectRequest = Self.makeWebSocketRequest(wsURL: reconnectURL, roomAuthToken: roomAuthToken)

            totalReconnects += 1
            currentConnectedAt = Date()
            let nextTask = session.webSocketTask(with: reconnectRequest)
            nextTask.delegate = RelayRedirectDelegate.shared
            nextTask.resume()
            webSocketTask = nextTask
            connected = true
            currentTask = nextTask
        }
    }

    private func recordPingAndCheckAlive(for task: URLSessionWebSocketTask) -> Bool {
        guard webSocketTask === task, isRunning else { return false }
        if unansweredPingCount >= 2 {
            connected = false
            return false
        }
        unansweredPingCount += 1
        return true
    }

    private func runPingLoop(for task: URLSessionWebSocketTask, interval: Duration) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard recordPingAndCheckAlive(for: task) else {
                task.cancel(with: .abnormalClosure, reason: nil)
                return
            }
            do {
                try await task.send(.string(RelayTransport.pingFrameText))
            } catch {
                task.cancel(with: .abnormalClosure, reason: nil)
                return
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
                case .envelope(var envelope):
                    reconnectAttempt = 0
                    recordLastSeenSentAt(envelope.sentAt)
                    if envelope.isBackfill != true && envelope.sentAt < replayCutoff {
                        envelope.isBackfill = true
                    }
                    continuation?.yield(envelope)
                case .pong:
                    reconnectAttempt = 0
                    receivedPongCount += 1
                    lastPongDate = Date()
                case .ignored:
                    break
                }
            } catch {
                if webSocketTask === task {
                    connected = false
                }
                break
            }
        }
    }
}
