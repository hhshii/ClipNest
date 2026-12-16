import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

private struct ProtocolTestVectors: Decodable {
    struct KDF: Decodable {
        let passphrase: String
        let pbkdf2Salt: String
        let pbkdf2Iterations: UInt32
        let masterKeyHex: String
        let masterKeyBase64: String
        let encKeyHex: String
        let blobKeyHex: String
        let roomAuthToken: String
        let roomID: String
        let roomFingerprint: String
        let lanRoomTag: String
        let lanPSKHex: String
    }

    struct EnvelopeVector: Decodable {
        let version: Int
        let messageID: String
        let roomID: String
        let senderDeviceID: String
        let sentAt: String
        let nonceHex: String
        let ciphertextBase64: String
        let canonicalJSON: String
        let lanFrameBase64: String
    }

    struct TextClipItemVector: Decodable {
        let id: String
        let kind: String
        let text: String
        let originDeviceID: String
        let originDeviceName: String
        let isPinned: Bool
        let tags: [String]
        let createdAt: String
        let updatedAt: String
        let contentHash: String
        let canonicalJSON: String
        let envelope: EnvelopeVector
    }

    struct MediaBlobVector: Decodable {
        let itemID: String
        let kind: String
        let mediaFileName: String
        let mediaMimeType: String
        let blobID: String
        let plaintextBase64: String
        let contentHash: String
        let aadUTF8: String
        let nonceHex: String
        let ciphertextBase64: String
    }

    struct SecretExclusionVector: Decodable {
        let excluded: [String]
        let allowed: [String]
    }

    let version: Int
    let kdf: KDF
    let textClipItem: TextClipItemVector
    let mediaBlob: MediaBlobVector
    let secretExclusion: SecretExclusionVector
}

@Suite("Protocol Test Vector Verification")
struct ProtocolVectorTests {
    private static func loadVectors() throws -> ProtocolTestVectors {
        let testFileURL = URL(fileURLWithPath: #filePath)
        // <repo>/Packages/ClipNestCore/Tests/ClipNestCoreTests/ProtocolVectorTests.swift -> 5 parents up = <repo>
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let vectorsURL = repoRoot.appendingPathComponent("docs/test-vectors.json")
        let data = try Data(contentsOf: vectorsURL)
        return try JSONDecoder().decode(ProtocolTestVectors.self, from: data)
    }

    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func hexDecode(_ hex: String) throws -> Data {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else {
            throw CocoaError(.formatting)
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        for index in stride(from: 0, to: chars.count, by: 2) {
            let pair = String(chars[index...index + 1])
            guard let byte = UInt8(pair, radix: 16) else {
                throw CocoaError(.formatting)
            }
            bytes.append(byte)
        }
        return Data(bytes)
    }

    @Test("Swift ClipNestCore matches every field in docs/test-vectors.json")
    func matchesProtocolTestVectorsByteForByte() throws {
        let vectors = try Self.loadVectors()
        #expect(vectors.version == 1)

        // 1. PBKDF2-HMAC-SHA256 master key derivation
        #expect(vectors.kdf.pbkdf2Iterations == E2EECrypto.passphrasePBKDF2Iterations)
        let masterKeyData = try E2EECrypto.deriveMasterKeyData(
            fromPassphrase: vectors.kdf.passphrase,
            iterations: vectors.kdf.pbkdf2Iterations
        )
        #expect(Self.hexEncode(masterKeyData) == vectors.kdf.masterKeyHex)
        #expect(masterKeyData.base64EncodedString() == vectors.kdf.masterKeyBase64)

        let keyProvider = try InMemoryKeyProvider(rawData: masterKeyData)
        let crypto = E2EECrypto(keyProvider: keyProvider)
        #expect(try crypto.exportMasterKeyBase64() == vectors.kdf.masterKeyBase64)

        // 2. HKDF-SHA256 derived keys and room credentials
        let creds = try crypto.transportCredentials()
        #expect(creds.roomAuthToken == vectors.kdf.roomAuthToken)
        #expect(creds.roomID == vectors.kdf.roomID)
        #expect(crypto.roomFingerprint() == vectors.kdf.roomFingerprint)
        #expect(creds.lan.roomTag == vectors.kdf.lanRoomTag)
        #expect(crypto.lanRoomTag() == vectors.kdf.lanRoomTag)

        let lanPSKData = creds.lan.preSharedKey.withUnsafeBytes { Data($0) }
        #expect(Self.hexEncode(lanPSKData) == vectors.kdf.lanPSKHex)

        let masterKey = SymmetricKey(data: masterKeyData)
        let encKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.e2ee.salt.v1".utf8),
            info: Data("clipnest.aesgcm.v1".utf8),
            outputByteCount: 32
        )
        let encKeyData = encKey.withUnsafeBytes { Data($0) }
        #expect(Self.hexEncode(encKeyData) == vectors.kdf.encKeyHex)

        let blobKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.blob.salt.v1".utf8),
            info: Data("clipnest.blob.aes256gcm".utf8),
            outputByteCount: 32
        )
        let blobKeyData = blobKey.withUnsafeBytes { Data($0) }
        #expect(Self.hexEncode(blobKeyData) == vectors.kdf.blobKeyHex)

        // 3. Text ClipItem hash, canonical ISO-8601 JSON, deterministic AES-256-GCM envelope & LAN frame
        let isoFormatter = ISO8601DateFormatter()
        let itemID = try #require(UUID(uuidString: vectors.textClipItem.id))
        let itemKind = try #require(ClipContentKind(rawValue: vectors.textClipItem.kind))
        let createdAt = try #require(isoFormatter.date(from: vectors.textClipItem.createdAt))
        let updatedAt = try #require(isoFormatter.date(from: vectors.textClipItem.updatedAt))

        let computedTextHash = ClipItem.computeHash(kind: itemKind, text: vectors.textClipItem.text, payloadData: nil)
        #expect(computedTextHash == vectors.textClipItem.contentHash)

        let item = ClipItem(
            id: itemID,
            kind: itemKind,
            text: vectors.textClipItem.text,
            originDeviceID: vectors.textClipItem.originDeviceID,
            originDeviceName: vectors.textClipItem.originDeviceName,
            isPinned: vectors.textClipItem.isPinned,
            tags: vectors.textClipItem.tags,
            createdAt: createdAt,
            updatedAt: updatedAt
        )

        let canonicalEncoder = JSONEncoder()
        canonicalEncoder.dateEncodingStrategy = .iso8601
        canonicalEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encodedItemData = try canonicalEncoder.encode(item)
        #expect(String(data: encodedItemData, encoding: .utf8) == vectors.textClipItem.canonicalJSON)

        let envNonce = try AES.GCM.Nonce(data: Self.hexDecode(vectors.textClipItem.envelope.nonceHex))
        let sealedEnvelopeBox = try AES.GCM.seal(encodedItemData, using: encKey, nonce: envNonce)
        let sealedCombined = try #require(sealedEnvelopeBox.combined)
        #expect(sealedCombined.base64EncodedString() == vectors.textClipItem.envelope.ciphertextBase64)

        let envelopeDecoder = JSONDecoder()
        envelopeDecoder.dateDecodingStrategy = .iso8601
        let vectorEnvelope = try envelopeDecoder.decode(
            SyncEnvelope.self,
            from: Data(vectors.textClipItem.envelope.canonicalJSON.utf8)
        )
        #expect(vectorEnvelope.version == vectors.textClipItem.envelope.version)
        #expect(vectorEnvelope.messageID == UUID(uuidString: vectors.textClipItem.envelope.messageID))
        #expect(vectorEnvelope.roomID == vectors.textClipItem.envelope.roomID)
        #expect(vectorEnvelope.senderDeviceID == vectors.textClipItem.envelope.senderDeviceID)
        #expect(vectorEnvelope.sentAt == isoFormatter.date(from: vectors.textClipItem.envelope.sentAt))
        #expect(vectorEnvelope.ciphertext == sealedCombined)

        // Open vector envelope via E2EECrypto.open(envelope:)
        let openedItem = try crypto.open(envelope: vectorEnvelope)
        #expect(openedItem == item)

        // Verify LANFrameCodec 4-byte big-endian length-prefixed frame
        let expectedLANFrame = try #require(Data(base64Encoded: vectors.textClipItem.envelope.lanFrameBase64))
        let encodedCanonicalEnvelope = try canonicalEncoder.encode(vectorEnvelope)
        #expect(String(data: encodedCanonicalEnvelope, encoding: .utf8) == vectors.textClipItem.envelope.canonicalJSON)
        let framedPayload = try LANFrameCodec.encodePayload(encodedCanonicalEnvelope)
        #expect(framedPayload == expectedLANFrame)
        let decodedFromFrame = try LANFrameCodec.decodeFrame(expectedLANFrame)
        #expect(decodedFromFrame == vectorEnvelope)

        // 4. Media blob hash, AAD, deterministic AES-256-GCM sealing & E2EECrypto.openBlob
        let blobKind = try #require(ClipContentKind(rawValue: vectors.mediaBlob.kind))
        let blobPlaintext = try #require(Data(base64Encoded: vectors.mediaBlob.plaintextBase64))
        let computedBlobHash = ClipItem.computeHash(kind: blobKind, text: nil, payloadData: blobPlaintext)
        #expect(computedBlobHash == vectors.mediaBlob.contentHash)

        let aad = E2EECrypto.blobAAD(roomID: vectors.kdf.roomID, blobID: vectors.mediaBlob.blobID)
        #expect(String(data: aad, encoding: .utf8) == vectors.mediaBlob.aadUTF8)

        let blobNonce = try AES.GCM.Nonce(data: Self.hexDecode(vectors.mediaBlob.nonceHex))
        let sealedBlobBox = try AES.GCM.seal(blobPlaintext, using: blobKey, nonce: blobNonce, authenticating: aad)
        let sealedBlobCombined = try #require(sealedBlobBox.combined)
        #expect(sealedBlobCombined.base64EncodedString() == vectors.mediaBlob.ciphertextBase64)

        let openedBlob = try crypto.openBlob(sealedBlobCombined, authenticating: aad)
        #expect(openedBlob == blobPlaintext)

        // Wrong AAD must fail decryption
        let wrongAAD = E2EECrypto.blobAAD(roomID: vectors.kdf.roomID, blobID: "00000000-0000-0000-0000-000000000000")
        #expect(throws: E2EEError.decryptionFailed) {
            _ = try crypto.openBlob(sealedBlobCombined, authenticating: wrongAAD)
        }

        // 5. Secret exclusion rules
        for excludedText in vectors.secretExclusion.excluded {
            #expect(ClipItem.isExcludedSecretText(excludedText))
        }
        for allowedText in vectors.secretExclusion.allowed {
            #expect(!ClipItem.isExcludedSecretText(allowedText))
        }
    }
}
