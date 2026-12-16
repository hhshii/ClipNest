import { asset } from '@kit.AssetStoreKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { CryptoEngine } from '../core/CryptoEngine';
import { E2EEError, MutableMasterKeyProvider } from '../core/E2EECrypto';
import { base64ToBytes, bytesToBase64, utf8Encode } from '../core/Encoding';

const MASTER_KEY_ALIAS: string = 'app.fawen.clipnest.master.key.v2';
const FALLBACK_PREFS_NAME: string = 'clipnest_keystore_fallback';
const FALLBACK_KEY_FIELD: string = 'master_key_b64';

/**
 * Hardware-backed master key store using `@kit.AssetStoreKit` (HarmonyOS Asset Store),
 * with automatic `@kit.ArkData` Preferences fallback for Previewer / unprovisioned environments.
 */
export class AssetKeyProvider implements MutableMasterKeyProvider {
  private readonly context: common.Context;
  private readonly engine: CryptoEngine;
  private cachedKey?: Uint8Array;

  constructor(context: common.Context, engine: CryptoEngine) {
    this.context = context;
    this.engine = engine;
  }

  async loadOrCreateMasterKey(): Promise<Uint8Array> {
    if (this.cachedKey && this.cachedKey.length === 32) {
      return this.cachedKey.slice();
    }

    const fromAsset = await this.queryAssetStore();
    if (fromAsset && fromAsset.length === 32) {
      this.cachedKey = fromAsset.slice();
      return fromAsset;
    }

    const fromFallback = await this.loadFallbackPrefs();
    if (fromFallback && fromFallback.length === 32) {
      this.cachedKey = fromFallback.slice();
      await this.writeAssetStore(fromFallback);
      return fromFallback;
    }

    const generated = await this.engine.randomBytes(32);
    await this.replaceMasterKey(generated);
    return generated;
  }

  async replaceMasterKey(rawData: Uint8Array): Promise<void> {
    if (rawData.length !== 32) {
      throw new E2EEError('invalidMasterKey', 'Master key must be 32 bytes');
    }
    this.cachedKey = rawData.slice();
    const storedInAsset = await this.writeAssetStore(rawData);
    if (!storedInAsset) {
      await this.saveFallbackPrefs(rawData);
    }
  }

  private async queryAssetStore(): Promise<Uint8Array | undefined> {
    try {
      const query: asset.AssetMap = new Map();
      query.set(asset.Tag.ALIAS, utf8Encode(MASTER_KEY_ALIAS));
      query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const results = await asset.query(query);
      if (results.length === 0) {
        return undefined;
      }
      const secret = results[0].get(asset.Tag.SECRET) as Uint8Array | undefined;
      if (secret && secret.length === 32) {
        return new Uint8Array(secret);
      }
      return undefined;
    } catch {
      return undefined;
    }
  }

  private async writeAssetStore(rawData: Uint8Array): Promise<boolean> {
    try {
      const existing = await this.queryAssetStore();
      if (existing) {
        const query: asset.AssetMap = new Map();
        query.set(asset.Tag.ALIAS, utf8Encode(MASTER_KEY_ALIAS));
        const attrsToUpdate: asset.AssetMap = new Map();
        attrsToUpdate.set(asset.Tag.SECRET, rawData);
        await asset.update(query, attrsToUpdate);
        return true;
      }
      const attr: asset.AssetMap = new Map();
      attr.set(asset.Tag.ALIAS, utf8Encode(MASTER_KEY_ALIAS));
      attr.set(asset.Tag.SECRET, rawData);
      attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
      attr.set(asset.Tag.IS_PERSISTENT, true);
      await asset.add(attr);
      return true;
    } catch {
      return false;
    }
  }

  private async loadFallbackPrefs(): Promise<Uint8Array | undefined> {
    try {
      const store = await preferences.getPreferences(this.context, FALLBACK_PREFS_NAME);
      const b64 = (await store.get(FALLBACK_KEY_FIELD, '')) as string;
      if (b64.length === 0) {
        return undefined;
      }
      const raw = base64ToBytes(b64);
      return raw.length === 32 ? raw : undefined;
    } catch {
      return undefined;
    }
  }

  private async saveFallbackPrefs(rawData: Uint8Array): Promise<void> {
    try {
      const store = await preferences.getPreferences(this.context, FALLBACK_PREFS_NAME);
      await store.put(FALLBACK_KEY_FIELD, bytesToBase64(rawData));
      await store.flush();
    } catch {
      // Ignore fallback write failure if AssetStore succeeded
    }
  }
}
