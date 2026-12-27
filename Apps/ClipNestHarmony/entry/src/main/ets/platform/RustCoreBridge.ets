import { ClipContentKind, isExcludedSecretText } from '../core/ClipItem';
import { ClassificationResult, cleanTrackingParameters, classifyText as fallbackClassifyText } from '../core/ContentClassifier';
import { CryptoEngine } from '../core/CryptoEngine';
import { E2EECrypto } from '../core/E2EECrypto';
import { bytesEqual, utf8Encode } from '../core/Encoding';

export interface RustDerivedSubkeys {
  encKey: Uint8Array; blobKey: Uint8Array; lanPsk: Uint8Array;
  roomAuthToken: string; roomId: string; lanRoomTag: string; roomFingerprint: string;
}
export interface RustClassificationResult extends ClassificationResult { cleanedText: string; }

interface NativeClipNestFFI {
  coreVersion(): number;
  pbkdf2V1(passphrase: Uint8Array): Uint8Array;
  argon2idV2(passphrase: Uint8Array, salt: Uint8Array, mKib: number, tCost: number, pLanes: number): Uint8Array;
  deriveSubkeys(master32: Uint8Array): RustDerivedSubkeys;
  aesGcmSeal(key32: Uint8Array, nonce12: Uint8Array | null, plaintext: Uint8Array, aad: Uint8Array): Uint8Array;
  aesGcmOpen(key32: Uint8Array, combined: Uint8Array, aad: Uint8Array): Uint8Array;
  computeContentHash(kind: string, text: string | null, payload: Uint8Array | null): string;
  classifyText(text: string): string;
  isExcludedSecret(text: string): boolean;
}
interface NapiLoaderGlobal { requireNapi?: (moduleName: string) => NativeClipNestFFI | undefined; }

const PBKDF2_V1_SALT_BYTES = utf8Encode(E2EECrypto.PASSPHRASE_PBKDF2_SALT);
const assertKey32 = (k: Uint8Array, label: string): void => {
  if (k.length !== 32) throw new Error(`${label} must be 32 bytes, got ${k.length}`);
};

/** ArkTS wrapper around the Rust shared core N-API module (`libclipnest_ffi.so`). */
export class RustCoreBridge {
  private static cachedModule: NativeClipNestFFI | null | undefined = undefined;

  private static resolveModule(): NativeClipNestFFI | null {
    if (RustCoreBridge.cachedModule === undefined) {
      try {
        const loader = (globalThis as NapiLoaderGlobal).requireNapi;
        const mod = typeof loader === 'function' ? loader('clipnest_ffi') : undefined;
        RustCoreBridge.cachedModule = mod && typeof mod.coreVersion === 'function' && mod.coreVersion() > 0 ? mod : null;
      } catch { RustCoreBridge.cachedModule = null; }
    }
    return RustCoreBridge.cachedModule;
  }

  private static requireModule(): NativeClipNestFFI {
    const mod = RustCoreBridge.resolveModule();
    if (!mod) throw new Error('libclipnest_ffi.so is not available in this runtime');
    return mod;
  }

  static isAvailable(): boolean { return RustCoreBridge.resolveModule() !== null; }
  static coreVersion(): number { return RustCoreBridge.resolveModule()?.coreVersion() ?? 0; }
  static pbkdf2V1(passphrase: Uint8Array): Uint8Array { return new Uint8Array(RustCoreBridge.requireModule().pbkdf2V1(passphrase)); }
  static argon2idV2(passphrase: Uint8Array, salt: Uint8Array, mKib = 65536, tCost = 3, pLanes = 1): Uint8Array {
    return new Uint8Array(RustCoreBridge.requireModule().argon2idV2(passphrase, salt, mKib, tCost, pLanes));
  }
  static computeContentHash(kind: string, text: string | null, payload: Uint8Array | null): string {
    return RustCoreBridge.requireModule().computeContentHash(kind, text, payload);
  }
  static isExcludedSecret(text: string): boolean {
    const mod = RustCoreBridge.resolveModule();
    return mod ? mod.isExcludedSecret(text) : isExcludedSecretText(text);
  }

  static deriveSubkeys(master32: Uint8Array): RustDerivedSubkeys {
    assertKey32(master32, 'Master key');
    const r = RustCoreBridge.requireModule().deriveSubkeys(master32);
    return {
      encKey: new Uint8Array(r.encKey), blobKey: new Uint8Array(r.blobKey), lanPsk: new Uint8Array(r.lanPsk),
      roomAuthToken: r.roomAuthToken, roomId: r.roomId, lanRoomTag: r.lanRoomTag, roomFingerprint: r.roomFingerprint,
    };
  }

  static aesGcmSeal(key32: Uint8Array, nonce12: Uint8Array | null, plaintext: Uint8Array, aad = new Uint8Array(0)): Uint8Array {
    assertKey32(key32, 'AES-256-GCM key');
    if (nonce12 !== null && nonce12.length !== 12) throw new Error(`AES-GCM nonce must be null or 12 bytes, got ${nonce12.length}`);
    return new Uint8Array(RustCoreBridge.requireModule().aesGcmSeal(key32, nonce12, plaintext, aad));
  }

  static aesGcmOpen(key32: Uint8Array, combined: Uint8Array, aad = new Uint8Array(0)): Uint8Array {
    assertKey32(key32, 'AES-256-GCM key');
    if (combined.length < 28) throw new Error(`AES-GCM combined payload too short: ${combined.length}`);
    return new Uint8Array(RustCoreBridge.requireModule().aesGcmOpen(key32, combined, aad));
  }

  static classifyText(text: string): RustClassificationResult {
    const mod = RustCoreBridge.resolveModule();
    if (!mod) {
      const fb = fallbackClassifyText(text);
      return { kind: fb.kind, cleanedText: fb.kind === 'url' ? cleanTrackingParameters(text) : text, tags: fb.tags };
    }
    const p = JSON.parse(mod.classifyText(text)) as RustClassificationResult;
    return { kind: p.kind as ClipContentKind, cleanedText: p.cleanedText, tags: Array.isArray(p.tags) ? p.tags : [] };
  }
}

/** `CryptoEngine` decorator accelerating PBKDF2 & AES-GCM via `RustCoreBridge` when loaded. */
export class RustAcceleratedCryptoEngine implements CryptoEngine {
  private readonly fallback: CryptoEngine;
  constructor(fallback: CryptoEngine) { this.fallback = fallback; }

  async pbkdf2Sha256(password: Uint8Array, salt: Uint8Array, iterations: number, keyLength: number): Promise<Uint8Array> {
    return RustCoreBridge.isAvailable() && iterations === E2EECrypto.PASSPHRASE_PBKDF2_ITERATIONS &&
      keyLength === 32 && bytesEqual(salt, PBKDF2_V1_SALT_BYTES)
      ? RustCoreBridge.pbkdf2V1(password) : this.fallback.pbkdf2Sha256(password, salt, iterations, keyLength);
  }
  hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, len: number): Promise<Uint8Array> { return this.fallback.hkdfSha256(ikm, salt, info, len); }
  sha256(data: Uint8Array): Promise<Uint8Array> { return this.fallback.sha256(data); }
  randomBytes(length: number): Promise<Uint8Array> { return this.fallback.randomBytes(length); }
  async aesGcmEncrypt(key: Uint8Array, plaintext: Uint8Array, nonce: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    return RustCoreBridge.isAvailable() ? RustCoreBridge.aesGcmSeal(key, nonce, plaintext, aad ?? new Uint8Array(0)) : this.fallback.aesGcmEncrypt(key, plaintext, nonce, aad);
  }
  async aesGcmDecrypt(key: Uint8Array, combined: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    return RustCoreBridge.isAvailable() ? RustCoreBridge.aesGcmOpen(key, combined, aad ?? new Uint8Array(0)) : this.fallback.aesGcmDecrypt(key, combined, aad);
  }
}
