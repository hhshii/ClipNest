/**
 * Pluggable cryptographic engine abstraction (`HarmonyCryptoEngine` / `WebCryptoEngine`).
 * Both implementations produce byte-identical outputs matching Apple CryptoKit / CommonCrypto.
 */
export interface CryptoEngine {
  pbkdf2Sha256(password: Uint8Array, salt: Uint8Array, iterations: number, keyLength: number): Promise<Uint8Array>;
  hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, outputLength: number): Promise<Uint8Array>;
  sha256(data: Uint8Array): Promise<Uint8Array>;
  /** Returns Apple CryptoKit `combined` layout: `12B nonce || ciphertext || 16B tag`. */
  aesGcmEncrypt(key: Uint8Array, plaintext: Uint8Array, nonce: Uint8Array, aad?: Uint8Array): Promise<Uint8Array>;
  aesGcmDecrypt(key: Uint8Array, combined: Uint8Array, aad?: Uint8Array): Promise<Uint8Array>;
  randomBytes(length: number): Promise<Uint8Array>;
}
