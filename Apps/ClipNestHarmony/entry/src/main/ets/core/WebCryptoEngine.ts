import { CryptoEngine } from './CryptoEngine';
import { concatBytes, toArrayBuffer } from './Encoding';

/** WebCrypto-backed `CryptoEngine` for Bun tests, Node 20+, and browsers. */
export class WebCryptoEngine implements CryptoEngine {
  private readonly subtle: SubtleCrypto;

  constructor(cryptoProvider?: Crypto) {
    const target = cryptoProvider ?? globalThis.crypto;
    if (!target || !target.subtle) throw new Error('WebCrypto subtle API is unavailable in this runtime');
    this.subtle = target.subtle;
  }

  async pbkdf2Sha256(password: Uint8Array, salt: Uint8Array, iterations: number, keyLength: number): Promise<Uint8Array> {
    const base = await this.subtle.importKey('raw', toArrayBuffer(password), 'PBKDF2', false, ['deriveBits']);
    return new Uint8Array(await this.subtle.deriveBits(
      { name: 'PBKDF2', hash: 'SHA-256', salt: toArrayBuffer(salt), iterations }, base, keyLength * 8
    ));
  }

  async hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, outputLength: number): Promise<Uint8Array> {
    const base = await this.subtle.importKey('raw', toArrayBuffer(ikm), 'HKDF', false, ['deriveBits']);
    return new Uint8Array(await this.subtle.deriveBits(
      { name: 'HKDF', hash: 'SHA-256', salt: toArrayBuffer(salt), info: toArrayBuffer(info) }, base, outputLength * 8
    ));
  }

  async sha256(data: Uint8Array): Promise<Uint8Array> {
    return new Uint8Array(await this.subtle.digest('SHA-256', toArrayBuffer(data)));
  }

  async aesGcmEncrypt(key: Uint8Array, plaintext: Uint8Array, nonce: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    if (nonce.length !== 12) throw new Error('AES-256-GCM requires a 12-byte nonce');
    const k = await this.importAesKey(key, 'encrypt');
    const enc = new Uint8Array(await this.subtle.encrypt(this.gcmParams(nonce, aad), k, toArrayBuffer(plaintext)));
    return concatBytes([nonce, enc]);
  }

  async aesGcmDecrypt(key: Uint8Array, combined: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    if (combined.length < 28) throw new Error('AES-GCM combined payload too short');
    const k = await this.importAesKey(key, 'decrypt');
    const dec = await this.subtle.decrypt(
      this.gcmParams(combined.subarray(0, 12), aad), k, toArrayBuffer(combined.subarray(12))
    );
    return new Uint8Array(dec);
  }

  async randomBytes(length: number): Promise<Uint8Array> {
    return globalThis.crypto.getRandomValues(new Uint8Array(length));
  }

  private importAesKey(key: Uint8Array, usage: 'encrypt' | 'decrypt'): Promise<CryptoKey> {
    if (key.length !== 32) throw new Error('AES-256-GCM requires a 32-byte key');
    return this.subtle.importKey('raw', toArrayBuffer(key), 'AES-GCM', false, [usage]);
  }

  private gcmParams(nonce: Uint8Array, aad?: Uint8Array): AesGcmParams {
    const params: AesGcmParams = { name: 'AES-GCM', iv: toArrayBuffer(nonce), tagLength: 128 };
    if (aad && aad.length > 0) params.additionalData = toArrayBuffer(aad);
    return params;
  }
}
