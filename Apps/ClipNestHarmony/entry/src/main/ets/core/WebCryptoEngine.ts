import { CryptoEngine } from './CryptoEngine';
import { concatBytes } from './Encoding';

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

/**
 * WebCrypto-backed `CryptoEngine` implementation.
 * Runs natively on Bun (`bun test`), Node 20+, and browsers without external dependencies.
 */
export class WebCryptoEngine implements CryptoEngine {
  private readonly subtle: SubtleCrypto;

  constructor(cryptoProvider?: Crypto) {
    const target = cryptoProvider ?? globalThis.crypto;
    if (!target || !target.subtle) {
      throw new Error('WebCrypto subtle API is unavailable in this runtime');
    }
    this.subtle = target.subtle;
  }

  async pbkdf2Sha256(
    password: Uint8Array,
    salt: Uint8Array,
    iterations: number,
    keyLength: number
  ): Promise<Uint8Array> {
    const baseKey = await this.subtle.importKey(
      'raw',
      toArrayBuffer(password),
      { name: 'PBKDF2' },
      false,
      ['deriveBits']
    );
    const derived = await this.subtle.deriveBits(
      {
        name: 'PBKDF2',
        hash: 'SHA-256',
        salt: toArrayBuffer(salt),
        iterations,
      },
      baseKey,
      keyLength * 8
    );
    return new Uint8Array(derived);
  }

  async hkdfSha256(
    ikm: Uint8Array,
    salt: Uint8Array,
    info: Uint8Array,
    outputLength: number
  ): Promise<Uint8Array> {
    const baseKey = await this.subtle.importKey(
      'raw',
      toArrayBuffer(ikm),
      { name: 'HKDF' },
      false,
      ['deriveBits']
    );
    const derived = await this.subtle.deriveBits(
      {
        name: 'HKDF',
        hash: 'SHA-256',
        salt: toArrayBuffer(salt),
        info: toArrayBuffer(info),
      },
      baseKey,
      outputLength * 8
    );
    return new Uint8Array(derived);
  }

  async sha256(data: Uint8Array): Promise<Uint8Array> {
    const digest = await this.subtle.digest('SHA-256', toArrayBuffer(data));
    return new Uint8Array(digest);
  }

  async aesGcmEncrypt(
    key: Uint8Array,
    plaintext: Uint8Array,
    nonce: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array> {
    if (key.length !== 32) {
      throw new Error('AES-256-GCM requires a 32-byte key');
    }
    if (nonce.length !== 12) {
      throw new Error('AES-256-GCM requires a 12-byte nonce');
    }
    const cryptoKey = await this.subtle.importKey(
      'raw',
      toArrayBuffer(key),
      { name: 'AES-GCM' },
      false,
      ['encrypt']
    );
    const params: AesGcmParams =
      aad && aad.length > 0
        ? {
            name: 'AES-GCM',
            iv: toArrayBuffer(nonce),
            additionalData: toArrayBuffer(aad),
            tagLength: 128,
          }
        : {
            name: 'AES-GCM',
            iv: toArrayBuffer(nonce),
            tagLength: 128,
          };
    const encryptedWithTag = new Uint8Array(
      await this.subtle.encrypt(params, cryptoKey, toArrayBuffer(plaintext))
    );
    // WebCrypto AES-GCM output is `ciphertext || 16B tag`, so prepending `nonce` yields Apple CryptoKit `combined`.
    return concatBytes([nonce, encryptedWithTag]);
  }

  async aesGcmDecrypt(
    key: Uint8Array,
    combined: Uint8Array,
    aad?: Uint8Array
  ): Promise<Uint8Array> {
    if (key.length !== 32) {
      throw new Error('AES-256-GCM requires a 32-byte key');
    }
    if (combined.length < 28) {
      throw new Error('AES-GCM combined payload too short');
    }
    const nonce = combined.slice(0, 12);
    const ciphertextAndTag = combined.slice(12);
    const cryptoKey = await this.subtle.importKey(
      'raw',
      toArrayBuffer(key),
      { name: 'AES-GCM' },
      false,
      ['decrypt']
    );
    const params: AesGcmParams =
      aad && aad.length > 0
        ? {
            name: 'AES-GCM',
            iv: toArrayBuffer(nonce),
            additionalData: toArrayBuffer(aad),
            tagLength: 128,
          }
        : {
            name: 'AES-GCM',
            iv: toArrayBuffer(nonce),
            tagLength: 128,
          };
    const decrypted = await this.subtle.decrypt(params, cryptoKey, toArrayBuffer(ciphertextAndTag));
    return new Uint8Array(decrypted);
  }

  async randomBytes(length: number): Promise<Uint8Array> {
    const out = new Uint8Array(length);
    globalThis.crypto.getRandomValues(out);
    return out;
  }
}
