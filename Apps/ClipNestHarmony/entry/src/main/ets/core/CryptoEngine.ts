/**
 * Pluggable cryptographic engine abstraction for ClipNest.
 *
 * - HarmonyOS NEXT production runtime: `HarmonyCryptoEngine` (`@kit.CryptoArchitectureKit`)
 * - Bun / WebCrypto verification runtime: `WebCryptoEngine` (`globalThis.crypto.subtle`)
 *
 * Both implementations MUST produce byte-identical outputs matching Apple CryptoKit / CommonCrypto.
 */
export interface CryptoEngine {
  /**
   * Derives `keyLength` bytes using PBKDF2-HMAC-SHA256.
   */
  pbkdf2Sha256(
    password: Uint8Array,
    salt: Uint8Array,
    iterations: number,
    keyLength: number
  ): Promise<Uint8Array>;

  /**
   * Derives `outputLength` bytes using HKDF-SHA256 (RFC 5869 Extract + Expand).
   */
  hkdfSha256(
    ikm: Uint8Array,
    salt: Uint8Array,
    info: Uint8Array,
    outputLength: number
  ): Promise<Uint8Array>;

  /**
   * Computes a 32-byte SHA-256 digest.
   */
  sha256(data: Uint8Array): Promise<Uint8Array>;

  /**
   * Encrypts `plaintext` with AES-256-GCM using a 32-byte `key` and 12-byte `nonce`.
   * Returns Apple CryptoKit `AES.GCM.SealedBox.combined` layout:
   * `12-byte nonce || ciphertext || 16-byte authentication tag`.
   */
  aesGcmEncrypt(
    key: Uint8Array,
    plaintext: Uint8Array,
    nonce: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array>;

  /**
   * Decrypts an AES-256-GCM `combined` buffer (`12B nonce || ciphertext || 16B tag`)
   * using a 32-byte `key` and optional `aad`. Throws if authentication fails.
   */
  aesGcmDecrypt(
    key: Uint8Array,
    combined: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array>;

  /**
   * Generates `length` cryptographically secure random bytes.
   */
  randomBytes(length: number): Promise<Uint8Array>;
}
