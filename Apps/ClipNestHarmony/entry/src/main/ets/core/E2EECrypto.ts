import {
  ClipItem,
  deserializeClipItemJSON,
  serializeClipItemJSON,
  SYNC_KEY_PREFIX,
} from './ClipItem';
import { CryptoEngine } from './CryptoEngine';
import {
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  utf8Decode,
  utf8Encode,
} from './Encoding';
import {
  createSyncEnvelope,
  SYNC_ENVELOPE_CURRENT_VERSION,
  SyncEnvelope,
} from './SyncEnvelope';

export type E2EEErrorCode =
  | 'invalidMasterKey'
  | 'passphraseTooShort'
  | 'encryptionFailed'
  | 'decryptionFailed'
  | 'unsupportedEnvelopeVersion'
  | 'keyStorageFailure';

export class E2EEError extends Error {
  readonly code: E2EEErrorCode;

  constructor(code: E2EEErrorCode, message: string) {
    super(message);
    this.name = 'E2EEError';
    this.code = code;
  }
}

export interface MasterKeyProvider {
  loadOrCreateMasterKey(): Promise<Uint8Array>;
}

export interface MutableMasterKeyProvider extends MasterKeyProvider {
  replaceMasterKey(rawData: Uint8Array): Promise<void>;
}

export class InMemoryKeyProvider implements MutableMasterKeyProvider {
  private storedKey: Uint8Array | undefined;
  private readonly engine?: CryptoEngine;

  constructor(initialKey?: Uint8Array, engine?: CryptoEngine) {
    if (initialKey !== undefined) {
      if (initialKey.length !== 32) {
        throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
      }
      this.storedKey = initialKey.slice();
    }
    this.engine = engine;
  }

  async loadOrCreateMasterKey(): Promise<Uint8Array> {
    if (this.storedKey !== undefined) {
      return this.storedKey.slice();
    }
    const generated = this.engine
      ? await this.engine.randomBytes(32)
      : fallbackKeyBytes();
    this.storedKey = generated.slice();
    return generated;
  }

  async replaceMasterKey(rawData: Uint8Array): Promise<void> {
    if (rawData.length !== 32) {
      throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    }
    this.storedKey = rawData.slice();
  }
}

function fallbackKeyBytes(): Uint8Array {
  const bytes = new Uint8Array(32);
  const maybeCrypto = (globalThis as Record<string, object | undefined>)['crypto'] as
    | { getRandomValues?: (arr: Uint8Array) => Uint8Array }
    | undefined;
  if (maybeCrypto && typeof maybeCrypto.getRandomValues === 'function') {
    maybeCrypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < 32; i++) {
      bytes[i] = Math.floor(Math.random() * 256) & 0xff;
    }
  }
  return bytes;
}

export interface SessionCredentials {
  roomID: string;
  roomAuthToken: string;
}

export interface LANSessionCredentials {
  roomID: string;
  roomTag: string;
  preSharedKey: Uint8Array;
}

export interface TransportCredentials {
  roomID: string;
  roomAuthToken: string;
  lan: LANSessionCredentials;
}

export interface SealOptions {
  nonce?: Uint8Array;
  messageID?: string;
  sentAt?: Date;
}

/**
 * 100% Swift `E2EECrypto.swift`-compatible End-to-End Encryption engine.
 *
 * All KDF salts, info labels, PBKDF2 iterations, roomID derivation, blob AAD,
 * and AES-256-GCM combined wire layout (`12B nonce || ciphertext || 16B tag`)
 * match Apple CryptoKit & ClipNestCore byte-for-byte.
 */
export class E2EECrypto {
  static readonly MINIMUM_PASSPHRASE_LENGTH: number = 8;
  static readonly PASSPHRASE_PBKDF2_ITERATIONS: number = 600_000;
  static readonly PASSPHRASE_PBKDF2_SALT: string = 'clipnest.passphrase.pbkdf2.salt.v2';

  static readonly ENC_KEY_SALT: string = 'clipnest.e2ee.salt.v1';
  static readonly ENC_KEY_INFO: string = 'clipnest.aesgcm.v1';

  static readonly BLOB_KEY_SALT: string = 'clipnest.blob.salt.v1';
  static readonly BLOB_KEY_INFO: string = 'clipnest.blob.aes256gcm';

  static readonly ROOM_AUTH_SALT: string = 'clipnest.room.auth.salt.v1';
  static readonly ROOM_AUTH_INFO: string = 'clipnest.room.auth';

  static readonly LAN_TAG_SALT: string = 'clipnest.lan.tag.salt.v1';
  static readonly LAN_TAG_INFO: string = 'clipnest.lan.tag';

  static readonly LAN_PSK_SALT: string = 'clipnest.lan.tls-psk.salt.v1';
  static readonly LAN_PSK_INFO: string = 'clipnest.lan.tls-psk.v1';

  private readonly keyProvider: MutableMasterKeyProvider;
  private readonly engine: CryptoEngine;

  constructor(keyProvider: MutableMasterKeyProvider, engine: CryptoEngine) {
    this.keyProvider = keyProvider;
    this.engine = engine;
  }

  /**
   * Derives a 256-bit master key from a user passphrase using PBKDF2-HMAC-SHA256
   * (600,000 iterations, salt `"clipnest.passphrase.pbkdf2.salt.v2"`).
   */
  static async deriveMasterKeyData(
    passphrase: string,
    engine: CryptoEngine,
    iterations: number = E2EECrypto.PASSPHRASE_PBKDF2_ITERATIONS
  ): Promise<Uint8Array> {
    const normalized = passphrase.trim();
    if (normalized.length === 0) {
      throw new E2EEError('invalidMasterKey', 'Passphrase cannot be empty');
    }
    try {
      return await engine.pbkdf2Sha256(
        utf8Encode(normalized),
        utf8Encode(E2EECrypto.PASSPHRASE_PBKDF2_SALT),
        iterations,
        32
      );
    } catch {
      throw new E2EEError('encryptionFailed', 'PBKDF2 key derivation failed');
    }
  }

  /**
   * Builds canonical blob AAD: `clipnest.blob:<lowercase-roomID>:<lowercase-blobID>`.
   */
  static blobAAD(roomID: string, blobID: string): Uint8Array {
    return utf8Encode(`clipnest.blob:${roomID.toLowerCase()}:${blobID.toLowerCase()}`);
  }

  /**
   * Strips optional `clipnest-key:` prefix and decodes a 32-byte Base64 master key.
   */
  static parseMasterKeyInput(input: string): Uint8Array {
    let cleaned = input.trim();
    if (cleaned.slice(0, SYNC_KEY_PREFIX.length).toLowerCase() === SYNC_KEY_PREFIX) {
      cleaned = cleaned.slice(SYNC_KEY_PREFIX.length).trim();
    }
    let raw: Uint8Array;
    try {
      raw = base64ToBytes(cleaned);
    } catch {
      throw new E2EEError('invalidMasterKey', 'Invalid Base64 sync key');
    }
    if (raw.length !== 32) {
      throw new E2EEError('invalidMasterKey', 'Sync key must decode to exactly 32 bytes');
    }
    return raw;
  }

  async exportMasterKeyBase64(): Promise<string> {
    const key = await this.loadValidMasterKey();
    return bytesToBase64(key);
  }

  async exportSyncKey(): Promise<string> {
    const b64 = await this.exportMasterKeyBase64();
    return `${SYNC_KEY_PREFIX}${b64}`;
  }

  async importMasterKeyBase64(base64OrSyncKey: string): Promise<void> {
    const rawData = E2EECrypto.parseMasterKeyInput(base64OrSyncKey);
    await this.keyProvider.replaceMasterKey(rawData);
  }

  async applyPassphrase(passphrase: string): Promise<void> {
    const trimmed = passphrase.trim();
    if (trimmed.length < E2EECrypto.MINIMUM_PASSPHRASE_LENGTH) {
      throw new E2EEError(
        'passphraseTooShort',
        `Passphrase must be at least ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} characters`
      );
    }
    const derived = await E2EECrypto.deriveMasterKeyData(trimmed, this.engine);
    await this.keyProvider.replaceMasterKey(derived);
  }

  async deriveEncryptionKey(): Promise<Uint8Array> {
    const masterKey = await this.loadValidMasterKey();
    return this.deriveEncryptionKeyFrom(masterKey);
  }

  async deriveBlobKey(): Promise<Uint8Array> {
    const masterKey = await this.loadValidMasterKey();
    return this.deriveBlobKeyFrom(masterKey);
  }

  async deriveRoomAuthToken(): Promise<string> {
    const masterKey = await this.loadValidMasterKey();
    return this.deriveRoomAuthTokenFrom(masterKey);
  }

  async deriveRoomID(): Promise<string> {
    const authToken = await this.deriveRoomAuthToken();
    return this.deriveRoomIDFromAuthToken(authToken);
  }

  async roomFingerprint(): Promise<string> {
    try {
      const roomID = await this.deriveRoomID();
      return roomID.slice(0, 8).toUpperCase();
    } catch {
      return 'KEY-ERR';
    }
  }

  async lanRoomTag(): Promise<string | undefined> {
    try {
      const masterKey = await this.loadValidMasterKey();
      return await this.deriveLANRoomTagFrom(masterKey);
    } catch {
      return undefined;
    }
  }

  async deriveLANPreSharedKey(): Promise<Uint8Array> {
    const masterKey = await this.loadValidMasterKey();
    return this.deriveLANPreSharedKeyFrom(masterKey);
  }

  async sessionCredentials(): Promise<SessionCredentials> {
    const masterKey = await this.loadValidMasterKey();
    const roomAuthToken = await this.deriveRoomAuthTokenFrom(masterKey);
    const roomID = await this.deriveRoomIDFromAuthToken(roomAuthToken);
    return { roomID, roomAuthToken };
  }

  async transportCredentials(): Promise<TransportCredentials> {
    const masterKey = await this.loadValidMasterKey();
    const roomAuthToken = await this.deriveRoomAuthTokenFrom(masterKey);
    const roomID = await this.deriveRoomIDFromAuthToken(roomAuthToken);
    const roomTag = await this.deriveLANRoomTagFrom(masterKey);
    const preSharedKey = await this.deriveLANPreSharedKeyFrom(masterKey);
    return {
      roomID,
      roomAuthToken,
      lan: {
        roomID,
        roomTag,
        preSharedKey,
      },
    };
  }

  async seal(
    item: ClipItem,
    senderDeviceID: string,
    options?: SealOptions
  ): Promise<SyncEnvelope> {
    const masterKey = await this.loadValidMasterKey();
    const encKey = await this.deriveEncryptionKeyFrom(masterKey);
    const roomAuthToken = await this.deriveRoomAuthTokenFrom(masterKey);
    const roomID = await this.deriveRoomIDFromAuthToken(roomAuthToken);

    const plaintext = utf8Encode(serializeClipItemJSON(item));
    const nonce = options?.nonce ?? (await this.engine.randomBytes(12));
    if (nonce.length !== 12) {
      throw new E2EEError('encryptionFailed', 'AES-GCM nonce must be 12 bytes');
    }

    let combined: Uint8Array;
    try {
      combined = await this.engine.aesGcmEncrypt(encKey, plaintext, nonce);
    } catch {
      throw new E2EEError('encryptionFailed', 'AES-256-GCM seal failed');
    }

    return createSyncEnvelope({
      version: SYNC_ENVELOPE_CURRENT_VERSION,
      messageID: options?.messageID,
      roomID,
      senderDeviceID,
      sentAt: options?.sentAt,
      ciphertext: combined,
    });
  }

  async open(envelope: SyncEnvelope): Promise<ClipItem> {
    if (envelope.version !== SYNC_ENVELOPE_CURRENT_VERSION) {
      throw new E2EEError(
        'unsupportedEnvelopeVersion',
        `Unsupported envelope version: ${envelope.version}`
      );
    }
    const masterKey = await this.loadValidMasterKey();
    const encKey = await this.deriveEncryptionKeyFrom(masterKey);
    try {
      const plaintext = await this.engine.aesGcmDecrypt(encKey, envelope.ciphertext);
      return deserializeClipItemJSON(utf8Decode(plaintext));
    } catch {
      throw new E2EEError('decryptionFailed', 'Failed to decrypt or decode SyncEnvelope');
    }
  }

  async sealBlob(
    data: Uint8Array,
    aad?: Uint8Array,
    nonce?: Uint8Array
  ): Promise<Uint8Array> {
    const masterKey = await this.loadValidMasterKey();
    const blobKey = await this.deriveBlobKeyFrom(masterKey);
    const iv = nonce ?? (await this.engine.randomBytes(12));
    if (iv.length !== 12) {
      throw new E2EEError('encryptionFailed', 'AES-GCM nonce must be 12 bytes');
    }
    try {
      return await this.engine.aesGcmEncrypt(
        blobKey,
        data,
        iv,
        aad && aad.length > 0 ? aad : undefined
      );
    } catch {
      throw new E2EEError('encryptionFailed', 'AES-256-GCM blob encryption failed');
    }
  }

  async openBlob(ciphertext: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    const masterKey = await this.loadValidMasterKey();
    const blobKey = await this.deriveBlobKeyFrom(masterKey);
    try {
      return await this.engine.aesGcmDecrypt(
        blobKey,
        ciphertext,
        aad && aad.length > 0 ? aad : undefined
      );
    } catch {
      throw new E2EEError('decryptionFailed', 'AES-256-GCM blob decryption failed');
    }
  }

  private async loadValidMasterKey(): Promise<Uint8Array> {
    const masterKey = await this.keyProvider.loadOrCreateMasterKey();
    if (masterKey.length !== 32) {
      throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    }
    return masterKey;
  }

  private async deriveEncryptionKeyFrom(masterKey: Uint8Array): Promise<Uint8Array> {
    return this.engine.hkdfSha256(
      masterKey,
      utf8Encode(E2EECrypto.ENC_KEY_SALT),
      utf8Encode(E2EECrypto.ENC_KEY_INFO),
      32
    );
  }

  private async deriveBlobKeyFrom(masterKey: Uint8Array): Promise<Uint8Array> {
    return this.engine.hkdfSha256(
      masterKey,
      utf8Encode(E2EECrypto.BLOB_KEY_SALT),
      utf8Encode(E2EECrypto.BLOB_KEY_INFO),
      32
    );
  }

  private async deriveRoomAuthTokenFrom(masterKey: Uint8Array): Promise<string> {
    const derived = await this.engine.hkdfSha256(
      masterKey,
      utf8Encode(E2EECrypto.ROOM_AUTH_SALT),
      utf8Encode(E2EECrypto.ROOM_AUTH_INFO),
      32
    );
    return bytesToHex(derived);
  }

  private async deriveRoomIDFromAuthToken(authToken: string): Promise<string> {
    const digest = await this.engine.sha256(utf8Encode(authToken));
    return bytesToHex(digest.subarray(0, 24));
  }

  private async deriveLANRoomTagFrom(masterKey: Uint8Array): Promise<string> {
    const derived = await this.engine.hkdfSha256(
      masterKey,
      utf8Encode(E2EECrypto.LAN_TAG_SALT),
      utf8Encode(E2EECrypto.LAN_TAG_INFO),
      6
    );
    return bytesToHex(derived);
  }

  private async deriveLANPreSharedKeyFrom(masterKey: Uint8Array): Promise<Uint8Array> {
    return this.engine.hkdfSha256(
      masterKey,
      utf8Encode(E2EECrypto.LAN_PSK_SALT),
      utf8Encode(E2EECrypto.LAN_PSK_INFO),
      32
    );
  }
}
