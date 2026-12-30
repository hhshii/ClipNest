import CommonCrypto
import CryptoKit
import Foundation
import Security

public enum E2EEError: Error, Equatable, Sendable {
    case invalidMasterKey, invalidSalt, passphraseTooShort(minimumLength: Int)
    case encryptionFailed, decryptionFailed, unsupportedEnvelopeVersion(Int), keychainFailure(OSStatus)
}

public protocol MasterKeyProvider: Sendable { func loadOrCreateMasterKey() throws -> SymmetricKey }
public protocol MutableMasterKeyProvider: MasterKeyProvider { func replaceMasterKey(_ rawData: Data) throws }

public final class InMemoryKeyProvider: MutableMasterKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var storedKey: SymmetricKey

    public init(key: SymmetricKey = SymmetricKey(size: .bits256)) { storedKey = key }
    public init(rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        storedKey = SymmetricKey(data: rawData)
    }

    public func loadOrCreateMasterKey() throws -> SymmetricKey { lock.withLock { storedKey } }
    public func replaceMasterKey(_ rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        lock.withLock { storedKey = SymmetricKey(data: rawData) }
    }
}

public struct KeychainKeyProvider: MutableMasterKeyProvider, Sendable {
    public let service: String, account: String, accessGroup: String?, synchronizable: Bool
    private static let cachedKeysLock = NSLock()
    private nonisolated(unsafe) static var cachedKeys: [String: Data] = [:]

    public init(service: String = AppGroupConfig.keychainService, account: String = "clipnest.master.key.v2",
                accessGroup: String? = nil, synchronizable: Bool = true) {
        self.service = service; self.account = account; self.accessGroup = accessGroup; self.synchronizable = synchronizable
    }

    private var cacheKey: String { "\(service)|\(account)|\(accessGroup ?? "")|\(synchronizable)" }

    /// Another process may have paired with a different room since the last invocation.
    public func invalidateCache() {
        _ = Self.cachedKeysLock.withLock { Self.cachedKeys.removeValue(forKey: cacheKey) }
    }

    private func baseQuery(forAdd: Bool = false) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
        ]
        if synchronizable { q[kSecAttrSynchronizable as String] = forAdd ? (kCFBooleanTrue as Any) : kSecAttrSynchronizableAny }
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let cached = Self.cachedKeysLock.withLock({ Self.cachedKeys[cacheKey] }), cached.count == 32 { return SymmetricKey(data: cached) }
        func cache(_ key: SymmetricKey) -> SymmetricKey {
            Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = key.withUnsafeBytes { Data($0) } }; return key
        }
        if let existing = try loadKey() { return cache(existing) }
        let generated = SymmetricKey(size: .bits256)
        do { try saveKey(generated); return cache(generated) }
        catch E2EEError.keychainFailure(errSecDuplicateItem) {
            if let synced = try loadKey() { return cache(synced) }
            throw E2EEError.keychainFailure(errSecDuplicateItem)
        }
    }

    public func replaceMasterKey(_ rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        let attrs: [String: Any] = [kSecValueData as String: rawData, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let status = SecItemUpdate(baseQuery() as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound { try saveKey(SymmetricKey(data: rawData)) }
        else if status != errSecSuccess { throw E2EEError.keychainFailure(status) }
        Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = rawData }
    }

    private func loadKey() throws -> SymmetricKey? {
        var q = baseQuery()
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else { throw E2EEError.keychainFailure(status) }
        return SymmetricKey(data: data)
    }

    private func saveKey(_ key: SymmetricKey) throws {
        var q = baseQuery(forAdd: true)
        q[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw E2EEError.keychainFailure(status) }
    }
}

public struct LANSessionCredentials: Sendable {
    let roomID: String, roomTag: String, preSharedKey: SymmetricKey
}

public struct E2EECrypto: Sendable {
    public static let minimumPassphraseLength = 8
    public static let passphrasePBKDF2Iterations: UInt32 = 600_000
    public static let argon2MemoryKiB: UInt32 = 65_536, argon2Iterations: UInt32 = 3, argon2Parallelism: UInt32 = 1
    public static let kdf2SaltByteCount = 16, kdf2SaltTokenPrefix = ClipItem.kdf2SaltPrefix

    private let keyProvider: any MasterKeyProvider
    public init(keyProvider: any MasterKeyProvider) { self.keyProvider = keyProvider }

    public static func deriveMasterKeyData(fromPassphrase passphrase: String, iterations: UInt32 = passphrasePBKDF2Iterations) throws -> Data {
        let normalized = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw E2EEError.invalidMasterKey }
        if iterations == passphrasePBKDF2Iterations, let rust = RustCoreBridge.pbkdf2V1(passphrase: normalized) { return rust }
        let pass = Data(normalized.utf8), salt = Data("clipnest.passphrase.pbkdf2.salt.v2".utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let rc = pass.withUnsafeBytes { p in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.bindMemory(to: Int8.self).baseAddress, pass.count,
                                     s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &out, 32)
            }
        }
        guard rc == kCCSuccess else { throw E2EEError.encryptionFailed }
        return Data(out)
    }

    public static func generateKDF2Salt() -> Data {
        var bytes = [UInt8](repeating: 0, count: kdf2SaltByteCount)
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
            ? Data(bytes) : SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    public static func deriveMasterKeyV2(
        fromPassphrase passphrase: String, salt: Data? = nil,
        memoryKiB: UInt32 = argon2MemoryKiB, iterations: UInt32 = argon2Iterations, parallelism: UInt32 = argon2Parallelism
    ) throws -> (masterKey: SymmetricKey, salt: Data) {
        let normalized = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw E2EEError.invalidMasterKey }
        let resolvedSalt: Data
        if let salt { guard salt.count == kdf2SaltByteCount else { throw E2EEError.invalidSalt }; resolvedSalt = salt }
        else { resolvedSalt = generateKDF2Salt() }
        let derived = try Argon2id.deriveKey(password: Data(normalized.utf8), salt: resolvedSalt,
                                             memoryKiB: memoryKiB, iterations: iterations, parallelism: parallelism, keyLength: 32)
        return (SymmetricKey(data: derived), resolvedSalt)
    }

    public static func encodeKDF2SaltToken(_ salt: Data) throws -> String {
        guard salt.count == kdf2SaltByteCount else { throw E2EEError.invalidSalt }
        return "\(kdf2SaltTokenPrefix)\(QRPairingCodec.base64URLEncode(salt))"
    }

    public static func decodeKDF2SaltToken(_ token: String) throws -> Data {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > kdf2SaltTokenPrefix.count, t.prefix(kdf2SaltTokenPrefix.count).lowercased() == kdf2SaltTokenPrefix,
              let decoded = QRPairingCodec.base64URLDecode(String(t.dropFirst(kdf2SaltTokenPrefix.count))),
              decoded.count == kdf2SaltByteCount else { throw E2EEError.invalidSalt }
        return decoded
    }

    public static func isExcludedSecretText(_ text: String) -> Bool { ClipItem.isExcludedSecretText(text) }

    public func exportMasterKeyBase64() throws -> String {
        try keyProvider.loadOrCreateMasterKey().withUnsafeBytes { Data($0).base64EncodedString() }
    }

    public func importMasterKeyBase64(_ base64: String) throws {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count == 32,
              let mutable = keyProvider as? any MutableMasterKeyProvider else { throw E2EEError.invalidMasterKey }
        try mutable.replaceMasterKey(raw)
    }

    public func applyPassphrase(_ passphrase: String) throws {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumPassphraseLength else { throw E2EEError.passphraseTooShort(minimumLength: Self.minimumPassphraseLength) }
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else { throw E2EEError.invalidMasterKey }
        try mutable.replaceMasterKey(try Self.deriveMasterKeyData(fromPassphrase: trimmed))
    }

    @discardableResult
    public func applyPassphraseV2(_ passphrase: String, salt: Data? = nil, memoryKiB: UInt32 = argon2MemoryKiB,
                                  iterations: UInt32 = argon2Iterations, parallelism: UInt32 = argon2Parallelism) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumPassphraseLength else { throw E2EEError.passphraseTooShort(minimumLength: Self.minimumPassphraseLength) }
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else { throw E2EEError.invalidMasterKey }
        let (key, resolvedSalt) = try Self.deriveMasterKeyV2(fromPassphrase: trimmed, salt: salt, memoryKiB: memoryKiB, iterations: iterations, parallelism: parallelism)
        try mutable.replaceMasterKey(key.withUnsafeBytes { Data($0) })
        return resolvedSalt
    }

    public func exportPairingURI(relayURL: String? = nil, deviceName: String? = nil) throws -> String {
        try QRPairingCodec.encode(QRPairingPayload(symmetricKey: try keyProvider.loadOrCreateMasterKey(), relayURL: relayURL, deviceName: deviceName))
    }

    @discardableResult
    public func importPairingURI(_ uri: String) throws -> QRPairingPayload {
        let payload = try QRPairingCodec.decode(uri)
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else { throw E2EEError.invalidMasterKey }
        try mutable.replaceMasterKey(payload.masterKey)
        return payload
    }

    private struct DerivedBundle: Sendable {
        let roomAuthToken: String, roomID: String, roomFingerprint: String, lanRoomTag: String
        let encKey: SymmetricKey, blobKey: SymmetricKey, lanPSK: SymmetricKey
    }

    private static let derivedCacheLock = NSLock()
    private nonisolated(unsafe) static var derivedCache: [Data: DerivedBundle] = [:]

    private static func hkdf(_ key: SymmetricKey, salt: String, info: String, bytes: Int = 32) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(salt.utf8), info: Data(info.utf8), outputByteCount: bytes)
    }

    private func derivedBundle() throws -> DerivedBundle {
        let masterKey = try keyProvider.loadOrCreateMasterKey()
        guard masterKey.bitCount == 256 else { throw E2EEError.invalidMasterKey }
        let keyID = masterKey.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
        if let cached = Self.derivedCacheLock.withLock({ Self.derivedCache[keyID] }) { return cached }
        let authToken = Self.hkdf(masterKey, salt: "clipnest.room.auth.salt.v1", info: "clipnest.room.auth").withUnsafeBytes { ClipItem.hexString(from: $0) }
        let roomID = ClipItem.hexString(from: SHA256.hash(data: Data(authToken.utf8)).prefix(24))
        let bundle = DerivedBundle(
            roomAuthToken: authToken, roomID: roomID, roomFingerprint: String(roomID.prefix(8)).uppercased(),
            lanRoomTag: Self.hkdf(masterKey, salt: "clipnest.lan.tag.salt.v1", info: "clipnest.lan.tag", bytes: 6).withUnsafeBytes { ClipItem.hexString(from: $0) },
            encKey: Self.hkdf(masterKey, salt: "clipnest.e2ee.salt.v1", info: "clipnest.aesgcm.v1"),
            blobKey: Self.hkdf(masterKey, salt: "clipnest.blob.salt.v1", info: "clipnest.blob.aes256gcm"),
            lanPSK: Self.hkdf(masterKey, salt: "clipnest.lan.tls-psk.salt.v1", info: "clipnest.lan.tls-psk.v1")
        )
        Self.derivedCacheLock.withLock {
            if Self.derivedCache.count > 16 { Self.derivedCache.removeAll(keepingCapacity: true) }
            Self.derivedCache[keyID] = bundle
        }
        return bundle
    }

    public func deriveRoomID() throws -> String { try derivedBundle().roomID }
    func refreshedRoomID() throws -> String {
        (keyProvider as? KeychainKeyProvider)?.invalidateCache()
        return try deriveRoomID()
    }
    public func deriveRoomAuthToken() throws -> String { try derivedBundle().roomAuthToken }
    public func lanRoomTag() -> String? { try? derivedBundle().lanRoomTag }
    public func roomFingerprint() -> String { (try? derivedBundle().roomFingerprint) ?? "KEY-ERR" }
    public func sessionCredentials() throws -> (roomID: String, roomAuthToken: String) { let b = try derivedBundle(); return (b.roomID, b.roomAuthToken) }

    public func transportCredentials() throws -> (roomID: String, roomAuthToken: String, lan: LANSessionCredentials) {
        let b = try derivedBundle()
        return (b.roomID, b.roomAuthToken, LANSessionCredentials(roomID: b.roomID, roomTag: b.lanRoomTag, preSharedKey: b.lanPSK))
    }

    private static func aesSeal(_ data: Data, key: SymmetricKey, aad: Data? = nil) throws -> Data {
        if let rust = RustCoreBridge.aesGCMSeal(key: key, plaintext: data, aad: aad) { return rust }
        let box = (aad?.isEmpty == false) ? try AES.GCM.seal(data, using: key, authenticating: aad!) : try AES.GCM.seal(data, using: key)
        guard let combined = box.combined else { throw E2EEError.encryptionFailed }
        return combined
    }

    private static func aesOpen(_ ciphertext: Data, key: SymmetricKey, aad: Data? = nil) throws -> Data {
        if let rust = RustCoreBridge.aesGCMOpen(key: key, combined: ciphertext, aad: aad) { return rust }
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            return (aad?.isEmpty == false) ? try AES.GCM.open(box, using: key, authenticating: aad!) : try AES.GCM.open(box, using: key)
        } catch { throw E2EEError.decryptionFailed }
    }

    public func seal(item: ClipItem, senderDeviceID: String, isBackfill: Bool? = nil) throws -> SyncEnvelope {
        let b = try derivedBundle()
        let combined = try Self.aesSeal(try SyncJSON.encoder.encode(item), key: b.encKey)
        return SyncEnvelope(version: SyncEnvelope.currentVersion, roomID: b.roomID, senderDeviceID: senderDeviceID, ciphertext: combined, isBackfill: isBackfill)
    }

    public func open(envelope: SyncEnvelope) throws -> ClipItem {
        guard envelope.version == SyncEnvelope.currentVersion else { throw E2EEError.unsupportedEnvelopeVersion(envelope.version) }
        do { return try SyncJSON.decoder.decode(ClipItem.self, from: try Self.aesOpen(envelope.ciphertext, key: try derivedBundle().encKey)) }
        catch { throw E2EEError.decryptionFailed }
    }

    public func sealBlob(_ data: Data, authenticating aad: Data? = nil) throws -> Data { try Self.aesSeal(data, key: try derivedBundle().blobKey, aad: aad) }
    public func openBlob(_ ciphertext: Data, authenticating aad: Data? = nil) throws -> Data { try Self.aesOpen(ciphertext, key: try derivedBundle().blobKey, aad: aad) }
    public static func blobAAD(roomID: String, blobID: String) -> Data { Data("clipnest.blob:\(roomID.lowercased()):\(blobID.lowercased())".utf8) }
}
