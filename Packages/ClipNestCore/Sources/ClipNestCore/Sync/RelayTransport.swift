import Foundation

/// Phase 2 transport: lightweight E2EE WebSocket relay (Cloudflare Workers + Durable Objects or self-hosted).
/// Provides 100-300ms cross-network delivery when devices are on different Wi-Fi/cellular networks.
public actor RelayTransport: SyncTransport {
    public nonisolated let channel: SyncChannelKind = .relay

    private let baseURL: URL
    private let roomID: String
    private let deviceID: String
    private let session: URLSession

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var connected = false
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    public init(
        baseURL: URL,
        roomID: String,
        deviceID: String,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.roomID = roomID
        self.deviceID = deviceID
        self.session = session
    }

    public func isAvailable() async -> Bool {
        connected && webSocketTask != nil
    }

    public func start() async throws {
        ensureStream()
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SyncTransportError.invalidEndpoint
        }
        components.path = "/ws"
        components.queryItems = [
            URLQueryItem(name: "room", value: roomID),
            URLQueryItem(name: "device", value: deviceID),
        ]
        guard let wsURL = components.url else {
            throw SyncTransportError.invalidEndpoint
        }

        let task = session.webSocketTask(with: wsURL)
        task.resume()
        webSocketTask = task
        connected = true

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    public func stop() async {
        connected = false
        receiveTask?.cancel()
        receiveTask = nil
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
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        try await task.send(.data(data))
    }

    public func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data?
                switch message {
                case .data(let d):
                    data = d
                case .string(let s):
                    data = s.data(using: .utf8)
                @unknown default:
                    data = nil
                }
                if let data, let envelope = try? decoder.decode(SyncEnvelope.self, from: data) {
                    continuation?.yield(envelope)
                }
            } catch {
                connected = false
                break
            }
        }
    }
}
