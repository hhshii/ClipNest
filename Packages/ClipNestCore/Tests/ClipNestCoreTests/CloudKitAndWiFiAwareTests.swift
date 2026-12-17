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
}
