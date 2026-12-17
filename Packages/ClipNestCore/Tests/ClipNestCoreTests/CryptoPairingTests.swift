import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

@Suite("QR Pairing, Argon2id KDF v2, and Noise CNL3 Tests")
struct CryptoPairingTests {
    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 1. High-Entropy QR Pairing Codec (P0.4)

    @Test("QRPairingCodec round-trips minimal and full payloads with base64url master key")
    func qrPairingRoundTrip() throws {
        let rawKey = Data((0..<32).map { UInt8($0 * 7 &+ 3) })
        let minimal = QRPairingPayload(masterKey: rawKey)
        let minimalURI = try QRPairingCodec.encode(minimal)

        #expect(minimalURI.hasPrefix("clipnest-pair://v2?k="))
        let keyValue = String(minimalURI.dropFirst("clipnest-pair://v2?k=".count))
        #expect(keyValue.count == 43) // 32 bytes unpadded base64url == 43 chars
        #expect(!keyValue.contains("+") && !keyValue.contains("/") && !keyValue.contains("="))

        let decodedMinimal = try QRPairingCodec.decode(minimalURI)
        #expect(decodedMinimal.version == 2)
        #expect(decodedMinimal.masterKey == rawKey)
        #expect(decodedMinimal.relayURL == nil)
        #expect(decodedMinimal.deviceName == nil)

        // Full payload with relay URL + Unicode device name with special query characters
        let full = QRPairingPayload(
            masterKey: rawKey,
            relayURL: "wss://relay.clipnest.example:8443",
            deviceName: "Fawen's MacBook Pro & 剪存"
        )
        let fullURI = try QRPairingCodec.encode(full)
        #expect(fullURI.contains("&r="))
        #expect(fullURI.contains("&n="))

        let decodedFull = try QRPairingCodec.decode(fullURI)
        #expect(decodedFull.version == 2)
        #expect(decodedFull.masterKey == rawKey)
        #expect(decodedFull.relayURL == "wss://relay.clipnest.example:8443")
        #expect(decodedFull.deviceName == "Fawen's MacBook Pro & 剪存")

        // Loopback HTTP relay URL is allowed by RelayEndpoint.validate
        let loopbackPayload = QRPairingPayload(
            masterKey: rawKey,
            relayURL: "http://127.0.0.1:8787"
        )
        let decodedLoopback = try QRPairingCodec.decode(try QRPairingCodec.encode(loopbackPayload))
        #expect(decodedLoopback.relayURL == "http://127.0.0.1:8787")
    }

    @Test("QRPairingCodec strictly rejects malformed, oversized, and unsafe URIs")
    func qrPairingRejectsInvalidInputs() throws {
        let validKey = QRPairingCodec.base64URLEncode(Data(repeating: 0xAB, count: 32))
        let shortKey = QRPairingCodec.base64URLEncode(Data(repeating: 0xAB, count: 31))
        let longKey = QRPairingCodec.base64URLEncode(Data(repeating: 0xAB, count: 33))

        #expect(throws: QRPairingError.invalidURI) {
            _ = try QRPairingCodec.decode("   ")
        }
        #expect(throws: QRPairingError.invalidScheme("https")) {
            _ = try QRPairingCodec.decode("https://v2?k=\(validKey)")
        }
        #expect(throws: QRPairingError.unsupportedVersion("v1")) {
            _ = try QRPairingCodec.decode("clipnest-pair://v1?k=\(validKey)")
        }
        #expect(throws: QRPairingError.missingMasterKey) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?r=https%3A%2F%2Frelay.example.com")
        }
        #expect(throws: QRPairingError.invalidMasterKey) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(shortKey)")
        }
        #expect(throws: QRPairingError.invalidMasterKey) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(longKey)")
        }
        #expect(throws: QRPairingError.invalidMasterKey) {
            // Standard base64 characters ('+', '/', '=') are rejected
            let stdBase64 = Data(repeating: 0xFB, count: 32).base64EncodedString()
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(stdBase64)")
        }
        #expect(throws: QRPairingError.invalidRelayURL) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(validKey)&r=http%3A%2F%2Fevil.example.com")
        }
        #expect(throws: QRPairingError.invalidRelayURL) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(validKey)&r=https%3A%2F%2Fuser%3Apass%40relay.example.com")
        }
        #expect(throws: QRPairingError.duplicateParameter("k")) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(validKey)&k=\(validKey)")
        }
        #expect(throws: QRPairingError.unexpectedParameter("evil")) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(validKey)&evil=1")
        }
        #expect(throws: QRPairingError.invalidDeviceName) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(validKey)&n=bad%00name")
        }
        #expect(throws: QRPairingError.invalidURI) {
            _ = try QRPairingCodec.decode("clipnest-pair://v2/extra?k=\(validKey)")
        }
        #expect(throws: QRPairingError.uriTooLong(QRPairingCodec.maxURILength + 1)) {
            let padding = String(repeating: "a", count: QRPairingCodec.maxURILength + 1 - "clipnest-pair://v2?k=".count)
            _ = try QRPairingCodec.decode("clipnest-pair://v2?k=\(padding)")
        }
    }

    @Test("Secret exclusion blocks clipnest-pair://, clipnest-key:, and clipnest-kdf2: URIs")
    func secretExclusionCoversPairingAndKDF2() throws {
        let payload = QRPairingCodec.makeRandomPayload(relayURL: "wss://relay.example.com", deviceName: "iPhone")
        let uri = try QRPairingCodec.encode(payload)

        #expect(ClipItem.isExcludedSecretText(uri))
        #expect(E2EECrypto.isExcludedSecretText(uri))
        #expect(E2EECrypto.isExcludedSecretText("  CLIPNEST-PAIR://v2?k=abc  \n"))
        #expect(E2EECrypto.isExcludedSecretText("clipnest-key:dGVzdA=="))
        #expect(E2EECrypto.isExcludedSecretText("\tCLIPNEST-KDF2:AAAAAAAAAAAAAAAAAAAAAA"))

        // Embedded text or normal URLs are NOT excluded
        #expect(!E2EECrypto.isExcludedSecretText("Scan clipnest-pair://v2?k=abc in settings"))
        #expect(!E2EECrypto.isExcludedSecretText("https://example.com"))

        // End-to-end E2EECrypto export/import pairing URI
        let sender = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let receiver = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let exported = try sender.exportPairingURI(relayURL: "wss://relay.example.com", deviceName: "Mac")
        let imported = try receiver.importPairingURI(exported)
        #expect(imported.relayURL == "wss://relay.example.com")
        #expect(imported.deviceName == "Mac")
        #expect(try sender.deriveRoomID() == receiver.deriveRoomID())
    }

    #if canImport(CoreImage)
    @Test("CoreImage QR generator renders crisp scaled CGImage")
    func coreImageQRCodeGeneration() throws {
        let payload = QRPairingCodec.makeRandomPayload(relayURL: "wss://relay.example.com", deviceName: "Mac Studio")
        let image = try #require(try QRPairingCodec.generateQRCodeImage(for: payload, scale: 8))
        #expect(image.width > 100)
        #expect(image.height > 100)
        #expect(image.width == image.height)
    }
    #endif

    // MARK: - 2. Argon2id (RFC 9106) & Salted KDF v2 (P1.3)

    @Test("BLAKE2b matches RFC 7693 test vector")
    func blake2bRFC7693Vector() {
        let digest = Blake2b.hash(Data("abc".utf8), outputLength: 64)
        #expect(
            Self.hexEncode(digest)
                == "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923"
        )
    }

    @Test("Argon2id matches official RFC 9106 Section 5.3 test vector")
    func argon2idRFC9106Vector() throws {
        // RFC 9106 Section 5.3 (Argon2id):
        // Iterations: 3, Memory: 32 KiB, Parallelism: 4, Tag length: 32 bytes
        // Password: 32 bytes of 0x01
        // Salt: 16 bytes of 0x02
        // Secret: 8 bytes of 0x03
        // Associated data: 12 bytes of 0x04
        let tag = try Argon2id.deriveKey(
            password: Data(repeating: 0x01, count: 32),
            salt: Data(repeating: 0x02, count: 16),
            memoryKiB: 32,
            iterations: 3,
            parallelism: 4,
            keyLength: 32,
            secret: Data(repeating: 0x03, count: 8),
            associatedData: Data(repeating: 0x04, count: 12)
        )
        #expect(
            Self.hexEncode(tag)
                == "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659"
        )
    }

    @Test("E2EECrypto KDF v2 derives salted Argon2id keys and round-trips clipnest-kdf2 salt tokens")
    func saltedKDFv2AndTokenRoundTrip() throws {
        // Use fast memory parameter for unit test speed while also verifying default parameter constants
        #expect(E2EECrypto.argon2MemoryKiB == 65_536)
        #expect(E2EECrypto.argon2Iterations == 3)
        #expect(E2EECrypto.argon2Parallelism == 1)

        let (keyA, saltA) = try E2EECrypto.deriveMasterKeyV2(
            fromPassphrase: "correct-horse-battery-staple",
            salt: nil,
            memoryKiB: 256,
            iterations: 2,
            parallelism: 1
        )
        #expect(saltA.count == E2EECrypto.kdf2SaltByteCount)

        // Same passphrase + same salt => identical key
        let (keyARepeat, _) = try E2EECrypto.deriveMasterKeyV2(
            fromPassphrase: "  correct-horse-battery-staple \n",
            salt: saltA,
            memoryKiB: 256,
            iterations: 2,
            parallelism: 1
        )
        #expect(keyA.withUnsafeBytes { Data($0) } == keyARepeat.withUnsafeBytes { Data($0) })

        // Same passphrase + different random salt => different key
        let (keyB, saltB) = try E2EECrypto.deriveMasterKeyV2(
            fromPassphrase: "correct-horse-battery-staple",
            salt: nil,
            memoryKiB: 256,
            iterations: 2,
            parallelism: 1
        )
        #expect(saltA != saltB)
        #expect(keyA.withUnsafeBytes { Data($0) } != keyB.withUnsafeBytes { Data($0) })

        // Salt token encoding/decoding
        let token = try E2EECrypto.encodeKDF2SaltToken(saltA)
        #expect(token.hasPrefix("clipnest-kdf2:"))
        #expect(try E2EECrypto.decodeKDF2SaltToken(token) == saltA)
        #expect(try E2EECrypto.decodeKDF2SaltToken("  \(token.uppercased().prefix(14))\(token.dropFirst(14))  ") == saltA)

        // Invalid salts rejected
        #expect(throws: E2EEError.invalidSalt) {
            _ = try E2EECrypto.encodeKDF2SaltToken(Data(repeating: 1, count: 15))
        }
        #expect(throws: E2EEError.invalidSalt) {
            _ = try E2EECrypto.decodeKDF2SaltToken("clipnest-key:abc")
        }
        #expect(throws: E2EEError.invalidSalt) {
            _ = try E2EECrypto.deriveMasterKeyV2(fromPassphrase: "long-enough-passphrase", salt: Data(repeating: 0, count: 8))
        }

        // Two devices joining the same v2 room via passphrase + salt token
        let device1 = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let device2 = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let sharedSalt = try device1.applyPassphraseV2(
            "my-strong-v2-passphrase",
            memoryKiB: 256,
            iterations: 2,
            parallelism: 1
        )
        let decodedSalt = try E2EECrypto.decodeKDF2SaltToken(try E2EECrypto.encodeKDF2SaltToken(sharedSalt))
        _ = try device2.applyPassphraseV2(
            "my-strong-v2-passphrase",
            salt: decodedSalt,
            memoryKiB: 256,
            iterations: 2,
            parallelism: 1
        )
        #expect(try device1.deriveRoomID() == device2.deriveRoomID())
    }

    // MARK: - 3. Noise-Aligned CNL3 Handshake (P1.3)

    @Test("Noise_NNpsk0 completes 1-RTT handshake, transports framed records, and detects tampering")
    func noiseNNpsk0RoundTripAndTamper() throws {
        let psk = SymmetricKey(size: .bits256)
        var initiator = try NoiseHandshakeState(pattern: .nnpsk0, initiator: true, psk: psk)
        var responder = try NoiseHandshakeState(pattern: .nnpsk0, initiator: false, psk: psk)

        // Message 1: Initiator -> Responder
        let (msg1, initSess1) = try initiator.writeMessage(payload: Data("hello-cnl3".utf8))
        #expect(initSess1 == nil)
        let (payload1, respSess1) = try responder.readMessage(msg1)
        #expect(payload1 == Data("hello-cnl3".utf8))
        #expect(respSess1 == nil)

        // Message 2: Responder -> Initiator
        let (msg2, respSess2) = try responder.writeMessage(payload: Data("ack-cnl3".utf8))
        let responderSession = try #require(respSess2)
        let (payload2, initSess2) = try initiator.readMessage(msg2)
        let initiatorSession = try #require(initSess2)
        #expect(payload2 == Data("ack-cnl3".utf8))
        #expect(initiatorSession.handshakeHash == responderSession.handshakeHash)
        #expect(initiatorSession.remoteStaticPublicKey == nil)

        // Bidirectional framed records
        let frameC2S = try initiatorSession.sealFramedRecord(Data("clip-from-mac".utf8))
        let bodyC2S = Data(frameC2S.dropFirst(LANFrameCodec.headerByteCount))
        #expect(try responderSession.openRecordBody(bodyC2S) == Data("clip-from-mac".utf8))

        let frameS2C = try responderSession.sealFramedRecord(Data("clip-from-iphone".utf8))
        let bodyS2C = Data(frameS2C.dropFirst(LANFrameCodec.headerByteCount))
        #expect(try initiatorSession.openRecordBody(bodyS2C) == Data("clip-from-iphone".utf8))

        // Replay of already-decrypted record fails because nonce advanced
        #expect(throws: NoiseError.decryptionFailed) {
            _ = try responderSession.openRecordBody(bodyC2S)
        }

        // Tampered ciphertext fails AND does NOT advance receiver nonce (Noise spec §5.1)
        let validNext = try initiatorSession.encryptMessage(Data("after-tamper".utf8))
        var tampered = validNext
        tampered[0] ^= 0x01
        #expect(throws: NoiseError.decryptionFailed) {
            _ = try responderSession.decryptMessage(tampered)
        }
        #expect(try responderSession.decryptMessage(validNext) == Data("after-tamper".utf8))

        // Rekeying keeps both peers in sync
        try initiatorSession.rekeySend()
        try responderSession.rekeyRecv()
        let postRekey = try initiatorSession.encryptMessage(Data("post-rekey".utf8))
        #expect(try responderSession.decryptMessage(postRekey) == Data("post-rekey".utf8))
    }

    @Test("Noise_XXpsk3 authenticates static keys, rejects wrong PSK, and provides forward secrecy")
    func noiseXXpsk3MutualAuthWrongPSKAndForwardSecrecy() throws {
        let psk = SymmetricKey(size: .bits256)
        let wrongPSK = SymmetricKey(size: .bits256)
        let aliceStatic = Curve25519.KeyAgreement.PrivateKey()
        let bobStatic = Curve25519.KeyAgreement.PrivateKey()

        func runXXpsk3(pskA: SymmetricKey, pskB: SymmetricKey) throws -> (NoiseTransportSession, NoiseTransportSession) {
            var alice = try NoiseHandshakeState(pattern: .xxpsk3, initiator: true, psk: pskA, localStatic: aliceStatic)
            var bob = try NoiseHandshakeState(pattern: .xxpsk3, initiator: false, psk: pskB, localStatic: bobStatic)

            let (m1, _) = try alice.writeMessage(payload: Data("m1".utf8))
            let (p1, _) = try bob.readMessage(m1)
            #expect(p1 == Data("m1".utf8))

            let (m2, _) = try bob.writeMessage(payload: Data("m2".utf8))
            let (p2, _) = try alice.readMessage(m2)
            #expect(p2 == Data("m2".utf8))

            let (m3, aliceSessionOpt) = try alice.writeMessage(payload: Data("m3".utf8))
            let (p3, bobSessionOpt) = try bob.readMessage(m3)
            #expect(p3 == Data("m3".utf8))

            return (try #require(aliceSessionOpt), try #require(bobSessionOpt))
        }

        // Session 1 succeeds with mutual static key authentication
        let (alice1, bob1) = try runXXpsk3(pskA: psk, pskB: psk)
        #expect(alice1.handshakeHash == bob1.handshakeHash)
        #expect(alice1.remoteStaticPublicKey == bobStatic.publicKey.rawRepresentation)
        #expect(bob1.remoteStaticPublicKey == aliceStatic.publicKey.rawRepresentation)

        // Session 2 with identical PSK & static keys uses fresh ephemerals => forward secrecy
        let (alice2, bob2) = try runXXpsk3(pskA: psk, pskB: psk)
        #expect(alice2.handshakeHash == bob2.handshakeHash)
        #expect(alice1.handshakeHash != alice2.handshakeHash)

        let ct1 = try alice1.encryptMessage(Data("same-secret".utf8))
        let ct2 = try alice2.encryptMessage(Data("same-secret".utf8))
        #expect(ct1 != ct2)
        #expect(try bob1.decryptMessage(ct1) == Data("same-secret".utf8))
        #expect(try bob2.decryptMessage(ct2) == Data("same-secret".utf8))

        // Cross-session decryption fails
        #expect(throws: NoiseError.decryptionFailed) {
            _ = try bob1.decryptMessage(ct2)
        }

        // Wrong PSK fails in Message 3
        #expect(throws: NoiseError.decryptionFailed) {
            _ = try runXXpsk3(pskA: psk, pskB: wrongPSK)
        }
    }
}
