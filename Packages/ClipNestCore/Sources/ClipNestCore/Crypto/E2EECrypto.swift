import CryptoKit
import Foundation
import Security

public enum E2EEError: Error, Equatable, Sendable {
    case invalidMasterKey
    case encryptionFailed
    case decryptionFailed
    case unsupportedEnvelopeVersion(Int)
    case keychainFailure(OSStatus)
}

public protocol MasterKeyProvider: Sendable {
    func loadOrCreateMasterKey() throws -> SymmetricKey
}

public final class InMemoryKeyProvider: MasterKeyProvider, @unchecked Sendable {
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
}

/// Stores and synchronizes the 256-bit master key via iCloud Keychain so devices
/// signed into the same Apple ID share the key automatically without QR pairing.
public struct KeychainKeyProvider: MasterKeyProvider, Sendable {
    public let service: String
    public let account: String
    public let accessGroup: String?
    public let synchronizable: Bool

    public init(
        service: String = AppGroupConfig.keychainService,
        account: String = "clipnest.master.key.v1",
        accessGroup: String? = nil,
        synchronizable: Bool = true
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    public func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let existing = try loadKey() {
            return existing
        }
        let generated = SymmetricKey(size: .bits256)
        try saveKey(generated)
        return generated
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

public struct E2EECrypto: Sendable {
    private let keyProvider: any MasterKeyProvider

    public init(keyProvider: any MasterKeyProvider) {
        self.keyProvider = keyProvider
    }

    /// Derives a privacy-preserving room identifier for relay routing without exposing the key.
    public func deriveRoomID() throws -> String {
        let masterKey = try keyProvider.loadOrCreateMasterKey()
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.room.salt.v1".utf8),
            info: Data("clipnest.room.id".utf8),
            outputByteCount: 24
        )
        return derived.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    public func seal(item: ClipItem, senderDeviceID: String) throws -> SyncEnvelope {
        let encKey = try deriveEncryptionKey()
        let roomID = try deriveRoomID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(item)

        let sealedBox = try AES.GCM.seal(plaintext, using: encKey)
        guard let combined = sealedBox.combined else {
            throw E2EEError.encryptionFailed
        }

        return SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            roomID: roomID,
            senderDeviceID: senderDeviceID,
            ciphertext: combined
        )
    }

    public func open(envelope: SyncEnvelope) throws -> ClipItem {
        guard envelope.version == SyncEnvelope.currentVersion else {
            throw E2EEError.unsupportedEnvelopeVersion(envelope.version)
        }
        let encKey = try deriveEncryptionKey()
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: envelope.ciphertext)
            let plaintext = try AES.GCM.open(sealedBox, using: encKey)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(ClipItem.self, from: plaintext)
        } catch {
            throw E2EEError.decryptionFailed
        }
    }

    private func deriveEncryptionKey() throws -> SymmetricKey {
        let masterKey = try keyProvider.loadOrCreateMasterKey()
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: Data("clipnest.e2ee.salt.v1".utf8),
            info: Data("clipnest.aesgcm.v1".utf8),
            outputByteCount: 32
        )
    }
}
