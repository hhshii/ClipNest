import { common } from '@kit.AbilityKit';
import { ClipItem, isExcludedSecretText } from '../core/ClipItem';
import { ClipDeviceSummary, InMemoryClipStore } from '../core/ClipStore';
import { cleanTrackingParameters } from '../core/ContentClassifier';
import { E2EECrypto, E2EEError } from '../core/E2EECrypto';
import { DEFAULT_RELAY_URL, validateRelayBaseURL } from '../core/RelayEndpoint';
import {
  ChannelState,
  ReceiveSource,
  SyncChannelKind,
  SyncCoordinator,
  SyncDiagnosticEvent,
  SyncRuntimeStatus,
} from '../core/SyncCoordinator';
import {
  clonePreferences,
  createDefaultPreferences,
  HarmonySyncPreferences,
} from '../core/SyncSettings';
import { AssetKeyProvider } from '../platform/AssetKeyProvider';
import { ClipboardBridge } from '../platform/ClipboardBridge';
import { HarmonyCryptoEngine } from '../platform/HarmonyCryptoEngine';
import { HarmonyLANTransport } from '../platform/HarmonyLANTransport';
import { HarmonyMediaStorage, PreferencesStore } from '../platform/PreferencesStore';
import { HarmonyRelayBlobClient, HarmonyRelayTransport } from '../platform/HarmonyRelayTransport';
import { MediaPickerBridge } from '../platform/MediaPickerBridge';
import { IncomingSharePayload } from '../platform/ShareIntentParser';

export type ClipFilterCategory = 'all' | 'pinned' | 'text' | 'link' | 'media';

export interface ViewStateSnapshot {
  items: ClipItem[];
  filteredItems: ClipItem[];
  devices: ClipDeviceSummary[];
  selectedDeviceID: string;
  selectedCategory: ClipFilterCategory;
  searchQuery: string;
  roomFingerprint: string;
  lanState: ChannelState;
  relayState: ChannelState;
  preferences: HarmonySyncPreferences;
  keyMismatchWarning: boolean;
  isPulling: boolean;
  isUploadingMedia: boolean;
  toastMessage: string;
}

/**
 * Main HarmonyOS NEXT reactive controller coordinating E2EE crypto, LAN + Relay transports,
 * AssetStore key management, pasteboard read/write, media picker, and UI state updates.
 */
export class ClipNestViewModel {
  private readonly context: common.Context;
  private readonly cryptoEngine: HarmonyCryptoEngine;
  private readonly keyProvider: AssetKeyProvider;
  private readonly crypto: E2EECrypto;
  private readonly prefsStore: PreferencesStore;
  private readonly mediaStore: HarmonyMediaStorage;
  private readonly clipStore: InMemoryClipStore;
  private readonly clipboard: ClipboardBridge;
  private readonly mediaPicker: MediaPickerBridge;

  private coordinator?: SyncCoordinator;
  private started: boolean = false;
  private toastTimerId: number = -1;
  private listeners: Array<(snapshot: ViewStateSnapshot) => void> = [];

  private items: ClipItem[] = [];
  private devices: ClipDeviceSummary[] = [];
  private selectedDeviceID: string = '';
  private selectedCategory: ClipFilterCategory = 'all';
  private searchQuery: string = '';
  private roomFingerprint: string = '--------';
  private runtimeStatus: SyncRuntimeStatus = {
    lanEnabled: true,
    lanConnected: false,
    lanState: 'waiting',
    relayEnabled: true,
    relayConnected: false,
    relayState: 'waiting',
  };
  private preferences: HarmonySyncPreferences = createDefaultPreferences('harmony-init');
  private keyMismatchWarning: boolean = false;
  private isPulling: boolean = false;
  private isUploadingMedia: boolean = false;
  private toastMessage: string = '';

  constructor(context: common.Context) {
    this.context = context;
    this.cryptoEngine = new HarmonyCryptoEngine();
    this.keyProvider = new AssetKeyProvider(context, this.cryptoEngine);
    this.crypto = new E2EECrypto(this.keyProvider, this.cryptoEngine);
    this.prefsStore = new PreferencesStore(context);
    this.mediaStore = new HarmonyMediaStorage(context);
    this.clipStore = new InMemoryClipStore([], 200);
    this.clipboard = new ClipboardBridge();
    this.mediaPicker = new MediaPickerBridge();

    this.clipStore.setMutationHook(async () => {
      await this.prefsStore.saveHistoryJSON(this.clipStore.exportSnapshotJSON());
      await this.refreshItemsFromStore();
    });
  }

  subscribe(listener: (snapshot: ViewStateSnapshot) => void): () => void {
    this.listeners.push(listener);
    listener(this.buildSnapshot());
    return () => {
      this.listeners = this.listeners.filter((fn) => fn !== listener);
    };
  }

  buildSnapshot(): ViewStateSnapshot {
    return {
      items: this.items,
      filteredItems: this.computeFilteredItems(),
      devices: this.devices,
      selectedDeviceID: this.selectedDeviceID,
      selectedCategory: this.selectedCategory,
      searchQuery: this.searchQuery,
      roomFingerprint: this.roomFingerprint,
      lanState: this.runtimeStatus.lanState,
      relayState: this.runtimeStatus.relayState,
      preferences: clonePreferences(this.preferences),
      keyMismatchWarning: this.keyMismatchWarning,
      isPulling: this.isPulling,
      isUploadingMedia: this.isUploadingMedia,
      toastMessage: this.toastMessage,
    };
  }

  async startIfNeeded(): Promise<void> {
    if (this.started) {
      return;
    }
    this.started = true;
    this.preferences = await this.prefsStore.loadPreferences();
    const savedHistory = await this.prefsStore.loadHistoryJSON();
    this.clipStore.importSnapshotJSON(savedHistory);
    await this.refreshItemsFromStore();

    this.roomFingerprint = await this.crypto.roomFingerprint();
    await this.rebuildCoordinator();
    this.emit();
  }

  async shutdown(): Promise<void> {
    if (this.toastTimerId >= 0) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
    if (this.coordinator) {
      await this.coordinator.stop();
      this.coordinator = undefined;
    }
    this.started = false;
  }

  async onAppForeground(): Promise<void> {
    if (!this.started) {
      return;
    }
    await this.clipStore.pruneExpired();
    await this.refreshItemsFromStore();
    if (this.preferences.relayEnabled) {
      await this.pullLatestFromRelay(true);
    }
  }

  /**
   * Instant toggle for LAN channel (from header pill or SettingsSheet).
   */
  async toggleLanEnabled(): Promise<void> {
    await this.setLanEnabled(!this.preferences.lanEnabled);
  }

  async setLanEnabled(enabled: boolean): Promise<void> {
    this.preferences.lanEnabled = enabled;
    await this.prefsStore.savePreferences(this.preferences);
    if (this.coordinator) {
      this.runtimeStatus = await this.coordinator.setLanEnabled(enabled);
    }
    this.showToast(enabled ? '已开启局域网直连 (LAN)' : '已关闭局域网直连 (LAN)');
    this.emit();
  }

  /**
   * Instant toggle for Relay channel (from header pill or SettingsSheet).
   */
  async toggleRelayEnabled(): Promise<void> {
    await this.setRelayEnabled(!this.preferences.relayEnabled);
  }

  async setRelayEnabled(enabled: boolean): Promise<void> {
    this.preferences.relayEnabled = enabled;
    await this.prefsStore.savePreferences(this.preferences);
    if (this.coordinator) {
      this.runtimeStatus = await this.coordinator.setRelayEnabled(enabled);
    }
    this.showToast(enabled ? '已开启加密中继 (Relay)' : '已关闭加密中继 (Relay)');
    this.emit();
  }

  async setAutoWriteRemote(enabled: boolean): Promise<void> {
    this.preferences.autoWriteRemoteToPasteboard = enabled;
    await this.prefsStore.savePreferences(this.preferences);
    this.emit();
  }

  async updateRelayURL(newURL: string): Promise<boolean> {
    const validated = validateRelayBaseURL(newURL);
    if (!validated) {
      this.showToast('请输入有效的 wss:// 或 https:// 中继地址');
      return false;
    }
    this.preferences.relayURL = validated;
    await this.prefsStore.savePreferences(this.preferences);
    await this.rebuildCoordinator();
    this.showToast('已更新中继地址并重新连接');
    this.emit();
    return true;
  }

  async resetDefaultRelayURL(): Promise<void> {
    if (DEFAULT_RELAY_URL.trim().length > 0) {
      await this.updateRelayURL(DEFAULT_RELAY_URL);
      return;
    }
    this.preferences.relayURL = '';
    await this.prefsStore.savePreferences(this.preferences);
    await this.rebuildCoordinator();
    this.emit();
  }

  /**
   * Called directly from HarmonyOS `PasteButton` Security Component `onClick`!
   * Reads the system clipboard with zero permission prompts and syncs immediately.
   */
  async syncFromSystemPasteboard(): Promise<void> {
    if (!this.coordinator) {
      return;
    }
    try {
      const clip = await this.clipboard.readSystemClipboard();
      if (clip.kind === 'text' && clip.text) {
        if (isExcludedSecretText(clip.text)) {
          this.showToast('检测到剪存同步密钥，已自动忽略避免外泄');
          return;
        }
        if (
          this.clipboard.isRecentSelfWriteText(clip.text) ||
          this.coordinator.isEchoSuppressedText(clip.text)
        ) {
          this.showToast('剪贴板内容刚同步，无需重复发送');
          return;
        }
        const report = await this.coordinator.captureLocalText(clip.text);
        if (report.realtimeChannelsUsed.length > 0) {
          this.showToast(`已加密同步 (${report.realtimeChannelsUsed.join(' + ').toUpperCase()})`);
        } else {
          this.showToast('已保存到本地剪存');
        }
      } else if (clip.kind === 'image' && clip.imageBytes) {
        if (
          this.clipboard.isRecentSelfWriteImage(clip.imageBytes) ||
          this.coordinator.isEchoSuppressedMedia(clip.imageBytes)
        ) {
          this.showToast('剪贴板图片刚同步，无需重复发送');
          return;
        }
        this.isUploadingMedia = true;
        this.emit();
        try {
          const report = await this.coordinator.captureLocalMedia(
            'image',
            clip.imageBytes,
            clip.mimeType ?? 'image/jpeg',
            'clipboard.jpg',
            undefined,
            ['image']
          );
          this.showToast(
            report.realtimeChannelsUsed.length > 0 ? '已加密同步剪贴板图片' : '已保存剪贴板图片'
          );
        } finally {
          this.isUploadingMedia = false;
          this.emit();
        }
      } else {
        this.showToast('系统剪贴板为空');
      }
    } catch {
      this.showToast('读取系统剪贴板失败');
    }
  }

  async pickAndSendMedia(): Promise<void> {
    if (!this.coordinator) {
      return;
    }
    try {
      const picked = await this.mediaPicker.pickPhotosOrVideos(5);
      if (picked.length === 0) {
        return;
      }
      this.isUploadingMedia = true;
      this.emit();
      try {
        for (let i = 0; i < picked.length; i++) {
          const media = picked[i];
          await this.coordinator.captureLocalMedia(
            media.kind,
            media.data,
            media.mimeType,
            media.fileName,
            undefined,
            [media.kind]
          );
        }
        this.showToast(`已加密发送 ${picked.length} 项媒体`);
      } finally {
        this.isUploadingMedia = false;
        this.emit();
      }
    } catch {
      this.showToast('选择或发送媒体失败');
    }
  }

  async handleIncomingShare(payload: IncomingSharePayload): Promise<void> {
    if (!this.coordinator) {
      return;
    }
    if (payload.kind === 'text' && payload.text) {
      await this.coordinator.captureLocalText(payload.text);
      this.showToast('已接收系统分享并加密同步');
    } else if (payload.kind === 'mediaUri' && payload.uris) {
      this.isUploadingMedia = true;
      this.emit();
      try {
        for (let i = 0; i < payload.uris.length; i++) {
          const media = await this.mediaPicker.readUriPayload(payload.uris[i]);
          if (media) {
            await this.coordinator.captureLocalMedia(
              media.kind,
              media.data,
              media.mimeType,
              media.fileName,
              undefined,
              [media.kind]
            );
          }
        }
        this.showToast('已接收分享媒体并加密同步');
      } finally {
        this.isUploadingMedia = false;
        this.emit();
      }
    }
  }

  async pullLatestFromRelay(silent: boolean = false): Promise<void> {
    if (!this.coordinator || this.isPulling) {
      return;
    }
    if (!this.preferences.relayEnabled) {
      if (!silent) {
        this.showToast('请先开启加密中继 (Relay)');
      }
      return;
    }
    this.isPulling = true;
    this.emit();
    try {
      const pulled = await this.coordinator.pullRecentFromRelay();
      if (!silent) {
        this.showToast(pulled.length > 0 ? `已拉取 ${pulled.length} 条新记录` : '已是最新');
      }
    } catch {
      if (!silent) {
        this.showToast('拉取失败，请检查网络连接');
      }
    } finally {
      this.isPulling = false;
      this.emit();
    }
  }

  async copyItem(item: ClipItem, cleanURL: boolean = false): Promise<void> {
    // Suppress local echo BEFORE writing to pasteboard; never mutate origin or re-push.
    this.coordinator?.suppressLocalEcho(item);
    if (item.text !== undefined && item.text.length > 0) {
      const targetText = cleanURL && item.kind === 'url'
        ? cleanTrackingParameters(item.text)
        : item.text;
      if (targetText !== item.text) {
        this.coordinator?.suppressLocalEchoText(targetText);
      }
      await this.clipboard.writeText(targetText, item.contentHash);
      this.showToast(cleanURL ? '已去追踪参数并复制' : '已复制到剪贴板');
      return;
    }
    if (item.kind === 'image' && this.coordinator) {
      const localName = await this.coordinator.ensureLocalMediaFileName(item);
      if (localName) {
        const bytes = await this.coordinator.readLocalMediaBytes(localName);
        if (bytes && bytes.length > 0) {
          this.coordinator.suppressLocalEchoMedia(bytes, item.contentHash);
          await this.clipboard.writeImageBytes(bytes, item.contentHash);
          this.showToast('已复制图片到剪贴板');
          return;
        }
      }
      this.showToast('正在下载加密图片，请稍候');
    }
  }

  async togglePin(item: ClipItem): Promise<void> {
    const updated = this.coordinator
      ? await this.coordinator.togglePinAndSync(item.id)
      : await this.clipStore.togglePin(item.id);
    if (updated) {
      this.showToast(updated.isPinned ? '已置顶收藏' : '已取消置顶');
    }
  }

  async deleteItem(item: ClipItem): Promise<void> {
    if (this.coordinator) {
      await this.coordinator.deleteAndSync(item.id);
    } else {
      await this.clipStore.delete(item.id);
      if (item.localMediaFileName) {
        await this.mediaStore.delete(item.localMediaFileName);
      }
    }
    this.showToast('已删除记录');
  }

  async copyRoomFingerprint(): Promise<void> {
    await this.clipboard.writeText(this.roomFingerprint);
    this.showToast(`已复制房间指纹 ${this.roomFingerprint}`);
  }

  async copySyncKey(): Promise<void> {
    const syncKey = await this.crypto.exportSyncKey();
    await this.clipboard.writeText(syncKey);
    this.showToast('已复制同步密钥 (clipnest-key:...)');
  }

  /**
   * Called from SettingsSheet's `PasteButton` `onClick` to import `clipnest-key:...` safely.
   */
  async importSyncKeyFromPasteboard(): Promise<boolean> {
    try {
      const clip = await this.clipboard.readSystemClipboard();
      if (clip.kind !== 'text' || !clip.text) {
        this.showToast('剪贴板中没有文本密钥');
        return false;
      }
      return await this.importSyncKeyText(clip.text);
    } catch {
      this.showToast('读取剪贴板密钥失败');
      return false;
    }
  }

  async importSyncKeyText(rawText: string): Promise<boolean> {
    try {
      await this.crypto.importMasterKeyBase64(rawText);
      this.keyMismatchWarning = false;
      this.roomFingerprint = await this.crypto.roomFingerprint();
      await this.rebuildCoordinator();
      this.showToast(`已导入密钥，房间指纹 ${this.roomFingerprint}`);
      this.emit();
      return true;
    } catch {
      this.showToast('同步密钥格式无效，请检查后重试');
      return false;
    }
  }

  async applyPassphrase(passphrase: string): Promise<boolean> {
    try {
      await this.crypto.applyPassphrase(passphrase);
      this.keyMismatchWarning = false;
      this.roomFingerprint = await this.crypto.roomFingerprint();
      await this.rebuildCoordinator();
      this.showToast(`已应用口令，房间指纹 ${this.roomFingerprint}`);
      this.emit();
      return true;
    } catch (err) {
      if (err instanceof E2EEError && err.code === 'passphraseTooShort') {
        this.showToast(`口令长度至少需要 ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} 个字符`);
      } else {
        this.showToast('口令派生失败，请重试');
      }
      return false;
    }
  }

  setCategory(category: ClipFilterCategory): void {
    this.selectedCategory = category;
    this.emit();
  }

  setSelectedDeviceID(deviceID: string): void {
    this.selectedDeviceID = deviceID;
    this.emit();
  }

  setSearchQuery(query: string): void {
    this.searchQuery = query;
    this.emit();
  }

  mediaFilePath(item: ClipItem): string | undefined {
    if (!item.localMediaFileName) {
      return undefined;
    }
    return `file://${this.mediaStore.filePath(item.localMediaFileName)}`;
  }

  private async rebuildCoordinator(): Promise<void> {
    if (this.coordinator) {
      await this.coordinator.stop();
      this.coordinator = undefined;
    }

    const creds = await this.crypto.transportCredentials();
    const lanTransport = new HarmonyLANTransport(
      this.context,
      this.preferences.deviceID,
      creds.lan
    );

    const validRelayURL = validateRelayBaseURL(this.preferences.relayURL);
    const relayTransport = validRelayURL
      ? new HarmonyRelayTransport(
          validRelayURL,
          creds.roomID,
          this.preferences.deviceID,
          creds.roomAuthToken
        )
      : undefined;
    const blobClient = validRelayURL ? new HarmonyRelayBlobClient(validRelayURL) : undefined;

    this.coordinator = new SyncCoordinator({
      deviceID: this.preferences.deviceID,
      deviceName: this.preferences.deviceName,
      store: this.clipStore,
      mediaStore: this.mediaStore,
      crypto: this.crypto,
      lanTransport,
      relayTransport,
      blobClient,
      lanEnabled: this.preferences.lanEnabled,
      relayEnabled: this.preferences.relayEnabled,
      onRemoteItemReceived: async (
        item: ClipItem,
        channel: SyncChannelKind,
        source?: ReceiveSource
      ) => {
        await this.handleRemoteItemReceived(item, channel, source ?? 'realtime');
      },
      onDiagnosticEvent: (event: SyncDiagnosticEvent) => {
        this.handleDiagnosticEvent(event);
      },
      onStatusChanged: (status: SyncRuntimeStatus) => {
        this.runtimeStatus = status;
        this.emit();
      },
    });

    await this.coordinator.start();
    this.runtimeStatus = await this.coordinator.runtimeStatus();
    this.emit();
  }

  private shouldAutoWriteToPasteboard(item: ClipItem, source: ReceiveSource): boolean {
    if (!this.preferences.autoWriteRemoteToPasteboard) {
      return false;
    }
    if (source === 'realtime') {
      return true;
    }
    // Never overwrite system pasteboard with stale backfill items;
    // only allow a single newest fresh item (<= 2 minutes old and newer than latest local clip).
    const ageMs = Date.now() - item.createdAt.getTime();
    if (ageMs > 2 * 60 * 1000) {
      return false;
    }
    let latestLocalCreatedMs = -1;
    for (let i = 0; i < this.items.length; i++) {
      const existing = this.items[i];
      if (existing.originDeviceID === this.preferences.deviceID) {
        const ts = existing.createdAt.getTime();
        if (ts > latestLocalCreatedMs) {
          latestLocalCreatedMs = ts;
        }
      }
    }
    if (latestLocalCreatedMs >= 0 && item.createdAt.getTime() <= latestLocalCreatedMs) {
      return false;
    }
    return true;
  }

  private async handleRemoteItemReceived(
    item: ClipItem,
    channel: SyncChannelKind,
    source: ReceiveSource = 'realtime'
  ): Promise<void> {
    this.keyMismatchWarning = false;
    if (item.deletedAt !== undefined) {
      await this.refreshItemsFromStore();
      return;
    }
    if (this.shouldAutoWriteToPasteboard(item, source)) {
      if (item.text !== undefined && item.text.length > 0) {
        if (
          !this.clipboard.isRecentSelfWrite(item.contentHash) &&
          !this.clipboard.isRecentSelfWriteText(item.text)
        ) {
          this.coordinator?.suppressLocalEcho(item);
          await this.clipboard.writeText(item.text, item.contentHash);
        }
      } else if (item.kind === 'image' && item.localMediaFileName && this.coordinator) {
        const bytes = await this.coordinator.readLocalMediaBytes(item.localMediaFileName);
        if (
          bytes &&
          bytes.length > 0 &&
          !this.clipboard.isRecentSelfWrite(item.contentHash) &&
          !this.clipboard.isRecentSelfWriteImage(bytes, item.contentHash)
        ) {
          this.coordinator.suppressLocalEchoMedia(bytes, item.contentHash);
          await this.clipboard.writeImageBytes(bytes, item.contentHash);
        }
      }
    }
    this.showToast(`收到来自 ${item.originDeviceName} (${channel.toUpperCase()})`);
    await this.refreshItemsFromStore();
  }

  private handleDiagnosticEvent(event: SyncDiagnosticEvent): void {
    if (event.kind === 'decryptionFailed') {
      this.keyMismatchWarning = true;
      this.emit();
    } else if (event.kind === 'mediaReady') {
      void this.refreshItemsFromStore();
    } else if (event.kind === 'mediaTransferFailed' && event.reason) {
      this.showToast(event.reason);
    }
  }

  private async refreshItemsFromStore(): Promise<void> {
    this.items = await this.clipStore.list(200);
    this.devices = await this.clipStore.listDevices();
    if (
      this.selectedDeviceID.length > 0 &&
      !this.devices.some((dev) => dev.deviceID === this.selectedDeviceID)
    ) {
      this.selectedDeviceID = '';
    }
    this.emit();
  }

  private computeFilteredItems(): ClipItem[] {
    const query = this.searchQuery.trim().toLowerCase();
    const out: ClipItem[] = [];
    for (let i = 0; i < this.items.length; i++) {
      const item = this.items[i];
      if (this.selectedDeviceID.length > 0 && item.originDeviceID !== this.selectedDeviceID) {
        continue;
      }
      if (!this.matchesCategory(item, this.selectedCategory)) {
        continue;
      }
      if (query.length > 0) {
        const textMatch = item.text ? item.text.toLowerCase().includes(query) : false;
        const devMatch = item.originDeviceName.toLowerCase().includes(query);
        const tagMatch = item.tags.some((t) => t.toLowerCase().includes(query));
        if (!textMatch && !devMatch && !tagMatch) {
          continue;
        }
      }
      out.push(item);
    }
    return out;
  }

  private matchesCategory(item: ClipItem, category: ClipFilterCategory): boolean {
    switch (category) {
      case 'all':
        return true;
      case 'pinned':
        return item.isPinned;
      case 'text':
        return item.kind === 'text' || item.kind === 'color';
      case 'link':
        return item.kind === 'url';
      case 'media':
        return item.kind === 'image' || item.kind === 'video' || item.kind === 'file';
    }
  }

  private showToast(message: string): void {
    this.toastMessage = message;
    this.emit();
    if (this.toastTimerId >= 0) {
      clearTimeout(this.toastTimerId);
    }
    this.toastTimerId = setTimeout(() => {
      this.toastMessage = '';
      this.toastTimerId = -1;
      this.emit();
    }, 2600);
  }

  private emit(): void {
    const snap = this.buildSnapshot();
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i](snap);
    }
  }
}
