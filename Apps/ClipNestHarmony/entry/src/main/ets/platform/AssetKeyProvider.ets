import { asset } from '@kit.AssetStoreKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { CryptoEngine } from '../core/CryptoEngine';
import { E2EEError, MutableMasterKeyProvider } from '../core/E2EECrypto';
import { base64ToBytes, bytesToBase64, utf8Encode } from '../core/Encoding';

const MASTER_KEY_ALIAS_BYTES = utf8Encode('app.fawen.clipnest.master.key.v2');
const FALLBACK_PREFS_NAME = 'clipnest_keystore_fallback';
const FALLBACK_KEY_FIELD = 'master_key_b64';

/** Hardware-backed master key store (`@kit.AssetStoreKit`) with Preferences fallback. */
export class AssetKeyProvider implements MutableMasterKeyProvider {
  private readonly context: common.Context;
  private readonly engine: CryptoEngine;
  private cachedKey?: Uint8Array;
  private loadingPromise?: Promise<Uint8Array>;

  constructor(context: common.Context, engine: CryptoEngine) { this.context = context; this.engine = engine; }

  async loadOrCreateMasterKey(): Promise<Uint8Array> {
    if (this.cachedKey?.length === 32) return this.cachedKey.slice();
    if (!this.loadingPromise) {
      this.loadingPromise = this.resolveMasterKey().finally(() => { this.loadingPromise = undefined; });
    }
    return (await this.loadingPromise).slice();
  }

  async replaceMasterKey(rawData: Uint8Array): Promise<void> {
    if (rawData.length !== 32) throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    this.cachedKey = rawData.slice();
    if (!(await this.writeAssetStore(rawData))) await this.saveFallbackPrefs(rawData);
  }

  private async resolveMasterKey(): Promise<Uint8Array> {
    const existing = (await this.queryAssetStore()) ?? (await this.loadFallbackPrefs());
    if (existing) {
      this.cachedKey = existing.slice();
      await this.writeAssetStore(existing);
      return this.cachedKey;
    }
    const generated = await this.engine.randomBytes(32);
    if (!this.cachedKey) await this.replaceMasterKey(generated);
    return this.cachedKey!;
  }

  private aliasMap(): asset.AssetMap {
    const map: asset.AssetMap = new Map();
    map.set(asset.Tag.ALIAS, MASTER_KEY_ALIAS_BYTES);
    return map;
  }

  private async queryAssetStore(): Promise<Uint8Array | undefined> {
    try {
      const q = this.aliasMap();
      q.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const secret = (await asset.query(q))[0]?.get(asset.Tag.SECRET) as Uint8Array | undefined;
      return secret?.length === 32 ? new Uint8Array(secret) : undefined;
    } catch { return undefined; }
  }

  private async writeAssetStore(rawData: Uint8Array): Promise<boolean> {
    try {
      if (await this.queryAssetStore()) {
        const attrs: asset.AssetMap = new Map();
        attrs.set(asset.Tag.SECRET, rawData);
        await asset.update(this.aliasMap(), attrs);
        return true;
      }
      const attr = this.aliasMap();
      attr.set(asset.Tag.SECRET, rawData);
      attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
      attr.set(asset.Tag.IS_PERSISTENT, true);
      await asset.add(attr);
      return true;
    } catch { return false; }
  }

  private async loadFallbackPrefs(): Promise<Uint8Array | undefined> {
    try {
      const b64 = (await (await preferences.getPreferences(this.context, FALLBACK_PREFS_NAME)).get(FALLBACK_KEY_FIELD, '')) as string;
      const raw = b64 ? base64ToBytes(b64) : undefined;
      return raw?.length === 32 ? raw : undefined;
    } catch { return undefined; }
  }

  private async saveFallbackPrefs(rawData: Uint8Array): Promise<void> {
    try {
      const store = await preferences.getPreferences(this.context, FALLBACK_PREFS_NAME);
      await store.put(FALLBACK_KEY_FIELD, bytesToBase64(rawData));
      await store.flush();
    } catch { /* ignore fallback failure */ }
  }
}
