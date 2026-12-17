/**
 * Node-API / ohos-rs TypeScript declarations for `libclipnest_ffi.so`
 * backed by `crates/clipnest-ffi` (`clipnest_core.h`).
 */

export interface NativeDerivedSubkeys {
  /** 32-byte AES-256-GCM envelope encryption key. */
  encKey: Uint8Array;
  /** 32-byte AES-256-GCM blob encryption key. */
  blobKey: Uint8Array;
  /** 32-byte LAN pre-shared key. */
  lanPsk: Uint8Array;
  /** 64-character lowercase hex room auth token. */
  roomAuthToken: string;
  /** 48-character lowercase hex room ID. */
  roomId: string;
  /** 12-character lowercase hex LAN room tag. */
  lanRoomTag: string;
  /** 8-character uppercase hex room fingerprint. */
  roomFingerprint: string;
}

/**
 * Returns the native Rust core ABI version (1 when operational).
 * Maps to `cn_core_version()`.
 */
export declare function coreVersion(): number;

/**
 * Derives a 32-byte master key via PBKDF2-HMAC-SHA256 (600,000 iterations, ClipNest v1 salt).
 * Maps to `cn_pbkdf2_v1`.
 */
export declare function pbkdf2V1(passphrase: Uint8Array): Uint8Array;

/**
 * Derives a 32-byte master key via Argon2id (RFC 9106).
 * Maps to `cn_argon2id_v2`.
 */
export declare function argon2idV2(
  passphrase: Uint8Array,
  salt: Uint8Array,
  mKib: number,
  tCost: number,
  pLanes: number
): Uint8Array;

/**
 * Derives all domain-separated ClipNest subkeys and room identifiers from a 32-byte master key.
 * Maps to `cn_derive_subkeys`.
 */
export declare function deriveSubkeys(master32: Uint8Array): NativeDerivedSubkeys;

/**
 * Encrypts plaintext with AES-256-GCM and returns `12B nonce || ciphertext || 16B tag`.
 * Pass `null` for `nonce12` to generate a random 12-byte nonce in Rust.
 * Maps to `cn_aes_gcm_seal`.
 */
export declare function aesGcmSeal(
  key32: Uint8Array,
  nonce12: Uint8Array | null,
  plaintext: Uint8Array,
  aad: Uint8Array
): Uint8Array;

/**
 * Decrypts a combined AES-256-GCM payload (`12B nonce || ciphertext || 16B tag`) with optional AAD.
 * Maps to `cn_aes_gcm_open`.
 */
export declare function aesGcmOpen(
  key32: Uint8Array,
  combined: Uint8Array,
  aad: Uint8Array
): Uint8Array;

/**
 * Computes the 64-character lowercase hex SHA-256 content hash for a clipboard item.
 * Maps to `cn_compute_content_hash`.
 */
export declare function computeContentHash(
  kind: string,
  text: string | null,
  payload: Uint8Array | null
): string;

/**
 * Classifies clipboard text and returns UTF-8 JSON `{"kind":"...","cleanedText":"...","tags":[...]}`.
 * Maps to `cn_classify_text`.
 */
export declare function classifyText(text: string): string;

/**
 * Returns `true` when `text` matches a ClipNest secret prefix that must never sync.
 * Maps to `cn_is_excluded_secret`.
 */
export declare function isExcludedSecret(text: string): boolean;
