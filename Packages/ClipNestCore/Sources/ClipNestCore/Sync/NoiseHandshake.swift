import CryptoKit
import Foundation

public enum NoiseError: Error, Equatable, Sendable {
    case invalidPSKLength, missingStaticKey, invalidPublicKey, invalidRoleTurn
    case handshakeAlreadyComplete, handshakeIncomplete, messageTooShort, messageTooLarge(Int)
    case decryptionFailed, nonceExhausted, noCipherKey
}

public enum NoisePattern: String, Equatable, Hashable, Sendable {
    case nnpsk0 = "Noise_NNpsk0_25519_ChaChaPoly_SHA256"
    case xxpsk3 = "Noise_XXpsk3_25519_ChaChaPoly_SHA256"
    public var protocolName: String { rawValue }
    var messagePatterns: [[NoiseToken]] {
        switch self {
        case .nnpsk0: return [[.psk, .e], [.e, .ee]]
        case .xxpsk3: return [[.e], [.e, .ee, .s, .es], [.s, .se, .psk]]
        }
    }
}

enum NoiseToken: Sendable { case e, s, ee, es, se, ss, psk }

public struct NoiseCipherState: Sendable {
    public static let tagByteCount = 16
    public static let maxNonce: UInt64 = .max
    private var key: SymmetricKey?, nonce: UInt64 = 0

    public init(key: SymmetricKey? = nil) { self.key = key }
    public var hasKey: Bool { key != nil }
    public var currentNonce: UInt64 { nonce }
    public mutating func initializeKey(_ newKey: SymmetricKey?) { key = newKey; nonce = 0 }

    public mutating func encryptWithAd(_ ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < Self.maxNonce else { throw NoiseError.nonceExhausted }
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.makeNonce(nonce), authenticating: ad)
        nonce += 1
        var out = Data(capacity: sealed.ciphertext.count + Self.tagByteCount)
        out.append(sealed.ciphertext); out.append(sealed.tag)
        return out
    }

    public mutating func decryptWithAd(_ ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < Self.maxNonce else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= Self.tagByteCount else { throw NoiseError.decryptionFailed }
        let ctLen = ciphertext.count - Self.tagByteCount
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.makeNonce(nonce), ciphertext: ciphertext.prefix(ctLen), tag: ciphertext.suffix(Self.tagByteCount))
            let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return plaintext
        } catch { throw NoiseError.decryptionFailed }
    }

    public mutating func rekey() throws {
        guard let key else { throw NoiseError.noCipherKey }
        let sealed = try ChaChaPoly.seal(Data(repeating: 0, count: 32), using: key, nonce: Self.makeNonce(Self.maxNonce), authenticating: Data())
        self.key = SymmetricKey(data: sealed.ciphertext.prefix(32))
    }

    private static func makeNonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        bytes.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            var le = n.littleEndian
            withUnsafeBytes(of: &le) { src in for i in 0..<8 { dst[4 + i] = src[i] } }
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

public struct NoiseSymmetricState: Sendable {
    public private(set) var cipherState: NoiseCipherState
    public private(set) var chainingKey: Data
    public private(set) var handshakeHash: Data

    public init(protocolName: String) {
        let name = Data(protocolName.utf8)
        let h = name.count <= 32 ? name + Data(repeating: 0, count: 32 - name.count) : Data(SHA256.hash(data: name))
        self.handshakeHash = h; self.chainingKey = h; self.cipherState = NoiseCipherState(key: nil)
    }

    public mutating func mixKey(_ ikm: Data) {
        let out = Self.hkdf(chainingKey, ikm, outputs: 2)
        chainingKey = out[0]; cipherState.initializeKey(SymmetricKey(data: out[1]))
    }

    public mutating func mixHash(_ data: Data) {
        var hasher = SHA256(); hasher.update(data: handshakeHash); hasher.update(data: data)
        handshakeHash = Data(hasher.finalize())
    }

    public mutating func mixKeyAndHash(_ ikm: Data) {
        let out = Self.hkdf(chainingKey, ikm, outputs: 3)
        chainingKey = out[0]; mixHash(out[1]); cipherState.initializeKey(SymmetricKey(data: out[2]))
    }

    public mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ct = try cipherState.encryptWithAd(handshakeHash, plaintext: plaintext); mixHash(ct); return ct
    }

    public mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let pt = try cipherState.decryptWithAd(handshakeHash, ciphertext: ciphertext); mixHash(ciphertext); return pt
    }

    public func split() -> (NoiseCipherState, NoiseCipherState) {
        let out = Self.hkdf(chainingKey, Data(), outputs: 2)
        return (NoiseCipherState(key: SymmetricKey(data: out[0])), NoiseCipherState(key: SymmetricKey(data: out[1])))
    }

    private static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private static func hkdf(_ ck: Data, _ ikm: Data, outputs: Int) -> [Data] {
        let tempKey = hmac(ck, ikm)
        var result: [Data] = []; var prev = Data()
        for idx in 1...outputs {
            var input = prev; input.append(UInt8(idx))
            prev = hmac(tempKey, input); result.append(prev)
        }
        return result
    }
}

public final class NoiseTransportSession: @unchecked Sendable {
    public static let magic: [UInt8] = [0x43, 0x4E, 0x4C, 0x33]
    public static let maxCiphertextFrameSize = LANFrameCodec.maxFrameSize + NoiseCipherState.tagByteCount

    private let sendLock = NSLock(), recvLock = NSLock()
    private var sendCipher: NoiseCipherState, recvCipher: NoiseCipherState
    public let pattern: NoisePattern, isInitiator: Bool, handshakeHash: Data, remoteStaticPublicKey: Data?

    init(pattern: NoisePattern, isInitiator: Bool, sendCipher: NoiseCipherState, recvCipher: NoiseCipherState,
         handshakeHash: Data, remoteStaticPublicKey: Data?) {
        self.pattern = pattern; self.isInitiator = isInitiator; self.sendCipher = sendCipher
        self.recvCipher = recvCipher; self.handshakeHash = handshakeHash; self.remoteStaticPublicKey = remoteStaticPublicKey
    }

    public func encryptMessage(_ plaintext: Data, associatedData: Data = Data()) throws -> Data {
        try sendLock.withLock { try sendCipher.encryptWithAd(associatedData, plaintext: plaintext) }
    }

    public func decryptMessage(_ ciphertext: Data, associatedData: Data = Data()) throws -> Data {
        try recvLock.withLock { try recvCipher.decryptWithAd(associatedData, ciphertext: ciphertext) }
    }

    public func sealFramedRecord(_ plaintext: Data) throws -> Data {
        guard !plaintext.isEmpty, plaintext.count <= LANFrameCodec.maxFrameSize else { throw NoiseError.messageTooLarge(plaintext.count) }
        let body = try encryptMessage(plaintext)
        var frame = Data(capacity: LANFrameCodec.headerByteCount + body.count)
        var lenBE = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    public func openRecordBody(_ body: Data) throws -> Data {
        guard body.count > NoiseCipherState.tagByteCount, body.count <= Self.maxCiphertextFrameSize else { throw NoiseError.messageTooLarge(body.count) }
        return try decryptMessage(body)
    }

    public func rekeySend() throws { try sendLock.withLock { try sendCipher.rekey() } }
    public func rekeyRecv() throws { try recvLock.withLock { try recvCipher.rekey() } }
}

public struct NoiseHandshakeState: Sendable {
    public static let dhPublicKeyLength = 32, pskLength = 32
    public let pattern: NoisePattern, isInitiator: Bool

    private var symmetricState: NoiseSymmetricState
    private let localStatic: Curve25519.KeyAgreement.PrivateKey?
    private var localEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private let presetEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var remoteStatic: Curve25519.KeyAgreement.PublicKey?
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private let psk: Data
    private var messageIndex = 0
    private let messagePatterns: [[NoiseToken]]

    public init(
        pattern: NoisePattern, initiator: Bool, psk: SymmetricKey,
        localStatic: Curve25519.KeyAgreement.PrivateKey? = nil, prologue: Data = Data("CNL3".utf8),
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey? = nil
    ) throws {
        let pskData = psk.withUnsafeBytes { Data($0) }
        guard pskData.count == Self.pskLength else { throw NoiseError.invalidPSKLength }
        if pattern == .xxpsk3, localStatic == nil { throw NoiseError.missingStaticKey }
        self.pattern = pattern; self.isInitiator = initiator; self.psk = pskData
        self.localStatic = localStatic; self.presetEphemeral = ephemeralKey; self.messagePatterns = pattern.messagePatterns
        var sym = NoiseSymmetricState(protocolName: pattern.protocolName)
        sym.mixHash(prologue)
        self.symmetricState = sym
    }

    public var isComplete: Bool { messageIndex >= messagePatterns.count }
    public var isMyTurnToWrite: Bool { !isComplete && (isInitiator == (messageIndex % 2 == 0)) }

    public mutating func writeMessage(payload: Data = Data()) throws -> (message: Data, session: NoiseTransportSession?) {
        guard !isComplete else { throw NoiseError.handshakeAlreadyComplete }
        guard isMyTurnToWrite else { throw NoiseError.invalidRoleTurn }
        var message = Data()
        for token in messagePatterns[messageIndex] {
            switch token {
            case .e:
                let ephemeral = presetEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
                localEphemeral = ephemeral
                let pub = ephemeral.publicKey.rawRepresentation
                message.append(pub); symmetricState.mixHash(pub); symmetricState.mixKey(pub)
            case .s:
                guard let localStatic else { throw NoiseError.missingStaticKey }
                message.append(try symmetricState.encryptAndHash(localStatic.publicKey.rawRepresentation))
            default:
                try mixSharedToken(token)
            }
        }
        message.append(try symmetricState.encryptAndHash(payload))
        messageIndex += 1
        return (message, isComplete ? makeTransportSession() : nil)
    }

    public mutating func readMessage(_ message: Data) throws -> (payload: Data, session: NoiseTransportSession?) {
        guard !isComplete else { throw NoiseError.handshakeAlreadyComplete }
        guard !isMyTurnToWrite else { throw NoiseError.invalidRoleTurn }
        var cursor = message.startIndex
        for token in messagePatterns[messageIndex] {
            switch token {
            case .e:
                guard message.distance(from: cursor, to: message.endIndex) >= Self.dhPublicKeyLength else { throw NoiseError.messageTooShort }
                let next = message.index(cursor, offsetBy: Self.dhPublicKeyLength)
                let pubBytes = Data(message[cursor..<next]); cursor = next
                guard let pubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubBytes) else { throw NoiseError.invalidPublicKey }
                remoteEphemeral = pubKey; symmetricState.mixHash(pubBytes); symmetricState.mixKey(pubBytes)
            case .s:
                let len = Self.dhPublicKeyLength + (symmetricState.cipherState.hasKey ? NoiseCipherState.tagByteCount : 0)
                guard message.distance(from: cursor, to: message.endIndex) >= len else { throw NoiseError.messageTooShort }
                let next = message.index(cursor, offsetBy: len)
                let staticBytes = try symmetricState.decryptAndHash(Data(message[cursor..<next])); cursor = next
                guard staticBytes.count == Self.dhPublicKeyLength,
                      let pubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: staticBytes) else { throw NoiseError.invalidPublicKey }
                remoteStatic = pubKey
            default:
                try mixSharedToken(token)
            }
        }
        let payload = try symmetricState.decryptAndHash(Data(message[cursor..<message.endIndex]))
        messageIndex += 1
        return (payload, isComplete ? makeTransportSession() : nil)
    }

    private mutating func mixSharedToken(_ token: NoiseToken) throws {
        switch token {
        case .ee: try mixDH(localEphemeral, remoteEphemeral)
        case .es: try isInitiator ? mixDH(localEphemeral, remoteStatic) : mixDH(localStatic, remoteEphemeral)
        case .se: try isInitiator ? mixDH(localStatic, remoteEphemeral) : mixDH(localEphemeral, remoteStatic)
        case .ss: try mixDH(localStatic, remoteStatic)
        case .psk: symmetricState.mixKeyAndHash(psk)
        case .e, .s: break
        }
    }

    private mutating func mixDH(_ priv: Curve25519.KeyAgreement.PrivateKey?, _ pub: Curve25519.KeyAgreement.PublicKey?) throws {
        guard let priv, let pub else { throw NoiseError.invalidRoleTurn }
        let secret = try priv.sharedSecretFromKeyAgreement(with: pub)
        symmetricState.mixKey(secret.withUnsafeBytes { Data($0) })
    }

    private func makeTransportSession() -> NoiseTransportSession {
        let (c1, c2) = symmetricState.split()
        return NoiseTransportSession(
            pattern: pattern, isInitiator: isInitiator,
            sendCipher: isInitiator ? c1 : c2, recvCipher: isInitiator ? c2 : c1,
            handshakeHash: symmetricState.handshakeHash, remoteStaticPublicKey: remoteStatic?.rawRepresentation
        )
    }
}
