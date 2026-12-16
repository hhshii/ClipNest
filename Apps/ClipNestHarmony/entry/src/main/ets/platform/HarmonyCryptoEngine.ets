import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CryptoEngine } from '../core/CryptoEngine';
import { concatBytes } from '../core/Encoding';

/**
 * Production HarmonyOS NEXT cryptographic engine backed by `@kit.CryptoArchitectureKit`.
 *
 * Implements PBKDF2-HMAC-SHA256, HKDF-SHA256, SHA-256, AES-256-GCM (Apple CryptoKit
 * `combined` wire format: `12B nonce || ciphertext || 16B authTag`), and CSPRNG.
 */
export class HarmonyCryptoEngine implements CryptoEngine {
  async pbkdf2Sha256(
    password: Uint8Array,
    salt: Uint8Array,
    iterations: number,
    keyLength: number
  ): Promise<Uint8Array> {
    const kdf = cryptoFramework.createKdf('PBKDF2|SHA256');
    const spec: cryptoFramework.PBKDF2Spec = {
      algName: 'PBKDF2',
      password: password,
      salt: salt,
      iterations: iterations,
      keySize: keyLength,
    };
    const result = await kdf.generateSecret(spec);
    return new Uint8Array(result.data);
  }

  async hkdfSha256(
    ikm: Uint8Array,
    salt: Uint8Array,
    info: Uint8Array,
    outputLength: number
  ): Promise<Uint8Array> {
    const kdf = cryptoFramework.createKdf('HKDF|SHA256|EXTRACT_AND_EXPAND');
    const spec: cryptoFramework.HKDFSpec = {
      algName: 'HKDF',
      key: ikm,
      salt: salt,
      info: info,
      keySize: outputLength,
    };
    const result = await kdf.generateSecret(spec);
    return new Uint8Array(result.data);
  }

  async sha256(data: Uint8Array): Promise<Uint8Array> {
    const md = cryptoFramework.createMd('SHA256');
    if (data.length > 0) {
      await md.update({ data: data });
    }
    const digest = await md.digest();
    return new Uint8Array(digest.data);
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

    const symKeyGenerator = cryptoFramework.createSymKeyGenerator('AES256');
    const symKey = await symKeyGenerator.convertKey({ data: key });
    const cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');

    const gcmParams: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec',
      iv: { data: nonce },
      aad: { data: aad ?? new Uint8Array(0) },
      authTag: { data: new Uint8Array(16) },
    };

    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, symKey, gcmParams);

    const chunks: Uint8Array[] = [nonce];
    if (plaintext.length > 0) {
      const updated = await cipher.update({ data: plaintext });
      if (updated && updated.data.length > 0) {
        chunks.push(new Uint8Array(updated.data));
      }
    }
    // In HarmonyOS CryptoArchitectureKit AES-GCM encrypt mode, doFinal(null) yields the 16-byte auth tag.
    const authTagBlob = await cipher.doFinal(null);
    if (!authTagBlob || authTagBlob.data.length !== 16) {
      throw new Error('AES-GCM encryption did not return a 16-byte authentication tag');
    }
    chunks.push(new Uint8Array(authTagBlob.data));
    return concatBytes(chunks);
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
    const ciphertext = combined.slice(12, combined.length - 16);
    const authTag = combined.slice(combined.length - 16);

    const symKeyGenerator = cryptoFramework.createSymKeyGenerator('AES256');
    const symKey = await symKeyGenerator.convertKey({ data: key });
    const cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');

    const gcmParams: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec',
      iv: { data: nonce },
      aad: { data: aad ?? new Uint8Array(0) },
      authTag: { data: authTag },
    };

    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, gcmParams);

    const parts: Uint8Array[] = [];
    if (ciphertext.length > 0) {
      const updated = await cipher.update({ data: ciphertext });
      if (updated && updated.data.length > 0) {
        parts.push(new Uint8Array(updated.data));
      }
    }
    const finalBlock = await cipher.doFinal(null);
    if (finalBlock && finalBlock.data.length > 0) {
      parts.push(new Uint8Array(finalBlock.data));
    }
    return concatBytes(parts);
  }

  async randomBytes(length: number): Promise<Uint8Array> {
    const rand = cryptoFramework.createRandom();
    const blob = await rand.generateRandom(length);
    return new Uint8Array(blob.data);
  }
}
