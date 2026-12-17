import CryptoKit
import Foundation

/// Cross-platform authenticated & forward-secret LAN transport protocol (`CNL2`):
/// P-256 ECDH + HMAC-SHA256 PSK auth + HKDF-SHA256 session keys + framed AES-256-GCM records.
public enum LANv2Error: Error, Equatable, Sendable {
    case invalidMagicOrVersion, invalidPublicKey, authenticationFailed, decryptionFailed, sequenceExhausted
    case frameTooLarge(Int)
}

public enum LANv2Protocol {
    public static let magic: [UInt8] = [0x43, 0x4E, 0x4C, 0x32] // "CNL2"
    public static let version: UInt8 = 0x02
    public static let publicKeyByteCount = 65
    public static let nonceByteCount = 32
    public static let macByteCount = 32
    public static let helloByteCount = 4 + 1 + publicKeyByteCount + nonceByteCount + macByteCount // 134
    public static let gcmTagByteCount = 16
    public static let maxCiphertextFrameSize = LANFrameCodec.maxFrameSize + gcmTagByteCount

    private static let c2sAuthPrefix = Data("clipnest.lan.v2.c2s".utf8)
    private static let s2cAuthPrefix = Data("clipnest.lan.v2.s2c".utf8)
    private static let c2sKeyInfo = Data("clipnest.lan.v2.key.c2s".utf8)
    private static let s2cKeyInfo = Data("clipnest.lan.v2.key.s2c".utf8)
    private static let c2sIVInfo = Data("clipnest.lan.v2.iv.c2s".utf8)
    private static let s2cIVInfo = Data("clipnest.lan.v2.iv.s2c".utf8)

    public struct ClientHelloState: Sendable {
        public let privateKey: P256.KeyAgreement.PrivateKey
        public let publicKeyX963: Data
        public let clientNonce: Data
        public let wireMessage: Data
    }

    public struct ServerHandshakeResult: Sendable {
        public let serverHelloWire: Data
        public let session: LANv2Session
    }

    public static func randomBytes(count: Int) -> Data {
        if count == 32 { return SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
        var bytes = [UInt8](repeating: 0, count: count)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes)
    }

    public static func makeClientHello(
        psk: SymmetricKey,
        privateKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
        clientNonce: Data = randomBytes(count: nonceByteCount)
    ) throws -> ClientHelloState {
        guard clientNonce.count == nonceByteCount else { throw LANv2Error.authenticationFailed }
        let pub = privateKey.publicKey.x963Representation
        guard pub.count == publicKeyByteCount, pub.first == 0x04 else { throw LANv2Error.invalidPublicKey }
        let mac = hmac(psk, parts: [c2sAuthPrefix, pub, clientNonce])
        return ClientHelloState(
            privateKey: privateKey,
            publicKeyX963: pub,
            clientNonce: clientNonce,
            wireMessage: packHello(pub: pub, nonce: clientNonce, mac: mac)
        )
    }

    public static func processClientHello(
        _ clientHelloWire: Data,
        psk: SymmetricKey,
        serverPrivateKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
        serverNonce: Data = randomBytes(count: nonceByteCount)
    ) throws -> ServerHandshakeResult {
        guard serverNonce.count == nonceByteCount else { throw LANv2Error.authenticationFailed }
        let (clientPub, clientNonce, clientAuth) = try parseHello(clientHelloWire)
        guard ctEqual(clientAuth, hmac(psk, parts: [c2sAuthPrefix, clientPub, clientNonce])) else {
            throw LANv2Error.authenticationFailed
        }
        guard let peerKey = try? P256.KeyAgreement.PublicKey(x963Representation: clientPub) else {
            throw LANv2Error.invalidPublicKey
        }
        let serverPub = serverPrivateKey.publicKey.x963Representation
        guard serverPub.count == publicKeyByteCount, serverPub.first == 0x04 else { throw LANv2Error.invalidPublicKey }

        let transcript = buildTranscript(clientPub, clientNonce, serverPub, serverNonce)
        let serverAuth = hmac(psk, parts: [s2cAuthPrefix, transcript])
        let shared = try serverPrivateKey.sharedSecretFromKeyAgreement(with: peerKey)
        return ServerHandshakeResult(
            serverHelloWire: packHello(pub: serverPub, nonce: serverNonce, mac: serverAuth),
            session: deriveSession(shared: shared, psk: psk, transcript: transcript, isClient: false)
        )
    }

    public static func finishClientHandshake(
        clientState: ClientHelloState,
        serverHelloWire: Data,
        psk: SymmetricKey
    ) throws -> LANv2Session {
        let (serverPub, serverNonce, serverAuth) = try parseHello(serverHelloWire)
        let transcript = buildTranscript(clientState.publicKeyX963, clientState.clientNonce, serverPub, serverNonce)
        guard ctEqual(serverAuth, hmac(psk, parts: [s2cAuthPrefix, transcript])) else {
            throw LANv2Error.authenticationFailed
        }
        guard let peerKey = try? P256.KeyAgreement.PublicKey(x963Representation: serverPub) else {
            throw LANv2Error.invalidPublicKey
        }
        let shared = try clientState.privateKey.sharedSecretFromKeyAgreement(with: peerKey)
        return deriveSession(shared: shared, psk: psk, transcript: transcript, isClient: true)
    }

    private static func packHello(pub: Data, nonce: Data, mac: Data) -> Data {
        var wire = Data(capacity: helloByteCount)
        wire.append(contentsOf: magic)
        wire.append(version)
        wire.append(pub)
        wire.append(nonce)
        wire.append(mac)
        return wire
    }

    private static func parseHello(_ wire: Data) throws -> (Data, Data, Data) {
        guard wire.count == helloByteCount else { throw LANv2Error.invalidMagicOrVersion }
        let start = wire.startIndex
        guard wire[start] == magic[0], wire[start + 1] == magic[1], wire[start + 2] == magic[2],
              wire[start + 3] == magic[3], wire[start + 4] == version else {
            throw LANv2Error.invalidMagicOrVersion
        }
        let pub = Data(wire[(start + 5)..<(start + 70)])
        guard pub.first == 0x04 else { throw LANv2Error.invalidPublicKey }
        return (pub, Data(wire[(start + 70)..<(start + 102)]), Data(wire[(start + 102)..<(start + 134)]))
    }

    private static func hmac(_ key: SymmetricKey, parts: [Data]) -> Data {
        var mac = HMAC<SHA256>(key: key)
        for part in parts { mac.update(data: part) }
        return Data(mac.finalize())
    }

    private static func buildTranscript(_ cPub: Data, _ cNonce: Data, _ sPub: Data, _ sNonce: Data) -> Data {
        var t = Data(capacity: 5 + cPub.count + cNonce.count + sPub.count + sNonce.count)
        t.append(contentsOf: magic)
        t.append(version)
        t.append(cPub); t.append(cNonce); t.append(sPub); t.append(sNonce)
        return t
    }

    private static func deriveSession(shared: SharedSecret, psk: SymmetricKey, transcript: Data, isClient: Bool) -> LANv2Session {
        var ikmData = shared.withUnsafeBytes { Data($0) }
        ikmData.append(psk.withUnsafeBytes { Data($0) })
        let ikm = SymmetricKey(data: ikmData)
        let salt = Data(SHA256.hash(data: transcript))
        let c2sKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: c2sKeyInfo, outputByteCount: 32)
        let s2cKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: s2cKeyInfo, outputByteCount: 32)
        let c2sIV = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: c2sIVInfo, outputByteCount: 4).withUnsafeBytes { Data($0) }
        let s2cIV = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: s2cIVInfo, outputByteCount: 4).withUnsafeBytes { Data($0) }
        return LANv2Session(
            sendKey: isClient ? c2sKey : s2cKey,
            sendNonceBase: isClient ? c2sIV : s2cIV,
            recvKey: isClient ? s2cKey : c2sKey,
            recvNonceBase: isClient ? s2cIV : c2sIV
        )
    }

    private static func ctEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

public final class LANv2Session: @unchecked Sendable {
    private let sendLock = NSLock(), recvLock = NSLock()
    private let sendKey: SymmetricKey, recvKey: SymmetricKey
    private let sendNonceBase: Data, recvNonceBase: Data
    private var sendSeq: UInt64 = 0, recvSeq: UInt64 = 0

    init(sendKey: SymmetricKey, sendNonceBase: Data, recvKey: SymmetricKey, recvNonceBase: Data) {
        self.sendKey = sendKey; self.sendNonceBase = sendNonceBase
        self.recvKey = recvKey; self.recvNonceBase = recvNonceBase
    }

    public func sealFramedRecord(_ plaintext: Data) throws -> Data {
        guard !plaintext.isEmpty, plaintext.count <= LANFrameCodec.maxFrameSize else {
            throw LANv2Error.frameTooLarge(plaintext.count)
        }
        return try sendLock.withLock {
            guard sendSeq < UInt64.max else { throw LANv2Error.sequenceExhausted }
            let seq = sendSeq; sendSeq += 1
            let sealed = try AES.GCM.seal(
                plaintext,
                using: sendKey,
                nonce: try AES.GCM.Nonce(data: Self.nonce(sendNonceBase, seq)),
                authenticating: Self.aad(seq, UInt32(plaintext.count))
            )
            let bodyCount = sealed.ciphertext.count + sealed.tag.count
            var frame = Data(capacity: LANFrameCodec.headerByteCount + bodyCount)
            var lenBE = UInt32(bodyCount).bigEndian
            withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)
            return frame
        }
    }

    public func openRecordBody(_ body: Data) throws -> Data {
        guard body.count > LANv2Protocol.gcmTagByteCount, body.count <= LANv2Protocol.maxCiphertextFrameSize else {
            throw LANv2Error.frameTooLarge(body.count)
        }
        return try recvLock.withLock {
            guard recvSeq < UInt64.max else { throw LANv2Error.sequenceExhausted }
            let seq = recvSeq; recvSeq += 1
            let ctLen = body.count - LANv2Protocol.gcmTagByteCount
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: try AES.GCM.Nonce(data: Self.nonce(recvNonceBase, seq)),
                    ciphertext: body.prefix(ctLen),
                    tag: body.suffix(LANv2Protocol.gcmTagByteCount)
                )
                return try AES.GCM.open(box, using: recvKey, authenticating: Self.aad(seq, UInt32(ctLen)))
            } catch {
                throw LANv2Error.decryptionFailed
            }
        }
    }

    private static func nonce(_ base: Data, _ seq: UInt64) -> Data {
        var out = Data(capacity: 12); out.append(base)
        var s = seq.bigEndian; withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        return out
    }

    private static func aad(_ seq: UInt64, _ len: UInt32) -> Data {
        var out = Data(capacity: 12)
        var s = seq.bigEndian; var l = len.bigEndian
        withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
        return out
    }
}
