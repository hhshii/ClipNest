import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { generateUUID } from '../core/Encoding';
import { createDefaultPreferences, HarmonySyncPreferences } from '../core/SyncSettings';
import { DEFAULT_RELAY_URL } from '../core/RelayEndpoint';
import { MediaStorage } from '../core/SyncCoordinator';

const PREFS_NAME: string = 'clipnest_settings_v1';
const KEY_DEVICE_ID: string = 'device_id';
const KEY_LAN_ENABLED: string = 'lan_enabled';
const KEY_RELAY_ENABLED: string = 'relay_enabled';
const KEY_RELAY_URL: string = 'relay_url';
const KEY_AUTO_WRITE_REMOTE: string = 'auto_write_remote';
const KEY_HISTORY_JSON: string = 'clips_history_v1';

/**
 * `@kit.ArkData` Preferences persistence for sync settings and clip history snapshot.
 */
export class PreferencesStore {
  private readonly context: common.Context;
  private prefs?: preferences.Preferences;

  constructor(context: common.Context) {
    this.context = context;
  }

  private async getPrefs(): Promise<preferences.Preferences> {
    if (!this.prefs) {
      this.prefs = await preferences.getPreferences(this.context, PREFS_NAME);
    }
    return this.prefs;
  }

  async loadPreferences(): Promise<HarmonySyncPreferences> {
    const store = await this.getPrefs();
    let deviceID = (await store.get(KEY_DEVICE_ID, '')) as string;
    if (deviceID.length === 0) {
      deviceID = `harmony-${generateUUID().toLowerCase()}`;
      await store.put(KEY_DEVICE_ID, deviceID);
      await store.flush();
    }

    const marketName = deviceInfo.marketName && deviceInfo.marketName.length > 0
      ? deviceInfo.marketName
      : 'HarmonyOS 设备';
    const defaults = createDefaultPreferences(deviceID, marketName);

    const lanEnabled = (await store.get(KEY_LAN_ENABLED, defaults.lanEnabled)) as boolean;
    const relayEnabled = (await store.get(KEY_RELAY_ENABLED, defaults.relayEnabled)) as boolean;
    const relayURL = (await store.get(KEY_RELAY_URL, DEFAULT_RELAY_URL)) as string;
    const autoWriteRemote = (await store.get(
      KEY_AUTO_WRITE_REMOTE,
      defaults.autoWriteRemoteToPasteboard
    )) as boolean;

    return {
      lanEnabled,
      relayEnabled,
      relayURL,
      autoWriteRemoteToPasteboard: autoWriteRemote,
      deviceID,
      deviceName: marketName,
    };
  }

  async savePreferences(prefs: HarmonySyncPreferences): Promise<void> {
    const store = await this.getPrefs();
    await store.put(KEY_DEVICE_ID, prefs.deviceID);
    await store.put(KEY_LAN_ENABLED, prefs.lanEnabled);
    await store.put(KEY_RELAY_ENABLED, prefs.relayEnabled);
    await store.put(KEY_RELAY_URL, prefs.relayURL);
    await store.put(KEY_AUTO_WRITE_REMOTE, prefs.autoWriteRemoteToPasteboard);
    await store.flush();
  }

  async loadHistoryJSON(): Promise<string> {
    const store = await this.getPrefs();
    return (await store.get(KEY_HISTORY_JSON, '[]')) as string;
  }

  async saveHistoryJSON(json: string): Promise<void> {
    const store = await this.getPrefs();
    await store.put(KEY_HISTORY_JSON, json);
    await store.flush();
  }
}

/**
 * Sandboxed media file storage in `context.filesDir/clipnest_media` via `@kit.CoreFileKit`.
 */
export class HarmonyMediaStorage implements MediaStorage {
  private readonly mediaDir: string;

  constructor(context: common.Context) {
    this.mediaDir = `${context.filesDir}/clipnest_media`;
    this.ensureDir();
  }

  filePath(fileName: string): string {
    const sanitized = fileName.replace(/[\\/]/g, '');
    return `${this.mediaDir}/${sanitized}`;
  }

  async save(data: Uint8Array, id: string, fileExtension: string): Promise<string> {
    this.ensureDir();
    const ext = fileExtension.startsWith('.') ? fileExtension.slice(1) : fileExtension;
    const safeExt = ext.length > 0 ? ext : 'bin';
    const fileName = `${id.toLowerCase()}.${safeExt}`;
    const fullPath = this.filePath(fileName);

    const file = fileIo.openSync(
      fullPath,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
    );
    try {
      fileIo.writeSync(file.fd, data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength));
    } finally {
      fileIo.closeSync(file);
    }
    return fileName;
  }

  async read(fileName: string): Promise<Uint8Array | undefined> {
    const fullPath = this.filePath(fileName);
    try {
      const stat = fileIo.statSync(fullPath);
      if (stat.size <= 0) {
        return new Uint8Array(0);
      }
      const buffer = new ArrayBuffer(stat.size);
      const file = fileIo.openSync(fullPath, fileIo.OpenMode.READ_ONLY);
      try {
        fileIo.readSync(file.fd, buffer);
      } finally {
        fileIo.closeSync(file);
      }
      return new Uint8Array(buffer);
    } catch {
      return undefined;
    }
  }

  async exists(fileName: string): Promise<boolean> {
    try {
      return fileIo.accessSync(this.filePath(fileName));
    } catch {
      return false;
    }
  }

  async delete(fileName: string): Promise<void> {
    try {
      fileIo.unlinkSync(this.filePath(fileName));
    } catch {
      // Already deleted
    }
  }

  async pruneOrphans(keepFileNames: Set<string>): Promise<void> {
    try {
      const entries = fileIo.listFileSync(this.mediaDir);
      for (let i = 0; i < entries.length; i++) {
        const entry = entries[i];
        if (!keepFileNames.has(entry)) {
          await this.delete(entry);
        }
      }
    } catch {
      // Directory not initialized yet
    }
  }

  private ensureDir(): void {
    try {
      if (!fileIo.accessSync(this.mediaDir)) {
        fileIo.mkdirSync(this.mediaDir, true);
      }
    } catch {
      try {
        fileIo.mkdirSync(this.mediaDir, true);
      } catch {
        // Already exists
      }
    }
  }
}
