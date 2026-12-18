import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

@Suite("CloudKit CKSyncEngine & WiFiAware Tests")
struct CloudKitAndWiFiAwareTests {
    @Test("CKSyncEngine state key and legacy change token are both cleared by clearStoredChangeToken")
    func clearStoredChangeTokenClearsBothStateAndLegacyKeys() throws {
        let suiteName = "com.clipnest.tests.cksyncengine.state.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let containerID = "iCloud.app.fawen.clipnest.unit"
        let stateKey = CloudKitTransport.syncEngineStateKey(for: containerID)
        let legacyKey = "clipnest.cloudkit.zone_token.v1.\(containerID).ClipNestSyncZone"

        defaults.set(Data([0xAA, 0xBB]), forKey: stateKey)
        defaults.set(Data([0xCC, 0xDD]), forKey: legacyKey)
        #expect(defaults.data(forKey: stateKey) != nil)
        #expect(defaults.data(forKey: legacyKey) != nil)

        CloudKitTransport.clearStoredChangeToken(containerIdentifier: containerID, defaults: defaults)
        #expect(defaults.data(forKey: stateKey) == nil)
        #expect(defaults.data(forKey: legacyKey) == nil)
        #expect(CloudKitTransport.loadStateSerialization(containerIdentifier: containerID, defaults: defaults) == nil)
    }

    @Test("CloudKitTransport encodes and decodes inline ciphertext records")
    func cloudKitInlineRecordRoundTrip() throws {
        let messageID = UUID()
        let sentAt = Date(timeIntervalSince1970: 1_760_000_000)
        let payload = Data("encrypted-clipboard-text-payload".utf8)
        let envelope = SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            messageID: messageID,
            roomID: "room-abc",
            senderDeviceID: "mac-01",
            sentAt: sentAt,
            ciphertext: payload
        )

        let built = try CloudKitTransport.makeRecord(for: envelope)
        #expect(built.tempAssetURL == nil)
        #expect(built.record.recordType == CloudKitTransport.recordType)
        #expect(built.record.recordID.recordName == messageID.uuidString)
        #expect(built.record.recordID.zoneID == CloudKitTransport.customZoneID)
        #expect(built.record["ciphertextAsset"] == nil)

        let decoded = try #require(CloudKitTransport.decodeEnvelope(from: built.record))
        #expect(decoded == envelope)
    }

    @Test("CloudKitTransport offloads large encrypted media payloads to CKAsset")
    func cloudKitLargeMediaAssetRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-asset-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largePayload = Data(repeating: 0x5A, count: CloudKitTransport.inlineCiphertextLimitBytes + 4096)
        let envelope = SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            messageID: UUID(),
            roomID: "room-media",
            senderDeviceID: "iphone-01",
            sentAt: Date(timeIntervalSince1970: 1_760_000_500),
            ciphertext: largePayload
        )

        let built = try CloudKitTransport.makeRecord(for: envelope, assetDirectory: tempDir)
        let assetURL = try #require(built.tempAssetURL)
        #expect(FileManager.default.fileExists(atPath: assetURL.path))
        #expect(built.record["ciphertextAsset"] is CKAsset)

        let decoded = try #require(CloudKitTransport.decodeEnvelope(from: built.record))
        #expect(decoded == envelope)
    }

    @Test("CloudKitTransport diagnostics and stopped-state errors remain source-compatible")
    func cloudKitTransportStoppedDiagnosticsAndErrors() async throws {
        let suiteName = "com.clipnest.tests.cksyncengine.diag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let transport = CloudKitTransport(
            containerIdentifier: "iCloud.app.fawen.clipnest.unit",
            cleanupPolicy: ICloudCleanupPolicy(mode: .byDays, maxDays: 14),
            changeTokenDefaults: defaults
        )

        let initialDiag = await transport.diagnostics()
        #expect(initialDiag.accountStatus == "未启动")
        #expect(initialDiag.kvsKeyCount == 0)
        #expect(initialDiag.cloudKitAvailable == false)
        #expect(initialDiag.cleanupPolicy == ICloudCleanupPolicy(mode: .byDays, maxDays: 14))

        let env = SyncEnvelope(
            roomID: "room-1",
            senderDeviceID: "dev-1",
            ciphertext: Data([0x01, 0x02, 0x03])
        )
        await #expect(throws: SyncTransportError.self) {
            try await transport.send(env)
        }
        await #expect(throws: SyncTransportError.self) {
            _ = try await transport.pullRecentWithReport(limit: 10)
        }

        let report = await transport.runCleanupNow()
        #expect(report.deletedKVSCount == 0)
        #expect(report.deletedCloudKitCount == 0)
    }

    @Test("WiFiAwareAvailability reports accurate platform status and default service name")
    func wifiAwareAvailabilityStatus() {
        #expect(WiFiAwareAvailability.defaultServiceName == AppGroupConfig.bonjourServiceType)
        let status = WiFiAwareAvailability.status()
        #expect(status.serviceName == "_clipnest._tcp")

        #if os(macOS)
        #expect(status.isSupportedOnPlatform == false)
        #expect(status.isHardwareSupported == false)
        #expect(status.isServiceDeclared == false)
        #expect(status.isReadyForUse == false)
        #expect(status.reason != nil)
        #expect(WiFiAwareAvailability.isSupported == false)
        #expect(WiFiAwareAvailability.isServiceDeclared() == false)
        #endif
    }

    @Test("WiFiAwareFraming performs CNL2 authenticated encrypted envelope round-trip and rejects wrong rooms")
    func wifiAwareFramingRoundTripAndRoomIsolation() throws {
        let psk = SymmetricKey(size: .bits256)
        let clientHello = try LANv2Protocol.makeClientHello(psk: psk)
        let serverResult = try LANv2Protocol.processClientHello(clientHello.wireMessage, psk: psk)
        let clientSession = try LANv2Protocol.finishClientHandshake(
            clientState: clientHello,
            serverHelloWire: serverResult.serverHelloWire,
            psk: psk
        )
        let serverSession = serverResult.session

        let envelope = SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            messageID: UUID(),
            roomID: "room-wifi-aware",
            senderDeviceID: "iphone-pro",
            sentAt: Date(timeIntervalSince1970: 1_760_100_000),
            ciphertext: Data("super-secret-clip".utf8)
        )

        let framed = try WiFiAwareFraming.encodeEnvelope(
            envelope,
            expectedRoomID: "ROOM-WIFI-AWARE",
            using: clientSession
        )
        let header = framed.prefix(LANFrameCodec.headerByteCount)
        let body = framed.dropFirst(LANFrameCodec.headerByteCount)
        let decodedLength = try WiFiAwareFraming.decodeFrameBodyLength(from: Data(header))
        #expect(decodedLength == body.count)

        let decoded = try WiFiAwareFraming.decodeEnvelope(
            fromEncryptedBody: Data(body),
            expectedRoomID: "room-wifi-aware",
            using: serverSession
        )
        #expect(decoded == envelope)

        // Wrong room on encode must be rejected
        let wrongRoomEnv = SyncEnvelope(
            roomID: "other-room",
            senderDeviceID: "iphone-pro",
            ciphertext: Data("payload".utf8)
        )
        #expect(throws: SyncTransportError.self) {
            _ = try WiFiAwareFraming.encodeEnvelope(
                wrongRoomEnv,
                expectedRoomID: "room-wifi-aware",
                using: clientSession
            )
        }

        // Wrong room on decode must be rejected
        let validFrame = try WiFiAwareFraming.encodeEnvelope(
            envelope,
            expectedRoomID: "room-wifi-aware",
            using: clientSession
        )
        let validBody = Data(validFrame.dropFirst(LANFrameCodec.headerByteCount))
        #expect(throws: LANv2Error.authenticationFailed) {
            _ = try WiFiAwareFraming.decodeEnvelope(
                fromEncryptedBody: validBody,
                expectedRoomID: "different-room",
                using: serverSession
            )
        }
    }

    @Test("isCloudKitRemoteNotification returns false for non-CloudKit dictionaries and handles payloads safely")
    func isCloudKitRemoteNotificationPayloadFiltering() {
        #expect(CloudKitTransport.isCloudKitRemoteNotification([:]) == false)
        #expect(CloudKitTransport.isCloudKitRemoteNotification(["aps": ["alert": "Hello"]]) == false)
        #expect(CloudKitTransport.isCloudKitRemoteNotification(["aps": ["content-available": 1]]) == false)
        #expect(CloudKitTransport.isCloudKitRemoteNotification(["foo": "bar", "count": 42]) == false)

        // Malformed "ck" payloads must be handled safely without throwing or crashing.
        _ = CloudKitTransport.isCloudKitRemoteNotification(["ck": "not-a-dictionary"])
        _ = CloudKitTransport.isCloudKitRemoteNotification(["ck": [:]])

        let ckZonePayload: [AnyHashable: Any] = [
            "ck": [
                "ce": 2,
                "cid": AppGroupConfig.iCloudContainerID,
                "nid": UUID().uuidString,
                "fet": [
                    "dbs": 2,
                    "zid": CloudKitTransport.customZoneID.zoneName,
                    "zoid": CKCurrentUserDefaultName,
                ],
            ],
        ]
        #expect(CloudKitTransport.isCloudKitRemoteNotification(ckZonePayload) == true)
    }

    @Test("pullRecent yields unseen KVS envelopes chronologically to incomingStream, deduplicates repeats, and drives handleRemoteNotification")
    func pullRecentYieldsKVSEnvelopesChronologicallyAndDeduplicates() async throws {
        let suiteName = "com.clipnest.tests.cksyncengine.kvs-pull.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        final class LockedEnvelopeStore: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [SyncEnvelope] = []

            func append(_ envelope: SyncEnvelope) {
                lock.lock()
                storage.append(envelope)
                lock.unlock()
            }

            func snapshot() -> [SyncEnvelope] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        actor ReceivedRecorder {
            private(set) var entries: [(item: ClipItem, channel: SyncChannelKind)] = []

            func record(_ item: ClipItem, channel: SyncChannelKind) {
                entries.append((item, channel))
            }

            func count() -> Int { entries.count }
        }

        let sharedKey = SymmetricKey(size: .bits256)
        let senderCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let receiverCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let kvsBox = LockedEnvelopeStore()
        let recorder = ReceivedRecorder()

        let transport = CloudKitTransport(
            containerIdentifier: "iCloud.app.fawen.clipnest.unit",
            cleanupPolicy: .disabled,
            changeTokenDefaults: defaults,
            kvsEnvelopeReader: { _ in kvsBox.snapshot() },
            kvsSynchronizer: { true },
            accountStatusProvider: { .noAccount },
            testSyncEngineConfigurator: { _ in },
            skipSettingsReconcileForTesting: true
        )

        // Stopped transport must ignore remote notifications cleanly.
        #expect(await transport.handleRemoteNotification() == false)

        let coordinator = SyncCoordinator(
            deviceID: "iphone-receiver",
            deviceName: "iPhone Receiver",
            store: InMemoryClipStore(),
            crypto: receiverCrypto,
            cloudKitTransport: transport,
            onRemoteItemReceived: { item, channel in
                await recorder.record(item, channel: channel)
            }
        )
        await coordinator.start()
        defer { Task { await coordinator.stop() } }

        let baseTime = Date(timeIntervalSince1970: 1_760_200_000)
        let olderItem = ClipItem(
            kind: .text,
            text: "First KVS clip",
            originDeviceID: "mac-sender",
            originDeviceName: "Mac Sender",
            createdAt: baseTime,
            updatedAt: baseTime
        )
        let newerItem = ClipItem(
            kind: .text,
            text: "Second KVS clip",
            originDeviceID: "mac-sender",
            originDeviceName: "Mac Sender",
            createdAt: baseTime.addingTimeInterval(60),
            updatedAt: baseTime.addingTimeInterval(60)
        )

        // Seal envelopes with explicit out-of-order sentAt timestamps in the backing KVS store.
        let sealedOlder = try senderCrypto.seal(item: olderItem, senderDeviceID: "mac-sender")
        let envOlder = SyncEnvelope(
            version: sealedOlder.version,
            messageID: sealedOlder.messageID,
            roomID: sealedOlder.roomID,
            senderDeviceID: sealedOlder.senderDeviceID,
            sentAt: baseTime,
            ciphertext: sealedOlder.ciphertext
        )
        let sealedNewer = try senderCrypto.seal(item: newerItem, senderDeviceID: "mac-sender")
        let envNewer = SyncEnvelope(
            version: sealedNewer.version,
            messageID: sealedNewer.messageID,
            roomID: sealedNewer.roomID,
            senderDeviceID: sealedNewer.senderDeviceID,
            sentAt: baseTime.addingTimeInterval(60),
            ciphertext: sealedNewer.ciphertext
        )

        // Insert newer first so chronological sorting is actively exercised.
        kvsBox.append(envNewer)
        kvsBox.append(envOlder)

        // Discard pullRecent() return value (matching silent background/polling callers).
        _ = try await transport.pullRecent(limit: 20, userInitiated: false)

        let deadline1 = ContinuousClock.now + .seconds(2)
        while await recorder.count() < 2, ContinuousClock.now < deadline1 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let firstDelivery = await recorder.entries
        #expect(firstDelivery.count == 2)
        #expect(firstDelivery.map(\.item.text) == ["First KVS clip", "Second KVS clip"])
        #expect(firstDelivery.allSatisfy { $0.channel == .cloudKit })

        // Repeated pull with the same KVS contents must deduplicate and yield zero new envelopes.
        let repeatReport = try await transport.pullRecentWithReport(limit: 20, userInitiated: false)
        #expect(repeatReport.kvsCount == 2)
        #expect(repeatReport.newKVSCount == 0)
        #expect(await transport.handleRemoteNotification() == false)
        #expect(await recorder.count() == 2)

        // A newly added KVS envelope should wake handleRemoteNotification() -> true and deliver once.
        let thirdItem = ClipItem(
            kind: .text,
            text: "Third KVS clip",
            originDeviceID: "mac-sender",
            originDeviceName: "Mac Sender",
            createdAt: baseTime.addingTimeInterval(120),
            updatedAt: baseTime.addingTimeInterval(120)
        )
        let sealedThird = try senderCrypto.seal(item: thirdItem, senderDeviceID: "mac-sender")
        let envThird = SyncEnvelope(
            version: sealedThird.version,
            messageID: sealedThird.messageID,
            roomID: sealedThird.roomID,
            senderDeviceID: sealedThird.senderDeviceID,
            sentAt: baseTime.addingTimeInterval(120),
            ciphertext: sealedThird.ciphertext
        )
        kvsBox.append(envThird)

        #expect(await transport.handleRemoteNotification() == true)

        let deadline2 = ContinuousClock.now + .seconds(2)
        while await recorder.count() < 3, ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let allDelivered = await recorder.entries
        #expect(allDelivered.map(\.item.text) == ["First KVS clip", "Second KVS clip", "Third KVS clip"])
        #expect(await transport.handleRemoteNotification() == false)
    }

    @Test("CloudKitTransport lazily configures syncEngine when CloudKit becomes available after start")
    func cloudKitTransportLazySyncEngineRecovery() async throws {
        let suiteName = "com.clipnest.tests.cksyncengine.lazy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        final class MockCloudState: @unchecked Sendable {
            private let lock = NSLock()
            private var status: CKAccountStatus = .temporarilyUnavailable
            private var configuredCount = 0

            func currentStatus() -> CKAccountStatus {
                lock.lock()
                defer { lock.unlock() }
                return status
            }

            func setStatus(_ newStatus: CKAccountStatus) {
                lock.lock()
                status = newStatus
                lock.unlock()
            }

            func markConfigured() {
                lock.lock()
                configuredCount += 1
                lock.unlock()
            }

            func getConfiguredCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return configuredCount
            }
        }

        let state = MockCloudState()
        let transport = CloudKitTransport(
            containerIdentifier: "iCloud.app.fawen.clipnest.unit",
            cleanupPolicy: .disabled,
            changeTokenDefaults: defaults,
            kvsEnvelopeReader: { _ in [] },
            kvsSynchronizer: { true },
            accountStatusProvider: { state.currentStatus() },
            testSyncEngineConfigurator: { _ in state.markConfigured() },
            skipSettingsReconcileForTesting: true
        )

        // Start succeeds via KVS even while CloudKit is transiently unavailable.
        try await transport.start()
        defer { Task { await transport.stop() } }

        #expect(await transport.diagnostics().cloudKitAvailable == false)
        #expect(state.getConfiguredCount() == 0)

        // CloudKit becomes available later; pulling recovers syncEngine lazily.
        state.setStatus(.available)
        _ = try await transport.pullRecentWithReport(limit: 10, userInitiated: true)
        #expect(await transport.diagnostics().cloudKitAvailable == true)
        #expect(state.getConfiguredCount() == 1)

        // Subsequent pulls must not reconfigure an already-configured syncEngine.
        _ = try await transport.pullRecentWithReport(limit: 10, userInitiated: true)
        #expect(state.getConfiguredCount() == 1)
    }

    @Test("SyncCoordinator sends > 280 KiB images to CloudKit transport and rejects > 10 MiB images")
    func syncCoordinatorCloudKitImageSizeCap() async throws {
        actor RecordingCloudTransport: SyncTransport {
            nonisolated let channel: SyncChannelKind = .cloudKit
            private(set) var sentEnvelopes: [SyncEnvelope] = []
            private var stream: AsyncStream<SyncEnvelope>?
            private var continuation: AsyncStream<SyncEnvelope>.Continuation?

            func isAvailable() async -> Bool { true }
            func start() async throws { ensureStream() }
            func stop() async { continuation?.finish() }
            func send(_ envelope: SyncEnvelope) async throws {
                sentEnvelopes.append(envelope)
            }
            func incomingStream() async -> AsyncStream<SyncEnvelope> {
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
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-ck-img-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sharedKey = SymmetricKey(size: .bits256)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let mockCloud = RecordingCloudTransport()
        let coordinator = SyncCoordinator(
            deviceID: "mac-img-test",
            deviceName: "Mac",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: tempDir),
            crypto: crypto,
            cloudKitTransport: mockCloud
        )
        await coordinator.start()
        defer { Task { await coordinator.stop() } }

        // 512 KiB (> previous 280 KiB limit, <= 10 MiB CKAsset limit) must reach CloudKit transport.
        let mediumImage = Data(repeating: 0x3C, count: 512 * 1024)
        let acceptedReport = try await coordinator.captureLocalImage(
            mediumImage,
            fileName: "medium.jpg",
            mimeType: "image/jpeg"
        )
        #expect(acceptedReport.archivedToCloudKit == true)
        #expect(acceptedReport.cloudError == nil)

        let sentAfterMedium = await mockCloud.sentEnvelopes
        #expect(sentAfterMedium.count == 1)
        let opened = try crypto.open(envelope: sentAfterMedium[0])
        #expect(opened.payloadData == mediumImage)

        // > 10 MiB must be rejected from iCloud with the updated 10MB message.
        let oversizedImage = Data(repeating: 0x7E, count: SyncCoordinator.maxCloudKitImageBytes + 1)
        let rejectedReport = try await coordinator.captureLocalImage(
            oversizedImage,
            fileName: "huge.jpg",
            mimeType: "image/jpeg"
        )
        #expect(rejectedReport.archivedToCloudKit == false)
        #expect(rejectedReport.cloudError == "图片超 10MB 暂不走 iCloud")
        #expect(await mockCloud.sentEnvelopes.count == 1)
    }
}
