import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

private actor MockTransport: SyncTransport {
    nonisolated let channel: SyncChannelKind
    var available: Bool
    var shouldFailSend: Bool
    private(set) var sentEnvelopes: [SyncEnvelope] = []
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    init(channel: SyncChannelKind, available: Bool = true, shouldFailSend: Bool = false) {
        self.channel = channel
        self.available = available
        self.shouldFailSend = shouldFailSend
    }

    func isAvailable() async -> Bool { available }
    func start() async throws { ensureStream() }
    func stop() async { continuation?.finish() }

    func send(_ envelope: SyncEnvelope) async throws {
        if shouldFailSend {
            throw SyncTransportError.sendFailed("mock failure")
        }
        sentEnvelopes.append(envelope)
    }

    func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    func emitIncoming(_ envelope: SyncEnvelope) {
        ensureStream()
        continuation?.yield(envelope)
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }
}

@Suite("ClipNestCore Tests")
struct ClipNestCoreTests {
    @Test("E2EE round-trip succeeds with shared key and fails with wrong key")
    func e2eeRoundTrip() throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let senderCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let receiverCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let strangerCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())

        let item = ClipItem(
            kind: .text,
            text: "Hello from MacBook Pro",
            originDeviceID: "mac-1",
            originDeviceName: "MacBook Pro"
        )

        let envelope = try senderCrypto.seal(item: item, senderDeviceID: "mac-1")
        #expect(try senderCrypto.deriveRoomID() == receiverCrypto.deriveRoomID())
        #expect(envelope.roomID == (try receiverCrypto.deriveRoomID()))

        let decrypted = try receiverCrypto.open(envelope: envelope)
        #expect(decrypted.id == item.id)
        #expect(decrypted.text == item.text)

        #expect(throws: E2EEError.decryptionFailed) {
            _ = try strangerCrypto.open(envelope: envelope)
        }
    }

    @Test("SyncCoordinator fans out across LAN and Relay for mixed multi-device networks and archives to CloudKit")
    func coordinatorFansOutAcrossLANAndRelay() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()
        let lan = MockTransport(channel: .lan, available: true)
        let relay = MockTransport(channel: .relay, available: true)
        let cloud = MockTransport(channel: .cloudKit, available: true)

        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "Mac",
            store: store,
            crypto: crypto,
            lanTransport: lan,
            relayTransport: relay,
            cloudKitTransport: cloud
        )

        let report = try await coordinator.captureLocalText("https://example.com?utm_source=test&id=42")
        #expect(report.realtimeChannelUsed == .lan)
        #expect(report.realtimeChannelsUsed == [.lan, .relay])
        #expect(report.archivedToCloudKit == true)
        #expect(report.item.kind == .url)
        #expect(await lan.sentEnvelopes.count == 1)
        #expect(await relay.sentEnvelopes.count == 1)
        #expect(await cloud.sentEnvelopes.count == 1)
    }

    @Test("SyncCoordinator falls back to Relay when LAN is unavailable or fails")
    func coordinatorFallsBackToRelay() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()
        let lan = MockTransport(channel: .lan, available: true, shouldFailSend: true)
        let relay = MockTransport(channel: .relay, available: true)

        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "Mac",
            store: store,
            crypto: crypto,
            lanTransport: lan,
            relayTransport: relay
        )

        let report = try await coordinator.captureLocalText("Fallback payload")
        #expect(report.realtimeChannelUsed == .relay)
        #expect(report.archivedToCloudKit == false)
        #expect(await relay.sentEnvelopes.count == 1)
    }

    @Test("Multi-channel delivery deduplicates identical ClipItem UUIDs")
    func multiChannelDeduplication() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let macCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let iphoneCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let iphoneStore = InMemoryClipStore()

        actor CallbackCounter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = CallbackCounter()

        let iphoneCoordinator = SyncCoordinator(
            deviceID: "iphone-1",
            deviceName: "iPhone",
            store: iphoneStore,
            crypto: iphoneCrypto,
            onRemoteItemReceived: { _, _ in
                await counter.increment()
            }
        )

        let item = ClipItem(
            kind: .text,
            text: "Synced once, delivered thrice",
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )
        let envelope = try macCrypto.seal(item: item, senderDeviceID: "mac-1")

        // Simulate receiving the exact same item from LAN, then Relay, then CloudKit.
        await iphoneCoordinator.handleIncoming(envelope: envelope, via: .lan)
        await iphoneCoordinator.handleIncoming(envelope: envelope, via: .relay)
        await iphoneCoordinator.handleIncoming(envelope: envelope, via: .cloudKit)

        let items = try await iphoneCoordinator.recentItems()
        #expect(items.count == 1)
        #expect(await counter.count == 1)
    }

    @Test("ContentClassifier identifies URLs, colors, codes and strips tracking parameters")
    func contentClassificationAndURLCleaning() {
        let urlResult = ContentClassifier.classify(text: "https://example.com/post?id=7&utm_source=x&spm=123")
        #expect(urlResult.kind == .url)
        #expect(urlResult.tags.contains("url"))

        let cleaned = ContentClassifier.cleanTrackingParameters(from: "https://example.com/post?id=7&utm_source=x&spm=123")
        #expect(cleaned == "https://example.com/post?id=7")

        let colorResult = ContentClassifier.classify(text: "#FF6B35")
        #expect(colorResult.kind == .color)

        let otpResult = ContentClassifier.classify(text: "482910")
        #expect(otpResult.tags.contains("code"))
    }

    @Test("E2EE blob seal/open round-trip and MediaFileStore persistence work cleanly")
    func blobEncryptionAndMediaStore() throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let sampleVideo = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let sealed = try crypto.sealBlob(sampleVideo)
        #expect(sealed != sampleVideo)
        let opened = try crypto.openBlob(sealed)
        #expect(opened == sampleVideo)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-media-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mediaStore = MediaFileStore(baseDirectory: tempDir)
        let id = UUID()
        let savedName = try mediaStore.save(data: sampleVideo, id: id, fileExtension: "mp4")
        #expect(savedName.hasSuffix(".mp4"))
        #expect(mediaStore.exists(fileName: savedName))
        #expect(mediaStore.loadData(fileName: savedName) == sampleVideo)
        mediaStore.delete(fileName: savedName)
        #expect(!mediaStore.exists(fileName: savedName))
    }
}
