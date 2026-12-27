import { ClipItem, deserializeClipItemJSON, serializeClipItemJSON, SYNC_KEY_PREFIX } from './ClipItem';
import { CryptoEngine } from './CryptoEngine';
import { base64ToBytes, bytesEqual, bytesToBase64, bytesToHex, utf8Decode, utf8Encode } from './Encoding';
import { createSyncEnvelope, SYNC_ENVELOPE_CURRENT_VERSION, SyncEnvelope } from './SyncEnvelope';

export type E2EEErrorCode =
  | 'invalidMasterKey' | 'passphraseTooShort' | 'encryptionFailed'
  | 'decryptionFailed' | 'unsupportedEnvelopeVersion' | 'keyStorageFailure';

export class E2EEError extends Error {
  readonly code: E2EEErrorCode;
  constructor(code: E2EEErrorCode, message: string) {
    super(message);
    this.name = 'E2EEError';
    this.code = code;
  }
}

export interface MasterKeyProvider { loadOrCreateMasterKey(): Promise<Uint8Array>; }
export interface MutableMasterKeyProvider extends MasterKeyProvider { replaceMasterKey(rawData: Uint8Array): Promise<void>; }
export interface SessionCredentials { roomID: string; roomAuthToken: string; }
export interface LANSessionCredentials { roomID: string; roomTag: string; preSharedKey: Uint8Array; }
export interface TransportCredentials { roomID: string; roomAuthToken: string; lan: LANSessionCredentials; }
export interface SealOptions { nonce?: Uint8Array; messageID?: string; sentAt?: Date; }

export class InMemoryKeyProvider implements MutableMasterKeyProvider {
  private storedKey?: Uint8Array;
  private readonly engine?: CryptoEngine;

  constructor(initialKey?: Uint8Array, engine?: CryptoEngine) {
    if (initialKey !== undefined) {
      if (initialKey.length !== 32) throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
      this.storedKey = initialKey.slice();
    }
    this.engine = engine;
  }

  async loadOrCreateMasterKey(): Promise<Uint8Array> {
    if (this.storedKey) return this.storedKey.slice();
    const gen = this.engine ? await this.engine.randomBytes(32) : globalThis.crypto?.getRandomValues(new Uint8Array(32));
    if (!gen || gen.length !== 32) throw new E2EEError('keyStorageFailure', 'Secure random source unavailable');
    if (!this.storedKey) this.storedKey = gen.slice();
    return this.storedKey.slice();
  }

  async replaceMasterKey(rawData: Uint8Array): Promise<void> {
    if (rawData.length !== 32) throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    this.storedKey = rawData.slice();
  }
}

interface DerivedKeyCache {
  masterKey: Uint8Array; encKey: Uint8Array; blobKey: Uint8Array;
  roomAuthToken: string; roomID: string; lanRoomTag: string; lanPSK: Uint8Array;
}

/** Swift-compatible E2EE engine with per-master-key HKDF subkey caching. */
export class E2EECrypto {
  static readonly MINIMUM_PASSPHRASE_LENGTH = 8;
  static readonly PASSPHRASE_PBKDF2_ITERATIONS = 600_000;
  static readonly PASSPHRASE_PBKDF2_SALT = 'clipnest.passphrase.pbkdf2.salt.v2';
  static readonly ENC_KEY_SALT = 'clipnest.e2ee.salt.v1';
  static readonly ENC_KEY_INFO = 'clipnest.aesgcm.v1';
  static readonly BLOB_KEY_SALT = 'clipnest.blob.salt.v1';
  static readonly BLOB_KEY_INFO = 'clipnest.blob.aes256gcm';
  static readonly ROOM_AUTH_SALT = 'clipnest.room.auth.salt.v1';
  static readonly ROOM_AUTH_INFO = 'clipnest.room.auth';
  static readonly LAN_TAG_SALT = 'clipnest.lan.tag.salt.v1';
  static readonly LAN_TAG_INFO = 'clipnest.lan.tag';
  static readonly LAN_PSK_SALT = 'clipnest.lan.tls-psk.salt.v1';
  static readonly LAN_PSK_INFO = 'clipnest.lan.tls-psk.v1';

  private readonly keyProvider: MutableMasterKeyProvider;
  private readonly engine: CryptoEngine;
  private derivedCache?: DerivedKeyCache;

  constructor(keyProvider: MutableMasterKeyProvider, engine: CryptoEngine) {
    this.keyProvider = keyProvider;
    this.engine = engine;
  }

  static async deriveMasterKeyData(passphrase: string, engine: CryptoEngine, iterations = E2EECrypto.PASSPHRASE_PBKDF2_ITERATIONS): Promise<Uint8Array> {
    const norm = passphrase.trim();
    if (!norm) throw new E2EEError('invalidMasterKey', 'Passphrase cannot be empty');
    try { return await engine.pbkdf2Sha256(utf8Encode(norm), utf8Encode(E2EECrypto.PASSPHRASE_PBKDF2_SALT), iterations, 32); }
    catch { throw new E2EEError('encryptionFailed', 'PBKDF2 key derivation failed'); }
  }

  static blobAAD(roomID: string, blobID: string): Uint8Array {
    return utf8Encode(`clipnest.blob:${roomID.toLowerCase()}:${blobID.toLowerCase()}`);
  }

  static parseMasterKeyInput(input: string): Uint8Array {
    let cleaned = input.trim();
    if (cleaned.slice(0, SYNC_KEY_PREFIX.length).toLowerCase() === SYNC_KEY_PREFIX) {
      cleaned = cleaned.slice(SYNC_KEY_PREFIX.length).trim();
    }
    let raw: Uint8Array;
    try { raw = base64ToBytes(cleaned); } catch { throw new E2EEError('invalidMasterKey', 'Invalid Base64 sync key'); }
    if (raw.length !== 32) throw new E2EEError('invalidMasterKey', 'Sync key must decode to exactly 32 bytes');
    return raw;
  }

  async exportMasterKeyBase64(): Promise<string> { return bytesToBase64(await this.loadValidMasterKey()); }
  async exportSyncKey(): Promise<string> { return `${SYNC_KEY_PREFIX}${await this.exportMasterKeyBase64()}`; }

  async importMasterKeyBase64(base64OrSyncKey: string): Promise<void> {
    await this.keyProvider.replaceMasterKey(E2EECrypto.parseMasterKeyInput(base64OrSyncKey));
    this.derivedCache = undefined;
  }

  async applyPassphrase(passphrase: string): Promise<void> {
    const trimmed = passphrase.trim();
    if (trimmed.length < E2EECrypto.MINIMUM_PASSPHRASE_LENGTH) {
      throw new E2EEError('passphraseTooShort', `Passphrase must be at least ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} characters`);
    }
    await this.keyProvider.replaceMasterKey(await E2EECrypto.deriveMasterKeyData(trimmed, this.engine));
    this.derivedCache = undefined;
  }

  async deriveEncryptionKey(): Promise<Uint8Array> { return (await this.derivedKeys()).encKey.slice(); }
  async deriveBlobKey(): Promise<Uint8Array> { return (await this.derivedKeys()).blobKey.slice(); }
  async deriveRoomAuthToken(): Promise<string> { return (await this.derivedKeys()).roomAuthToken; }
  async deriveRoomID(): Promise<string> { return (await this.derivedKeys()).roomID; }
  async deriveLANPreSharedKey(): Promise<Uint8Array> { return (await this.derivedKeys()).lanPSK.slice(); }
  async roomFingerprint(): Promise<string> { try { return (await this.derivedKeys()).roomID.slice(0, 8).toUpperCase(); } catch { return 'KEY-ERR'; } }
  async lanRoomTag(): Promise<string | undefined> { try { return (await this.derivedKeys()).lanRoomTag; } catch { return undefined; } }

  async sessionCredentials(): Promise<SessionCredentials> {
    const k = await this.derivedKeys();
    return { roomID: k.roomID, roomAuthToken: k.roomAuthToken };
  }

  async transportCredentials(): Promise<TransportCredentials> {
    const k = await this.derivedKeys();
    return {
      roomID: k.roomID, roomAuthToken: k.roomAuthToken,
      lan: { roomID: k.roomID, roomTag: k.lanRoomTag, preSharedKey: k.lanPSK.slice() },
    };
  }

  async seal(item: ClipItem, senderDeviceID: string, options?: SealOptions): Promise<SyncEnvelope> {
    const k = await this.derivedKeys();
    const ciphertext = await this.aesEncrypt(k.encKey, utf8Encode(serializeClipItemJSON(item)), undefined, options?.nonce);
    return createSyncEnvelope({
      version: SYNC_ENVELOPE_CURRENT_VERSION, messageID: options?.messageID,
      roomID: k.roomID, senderDeviceID, sentAt: options?.sentAt, ciphertext,
    });
  }

  async open(envelope: SyncEnvelope): Promise<ClipItem> {
    if (envelope.version !== SYNC_ENVELOPE_CURRENT_VERSION) {
      throw new E2EEError('unsupportedEnvelopeVersion', `Unsupported envelope version: ${envelope.version}`);
    }
    const plaintext = await this.aesDecrypt((await this.derivedKeys()).encKey, envelope.ciphertext);
    try { return deserializeClipItemJSON(utf8Decode(plaintext)); }
    catch { throw new E2EEError('decryptionFailed', 'Failed to decode SyncEnvelope'); }
  }

  async sealBlob(data: Uint8Array, aad?: Uint8Array, nonce?: Uint8Array): Promise<Uint8Array> {
    return this.aesEncrypt((await this.derivedKeys()).blobKey, data, aad, nonce);
  }

  async openBlob(ciphertext: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    return this.aesDecrypt((await this.derivedKeys()).blobKey, ciphertext, aad);
  }

  private async aesEncrypt(key: Uint8Array, plaintext: Uint8Array, aad?: Uint8Array, nonce?: Uint8Array): Promise<Uint8Array> {
    const iv = nonce ?? (await this.engine.randomBytes(12));
    if (iv.length !== 12) throw new E2EEError('encryptionFailed', 'AES-GCM nonce must be 12 bytes');
    try { return await this.engine.aesGcmEncrypt(key, plaintext, iv, aad && aad.length > 0 ? aad : undefined); }
    catch { throw new E2EEError('encryptionFailed', 'AES-256-GCM encryption failed'); }
  }

  private async aesDecrypt(key: Uint8Array, combined: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    try { return await this.engine.aesGcmDecrypt(key, combined, aad && aad.length > 0 ? aad : undefined); }
    catch { throw new E2EEError('decryptionFailed', 'AES-256-GCM decryption failed'); }
  }

  private async loadValidMasterKey(): Promise<Uint8Array> {
    const masterKey = await this.keyProvider.loadOrCreateMasterKey();
    if (masterKey.length !== 32) throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    return masterKey;
  }

  private async derivedKeys(): Promise<DerivedKeyCache> {
    const masterKey = await this.loadValidMasterKey();
    if (this.derivedCache && bytesEqual(this.derivedCache.masterKey, masterKey)) return this.derivedCache;
    const hkdf = (salt: string, info: string, len: number): Promise<Uint8Array> =>
      this.engine.hkdfSha256(masterKey, utf8Encode(salt), utf8Encode(info), len);
    const derived = await Promise.all([
      hkdf(E2EECrypto.ENC_KEY_SALT, E2EECrypto.ENC_KEY_INFO, 32),
      hkdf(E2EECrypto.BLOB_KEY_SALT, E2EECrypto.BLOB_KEY_INFO, 32),
      hkdf(E2EECrypto.ROOM_AUTH_SALT, E2EECrypto.ROOM_AUTH_INFO, 32),
      hkdf(E2EECrypto.LAN_TAG_SALT, E2EECrypto.LAN_TAG_INFO, 6),
      hkdf(E2EECrypto.LAN_PSK_SALT, E2EECrypto.LAN_PSK_INFO, 32),
    ]);
    const roomAuthToken = bytesToHex(derived[2]);
    const roomID = bytesToHex((await this.engine.sha256(utf8Encode(roomAuthToken))).subarray(0, 24));
    this.derivedCache = {
      masterKey: masterKey.slice(), encKey: derived[0], blobKey: derived[1],
      roomAuthToken, roomID, lanRoomTag: bytesToHex(derived[3]), lanPSK: derived[4],
    };
    return this.derivedCache;
  }
}
