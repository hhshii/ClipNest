import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CryptoEngine } from '../core/CryptoEngine';
import { concatBytes } from '../core/Encoding';

interface AesGcmParts { updated?: Uint8Array; finalData?: Uint8Array; }

/** Production HarmonyOS NEXT cryptographic engine backed by `@kit.CryptoArchitectureKit`. */
export class HarmonyCryptoEngine implements CryptoEngine {
  async pbkdf2Sha256(password: Uint8Array, salt: Uint8Array, iterations: number, keyLength: number): Promise<Uint8Array> {
    const spec: cryptoFramework.PBKDF2Spec = { algName: 'PBKDF2', password, salt, iterations, keySize: keyLength };
    return new Uint8Array((await cryptoFramework.createKdf('PBKDF2|SHA256').generateSecret(spec)).data);
  }

  async hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, outputLength: number): Promise<Uint8Array> {
    const spec: cryptoFramework.HKDFSpec = { algName: 'HKDF', key: ikm, salt, info, keySize: outputLength };
    return new Uint8Array((await cryptoFramework.createKdf('HKDF|SHA256|EXTRACT_AND_EXPAND').generateSecret(spec)).data);
  }

  async sha256(data: Uint8Array): Promise<Uint8Array> {
    const md = cryptoFramework.createMd('SHA256');
    if (data.length > 0) await md.update({ data });
    return new Uint8Array((await md.digest()).data);
  }

  async aesGcmEncrypt(key: Uint8Array, plaintext: Uint8Array, nonce: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    if (nonce.length !== 12) throw new Error('AES-256-GCM requires a 12-byte nonce');
    const res = await this.runAesGcm(
      cryptoFramework.CryptoMode.ENCRYPT_MODE, key, plaintext, nonce, new Uint8Array(16), aad
    );
    if (!res.finalData || res.finalData.length !== 16) {
      throw new Error('AES-GCM encryption did not return a 16-byte authentication tag');
    }
    return concatBytes(res.updated ? [nonce, res.updated, res.finalData] : [nonce, res.finalData]);
  }

  async aesGcmDecrypt(key: Uint8Array, combined: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
    if (combined.length < 28) throw new Error('AES-GCM combined payload too short');
    const res = await this.runAesGcm(
      cryptoFramework.CryptoMode.DECRYPT_MODE, key,
      combined.slice(12, combined.length - 16), combined.slice(0, 12), combined.slice(combined.length - 16), aad
    );
    const parts: Uint8Array[] = [];
    if (res.updated) parts.push(res.updated);
    if (res.finalData) parts.push(res.finalData);
    return concatBytes(parts);
  }

  async randomBytes(length: number): Promise<Uint8Array> {
    return new Uint8Array((await cryptoFramework.createRandom().generateRandom(length)).data);
  }

  private async runAesGcm(
    mode: cryptoFramework.CryptoMode, key: Uint8Array, input: Uint8Array,
    iv: Uint8Array, authTag: Uint8Array, aad?: Uint8Array
  ): Promise<AesGcmParts> {
    if (key.length !== 32) throw new Error('AES-256-GCM requires a 32-byte key');
    const symKey = await cryptoFramework.createSymKeyGenerator('AES256').convertKey({ data: key });
    const cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
    const params: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec', iv: { data: iv }, aad: { data: aad ?? new Uint8Array(0) }, authTag: { data: authTag },
    };
    await cipher.init(mode, symKey, params);
    const upd = input.length > 0 ? await cipher.update({ data: input }) : null;
    const fin = await cipher.doFinal(null);
    return {
      updated: upd && upd.data.length > 0 ? new Uint8Array(upd.data) : undefined,
      finalData: fin && fin.data.length > 0 ? new Uint8Array(fin.data) : undefined,
    };
  }
}
