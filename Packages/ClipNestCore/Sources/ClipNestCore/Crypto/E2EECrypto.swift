import CommonCrypto
import CryptoKit
import Foundation
import Security

public enum E2EEError: Error, Equatable, Sendable {
    case invalidMasterKey
    case invalidSalt
    case passphraseTooShort(minimumLength: Int)
    case encryptionFailed
    case decryptionFailed
    case unsupportedEnvelopeVersion(Int)
    case keychainFailure(OSStatus)
}

public protocol MasterKeyProvider: Sendable {
    func loadOrCreateMasterKey() throws -> SymmetricKey
}

public protocol MutableMasterKeyProvider: MasterKeyProvider {
    func replaceMasterKey(_ rawData: Data) throws
}

public final class InMemoryKeyProvider: MutableMasterKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var storedKey: SymmetricKey

    public init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.storedKey = key
    }

    public init(rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        self.storedKey = SymmetricKey(data: rawData)
    }

    public func loadOrCreateMasterKey() throws -> SymmetricKey {
        lock.withLock { storedKey }
    }

    public func replaceMasterKey(_ rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        lock.withLock {
            storedKey = SymmetricKey(data: rawData)
        }
    }
}

/// Stores and synchronizes the 256-bit master key via iCloud Keychain so devices
/// signed into the same Apple ID share the key automatically without QR pairing.
public struct KeychainKeyProvider: MutableMasterKeyProvider, Sendable {
    public let service: String
    public let account: String
    public let accessGroup: String?
    public let synchronizable: Bool

    public init(
        service: String = AppGroupConfig.keychainService,
        account: String = "clipnest.master.key.v2",
        accessGroup: String? = nil,
        synchronizable: Bool = true
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    private static let cachedKeysLock = NSLock()
    private nonisolated(unsafe) static var cachedKeys: [String: Data] = [:]

    private var cacheKey: String {
        "\(service)|\(account)|\(accessGroup ?? "")|\(synchronizable)"
    }

    public func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let cached = Self.cachedKeysLock.withLock({ Self.cachedKeys[cacheKey] }), cached.count == 32 {
            return SymmetricKey(data: cached)
        }
        if let existing = try loadKey() {
            let raw = existing.withUnsafeBytes { Data($0) }
            Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = raw }
            return existing
        }
        let generated = SymmetricKey(size: .bits256)
        do {
            try saveKey(generated)
            let raw = generated.withUnsafeBytes { Data($0) }
            Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = raw }
            return generated
        } catch E2EEError.keychainFailure(errSecDuplicateItem) {
            if let synced = try loadKey() {
                let raw = synced.withUnsafeBytes { Data($0) }
                Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = raw }
                return synced
            }
            throw E2EEError.keychainFailure(errSecDuplicateItem)
        }
    }

    public func replaceMasterKey(_ rawData: Data) throws {
        guard rawData.count == 32 else { throw E2EEError.invalidMasterKey }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: rawData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = rawData }
            return
        }
        if updateStatus == errSecItemNotFound {
            try saveKey(SymmetricKey(data: rawData))
            Self.cachedKeysLock.withLock { Self.cachedKeys[cacheKey] = rawData }
            return
        }
        throw E2EEError.keychainFailure(updateStatus)
    }

    private func loadKey() throws -> SymmetricKey? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            throw E2EEError.keychainFailure(status)
        }
        return SymmetricKey(data: data)
    }

    private func deleteExistingKeys() {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(query as CFDictionary)
    }

    private func saveKey(_ key: SymmetricKey) throws {
        let keyData = key.withUnsafeBytes { Data($0) }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue as Any
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw E2EEError.keychainFailure(status)
        }
    }
}

public struct LANSessionCredentials: Sendable {
    let roomID: String
    let roomTag: String
    let preSharedKey: SymmetricKey
}

public struct E2EECrypto: Sendable {
    public static let minimumPassphraseLength = 8
    public static let passphrasePBKDF2Iterations: UInt32 = 600_000
    public static let argon2MemoryKiB: UInt32 = 65_536
    public static let argon2Iterations: UInt32 = 3
    public static let argon2Parallelism: UInt32 = 1
    public static let kdf2SaltByteCount = 16
    public static let kdf2SaltTokenPrefix = ClipItem.kdf2SaltPrefix

    private let keyProvider: any MasterKeyProvider

    public init(keyProvider: any MasterKeyProvider) {
        self.keyProvider = keyProvider
    }

    /// Derives a 256-bit master key deterministically from a user-chosen sync passphrase
    /// using PBKDF2-HMAC-SHA256 (600,000 iterations) to resist offline brute-force attacks.
    /// Fails closed if CommonCrypto returns an error.
    public static func deriveMasterKeyData(
        fromPassphrase passphrase: String,
        iterations: UInt32 = passphrasePBKDF2Iterations
    ) throws -> Data {
        let normalized = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw E2EEError.invalidMasterKey
        }
        if iterations == passphrasePBKDF2Iterations,
           let rustDerived = RustCoreBridge.pbkdf2V1(passphrase: normalized) {
            return rustDerived
        }
        let passwordData = Data(normalized.utf8)
        let saltData = Data("clipnest.passphrase.pbkdf2.salt.v2".utf8)
        let derivedCount = 32
        var derivedBytes = [UInt8](repeating: 0, count: derivedCount)

        let status = passwordData.withUnsafeBytes { passwordRaw in
            saltData.withUnsafeBytes { saltRaw in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordRaw.bindMemory(to: Int8.self).baseAddress,
                    passwordData.count,
                    saltRaw.bindMemory(to: UInt8.self).baseAddress,
                    saltData.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derivedBytes,
                    derivedCount
                )
            }
        }

        guard status == kCCSuccess else {
            throw E2EEError.encryptionFailed
        }
        return Data(derivedBytes)
    }

    /// Generates a cryptographically random 16-byte per-room salt for Argon2id KDF v2.
    public static func generateKDF2Salt() -> Data {
        var bytes = [UInt8](repeating: 0, count: kdf2SaltByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        // Fallback to CryptoKit CSPRNG if SecRandomCopyBytes fails unexpectedly.
        return SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    /// Derives a 256-bit master key using RFC 9106 Argon2id with a per-room 16-byte salt (KDF v2).
    /// Pass `salt: nil` when creating a new room to generate a fresh random salt; pass the shared
    /// 16-byte salt when joining an existing v2 passphrase room.
    public static func deriveMasterKeyV2(
        fromPassphrase passphrase: String,
        salt: Data? = nil,
        memoryKiB: UInt32 = argon2MemoryKiB,
        iterations: UInt32 = argon2Iterations,
        parallelism: UInt32 = argon2Parallelism
    ) throws -> (masterKey: SymmetricKey, salt: Data) {
        let normalized = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw E2EEError.invalidMasterKey
        }
        let resolvedSalt: Data
        if let salt {
            guard salt.count == kdf2SaltByteCount else {
                throw E2EEError.invalidSalt
            }
            resolvedSalt = salt
        } else {
            resolvedSalt = generateKDF2Salt()
        }

        let derivedData = try Argon2id.deriveKey(
            password: Data(normalized.utf8),
            salt: resolvedSalt,
            memoryKiB: memoryKiB,
            iterations: iterations,
            parallelism: parallelism,
            keyLength: 32
        )
        return (SymmetricKey(data: derivedData), resolvedSalt)
    }

    /// Encodes a 16-byte KDF v2 salt as a compact `clipnest-kdf2:<base64url-salt>` token.
    public static func encodeKDF2SaltToken(_ salt: Data) throws -> String {
        guard salt.count == kdf2SaltByteCount else {
            throw E2EEError.invalidSalt
        }
        return "\(kdf2SaltTokenPrefix)\(QRPairingCodec.base64URLEncode(salt))"
    }

    /// Decodes a `clipnest-kdf2:<base64url-salt>` token into its exact 16-byte salt.
    public static func decodeKDF2SaltToken(_ token: String) throws -> Data {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > kdf2SaltTokenPrefix.count,
              trimmed.prefix(kdf2SaltTokenPrefix.count).lowercased() == kdf2SaltTokenPrefix else {
            throw E2EEError.invalidSalt
        }
        let encoded = String(trimmed.dropFirst(kdf2SaltTokenPrefix.count))
        guard let decoded = QRPairingCodec.base64URLDecode(encoded),
              decoded.count == kdf2SaltByteCount else {
            throw E2EEError.invalidSalt
        }
        return decoded
    }

    /// Returns true if clipboard text contains a ClipNest secret (`clipnest-key:`, `clipnest-pair://`, or `clipnest-kdf2:`)
    /// that must never be persisted in clipboard history or synced.
    public static func isExcludedSecretText(_ text: String) -> Bool {
        ClipItem.isExcludedSecretText(text)
    }

    public func exportMasterKeyBase64() throws -> String {
        let key = try keyProvider.loadOrCreateMasterKey()
        return key.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    public func importMasterKeyBase64(_ base64: String) throws {
        let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawData = Data(base64Encoded: cleaned), rawData.count == 32 else {
            throw E2EEError.invalidMasterKey
        }
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else {
            throw E2EEError.invalidMasterKey
        }
        try mutable.replaceMasterKey(rawData)
    }

    public func applyPassphrase(_ passphrase: String) throws {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumPassphraseLength else {
            throw E2EEError.passphraseTooShort(minimumLength: Self.minimumPassphraseLength)
        }
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else {
            throw E2EEError.invalidMasterKey
        }
        try mutable.replaceMasterKey(try Self.deriveMasterKeyData(fromPassphrase: trimmed))
    }

    /// Derives and stores a KDF v2 (Argon2id) master key, returning the 16-byte room salt.
    @discardableResult
    public func applyPassphraseV2(
        _ passphrase: String,
        salt: Data? = nil,
        memoryKiB: UInt32 = argon2MemoryKiB,
        iterations: UInt32 = argon2Iterations,
        parallelism: UInt32 = argon2Parallelism
    ) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumPassphraseLength else {
            throw E2EEError.passphraseTooShort(minimumLength: Self.minimumPassphraseLength)
        }
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else {
            throw E2EEError.invalidMasterKey
        }
        let (masterKey, resolvedSalt) = try Self.deriveMasterKeyV2(
            fromPassphrase: trimmed,
            salt: salt,
            memoryKiB: memoryKiB,
            iterations: iterations,
            parallelism: parallelism
        )
        try mutable.replaceMasterKey(masterKey.withUnsafeBytes { Data($0) })
        return resolvedSalt
    }

    /// Exports the current 256-bit master key and optional metadata as a `clipnest-pair://v2?...` URI.
    public func exportPairingURI(relayURL: String? = nil, deviceName: String? = nil) throws -> String {
        let key = try keyProvider.loadOrCreateMasterKey()
        let payload = QRPairingPayload(
            symmetricKey: key,
            relayURL: relayURL,
            deviceName: deviceName
        )
        return try QRPairingCodec.encode(payload)
    }

    /// Decodes a `clipnest-pair://v2?...` URI and installs its 256-bit master key.
    @discardableResult
    public func importPairingURI(_ uri: String) throws -> QRPairingPayload {
        let payload = try QRPairingCodec.decode(uri)
        guard let mutable = keyProvider as? any MutableMasterKeyProvider else {
            throw E2EEError.invalidMasterKey
        }
        try mutable.replaceMasterKey(payload.masterKey)
        return payload
    }

    private struct DerivedBundle: Sendable {
        let roomAuthToken: String
        let roomID: String
        let roomFingerprint: String
        let lanRoomTag: String
        let encKey: SymmetricKey
        let blobKey: SymmetricKey
        let lanPSK: SymmetricKey
    }

    private static let derivedCacheLock = NSLock()
    private nonisolated(unsafe) static var derivedCache: [Data: DerivedBundle] = [:]

    private func derivedBundle() throws -> DerivedBundle {
        let masterKey = try keyProvider.loadOrCreateMasterKey()
        guard masterKey.bitCount == 256 else { throw E2EEError.invalidMasterKey }
        let raw = masterKey.withUnsafeBytes { Data($0) }
        if let cached = Self.derivedCacheLock.withLock({ Self.derivedCache[raw] }) {
            return cached
        }
        let roomAuthToken = Self.deriveRoomAuthToken(from: masterKey)
        let roomID = Self.deriveRoomID(fromAuthToken: roomAuthToken)
        let bundle = DerivedBundle(
            roomAuthToken: roomAuthToken,
            roomID: roomID,
            roomFingerprint: String(roomID.prefix(8)).uppercased(),
            lanRoomTag: Self.deriveLANRoomTag(from: masterKey),
            encKey: Self.deriveEncryptionKey(from: masterKey),
            blobKey: Self.deriveBlobKey(from: masterKey),
            lanPSK: HKDF<SHA256>.deriveKey(
                inputKeyMaterial: masterKey,
                salt: Data("clipnest.lan.tls-psk.salt.v1".utf8),
                info: Data("clipnest.lan.tls-psk.v1".utf8),
                outputByteCount: 32
            )
        )
        Self.derivedCacheLock.withLock {
            if Self.derivedCache.count > 16 {
                Self.derivedCache.removeAll(keepingCapacity: true)
            }
            Self.derivedCache[raw] = bundle
        }
        return bundle
    }

    /// Derives a self-verifying room identifier: first 48 hex chars of `SHA256(roomAuthToken)`.
    /// Relay verifies `SHA256(X-ClipNest-Room-Auth).prefix(48) == roomID` statelessly at the edge,
    /// preventing room capture without exposing `encKey` or requiring TOFU state.
    public func deriveRoomID() throws -> String {
        try derivedBundle().roomID
    }

    /// Derives an independent 256-bit authentication token for Relay room access control.
    /// Cryptographically separated from `encKey` and `blobKey` via HKDF domain separation.
    public func deriveRoomAuthToken() throws -> String {
        try derivedBundle().roomAuthToken
    }

    /// Separate Bonjour discovery tag derived via HKDF so LAN TXT records never leak a `roomID` prefix.
    public func lanRoomTag() -> String? {
        try? derivedBundle().lanRoomTag
    }

    private static func deriveLANRoomTag(from masterKey: SymmetricKey) -> String {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.lan.tag.salt.v1".utf8),
            info: Data("clipnest.lan.tag".utf8),
            outputByteCount: 6
        )
        return derived.withUnsafeBytes { ClipItem.hexString(from: $0) }
    }

    public func roomFingerprint() -> String {
        guard let bundle = try? derivedBundle() else { return "KEY-ERR" }
        return bundle.roomFingerprint
    }

    /// Derives a consistent credential bundle from a single master-key snapshot to avoid split generations during key rotation.
    public func sessionCredentials() throws -> (roomID: String, roomAuthToken: String) {
        let bundle = try derivedBundle()
        return (bundle.roomID, bundle.roomAuthToken)
    }

    public func transportCredentials() throws -> (roomID: String, roomAuthToken: String, lan: LANSessionCredentials) {
        let bundle = try derivedBundle()
        let lan = LANSessionCredentials(roomID: bundle.roomID, roomTag: bundle.lanRoomTag, preSharedKey: bundle.lanPSK)
        return (bundle.roomID, bundle.roomAuthToken, lan)
    }

    private static func makeISOEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeISODecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public func seal(item: ClipItem, senderDeviceID: String, isBackfill: Bool? = nil) throws -> SyncEnvelope {
        let bundle = try derivedBundle()
        let plaintext = try Self.makeISOEncoder().encode(item)

        let combined: Data
        if let rustSealed = RustCoreBridge.aesGCMSeal(key: bundle.encKey, plaintext: plaintext) {
            combined = rustSealed
        } else {
            let sealedBox = try AES.GCM.seal(plaintext, using: bundle.encKey)
            guard let swiftCombined = sealedBox.combined else {
                throw E2EEError.encryptionFailed
            }
            combined = swiftCombined
        }

        return SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            roomID: bundle.roomID,
            senderDeviceID: senderDeviceID,
            ciphertext: combined,
            isBackfill: isBackfill
        )
    }

    public func open(envelope: SyncEnvelope) throws -> ClipItem {
        guard envelope.version == SyncEnvelope.currentVersion else {
            throw E2EEError.unsupportedEnvelopeVersion(envelope.version)
        }
        let bundle = try derivedBundle()
        do {
            let plaintext: Data
            if let rustOpened = RustCoreBridge.aesGCMOpen(key: bundle.encKey, combined: envelope.ciphertext) {
                plaintext = rustOpened
            } else {
                let sealedBox = try AES.GCM.SealedBox(combined: envelope.ciphertext)
                plaintext = try AES.GCM.open(sealedBox, using: bundle.encKey)
            }
            return try Self.makeISODecoder().decode(ClipItem.self, from: plaintext)
        } catch {
            throw E2EEError.decryptionFailed
        }
    }

    /// Encrypts an arbitrary media binary (image/video) with a domain-separated AES-256-GCM blob key
    /// and optional AAD context (e.g., `roomID:blobID`) to prevent blob substitution attacks.
    public func sealBlob(_ data: Data, authenticating aad: Data? = nil) throws -> Data {
        let bundle = try derivedBundle()
        if let rustSealed = RustCoreBridge.aesGCMSeal(key: bundle.blobKey, plaintext: data, aad: aad) {
            return rustSealed
        }
        let sealedBox: AES.GCM.SealedBox
        if let aad, !aad.isEmpty {
            sealedBox = try AES.GCM.seal(data, using: bundle.blobKey, authenticating: aad)
        } else {
            sealedBox = try AES.GCM.seal(data, using: bundle.blobKey)
        }
        guard let combined = sealedBox.combined else {
            throw E2EEError.encryptionFailed
        }
        return combined
    }

    /// Decrypts a domain-separated AES-256-GCM media binary downloaded from Relay blob storage.
    public func openBlob(_ ciphertext: Data, authenticating aad: Data? = nil) throws -> Data {
        let bundle = try derivedBundle()
        if let rustOpened = RustCoreBridge.aesGCMOpen(key: bundle.blobKey, combined: ciphertext, aad: aad) {
            return rustOpened
        }
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: ciphertext)
            if let aad, !aad.isEmpty {
                return try AES.GCM.open(sealedBox, using: bundle.blobKey, authenticating: aad)
            }
            return try AES.GCM.open(sealedBox, using: bundle.blobKey)
        } catch {
            throw E2EEError.decryptionFailed
        }
    }

    public static func blobAAD(roomID: String, blobID: String) -> Data {
        Data("clipnest.blob:\(roomID.lowercased()):\(blobID.lowercased())".utf8)
    }

    private static func deriveRoomAuthToken(from masterKey: SymmetricKey) -> String {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.room.auth.salt.v1".utf8),
            info: Data("clipnest.room.auth".utf8),
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { ClipItem.hexString(from: $0) }
    }

    private static func deriveRoomID(from masterKey: SymmetricKey) -> String {
        deriveRoomID(fromAuthToken: deriveRoomAuthToken(from: masterKey))
    }

    private static func deriveRoomID(fromAuthToken authToken: String) -> String {
        let digest = SHA256.hash(data: Data(authToken.utf8))
        return ClipItem.hexString(from: digest.prefix(24))
    }

    private static func deriveEncryptionKey(from masterKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.e2ee.salt.v1".utf8),
            info: Data("clipnest.aesgcm.v1".utf8),
            outputByteCount: 32
        )
    }

    private static func deriveBlobKey(from masterKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.blob.salt.v1".utf8),
            info: Data("clipnest.blob.aes256gcm".utf8),
            outputByteCount: 32
        )
    }
}
