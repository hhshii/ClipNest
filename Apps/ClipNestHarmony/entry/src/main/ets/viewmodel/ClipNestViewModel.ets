import { common } from '@kit.AbilityKit';
import { ClipItem, canUseContent, isDeletedClipItem, isExcludedSecretText } from '../core/ClipItem';
import { ClipDeviceSummary, InMemoryClipStore, matchesSearch, summarizeClipDevices } from '../core/ClipStore';
import { cleanTrackingParameters } from '../core/ContentClassifier';
import { E2EECrypto, E2EEError } from '../core/E2EECrypto';
import { DEFAULT_RELAY_URL, validateRelayBaseURL } from '../core/RelayEndpoint';
import {
  ChannelState, ReceiveSource, SyncChannelKind, SyncCoordinator, SyncDiagnosticEvent, SyncRuntimeStatus,
} from '../core/SyncCoordinator';
import { clonePreferences, createDefaultPreferences, HarmonySyncPreferences } from '../core/SyncSettings';
import { AssetKeyProvider } from '../platform/AssetKeyProvider';
import { ClipboardBridge } from '../platform/ClipboardBridge';
import { HarmonyCryptoEngine } from '../platform/HarmonyCryptoEngine';
import { HarmonyLANTransport } from '../platform/HarmonyLANTransport';
import { HarmonyMediaStorage, PreferencesStore } from '../platform/PreferencesStore';
import { HarmonyRelayBlobClient, HarmonyRelayTransport } from '../platform/HarmonyRelayTransport';
import { MediaPickerBridge, PickedMediaPayload } from '../platform/MediaPickerBridge';
import { IncomingSharePayload } from '../platform/ShareIntentParser';

export type ClipFilterCategory = 'all' | 'pinned' | 'text' | 'link' | 'media';

export interface ViewStateSnapshot {
  items: ClipItem[]; filteredItems: ClipItem[]; devices: ClipDeviceSummary[];
  selectedDeviceID: string; selectedCategory: ClipFilterCategory; searchQuery: string;
  roomFingerprint: string; lanState: ChannelState; relayState: ChannelState;
  preferences: HarmonySyncPreferences; keyMismatchWarning: boolean;
  isPulling: boolean; isUploadingMedia: boolean; toastMessage: string;
}

export function createInitialViewState(deviceID = 'harmony-ui'): ViewStateSnapshot {
  return {
    items: [], filteredItems: [], devices: [], selectedDeviceID: '', selectedCategory: 'all',
    searchQuery: '', roomFingerprint: '--------', lanState: 'waiting', relayState: 'waiting',
    preferences: createDefaultPreferences(deviceID), keyMismatchWarning: false,
    isPulling: false, isUploadingMedia: false, toastMessage: '',
  };
}

/** Main HarmonyOS NEXT reactive controller coordinating E2EE sync, pasteboard, media picker, and UI state. */
export class ClipNestViewModel {
  private readonly context: common.Context;
  private readonly cryptoEngine = new HarmonyCryptoEngine();
  private readonly crypto: E2EECrypto;
  private readonly prefsStore: PreferencesStore;
  private readonly mediaStore: HarmonyMediaStorage;
  private readonly clipStore = new InMemoryClipStore([], 200);
  private readonly clipboard = new ClipboardBridge();
  private readonly mediaPicker = new MediaPickerBridge();
  private coordinator?: SyncCoordinator;
  private started = false;
  private toastTimerId = -1;
  private listeners: Array<(snapshot: ViewStateSnapshot) => void> = [];
  private state: ViewStateSnapshot = createInitialViewState('harmony-init');

  constructor(context: common.Context) {
    this.context = context;
    this.crypto = new E2EECrypto(new AssetKeyProvider(context, this.cryptoEngine), this.cryptoEngine);
    this.prefsStore = new PreferencesStore(context);
    this.mediaStore = new HarmonyMediaStorage(context);
    this.clipStore.setMutationHook(async (items: ClipItem[]) => {
      await this.prefsStore.saveHistoryJSON(this.clipStore.exportSnapshotJSON(items));
      await this.refreshItemsFromStore(items);
    });
  }

  subscribe(listener: (snapshot: ViewStateSnapshot) => void): () => void {
    this.listeners.push(listener);
    listener(this.buildSnapshot());
    return () => { this.listeners = this.listeners.filter((fn) => fn !== listener); };
  }

  buildSnapshot(): ViewStateSnapshot {
    const s = this.state;
    return {
      items: s.items, filteredItems: this.computeFilteredItems(), devices: s.devices,
      selectedDeviceID: s.selectedDeviceID, selectedCategory: s.selectedCategory, searchQuery: s.searchQuery,
      roomFingerprint: s.roomFingerprint, lanState: s.lanState, relayState: s.relayState,
      preferences: clonePreferences(s.preferences), keyMismatchWarning: s.keyMismatchWarning,
      isPulling: s.isPulling, isUploadingMedia: s.isUploadingMedia, toastMessage: s.toastMessage,
    };
  }

  async startIfNeeded(): Promise<void> {
    if (this.started) return;
    this.started = true;
    this.state.preferences = await this.prefsStore.loadPreferences();
    this.clipStore.importSnapshotJSON(await this.prefsStore.loadHistoryJSON());
    await this.refreshItemsFromStore();
    this.state.roomFingerprint = await this.crypto.roomFingerprint();
    await this.rebuildCoordinator();
  }

  async shutdown(): Promise<void> {
    if (this.toastTimerId >= 0) { clearTimeout(this.toastTimerId); this.toastTimerId = -1; }
    if (this.coordinator) { await this.coordinator.stop(); this.coordinator = undefined; }
    this.started = false;
  }

  async onAppForeground(): Promise<void> {
    if (!this.started) return;
    await this.clipStore.pruneExpired();
    await this.refreshItemsFromStore();
    if (this.state.preferences.relayEnabled) await this.pullLatestFromRelay(true);
  }

  toggleLanEnabled(): Promise<void> { return this.setChannelEnabled('lan', !this.state.preferences.lanEnabled); }
  setLanEnabled(enabled: boolean): Promise<void> { return this.setChannelEnabled('lan', enabled); }
  toggleRelayEnabled(): Promise<void> { return this.setChannelEnabled('relay', !this.state.preferences.relayEnabled); }
  setRelayEnabled(enabled: boolean): Promise<void> { return this.setChannelEnabled('relay', enabled); }
  setCategory(category: ClipFilterCategory): void { this.state.selectedCategory = category; this.emit(); }
  setSelectedDeviceID(deviceID: string): void { this.state.selectedDeviceID = deviceID; this.emit(); }
  setSearchQuery(query: string): void { this.state.searchQuery = query; this.emit(); }
  mediaFilePath(item: ClipItem): string | undefined {
    return item.localMediaFileName ? `file://${this.mediaStore.filePath(item.localMediaFileName)}` : undefined;
  }

  async setAutoWriteRemote(enabled: boolean): Promise<void> {
    await this.savePrefs((p) => { p.autoWriteRemoteToPasteboard = enabled; });
    this.emit();
  }

  async updateRelayURL(newURL: string): Promise<boolean> {
    const validated = validateRelayBaseURL(newURL);
    if (!validated) { this.showToast('请输入有效的 wss:// 或 https:// 中继地址'); return false; }
    await this.savePrefs((p) => { p.relayURL = validated; });
    await this.rebuildCoordinator();
    this.showToast('已更新中继地址并重新连接');
    return true;
  }

  async resetDefaultRelayURL(): Promise<void> {
    if (DEFAULT_RELAY_URL.trim()) { await this.updateRelayURL(DEFAULT_RELAY_URL); return; }
    await this.savePrefs((p) => { p.relayURL = ''; });
    await this.rebuildCoordinator();
  }

  async syncFromSystemPasteboard(): Promise<void> {
    if (!this.coordinator) return;
    try {
      const clip = await this.clipboard.readSystemClipboard();
      if (clip.kind === 'text' && clip.text) {
        if (isExcludedSecretText(clip.text)) { this.showToast('检测到剪存同步密钥，已自动忽略避免外泄'); return; }
        if (this.clipboard.isRecentSelfWriteText(clip.text) || this.coordinator.isEchoSuppressedText(clip.text)) {
          this.showToast('剪贴板内容刚同步，无需重复发送'); return;
        }
        const r = await this.coordinator.captureLocalText(clip.text);
        this.showToast(r.realtimeChannelsUsed.length ? `已加密同步 (${r.realtimeChannelsUsed.join(' + ').toUpperCase()})` : '已保存到本地剪存');
      } else if (clip.kind === 'image' && clip.imageBytes) {
        if (this.clipboard.isRecentSelfWriteImage(clip.imageBytes) || this.coordinator.isEchoSuppressedMedia(clip.imageBytes)) {
          this.showToast('剪贴板图片刚同步，无需重复发送'); return;
        }
        await this.withMediaUpload(async () => {
          const r = await this.coordinator!.captureLocalMedia('image', clip.imageBytes!, clip.mimeType ?? 'image/jpeg', 'clipboard.jpg', undefined, ['image']);
          this.showToast(r.realtimeChannelsUsed.length ? '已加密同步剪贴板图片' : '已保存剪贴板图片');
        });
      } else { this.showToast('系统剪贴板为空'); }
    } catch { this.showToast('读取系统剪贴板失败'); }
  }

  async pickAndSendMedia(): Promise<void> {
    if (!this.coordinator) return;
    try {
      const picked = await this.mediaPicker.pickPhotosOrVideos(5);
      if (picked.length > 0) await this.withMediaUpload(async () => { await this.captureMediaList(picked); this.showToast(`已加密发送 ${picked.length} 项媒体`); });
    } catch { this.showToast('选择或发送媒体失败'); }
  }

  async handleIncomingShare(payload: IncomingSharePayload): Promise<void> {
    if (!this.coordinator) return;
    if (payload.kind === 'text' && payload.text) {
      await this.coordinator.captureLocalText(payload.text);
      this.showToast('已接收系统分享并加密同步');
    } else if (payload.kind === 'mediaUri' && payload.uris) {
      await this.withMediaUpload(async () => {
        const loaded: PickedMediaPayload[] = [];
        for (const uri of payload.uris!) { const m = await this.mediaPicker.readUriPayload(uri); if (m) loaded.push(m); }
        await this.captureMediaList(loaded);
        this.showToast('已接收分享媒体并加密同步');
      });
    }
  }

  async pullLatestFromRelay(silent = false): Promise<void> {
    if (!this.coordinator || this.state.isPulling) return;
    if (!this.state.preferences.relayEnabled) { if (!silent) this.showToast('请先开启加密中继 (Relay)'); return; }
    this.state.isPulling = true;
    this.emit();
    try {
      const pulled = await this.coordinator.pullRecentFromRelay();
      if (!silent) this.setToast(pulled.length > 0 ? `已拉取 ${pulled.length} 条新记录` : '已是最新');
    } catch { if (!silent) this.setToast('拉取失败，请检查网络连接'); }
    finally { this.state.isPulling = false; this.emit(); }
  }

  async copyItem(item: ClipItem, cleanURL = false): Promise<void> {
    this.coordinator?.suppressLocalEcho(item);
    const wrote = await this.writeItemToClipboard(item, cleanURL, false, true);
    if (wrote === 'text') this.showToast(cleanURL ? '已去追踪参数并复制' : '已复制到剪贴板');
    else if (wrote === 'image') this.showToast('已复制图片到剪贴板');
    else if (item.kind === 'image') this.showToast('正在下载加密图片，请稍候');
  }

  async togglePin(item: ClipItem): Promise<void> {
    const updated = this.coordinator ? await this.coordinator.togglePinAndSync(item.id) : await this.clipStore.togglePin(item.id);
    if (updated) this.showToast(updated.isPinned ? '已置顶收藏' : '已取消置顶');
  }

  async deleteItem(item: ClipItem): Promise<void> {
    if (this.coordinator) await this.coordinator.deleteAndSync(item.id);
    else { await this.clipStore.delete(item.id); if (item.localMediaFileName) await this.mediaStore.delete(item.localMediaFileName); }
    this.showToast('已删除记录');
  }

  async copyRoomFingerprint(): Promise<void> {
    await this.clipboard.writeText(this.state.roomFingerprint);
    this.showToast(`已复制房间指纹 ${this.state.roomFingerprint}`);
  }

  async copySyncKey(): Promise<void> {
    await this.clipboard.writeText(await this.crypto.exportSyncKey());
    this.showToast('已复制同步密钥 (clipnest-key:...)');
  }

  async importSyncKeyFromPasteboard(): Promise<boolean> {
    try {
      const clip = await this.clipboard.readSystemClipboard();
      if (clip.kind !== 'text' || !clip.text) { this.showToast('剪贴板中没有文本密钥'); return false; }
      return await this.importSyncKeyText(clip.text);
    } catch { this.showToast('读取剪贴板密钥失败'); return false; }
  }

  async importSyncKeyText(rawText: string): Promise<boolean> {
    try { await this.crypto.importMasterKeyBase64(rawText); await this.finishKeyUpdate('已导入密钥'); return true; }
    catch { this.showToast('同步密钥格式无效，请检查后重试'); return false; }
  }

  async applyPassphrase(passphrase: string): Promise<boolean> {
    try { await this.crypto.applyPassphrase(passphrase); await this.finishKeyUpdate('已应用口令'); return true; }
    catch (err) {
      this.showToast(err instanceof E2EEError && err.code === 'passphraseTooShort'
        ? `口令长度至少需要 ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} 个字符` : '口令派生失败，请重试');
      return false;
    }
  }

  private async setChannelEnabled(channel: SyncChannelKind, enabled: boolean): Promise<void> {
    await this.savePrefs((p) => { if (channel === 'lan') p.lanEnabled = enabled; else p.relayEnabled = enabled; });
    if (this.coordinator) {
      this.applyStatus(channel === 'lan' ? await this.coordinator.setLanEnabled(enabled) : await this.coordinator.setRelayEnabled(enabled));
    }
    this.showToast(`${enabled ? '已开启' : '已关闭'}${channel === 'lan' ? '局域网直连 (LAN)' : '加密中继 (Relay)'}`);
  }

  private async savePrefs(mutate: (prefs: HarmonySyncPreferences) => void): Promise<void> {
    mutate(this.state.preferences);
    await this.prefsStore.savePreferences(this.state.preferences);
  }

  private async writeItemToClipboard(
    item: ClipItem, cleanURL: boolean, skipSelfWrite: boolean, downloadMissing: boolean
  ): Promise<'text' | 'image' | 'none'> {
    if (item.text) {
      if (skipSelfWrite && (this.clipboard.isRecentSelfWrite(item.contentHash) || this.clipboard.isRecentSelfWriteText(item.text))) return 'none';
      const target = cleanURL && item.kind === 'url' ? cleanTrackingParameters(item.text) : item.text;
      this.coordinator?.suppressLocalEcho(item);
      if (target !== item.text) this.coordinator?.suppressLocalEchoText(target);
      await this.clipboard.writeText(target, item.contentHash);
      return 'text';
    }
    if (item.kind === 'image' && this.coordinator) {
      const localName = downloadMissing ? await this.coordinator.ensureLocalMediaFileName(item) : item.localMediaFileName;
      const bytes = localName ? await this.coordinator.readLocalMediaBytes(localName) : undefined;
      if (bytes?.length && (!skipSelfWrite ||
          (!this.clipboard.isRecentSelfWrite(item.contentHash) && !this.clipboard.isRecentSelfWriteImage(bytes, item.contentHash)))) {
        this.coordinator.suppressLocalEchoMedia(bytes, item.contentHash);
        await this.clipboard.writeImageBytes(bytes, item.contentHash);
        return 'image';
      }
    }
    return 'none';
  }

  private async finishKeyUpdate(prefix: string): Promise<void> {
    this.state.keyMismatchWarning = false;
    this.state.roomFingerprint = await this.crypto.roomFingerprint();
    await this.rebuildCoordinator();
    this.showToast(`${prefix}，房间指纹 ${this.state.roomFingerprint}`);
  }

  private async withMediaUpload(task: () => Promise<void>): Promise<void> {
    this.state.isUploadingMedia = true; this.emit();
    try { await task(); } finally { this.state.isUploadingMedia = false; this.emit(); }
  }

  private async captureMediaList(list: PickedMediaPayload[]): Promise<void> {
    for (const m of list) await this.coordinator!.captureLocalMedia(m.kind, m.data, m.mimeType, m.fileName, undefined, [m.kind]);
  }

  private async rebuildCoordinator(): Promise<void> {
    if (this.coordinator) { await this.coordinator.stop(); this.coordinator = undefined; }
    const p = this.state.preferences;
    const creds = await this.crypto.transportCredentials();
    const relayURL = validateRelayBaseURL(p.relayURL);
    this.coordinator = new SyncCoordinator({
      deviceID: p.deviceID, deviceName: p.deviceName, store: this.clipStore, mediaStore: this.mediaStore, crypto: this.crypto,
      lanTransport: new HarmonyLANTransport(this.context, p.deviceID, creds.lan),
      relayTransport: relayURL ? new HarmonyRelayTransport(relayURL, creds.roomID, p.deviceID, creds.roomAuthToken) : undefined,
      blobClient: relayURL ? new HarmonyRelayBlobClient(relayURL) : undefined,
      lanEnabled: p.lanEnabled, relayEnabled: p.relayEnabled,
      onRemoteItemReceived: (item, ch, src) => this.handleRemoteItemReceived(item, ch, src ?? 'realtime'),
      onDiagnosticEvent: (ev) => this.handleDiagnosticEvent(ev),
      onStatusChanged: (st) => { this.applyStatus(st); this.emit(); },
    });
    await this.coordinator.start();
    this.applyStatus(await this.coordinator.runtimeStatus());
    this.emit();
  }

  private shouldAutoWriteToPasteboard(item: ClipItem, source: ReceiveSource): boolean {
    if (!this.state.preferences.autoWriteRemoteToPasteboard) return false;
    if (source === 'realtime') return true;
    if (Date.now() - item.createdAt.getTime() > 2 * 60 * 1000) return false;
    const latestLocalMs = this.state.items.reduce(
      (max, cur) => (cur.originDeviceID === this.state.preferences.deviceID ? Math.max(max, cur.createdAt.getTime()) : max), -1
    );
    return latestLocalMs < 0 || item.createdAt.getTime() > latestLocalMs;
  }

  private async handleRemoteItemReceived(item: ClipItem, channel: SyncChannelKind, source: ReceiveSource): Promise<void> {
    this.state.keyMismatchWarning = false;
    if (item.deletedAt !== undefined) { await this.refreshItemsFromStore(); return; }
    if (this.shouldAutoWriteToPasteboard(item, source)) await this.writeItemToClipboard(item, false, true, false);
    this.setToast(`收到来自 ${item.originDeviceName} (${channel.toUpperCase()})`);
    await this.refreshItemsFromStore();
  }

  private handleDiagnosticEvent(event: SyncDiagnosticEvent): void {
    if (event.kind === 'decryptionFailed') { this.state.keyMismatchWarning = true; this.emit(); }
    else if (event.kind === 'mediaReady') void this.refreshItemsFromStore();
    else if (event.kind === 'mediaTransferFailed' && event.reason) this.showToast(event.reason);
  }

  private async refreshItemsFromStore(snapshot?: ClipItem[]): Promise<void> {
    const now = new Date();
    this.state.items = snapshot
      ? snapshot.filter((item) => !isDeletedClipItem(item) && canUseContent(item, now)).slice(0, 200)
      : await this.clipStore.list(200);
    this.state.devices = summarizeClipDevices(this.state.items, now);
    if (this.state.selectedDeviceID && !this.state.devices.some((d) => d.deviceID === this.state.selectedDeviceID)) {
      this.state.selectedDeviceID = '';
    }
    this.emit();
  }

  private computeFilteredItems(): ClipItem[] {
    const s = this.state;
    const q = s.searchQuery.trim().toLowerCase();
    return s.items.filter((item) =>
      (!s.selectedDeviceID || item.originDeviceID === s.selectedDeviceID) &&
      (s.selectedCategory === 'all' || (s.selectedCategory === 'pinned' ? item.isPinned
        : s.selectedCategory === 'text' ? (item.kind === 'text' || item.kind === 'color')
        : s.selectedCategory === 'link' ? item.kind === 'url'
        : (item.kind === 'image' || item.kind === 'video' || item.kind === 'file'))) &&
      (!q || matchesSearch(item, q))
    );
  }

  private applyStatus(st: SyncRuntimeStatus): void { this.state.lanState = st.lanState; this.state.relayState = st.relayState; }

  private setToast(message: string): void {
    this.state.toastMessage = message;
    if (this.toastTimerId >= 0) clearTimeout(this.toastTimerId);
    this.toastTimerId = setTimeout(() => { this.state.toastMessage = ''; this.toastTimerId = -1; this.emit(); }, 2600);
  }

  private showToast(message: string): void { this.setToast(message); this.emit(); }

  private emit(): void {
    if (this.listeners.length === 0) return;
    const snap = this.buildSnapshot();
    for (const listener of this.listeners) listener(snap);
  }
}
