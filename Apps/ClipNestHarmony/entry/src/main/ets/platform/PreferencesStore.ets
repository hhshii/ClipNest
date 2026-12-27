import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { generateUUID, toArrayBuffer } from '../core/Encoding';
import { DEFAULT_RELAY_URL } from '../core/RelayEndpoint';
import { MediaStorage } from '../core/SyncCoordinator';
import { createDefaultPreferences, HarmonySyncPreferences } from '../core/SyncSettings';

const PREFS_NAME = 'clipnest_settings_v1';
interface PrefKeys {
  deviceID: string; lan: string; relay: string; relayURL: string; autoWrite: string; history: string;
}
const KEYS: PrefKeys = {
  deviceID: 'device_id', lan: 'lan_enabled', relay: 'relay_enabled',
  relayURL: 'relay_url', autoWrite: 'auto_write_remote', history: 'clips_history_v1',
};

/** `@kit.ArkData` Preferences persistence for sync settings and clip history snapshot. */
export class PreferencesStore {
  private readonly context: common.Context;
  private prefs?: preferences.Preferences;

  constructor(context: common.Context) { this.context = context; }

  private async getPrefs(): Promise<preferences.Preferences> {
    if (!this.prefs) this.prefs = await preferences.getPreferences(this.context, PREFS_NAME);
    return this.prefs;
  }

  async loadPreferences(): Promise<HarmonySyncPreferences> {
    const store = await this.getPrefs();
    let deviceID = (await store.get(KEYS.deviceID, '')) as string;
    if (!deviceID) {
      deviceID = `harmony-${generateUUID().toLowerCase()}`;
      await store.put(KEYS.deviceID, deviceID);
      await store.flush();
    }
    const deviceName = deviceInfo.marketName || 'HarmonyOS 设备';
    const d = createDefaultPreferences(deviceID, deviceName);
    return {
      lanEnabled: (await store.get(KEYS.lan, d.lanEnabled)) as boolean,
      relayEnabled: (await store.get(KEYS.relay, d.relayEnabled)) as boolean,
      relayURL: (await store.get(KEYS.relayURL, DEFAULT_RELAY_URL)) as string,
      autoWriteRemoteToPasteboard: (await store.get(KEYS.autoWrite, d.autoWriteRemoteToPasteboard)) as boolean,
      deviceID, deviceName,
    };
  }

  async savePreferences(prefs: HarmonySyncPreferences): Promise<void> {
    const store = await this.getPrefs();
    await store.put(KEYS.deviceID, prefs.deviceID);
    await store.put(KEYS.lan, prefs.lanEnabled);
    await store.put(KEYS.relay, prefs.relayEnabled);
    await store.put(KEYS.relayURL, prefs.relayURL);
    await store.put(KEYS.autoWrite, prefs.autoWriteRemoteToPasteboard);
    await store.flush();
  }

  async loadHistoryJSON(): Promise<string> { return (await (await this.getPrefs()).get(KEYS.history, '[]')) as string; }
  async saveHistoryJSON(json: string): Promise<void> {
    const store = await this.getPrefs();
    await store.put(KEYS.history, json);
    await store.flush();
  }
}

/** Sandboxed media file storage in `context.filesDir/clipnest_media` via `@kit.CoreFileKit`. */
export class HarmonyMediaStorage implements MediaStorage {
  private readonly mediaDir: string;

  constructor(context: common.Context) { this.mediaDir = `${context.filesDir}/clipnest_media`; this.ensureDir(); }
  filePath(fileName: string): string { return `${this.mediaDir}/${fileName.replace(/[\\/]/g, '')}`; }

  async save(data: Uint8Array, id: string, fileExtension: string): Promise<string> {
    this.ensureDir();
    const fileName = `${id.toLowerCase()}.${fileExtension.replace(/^\./, '') || 'bin'}`;
    const file = fileIo.openSync(
      this.filePath(fileName), fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
    );
    try { fileIo.writeSync(file.fd, toArrayBuffer(data)); } finally { fileIo.closeSync(file); }
    return fileName;
  }

  async read(fileName: string): Promise<Uint8Array | undefined> {
    const fullPath = this.filePath(fileName);
    try {
      const stat = fileIo.statSync(fullPath);
      if (stat.size <= 0) return new Uint8Array(0);
      const buffer = new ArrayBuffer(stat.size);
      const file = fileIo.openSync(fullPath, fileIo.OpenMode.READ_ONLY);
      try { fileIo.readSync(file.fd, buffer); } finally { fileIo.closeSync(file); }
      return new Uint8Array(buffer);
    } catch { return undefined; }
  }

  async exists(fileName: string): Promise<boolean> { try { return fileIo.accessSync(this.filePath(fileName)); } catch { return false; } }
  async delete(fileName: string): Promise<void> { try { fileIo.unlinkSync(this.filePath(fileName)); } catch { /* deleted */ } }

  async pruneOrphans(keepFileNames: Set<string>): Promise<void> {
    try { for (const entry of fileIo.listFileSync(this.mediaDir)) if (!keepFileNames.has(entry)) await this.delete(entry); }
    catch { /* not initialized */ }
  }

  private ensureDir(): void {
    try { if (!fileIo.accessSync(this.mediaDir)) fileIo.mkdirSync(this.mediaDir, true); }
    catch { try { fileIo.mkdirSync(this.mediaDir, true); } catch { /* exists */ } }
  }
}
