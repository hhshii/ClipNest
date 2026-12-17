import CryptoKit
import Foundation

public enum NoiseError: Error, Equatable, Sendable {
    case invalidPSKLength
    case missingStaticKey
    case invalidPublicKey
    case invalidRoleTurn
    case handshakeAlreadyComplete
    case handshakeIncomplete
    case messageTooShort
    case messageTooLarge(Int)
    case decryptionFailed
    case nonceExhausted
    case noCipherKey
}

/// Supported Noise Protocol Framework (Revision 34) handshake patterns for ClipNest `CNL3`.
public enum NoisePattern: String, Equatable, Hashable, Sendable {
    /// 1-RTT ephemeral-only PSK handshake: `-> psk, e` / `<- e, ee`.
    case nnpsk0 = "Noise_NNpsk0_25519_ChaChaPoly_SHA256"
    /// 1.5-RTT mutually authenticated static+ephemeral PSK handshake: `-> e` / `<- e, ee, s, es` / `-> s, se, psk`.
    case xxpsk3 = "Noise_XXpsk3_25519_ChaChaPoly_SHA256"

    public var protocolName: String { rawValue }

    var messagePatterns: [[NoiseToken]] {
        switch self {
        case .nnpsk0:
            return [
                [.psk, .e],
                [.e, .ee],
            ]
        case .xxpsk3:
            return [
                [.e],
                [.e, .ee, .s, .es],
                [.s, .se, .psk],
            ]
        }
    }
}

enum NoiseToken: Sendable {
    case e, s, ee, es, se, ss, psk
}

/// Noise Protocol Framework `CipherState` over `ChaChaPoly` with strictly monotonic 64-bit nonces.
public struct NoiseCipherState: Sendable {
    public static let tagByteCount = 16
    public static let maxNonce: UInt64 = UInt64.max

    private var key: SymmetricKey?
    private var nonce: UInt64 = 0

    public init(key: SymmetricKey? = nil) {
        self.key = key
        self.nonce = 0
    }

    public var hasKey: Bool { key != nil }
    public var currentNonce: UInt64 { nonce }

    public mutating func initializeKey(_ newKey: SymmetricKey?) {
        key = newKey
        nonce = 0
    }

    /// `EncryptWithAd(ad, plaintext)` per Noise spec §5.1.
    public mutating func encryptWithAd(_ ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < Self.maxNonce else { throw NoiseError.nonceExhausted }
        let n = nonce
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: key,
            nonce: Self.makeNonce(n),
            authenticating: ad
        )
        nonce += 1
        var out = Data(capacity: sealed.ciphertext.count + Self.tagByteCount)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// `DecryptWithAd(ad, ciphertext)` per Noise spec §5.1.
    /// Does NOT increment `nonce` if authentication fails.
    public mutating func decryptWithAd(_ ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < Self.maxNonce else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= Self.tagByteCount else { throw NoiseError.decryptionFailed }
        let ctLen = ciphertext.count - Self.tagByteCount
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: Self.makeNonce(nonce),
                ciphertext: ciphertext.prefix(ctLen),
                tag: ciphertext.suffix(Self.tagByteCount)
            )
            let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return plaintext
        } catch {
            throw NoiseError.decryptionFailed
        }
    }

    /// `Rekey()` per Noise spec §4.2: `ENCRYPT(k, 2^64 - 1, zerolen, zeros32)[0..<32]`.
    public mutating func rekey() throws {
        guard let key else { throw NoiseError.noCipherKey }
        let zeros = Data(repeating: 0, count: 32)
        let sealed = try ChaChaPoly.seal(
            zeros,
            using: key,
            nonce: Self.makeNonce(Self.maxNonce),
            authenticating: Data()
        )
        self.key = SymmetricKey(data: sealed.ciphertext.prefix(32))
    }

    /// Noise `ChaChaPoly` 12-byte nonce: 4 zero bytes followed by 64-bit little-endian `n`.
    private static func makeNonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        bytes.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            dst[0] = 0; dst[1] = 0; dst[2] = 0; dst[3] = 0
            var le = n.littleEndian
            withUnsafeBytes(of: &le) { src in
                for i in 0..<8 { dst[4 + i] = src[i] }
            }
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

/// Noise Protocol Framework `SymmetricState` with chaining key `ck` and rolling transcript hash `h`.
public struct NoiseSymmetricState: Sendable {
    public private(set) var cipherState: NoiseCipherState
    public private(set) var chainingKey: Data
    public private(set) var handshakeHash: Data

    public init(protocolName: String) {
        let nameBytes = Data(protocolName.utf8)
        let initialH: Data
        if nameBytes.count <= 32 {
            var padded = nameBytes
            padded.append(Data(repeating: 0, count: 32 - nameBytes.count))
            initialH = padded
        } else {
            initialH = Data(SHA256.hash(data: nameBytes))
        }
        self.handshakeHash = initialH
        self.chainingKey = initialH
        self.cipherState = NoiseCipherState(key: nil)
    }

    /// `MixKey(input_key_material)` per Noise spec §5.2.
    public mutating func mixKey(_ inputKeyMaterial: Data) {
        let (ck, tempK) = Self.hkdf2(chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial)
        chainingKey = ck
        cipherState.initializeKey(SymmetricKey(data: tempK))
    }

    /// `MixHash(data)` per Noise spec §5.2.
    public mutating func mixHash(_ data: Data) {
        var hasher = SHA256()
        hasher.update(data: handshakeHash)
        hasher.update(data: data)
        handshakeHash = Data(hasher.finalize())
    }

    /// `MixKeyAndHash(input_key_material)` per Noise spec §5.2 (used for PSK tokens).
    public mutating func mixKeyAndHash(_ inputKeyMaterial: Data) {
        let (ck, tempH, tempK) = Self.hkdf3(chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial)
        chainingKey = ck
        mixHash(tempH)
        cipherState.initializeKey(SymmetricKey(data: tempK))
    }

    /// `EncryptAndHash(plaintext)` per Noise spec §5.2.
    public mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipherState.encryptWithAd(handshakeHash, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    /// `DecryptAndHash(ciphertext)` per Noise spec §5.2.
    public mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipherState.decryptWithAd(handshakeHash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    /// `Split()` per Noise spec §5.2 returning `(c1: initiator->responder, c2: responder->initiator)`.
    public func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = Self.hkdf2(chainingKey: chainingKey, inputKeyMaterial: Data())
        return (
            NoiseCipherState(key: SymmetricKey(data: k1)),
            NoiseCipherState(key: SymmetricKey(data: k2))
        )
    }

    // MARK: - Noise HKDF (SHA-256, Noise spec §4.3)

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private static func hkdf2(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = hmacSHA256(key: chainingKey, data: inputKeyMaterial)
        let output1 = hmacSHA256(key: tempKey, data: Data([0x01]))
        var input2 = output1
        input2.append(0x02)
        let output2 = hmacSHA256(key: tempKey, data: input2)
        return (output1, output2)
    }

    private static func hkdf3(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data, Data) {
        let tempKey = hmacSHA256(key: chainingKey, data: inputKeyMaterial)
        let output1 = hmacSHA256(key: tempKey, data: Data([0x01]))
        var input2 = output1
        input2.append(0x02)
        let output2 = hmacSHA256(key: tempKey, data: input2)
        var input3 = output2
        input3.append(0x03)
        let output3 = hmacSHA256(key: tempKey, data: input3)
        return (output1, output2, output3)
    }
}

/// Completed Noise transport session (`CNL3`) with thread-safe directional `CipherState`s.
public final class NoiseTransportSession: @unchecked Sendable {
    public static let magic: [UInt8] = [0x43, 0x4E, 0x4C, 0x33] // "CNL3"
    public static let maxCiphertextFrameSize = LANFrameCodec.maxFrameSize + NoiseCipherState.tagByteCount

    private let sendLock = NSLock()
    private let recvLock = NSLock()
    private var sendCipher: NoiseCipherState
    private var recvCipher: NoiseCipherState

    public let pattern: NoisePattern
    public let isInitiator: Bool
    public let handshakeHash: Data
    public let remoteStaticPublicKey: Data?

    init(
        pattern: NoisePattern,
        isInitiator: Bool,
        sendCipher: NoiseCipherState,
        recvCipher: NoiseCipherState,
        handshakeHash: Data,
        remoteStaticPublicKey: Data?
    ) {
        self.pattern = pattern
        self.isInitiator = isInitiator
        self.sendCipher = sendCipher
        self.recvCipher = recvCipher
        self.handshakeHash = handshakeHash
        self.remoteStaticPublicKey = remoteStaticPublicKey
    }

    public func encryptMessage(_ plaintext: Data, associatedData: Data = Data()) throws -> Data {
        try sendLock.withLock {
            try sendCipher.encryptWithAd(associatedData, plaintext: plaintext)
        }
    }

    public func decryptMessage(_ ciphertext: Data, associatedData: Data = Data()) throws -> Data {
        try recvLock.withLock {
            try recvCipher.decryptWithAd(associatedData, ciphertext: ciphertext)
        }
    }

    /// Seals a `CNL3` length-prefixed encrypted transport frame (`4-byte big-endian len || ciphertext || 16-byte tag`).
    public func sealFramedRecord(_ plaintext: Data) throws -> Data {
        guard !plaintext.isEmpty, plaintext.count <= LANFrameCodec.maxFrameSize else {
            throw NoiseError.messageTooLarge(plaintext.count)
        }
        let body = try encryptMessage(plaintext)
        var frame = Data(capacity: LANFrameCodec.headerByteCount + body.count)
        var lenBE = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    /// Opens a `CNL3` encrypted transport record body (`ciphertext || 16-byte tag`).
    public func openRecordBody(_ body: Data) throws -> Data {
        guard body.count > NoiseCipherState.tagByteCount, body.count <= Self.maxCiphertextFrameSize else {
            throw NoiseError.messageTooLarge(body.count)
        }
        return try decryptMessage(body)
    }

    public func rekeySend() throws {
        try sendLock.withLock { try sendCipher.rekey() }
    }

    public func rekeyRecv() throws {
        try recvLock.withLock { try recvCipher.rekey() }
    }
}

/// Noise Protocol Framework `HandshakeState` for `Noise_NNpsk0` and `Noise_XXpsk3` (`CNL3`).
public struct NoiseHandshakeState: Sendable {
    public static let dhPublicKeyLength = 32
    public static let pskLength = 32

    public let pattern: NoisePattern
    public let isInitiator: Bool

    private var symmetricState: NoiseSymmetricState
    private let localStatic: Curve25519.KeyAgreement.PrivateKey?
    private var localEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private let presetEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var remoteStatic: Curve25519.KeyAgreement.PublicKey?
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private let psk: Data
    private var messageIndex: Int = 0
    private let messagePatterns: [[NoiseToken]]

    public init(
        pattern: NoisePattern,
        initiator: Bool,
        psk: SymmetricKey,
        localStatic: Curve25519.KeyAgreement.PrivateKey? = nil,
        prologue: Data = Data("CNL3".utf8),
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey? = nil
    ) throws {
        let pskData = psk.withUnsafeBytes { Data($0) }
        guard pskData.count == Self.pskLength else {
            throw NoiseError.invalidPSKLength
        }
        if pattern == .xxpsk3, localStatic == nil {
            throw NoiseError.missingStaticKey
        }

        self.pattern = pattern
        self.isInitiator = initiator
        self.psk = pskData
        self.localStatic = localStatic
        self.presetEphemeral = ephemeralKey
        self.messagePatterns = pattern.messagePatterns

        var symmetric = NoiseSymmetricState(protocolName: pattern.protocolName)
        symmetric.mixHash(prologue)
        self.symmetricState = symmetric
    }

    public var isComplete: Bool {
        messageIndex >= messagePatterns.count
    }

    /// True if it is this peer's turn to call `writeMessage`.
    public var isMyTurnToWrite: Bool {
        guard !isComplete else { return false }
        let initiatorTurn = (messageIndex % 2 == 0)
        return isInitiator == initiatorTurn
    }

    /// Produces the next handshake message. Returns `(message, session)` where `session` is non-nil on the final handshake message.
    public mutating func writeMessage(payload: Data = Data()) throws -> (message: Data, session: NoiseTransportSession?) {
        guard !isComplete else { throw NoiseError.handshakeAlreadyComplete }
        guard isMyTurnToWrite else { throw NoiseError.invalidRoleTurn }

        var message = Data()
        let tokens = messagePatterns[messageIndex]

        for token in tokens {
            switch token {
            case .e:
                let ephemeral = presetEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
                localEphemeral = ephemeral
                let pub = ephemeral.publicKey.rawRepresentation
                message.append(pub)
                symmetricState.mixHash(pub)
                // Noise spec §9.2: in PSK handshakes, every `e` token also calls MixKey(e.public_key).
                symmetricState.mixKey(pub)

            case .s:
                guard let localStatic else { throw NoiseError.missingStaticKey }
                let encryptedStatic = try symmetricState.encryptAndHash(localStatic.publicKey.rawRepresentation)
                message.append(encryptedStatic)

            case .ee:
                guard let e = localEphemeral, let re = remoteEphemeral else {
                    throw NoiseError.invalidRoleTurn
                }
                symmetricState.mixKey(try dh(e, re))

            case .es:
                if isInitiator {
                    guard let e = localEphemeral, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(e, rs))
                } else {
                    guard let s = localStatic, let re = remoteEphemeral else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(s, re))
                }

            case .se:
                if isInitiator {
                    guard let s = localStatic, let re = remoteEphemeral else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(s, re))
                } else {
                    guard let e = localEphemeral, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(e, rs))
                }

            case .ss:
                guard let s = localStatic, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                symmetricState.mixKey(try dh(s, rs))

            case .psk:
                symmetricState.mixKeyAndHash(psk)
            }
        }

        let encryptedPayload = try symmetricState.encryptAndHash(payload)
        message.append(encryptedPayload)
        messageIndex += 1

        let session = isComplete ? makeTransportSession() : nil
        return (message, session)
    }

    /// Consumes the next handshake message. Returns `(payload, session)` where `session` is non-nil on the final handshake message.
    public mutating func readMessage(_ message: Data) throws -> (payload: Data, session: NoiseTransportSession?) {
        guard !isComplete else { throw NoiseError.handshakeAlreadyComplete }
        guard !isMyTurnToWrite else { throw NoiseError.invalidRoleTurn }

        var cursor = message.startIndex
        let tokens = messagePatterns[messageIndex]

        for token in tokens {
            switch token {
            case .e:
                guard message.distance(from: cursor, to: message.endIndex) >= Self.dhPublicKeyLength else {
                    throw NoiseError.messageTooShort
                }
                let next = message.index(cursor, offsetBy: Self.dhPublicKeyLength)
                let pubBytes = Data(message[cursor..<next])
                cursor = next
                guard let pubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubBytes) else {
                    throw NoiseError.invalidPublicKey
                }
                remoteEphemeral = pubKey
                symmetricState.mixHash(pubBytes)
                // Noise spec §9.2: in PSK handshakes, every `e` token also calls MixKey(e.public_key).
                symmetricState.mixKey(pubBytes)

            case .s:
                let chunkLen = Self.dhPublicKeyLength + (symmetricState.cipherState.hasKey ? NoiseCipherState.tagByteCount : 0)
                guard message.distance(from: cursor, to: message.endIndex) >= chunkLen else {
                    throw NoiseError.messageTooShort
                }
                let next = message.index(cursor, offsetBy: chunkLen)
                let encryptedStatic = Data(message[cursor..<next])
                cursor = next
                let staticBytes = try symmetricState.decryptAndHash(encryptedStatic)
                guard staticBytes.count == Self.dhPublicKeyLength,
                      let pubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: staticBytes) else {
                    throw NoiseError.invalidPublicKey
                }
                remoteStatic = pubKey

            case .ee:
                guard let e = localEphemeral, let re = remoteEphemeral else {
                    throw NoiseError.invalidRoleTurn
                }
                symmetricState.mixKey(try dh(e, re))

            case .es:
                if isInitiator {
                    guard let e = localEphemeral, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(e, rs))
                } else {
                    guard let s = localStatic, let re = remoteEphemeral else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(s, re))
                }

            case .se:
                if isInitiator {
                    guard let s = localStatic, let re = remoteEphemeral else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(s, re))
                } else {
                    guard let e = localEphemeral, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                    symmetricState.mixKey(try dh(e, rs))
                }

            case .ss:
                guard let s = localStatic, let rs = remoteStatic else { throw NoiseError.invalidRoleTurn }
                symmetricState.mixKey(try dh(s, rs))

            case .psk:
                symmetricState.mixKeyAndHash(psk)
            }
        }

        let remaining = Data(message[cursor..<message.endIndex])
        let payload = try symmetricState.decryptAndHash(remaining)
        messageIndex += 1

        let session = isComplete ? makeTransportSession() : nil
        return (payload, session)
    }

    private func dh(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey,
        _ publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return secret.withUnsafeBytes { Data($0) }
    }

    private func makeTransportSession() -> NoiseTransportSession {
        let (c1, c2) = symmetricState.split()
        return NoiseTransportSession(
            pattern: pattern,
            isInitiator: isInitiator,
            sendCipher: isInitiator ? c1 : c2,
            recvCipher: isInitiator ? c2 : c1,
            handshakeHash: symmetricState.handshakeHash,
            remoteStaticPublicKey: remoteStatic?.rawRepresentation
        )
    }
}
