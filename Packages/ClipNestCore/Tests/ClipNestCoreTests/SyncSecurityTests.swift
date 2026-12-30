import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import ClipNestCore

struct SyncSecurityTests {
    @Test("Shortcuts can recover a known remote copy via Relay, preserving both order and room boundaries")
    func latestHandoffViaRelay() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let otherRoom = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteClipStore(databaseURL: dir.appendingPathComponent("history.sqlite"))
        var clock = HybridLogicalClock(deviceID: "mac")
        let old = ClipItem(kind: .text, text: "pinned", originDeviceID: "mac", originDeviceName: "Mac",
                           isPinned: true, copyTimestamp: clock.tick())
        let current = ClipItem(kind: .text, text: "current", originDeviceID: "mac", originDeviceName: "Mac",
                               copyTimestamp: clock.tick())
        let foreign = ClipItem(kind: .text, text: "other room", originDeviceID: "mac", originDeviceName: "Mac",
                               copyTimestamp: clock.tick())
        let entries = try [crypto.seal(item: current, senderDeviceID: "mac"), crypto.seal(item: old, senderDeviceID: "mac"),
                           otherRoom.seal(item: foreign, senderDeviceID: "mac")]
        let history = String(decoding: try SyncJSON.encoder.encode(entries), as: UTF8.self)
        let body = #"{"ok":true,"envelopes":\#(history)}"#
        let server = try HTTPRedirectTestServer { request in
            guard request.hasPrefix("GET /recent?"), request.lowercased().contains("x-clipnest-room-auth:") else {
                return HTTPRedirectTestServer.ok
            }
            return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        }
        let port = try await server.start()
        defer { server.cancel() }
        let prefs = AppleSyncPreferences(lanEnabled: false, lanPreferPeerToPeer: false, relayEnabled: true,
                                         relayURL: "http://127.0.0.1:\(port)", cloudKitEnabled: false, autoCapture: false,
                                         autoWriteRemoteToPasteboard: true, iCloudCleanupPolicy: .disabled)
        let session = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: prefs, store: store, crypto: crypto)
        for _ in 0..<2 {
            guard case .received(let item, _) = try await session.perform(.pull) else {
                Issue.record("explicit retrieval must work for a cached item")
                return
            }
            #expect(item.id == current.id)
        }
        #expect(try await store.item(id: foreign.id) == nil)
        guard case .sent(let delivery) = try await session.perform(.send, input: .text("local")) else {
            Issue.record("expected a relay send")
            return
        }
        #expect(delivery.channels == [.relay])
        #expect(delivery.receipt == .unavailable)
        guard case .empty = try await session.perform(.pull) else {
            Issue.record("an older response must not replace a newer local copy")
            return
        }
    }

    @Test("An interrupted extension retries the same encrypted event and clears its queue only on success")
    func offlineExtensionRecovery() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let room = try crypto.deriveRoomID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("store.sqlite")
        let store = SQLiteClipStore(databaseURL: database)
        let offline = try HTTPRedirectTestServer { _ in "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        let live = try HTTPRedirectTestServer { _ in HTTPRedirectTestServer.ok }
        defer { offline.cancel(); live.cancel() }
        let failedPort = try await offline.start()
        let livePort = try await live.start()
        var prefs = AppleSyncPreferences(lanEnabled: false, lanPreferPeerToPeer: false, relayEnabled: true,
                                         relayURL: "http://127.0.0.1:\(failedPort)", cloudKitEnabled: false, autoCapture: false,
                                         autoWriteRemoteToPasteboard: true, iCloudCleanupPolicy: .disabled)
        let phone = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: prefs, store: store, crypto: crypto)
        guard case .sent(let failed) = try await phone.perform(.send, input: .text("waiting")) else {
            Issue.record("missing persisted event")
            return
        }
        #expect(failed.channels.isEmpty)
        #expect(try await store.pendingHandoffs(roomID: room).count == 1)
        guard case .preservedLocal = try await phone.perform(.pullUpdates, input: .text("waiting")) else {
            Issue.record("the pull automation ignored an unsent offline copy")
            return
        }
        #expect(try await store.pendingHandoffs(roomID: room).count == 1)
        await store.close()
        prefs.relayURL = "http://127.0.0.1:\(livePort)"
        let next = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: prefs,
                                         store: SQLiteClipStore(databaseURL: database), crypto: crypto)
        guard case .sent(let retry) = try await next.perform(.sendChanges, input: .text("waiting")) else {
            Issue.record("missing retry")
            return
        }
        #expect(retry.channels == [.relay])
        #expect(retry.item.representsSameCopy(as: failed.item))
        #expect(try await store.pendingHandoffs(roomID: room).isEmpty)
    }

    @Test("Pairing changes preserve local history without advertising the previous room's clipboard")
    func rePairingHistoryBoundary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteClipStore(databaseURL: dir.appendingPathComponent("pair.sqlite"))
        let first = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let second = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let origin = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: store, crypto: first)
        await origin.start()
        let saved = try await origin.captureLocalText("old room")
        await origin.stop()
        let lan = RecordingLAN()
        let next = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: store, crypto: second, lanTransport: lan)
        await next.start()
        let request = SyncEnvelope.lanPullRequest(roomID: try second.deriveRoomID(), senderDeviceID: "phone")
        await next.handleIncoming(envelope: request, via: .lan)
        _ = try await next.togglePinAndSync(id: saved.item.id)
        #expect(try await next.broadcastStoredItem(id: saved.item.id) == nil)
        #expect(await lan.sent.isEmpty)
        #expect(try await store.item(id: saved.item.id)?.isPinned == true)
        let copied = try #require(try await next.recopyStoredItem(id: saved.item.id))
        #expect(copied.item.copyOrder > saved.item.copyOrder)
        #expect(copied.item.isPinned)
        #expect(await lan.sent.count == 1)
        await next.stop()
    }

    @Test(arguments: [
        "http://relay.example.test", "ws://192.168.1.10:8787", "http://0.0.0.0:8787",
        "http://127.0.0.1.example.test", "http://localhost.example.test", "http://127.1",
        "wss://user:@relay.example.test", "https://@relay.example.test",
        "http://localhost@127.0.0.1:8787", "https:///missing-host"
    ])
    func rejectsUnsafeRelayEndpoints(_ endpoint: String) throws {
        let url = try #require(URL(string: endpoint))
        #expect(SyncSettings(relayBaseURLString: endpoint).relayBaseURL == nil)
        #expect(RelayBlobClient(relayBaseURL: url) == nil)
        #expect(throws: SyncTransportError.self) {
            try RelayTransport.makeWebSocketURL(baseURL: url, roomID: "room", deviceID: "device")
        }
        let request = RelayTransport.makeWebSocketRequest(wsURL: url, roomAuthToken: "test-auth")
        #expect(request.value(forHTTPHeaderField: "X-ClipNest-Room-Auth") == nil)
    }

    @Test(arguments: [
        "https://relay.example.test", "WSS://relay.example.test", "http://localhost:8787",
        "ws://127.0.0.1:8787", "http://127.0.0.2:8787", "ws://[::1]:8787"
    ])
    func acceptsTLSAndLoopbackRelayEndpoints(_ endpoint: String) throws {
        let url = try #require(RelayEndpoint.baseURL(from: " \(endpoint)\n"))
        let client = try #require(RelayBlobClient(relayBaseURL: url))
        let webSocketURL = try RelayTransport.makeWebSocketURL(baseURL: url, roomID: "room", deviceID: "device")
        let usesTLS = !endpoint.contains(":8787")
        #expect(client.httpBaseURL.scheme == (usesTLS ? "https" : "http"))
        #expect(webSocketURL.scheme == (usesTLS ? "wss" : "ws"))
        let request = RelayTransport.makeWebSocketRequest(wsURL: webSocketURL, roomAuthToken: "test-auth")
        #expect(request.value(forHTTPHeaderField: "X-ClipNest-Room-Auth") == "test-auth")
    }

    @Test func onlyFollowsRedirectsWithinTheOriginalRelayOrigin() throws {
        let secureSocket = try #require(URL(string: "wss://relay.example.test/ws"))
        let loopback = try #require(URL(string: "http://localhost:8787/recent"))
        let sameOrigin = try #require(URL(string: "https://RELAY.example.test:443/next"))
        let sameLoopback = try #require(URL(string: "http://localhost:8787/next"))
        #expect(RelayEndpoint.allowsRedirect(from: secureSocket, to: sameOrigin))
        #expect(RelayEndpoint.allowsRedirect(from: loopback, to: sameLoopback))

        for endpoint in [
            "https://other.example.test/next", "https://relay.example.test:444/next",
            "http://relay.example.test/next", "https://user@relay.example.test/next"
        ] {
            let url = try #require(URL(string: endpoint))
            #expect(!RelayEndpoint.allowsRedirect(from: secureSocket, to: url))
        }
        for endpoint in ["http://localhost:8788/next", "http://127.0.0.1:8787/next"] {
            let url = try #require(URL(string: endpoint))
            #expect(!RelayEndpoint.allowsRedirect(from: loopback, to: url))
        }
        let secureLoopback = try #require(URL(string: "https://localhost:8787/recent"))
        #expect(!RelayEndpoint.allowsRedirect(from: secureLoopback, to: sameLoopback))
    }

    @Test func httpClientFollowsSameOriginRedirectAndStopsCrossOriginRedirect() async throws {
        let destination = try HTTPRedirectTestServer { _ in
            HTTPRedirectTestServer.ok
        }
        defer { destination.cancel() }
        let destinationPort = try await destination.start()
        let relay = try HTTPRedirectTestServer { request in
            if request.hasPrefix("GET /recent?room=same-origin") {
                return "HTTP/1.1 307 Temporary Redirect\r\nLocation: /redirected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            if request.hasPrefix("GET /redirected "), request.lowercased().contains("x-clipnest-room-auth: test-auth") {
                return HTTPRedirectTestServer.ok
            }
            return "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(destinationPort)/redirected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { relay.cancel() }
        let port = try await relay.start()
        let url = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let client = try #require(RelayBlobClient(relayBaseURL: url, roomAuthToken: "test-auth"))

        let envelopes = try await client.fetchRecentEnvelopes(roomID: "same-origin", deviceID: "receiver")
        #expect(envelopes.isEmpty)
        await #expect(throws: RelayBlobError.httpStatus(307)) {
            try await client.fetchRecentEnvelopes(roomID: "cross-origin", deviceID: "receiver")
        }
        let envelope = SyncEnvelope(version: SyncEnvelope.currentVersion, roomID: "room", senderDeviceID: "sender", ciphertext: Data([1]))
        await #expect(throws: RelayBlobError.httpStatus(307)) {
            try await client.publishEnvelope(envelope)
        }
    }

    @Test func authenticatedWebSocketDoesNotReachCrossOriginRedirectTarget() async throws {
        let sourceRequests = RequestCount()
        let destinationRequests = RequestCount()
        let destination = try HTTPRedirectTestServer { _ in
            destinationRequests.record()
            return HTTPRedirectTestServer.ok
        }
        defer { destination.cancel() }
        let destinationPort = try await destination.start()
        let relay = try HTTPRedirectTestServer { request in
            if request.lowercased().contains("x-clipnest-room-auth: test-auth") {
                sourceRequests.record()
            }
            return "HTTP/1.1 307 Temporary Redirect\r\nLocation: ws://127.0.0.1:\(destinationPort)/ws\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { relay.cancel() }
        let port = try await relay.start()
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
        let transport = RelayTransport(baseURL: url, roomID: "room", deviceID: "sender", roomAuthToken: "test-auth")
        let envelope = SyncEnvelope(version: SyncEnvelope.currentVersion, roomID: "room", senderDeviceID: "sender", ciphertext: Data([1]))

        try await transport.start()
        await #expect(throws: (any Error).self) {
            try await transport.send(envelope)
        }
        await transport.stop()
        #expect(sourceRequests.value > 0)
        #expect(destinationRequests.value == 0)
    }

    @Test func rejectsEncryptedSecretsAndExpiredMediaBeforeStorageAndNotification() async throws {
        let fixture = SyncFixture()
        defer { fixture.cleanUp() }
        let bytes = Data("image bytes".utf8)
        let excludedSecret = " \nClIpNeSt-KeY:synthetic\t"
        let secret = ClipItem(kind: .image, text: excludedSecret, payloadData: bytes, originDeviceID: "sender", originDeviceName: "Sender")
        let expired = ClipItem(kind: .image, payloadData: bytes, originDeviceID: "sender", originDeviceName: "Sender", expiresAt: .distantPast)

        #expect(ClipItem.isExcludedSecretText(excludedSecret))
        #expect(!ClipItem.isExcludedSecretText("普通文本里的 clipnest-key: 示例"))
        let receivedSecret = try await fixture.receive(secret)
        let receivedExpired = try await fixture.receive(expired)
        #expect(receivedSecret == nil)
        #expect(receivedExpired == nil)
        #expect(await fixture.coordinator.ensureLocalMediaURL(for: secret) == nil)
        #expect(await fixture.coordinator.ensureLocalMediaURL(for: expired) == nil)
        #expect(try await fixture.store.list().isEmpty)
        #expect(await fixture.received.items.isEmpty)
        #expect(fixture.mediaNames.isEmpty)

        let regular = ClipItem(kind: .text, text: "A normal clipboard copy", originDeviceID: "sender", originDeviceName: "Sender")
        let receivedRegular = try await fixture.receive(regular)
        #expect(receivedRegular?.text == regular.text)
        #expect(await fixture.received.items.map(\.id) == [regular.id])
    }

    @Test func outgoingSecretsAndExpiredMediaNeverEnterHistoryOrTransport() async throws {
        let fixture = SyncFixture()
        defer { fixture.cleanUp() }
        let secret = try await fixture.coordinator.captureLocalText(" \nCLIPNEST-KEY:synthetic\t")
        let expiredText = try await fixture.coordinator.captureLocalText("Expired", expiresAt: .distantPast)
        let expiredMedia = try await fixture.coordinator.captureLocalImage(Data([1, 2, 3]), expiresAt: .distantPast)

        #expect(secret.realtimeChannelsUsed.isEmpty)
        #expect(expiredText.realtimeChannelsUsed.isEmpty)
        #expect(expiredMedia.realtimeChannelsUsed.isEmpty)
        #expect(try await fixture.store.list().isEmpty)
        #expect(await fixture.transport.sent.isEmpty)
        #expect(fixture.mediaNames.isEmpty)

        let regular = try await fixture.coordinator.captureLocalText("A normal clipboard copy")
        #expect(regular.realtimeChannelsUsed == [.lan])
        #expect(await fixture.transport.sent.count == 1)
        #expect(try await fixture.store.list().count == 1)
    }

    @Test func staleAndCorruptInlineFramesLeaveExistingMediaIntact() async throws {
        let fixture = SyncFixture()
        defer { fixture.cleanUp() }
        let original = ClipItem(
            kind: .image, payloadData: Data([1, 2, 3]), mediaFileName: "photo.jpg",
            originDeviceID: "sender", originDeviceName: "Sender"
        )
        let accepted = try await fixture.receive(original)
        let stored = try #require(accepted)
        let fileName = try #require(stored.localMediaFileName)

        var invalidHash = original
        invalidHash.payloadData = Data([4, 5, 6])
        invalidHash.updatedAt = original.updatedAt.addingTimeInterval(60)
        let corrupt = try await fixture.receive(invalidHash)
        #expect(corrupt == nil)
        #expect(await fixture.coordinator.ensureLocalMediaURL(for: invalidHash) == nil)

        var stale = invalidHash
        stale.contentHash = ClipItem.computeHash(kind: stale.kind, text: stale.text, payloadData: stale.payloadData)
        stale.updatedAt = original.updatedAt.addingTimeInterval(-60)
        let rejectedStale = try await fixture.receive(stale)
        #expect(rejectedStale == nil)

        var expired = stale
        expired.updatedAt = invalidHash.updatedAt
        expired.expiresAt = .distantPast
        let rejectedExpired = try await fixture.receive(expired)
        #expect(rejectedExpired == nil)

        let repeated = try await fixture.receive(original)
        #expect(repeated?.localMediaFileName == fileName)
        #expect(fixture.mediaNames == [fileName])
        #expect(fixture.mediaStore.loadData(fileName: fileName) == original.payloadData)
        #expect(try await fixture.store.list().first?.contentHash == original.contentHash)
        #expect(await fixture.received.items.map(\.id) == [original.id])
    }

    @Test func missingRoomCredentialsStopProcessingBeforeDecryption() async throws {
        let senderCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let item = ClipItem(kind: .text, text: "Text", originDeviceID: "sender", originDeviceName: "Sender")
        let envelope = try senderCrypto.seal(item: item, senderDeviceID: "sender")
        let store = InMemoryClipStore()
        let coordinator = SyncCoordinator(deviceID: "receiver", deviceName: "Receiver", store: store,
                                          crypto: E2EECrypto(keyProvider: UnavailableMasterKey()))
        let notifications = IncomingClips()
        await coordinator.setOnDiagnosticEvent { _ in await notifications.append(item) }

        #expect(await coordinator.handleIncoming(envelope: envelope, via: .relay) == nil)
        #expect(try await store.list().isEmpty)
        #expect(await notifications.items.isEmpty)
    }
}

private final class RequestCount: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    func record() { count.withLock { $0 += 1 } }
}

private struct HTTPRedirectTestServer {
    static let ok: String = {
        let body = #"{"ok":true,"envelopes":[]}"#
        return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }()

    private let listener: NWListener
    private let queue = DispatchQueue(label: "clipnest.tests.http-redirect")

    init(response: @escaping @Sendable (String) -> String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let queue = queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.respond(on: connection, response: response)
        }
    }

    func start() async throws -> UInt16 {
        let listener = listener
        let states = AsyncThrowingStream<UInt16, Error> { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { continuation.yield(port) }
                    continuation.finish()
                case .failed(let error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish()
                default: break
                }
            }
        }
        listener.start(queue: queue)
        var iterator = states.makeAsyncIterator()
        guard let port = try await iterator.next() else { throw URLError(.cannotConnectToHost) }
        listener.stateUpdateHandler = nil
        return port
    }

    func cancel() { listener.cancel() }

    private static func respond(
        on connection: NWConnection,
        accumulated: Data = Data(),
        response: @escaping @Sendable (String) -> String
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
            guard error == nil, let data else {
                connection.cancel()
                return
            }
            let request = accumulated + data
            if let headers = String(data: request, encoding: .utf8), headers.contains("\r\n\r\n") {
                connection.send(content: Data(response(headers).utf8), completion: .contentProcessed { _ in connection.cancel() })
            } else if !complete && request.count < 16_384 {
                respond(on: connection, accumulated: request, response: response)
            } else {
                connection.cancel()
            }
        }
    }
}

private struct UnavailableMasterKey: MasterKeyProvider {
    func loadOrCreateMasterKey() throws -> SymmetricKey { throw E2EEError.invalidMasterKey }
}

private actor IncomingClips {
    private(set) var items: [ClipItem] = []

    func append(_ item: ClipItem) { items.append(item) }
}

private actor RecordingLAN: SyncTransport {
    nonisolated let channel: SyncChannelKind = .lan
    private(set) var sent: [SyncEnvelope] = []

    func isAvailable() async -> Bool { true }
    func start() async throws {}
    func stop() async {}
    func send(_ envelope: SyncEnvelope) async throws { sent.append(envelope) }
    func incomingStream() async -> AsyncStream<SyncEnvelope> { AsyncStream { $0.finish() } }
}

private struct SyncFixture {
    let store = InMemoryClipStore()
    let transport = RecordingLAN()
    let received = IncomingClips()
    let coordinator: SyncCoordinator
    let mediaStore: MediaFileStore
    private let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())

    init() {
        let mediaDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        mediaStore = MediaFileStore(baseDirectory: mediaDirectory)
        let received = received
        coordinator = SyncCoordinator(deviceID: "receiver", deviceName: "Receiver", store: store, mediaStore: mediaStore,
                                      crypto: crypto, lanTransport: transport, onRemoteItemReceived: { item, _ in
                                          await received.append(item)
                                      })
    }

    func receive(_ item: ClipItem) async throws -> ClipItem? {
        let envelope = try crypto.seal(item: item, senderDeviceID: item.originDeviceID)
        return await coordinator.handleIncoming(envelope: envelope, via: .relay)
    }

    var mediaNames: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: mediaStore.baseDirectory.path)) ?? []
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: mediaStore.baseDirectory)
    }
}
