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

    @Test("Identical top-of-history media re-captured minutes later is deduplicated and not re-uploaded")
    func unchangedTopMediaDoesNotDuplicateOrReupload() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-dedup-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("clips-v1.json")
        let store1 = FileClipStore(fileURL: storeURL)
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("Media"))
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let relay = MockTransport(channel: .relay, available: true)

        let imageBytes = Data(repeating: 0xAB, count: 4096)
        let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: imageBytes)
        let earlier = Date().addingTimeInterval(-420) // 7 minutes ago

        let first = ClipItem(
            kind: .image,
            mediaFileName: "clipboard.jpg",
            mediaMimeType: "image/jpeg",
            mediaByteSize: imageBytes.count,
            contentHash: hash,
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone",
            createdAt: earlier
        )
        let firstOutcome = try await store1.upsert(first)
        if case .inserted = firstOutcome {} else {
            Issue.record("Expected first image insert to succeed")
        }

        // Simulate a second process / cold relaunch seeing the exact same clipboard image 7 minutes later.
        let store2 = FileClipStore(fileURL: storeURL)
        let coordinator = SyncCoordinator(
            deviceID: "iphone-1",
            deviceName: "iPhone",
            store: store2,
            mediaStore: mediaStore,
            crypto: crypto,
            relayTransport: relay
        )

        let report = try await coordinator.captureLocalImage(imageBytes, fileName: "clipboard.jpg")
        #expect(report.realtimeChannelsUsed.isEmpty)
        #expect(await relay.sentEnvelopes.count == 0)
        #expect(try await store2.list().count == 1)
    }

    @Test("FileClipStore reloads external writes from extensions before upserting")
    func fileClipStoreSyncsExternalWrites() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-crossproc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("clips-v1.json")
        let appStore = FileClipStore(fileURL: storeURL)
        let intentStore = FileClipStore(fileURL: storeURL)

        // App loads empty store first.
        #expect(try await appStore.list().isEmpty)

        // Widget / Intent writes a clip while app is running.
        let clip = ClipItem(
            kind: .text,
            text: "Shared from widget intent",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        _ = try await intentStore.upsert(clip)

        // Ensure modification timestamp differs so appStore detects external write.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(2)],
            ofItemAtPath: storeURL.path
        )

        // App store must see the intent's write and ignore a duplicate capture.
        let listed = try await appStore.list()
        #expect(listed.count == 1)

        let dup = ClipItem(
            kind: .text,
            text: "Shared from widget intent",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone",
            createdAt: Date().addingTimeInterval(600)
        )
        let outcome = try await appStore.upsert(dup)
        if case .ignoredDuplicate = outcome {} else {
            Issue.record("Expected duplicate after external write to be ignored")
        }
    }

    @Test("PBKDF2 passphrase derivation enforces minimum length and produces domain-separated room auth tokens")
    func passphraseKDFAndRoomAuthToken() throws {
        let keyProvider = InMemoryKeyProvider()
        let crypto = E2EECrypto(keyProvider: keyProvider)

        #expect(throws: E2EEError.passphraseTooShort(minimumLength: E2EECrypto.minimumPassphraseLength)) {
            try crypto.applyPassphrase("123456")
        }

        // Fast iteration count for unit test verification of determinism & separation.
        let keyA = try E2EECrypto.deriveMasterKeyData(fromPassphrase: "correct-horse-battery", iterations: 10_000)
        let keyB = try E2EECrypto.deriveMasterKeyData(fromPassphrase: "correct-horse-battery", iterations: 10_000)
        let keyC = try E2EECrypto.deriveMasterKeyData(fromPassphrase: "different-passphrase!", iterations: 10_000)
        #expect(keyA.count == 32)
        #expect(keyA == keyB)
        #expect(keyA != keyC)

        try keyProvider.replaceMasterKey(keyA)
        let creds = try crypto.sessionCredentials()
        #expect(creds.roomAuthToken.count == 64)
        #expect(creds.roomID.count == 48)
        #expect(creds.roomAuthToken != creds.roomID)
        let expectedRoomID = SHA256.hash(data: Data(creds.roomAuthToken.utf8))
            .prefix(24)
            .map { String(format: "%02x", $0) }
            .joined()
        #expect(creds.roomID == expectedRoomID)
        let lanTag = try #require(crypto.lanRoomTag())
        #expect(lanTag.count == 12)
        #expect(lanTag != String(creds.roomID.prefix(12)).lowercased())

        // Blob AAD binds blob ciphertext to its roomID & blobID (prevents cross-blob substitution).
        let aad1 = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: "blob-1")
        let aad2 = E2EECrypto.blobAAD(roomID: creds.roomID, blobID: "blob-2")
        let sealedBlob = try crypto.sealBlob(Data("secret-photo".utf8), authenticating: aad1)
        #expect(try crypto.openBlob(sealedBlob, authenticating: aad1) == Data("secret-photo".utf8))
        #expect(throws: E2EEError.decryptionFailed) {
            _ = try crypto.openBlob(sealedBlob, authenticating: aad2)
        }
    }

    @Test("FileClipStore deletes are not resurrected by another process and MediaFileStore blocks traversal")
    func fileClipStoreNoResurrectionAndMediaPathSafety() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-safety-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("clips-v1.json")
        let hostStore = FileClipStore(fileURL: storeURL)
        let extStore = FileClipStore(fileURL: storeURL)

        let item1 = ClipItem(kind: .text, text: "First", originDeviceID: "iphone-1", originDeviceName: "iPhone")
        let item2 = ClipItem(kind: .text, text: "Second", originDeviceID: "iphone-1", originDeviceName: "iPhone")
        _ = try await hostStore.upsert(item1)
        _ = try await hostStore.upsert(item2)

        // Extension deletes item1.
        try await extStore.delete(id: item1.id)
        #expect(try await hostStore.list().map(\.id) == [item2.id])

        // Host writes item3 -> must NOT resurrect item1!
        let item3 = ClipItem(kind: .text, text: "Third", originDeviceID: "iphone-1", originDeviceName: "iPhone")
        _ = try await hostStore.upsert(item3)
        let finalIDs = Set(try await hostStore.list().map(\.id))
        #expect(!finalIDs.contains(item1.id))
        #expect(finalIDs == [item2.id, item3.id])

        // Path traversal blocked by MediaFileStore.
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("Media"))
        #expect(mediaStore.validatedURL(for: "../clips-v1.json") == nil)
        #expect(mediaStore.validatedURL(for: "/etc/passwd") == nil)
        #expect(mediaStore.validatedURL(for: "valid-file.jpg") != nil)
    }

    @Test("SyncCoordinator silently drops envelopes from different rooms without triggering decryptionFailed")
    func foreignRoomEnvelopesAreSilentlyIgnored() async throws {
        let myCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let strangerCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()

        actor DiagCounter {
            var failures = 0
            func bump() { failures += 1 }
        }
        let diag = DiagCounter()

        let coordinator = SyncCoordinator(
            deviceID: "iphone-me",
            deviceName: "My iPhone",
            store: store,
            crypto: myCrypto
        )
        await coordinator.setOnDiagnosticEvent { event in
            if case .decryptionFailed = event {
                await diag.bump()
            }
        }

        let strangerItem = ClipItem(
            kind: .text,
            text: "Stranger cafe clipboard",
            originDeviceID: "mac-stranger",
            originDeviceName: "Stranger Mac"
        )
        let strangerEnvelope = try strangerCrypto.seal(item: strangerItem, senderDeviceID: "mac-stranger")
        await coordinator.handleIncoming(envelope: strangerEnvelope, via: .lan)

        #expect(try await store.list().isEmpty)
        #expect(await diag.failures == 0)
    }

    @Test("RelayTransport attaches X-ClipNest-Room-Auth header to WebSocket requests")
    func relayWebSocketRequestHeader() throws {
        let baseURL = URL(string: "https://clipnest-relay.fawen.workers.dev")!
        let wsURL = try RelayTransport.makeWebSocketURL(baseURL: baseURL, roomID: "0123456789abcdef", deviceID: "mac-1")
        let req = RelayTransport.makeWebSocketRequest(wsURL: wsURL, roomAuthToken: "deadbeef0123456789abcdef01234567")
        #expect(req.value(forHTTPHeaderField: "X-ClipNest-Room-Auth") == "deadbeef0123456789abcdef01234567")
    }

    @Test("Duplicate multi-channel media arrival preserves LAN file and upgrades Relay-first pointer")
    func duplicateMediaArrivalPreservesFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-dup-media-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = FileClipStore(fileURL: tempDir.appendingPathComponent("clips.json"))
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("Media", isDirectory: true))
        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "Mac",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )

        // Case 1: LAN delivers inline image first, then duplicate inline frame arrives with same UUID.
        let imageBytes = Data(repeating: 0xAB, count: 4096)
        let id1 = UUID()
        let item1 = ClipItem(
            id: id1,
            kind: .image,
            payloadData: imageBytes,
            mediaFileName: "photo.jpg",
            mediaMimeType: "image/jpeg",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        let env1 = try crypto.seal(item: item1, senderDeviceID: "iphone-1")
        await coordinator.handleIncoming(envelope: env1, via: .lan)
        await coordinator.handleIncoming(envelope: env1, via: .relay)

        let stored1 = try #require(try await store.list(limit: 10).first(where: { $0.id == id1 }))
        let url1 = await coordinator.ensureLocalMediaURL(for: stored1)
        #expect(url1 != nil)
        #expect(try Data(contentsOf: try #require(url1)) == imageBytes)

        // Case 2: Relay lightweight pointer arrives first (no payloadData), then LAN arrives with full payloadData.
        let imageBytes2 = Data(repeating: 0xCD, count: 4096)
        let id2 = UUID()
        let hash2 = ClipItem.computeHash(kind: .image, text: nil, payloadData: imageBytes2)
        let relayPointer = ClipItem(
            id: id2,
            kind: .image,
            payloadData: nil,
            mediaFileName: "photo2.jpg",
            mediaMimeType: "image/jpeg",
            mediaByteSize: imageBytes2.count,
            remoteBlobID: id2.uuidString.lowercased(),
            contentHash: hash2,
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        let lanFull = ClipItem(
            id: id2,
            kind: .image,
            payloadData: imageBytes2,
            mediaFileName: "photo2.jpg",
            mediaMimeType: "image/jpeg",
            mediaByteSize: imageBytes2.count,
            contentHash: hash2,
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        await coordinator.handleIncoming(envelope: try crypto.seal(item: relayPointer, senderDeviceID: "iphone-1"), via: .relay)
        await coordinator.handleIncoming(envelope: try crypto.seal(item: lanFull, senderDeviceID: "iphone-1"), via: .lan)

        let stored2 = try #require(try await store.list(limit: 10).first(where: { $0.id == id2 }))
        #expect(stored2.localMediaFileName != nil)
        let url2 = await coordinator.ensureLocalMediaURL(for: stored2)
        #expect(url2 != nil)
        #expect(try Data(contentsOf: try #require(url2)) == imageBytes2)
    }
}
