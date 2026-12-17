import { CryptoEngine } from '../core/CryptoEngine';
import { ClipContentKind } from '../core/ClipItem';
import { ClassificationResult, cleanTrackingParameters, classifyText as fallbackClassifyText } from '../core/ContentClassifier';
import { utf8Encode } from '../core/Encoding';

export interface RustDerivedSubkeys {
  encKey: Uint8Array;
  blobKey: Uint8Array;
  lanPsk: Uint8Array;
  roomAuthToken: string;
  roomId: string;
  lanRoomTag: string;
  roomFingerprint: string;
}

export interface RustClassificationResult extends ClassificationResult {
  cleanedText: string;
}

interface NativeClipNestFFI {
  coreVersion(): number;
  pbkdf2V1(passphrase: Uint8Array): Uint8Array;
  argon2idV2(
    passphrase: Uint8Array,
    salt: Uint8Array,
    mKib: number,
    tCost: number,
    pLanes: number
  ): Uint8Array;
  deriveSubkeys(master32: Uint8Array): RustDerivedSubkeys;
  aesGcmSeal(
    key32: Uint8Array,
    nonce12: Uint8Array | null,
    plaintext: Uint8Array,
    aad: Uint8Array
  ): Uint8Array;
  aesGcmOpen(key32: Uint8Array, combined: Uint8Array, aad: Uint8Array): Uint8Array;
  computeContentHash(kind: string, text: string | null, payload: Uint8Array | null): string;
  classifyText(text: string): string;
  isExcludedSecret(text: string): boolean;
}

interface NapiLoaderGlobal {
  requireNapi?: (moduleName: string) => NativeClipNestFFI | undefined;
}

const DEFAULT_ARGON2_MEMORY_KIB = 65536;
const DEFAULT_ARGON2_TIME_COST = 3;
const DEFAULT_ARGON2_PARALLELISM = 1;
const PBKDF2_V1_ITERATIONS = 600000;
const PBKDF2_V1_SALT = 'clipnest.passphrase.pbkdf2.salt.v2';

function loadNativeModule(): NativeClipNestFFI | null {
  try {
    const loader = (globalThis as NapiLoaderGlobal).requireNapi;
    if (typeof loader !== 'function') {
      return null;
    }
    const mod = loader('clipnest_ffi');
    if (!mod || typeof mod.coreVersion !== 'function') {
      return null;
    }
    return mod.coreVersion() > 0 ? mod : null;
  } catch {
    return null;
  }
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

const PBKDF2_V1_SALT_BYTES: Uint8Array = utf8Encode(PBKDF2_V1_SALT);

/**
 * ArkTS wrapper around the ClipNest Rust shared core Node-API module (`libclipnest_ffi.so`).
 *
 * When `libclipnest_ffi.so` is not bundled or cannot be loaded (e.g., Previewer, Bun tests,
 * or non-native builds), `isAvailable()` returns `false` and callers fall back cleanly to
 * `HarmonyCryptoEngine` / `WebCryptoEngine` and TypeScript `ContentClassifier`.
 */
export class RustCoreBridge {
  private static cachedModule: NativeClipNestFFI | null | undefined = undefined;

  private static resolveModule(): NativeClipNestFFI | null {
    if (RustCoreBridge.cachedModule === undefined) {
      RustCoreBridge.cachedModule = loadNativeModule();
    }
    return RustCoreBridge.cachedModule;
  }

  static isAvailable(): boolean {
    return RustCoreBridge.resolveModule() !== null;
  }

  static coreVersion(): number {
    const mod = RustCoreBridge.resolveModule();
    return mod ? mod.coreVersion() : 0;
  }

  static pbkdf2V1(passphrase: Uint8Array): Uint8Array {
    const mod = RustCoreBridge.requireModule();
    return new Uint8Array(mod.pbkdf2V1(passphrase));
  }

  static argon2idV2(
    passphrase: Uint8Array,
    salt: Uint8Array,
    mKib: number = DEFAULT_ARGON2_MEMORY_KIB,
    tCost: number = DEFAULT_ARGON2_TIME_COST,
    pLanes: number = DEFAULT_ARGON2_PARALLELISM
  ): Uint8Array {
    const mod = RustCoreBridge.requireModule();
    return new Uint8Array(mod.argon2idV2(passphrase, salt, mKib, tCost, pLanes));
  }

  static deriveSubkeys(master32: Uint8Array): RustDerivedSubkeys {
    if (master32.length !== 32) {
      throw new Error(`Master key must be 32 bytes, got ${master32.length}`);
    }
    const mod = RustCoreBridge.requireModule();
    const res = mod.deriveSubkeys(master32);
    return {
      encKey: new Uint8Array(res.encKey),
      blobKey: new Uint8Array(res.blobKey),
      lanPsk: new Uint8Array(res.lanPsk),
      roomAuthToken: res.roomAuthToken,
      roomId: res.roomId,
      lanRoomTag: res.lanRoomTag,
      roomFingerprint: res.roomFingerprint,
    };
  }

  static aesGcmSeal(
    key32: Uint8Array,
    nonce12: Uint8Array | null,
    plaintext: Uint8Array,
    aad: Uint8Array = new Uint8Array(0)
  ): Uint8Array {
    if (key32.length !== 32) {
      throw new Error(`AES-256-GCM key must be 32 bytes, got ${key32.length}`);
    }
    if (nonce12 !== null && nonce12.length !== 12) {
      throw new Error(`AES-GCM nonce must be null or 12 bytes, got ${nonce12.length}`);
    }
    const mod = RustCoreBridge.requireModule();
    return new Uint8Array(mod.aesGcmSeal(key32, nonce12, plaintext, aad));
  }

  static aesGcmOpen(
    key32: Uint8Array,
    combined: Uint8Array,
    aad: Uint8Array = new Uint8Array(0)
  ): Uint8Array {
    if (key32.length !== 32) {
      throw new Error(`AES-256-GCM key must be 32 bytes, got ${key32.length}`);
    }
    if (combined.length < 28) {
      throw new Error(`AES-GCM combined payload too short: ${combined.length}`);
    }
    const mod = RustCoreBridge.requireModule();
    return new Uint8Array(mod.aesGcmOpen(key32, combined, aad));
  }

  static computeContentHash(
    kind: string,
    text: string | null,
    payload: Uint8Array | null
  ): string {
    const mod = RustCoreBridge.requireModule();
    return mod.computeContentHash(kind, text, payload);
  }

  static classifyText(text: string): RustClassificationResult {
    const mod = RustCoreBridge.resolveModule();
    if (!mod) {
      const fallback = fallbackClassifyText(text);
      const cleaned = fallback.kind === 'url' ? cleanTrackingParameters(text) : text;
      return {
        kind: fallback.kind,
        cleanedText: cleaned,
        tags: fallback.tags,
      };
    }
    const rawJson = mod.classifyText(text);
    const parsed = JSON.parse(rawJson) as RustClassificationResult;
    return {
      kind: parsed.kind as ClipContentKind,
      cleanedText: parsed.cleanedText,
      tags: Array.isArray(parsed.tags) ? parsed.tags : [],
    };
  }

  static isExcludedSecret(text: string): boolean {
    const mod = RustCoreBridge.resolveModule();
    if (!mod) {
      const normalized = text.trim().toLowerCase();
      return (
        normalized.startsWith('clipnest-key:') ||
        normalized.startsWith('clipnest-pair://') ||
        normalized.startsWith('clipnest-kdf2:')
      );
    }
    return mod.isExcludedSecret(text);
  }

  private static requireModule(): NativeClipNestFFI {
    const mod = RustCoreBridge.resolveModule();
    if (!mod) {
      throw new Error('libclipnest_ffi.so is not available in this runtime');
    }
    return mod;
  }
}

/**
 * `CryptoEngine` decorator that accelerates supported operations through `RustCoreBridge`
 * when `libclipnest_ffi.so` is loaded, and falls back seamlessly to the wrapped
 * `HarmonyCryptoEngine` or `WebCryptoEngine` otherwise.
 */
export class RustAcceleratedCryptoEngine implements CryptoEngine {
  private readonly fallback: CryptoEngine;

  constructor(fallback: CryptoEngine) {
    this.fallback = fallback;
  }

  async pbkdf2Sha256(
    password: Uint8Array,
    salt: Uint8Array,
    iterations: number,
    keyLength: number
  ): Promise<Uint8Array> {
    if (
      RustCoreBridge.isAvailable() &&
      iterations === PBKDF2_V1_ITERATIONS &&
      keyLength === 32 &&
      bytesEqual(salt, PBKDF2_V1_SALT_BYTES)
    ) {
      return RustCoreBridge.pbkdf2V1(password);
    }
    return this.fallback.pbkdf2Sha256(password, salt, iterations, keyLength);
  }

  async hkdfSha256(
    ikm: Uint8Array,
    salt: Uint8Array,
    info: Uint8Array,
    outputLength: number
  ): Promise<Uint8Array> {
    return this.fallback.hkdfSha256(ikm, salt, info, outputLength);
  }

  async sha256(data: Uint8Array): Promise<Uint8Array> {
    return this.fallback.sha256(data);
  }

  async aesGcmEncrypt(
    key: Uint8Array,
    plaintext: Uint8Array,
    nonce: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array> {
    if (RustCoreBridge.isAvailable()) {
      return RustCoreBridge.aesGcmSeal(key, nonce, plaintext, aad ?? new Uint8Array(0));
    }
    return this.fallback.aesGcmEncrypt(key, plaintext, nonce, aad);
  }

  async aesGcmDecrypt(
    key: Uint8Array,
    combined: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array> {
    if (RustCoreBridge.isAvailable()) {
      return RustCoreBridge.aesGcmOpen(key, combined, aad ?? new Uint8Array(0));
    }
    return this.fallback.aesGcmDecrypt(key, combined, aad);
  }

  async randomBytes(length: number): Promise<Uint8Array> {
    return this.fallback.randomBytes(length);
  }
}
