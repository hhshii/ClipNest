import {
  canUseContent, ClipContentKind, ClipItem, cloneClipItem, computeClipHash, createClipItem,
  hasBinaryMedia, isDeletedClipItem, isExcludedSecretText, makeClipTombstone, makeToggledPinItem, matchesMediaHash,
} from './ClipItem';
import { ClipStore, UpsertOutcome } from './ClipStore';
import { classifyText } from './ContentClassifier';
import { E2EECrypto } from './E2EECrypto';
import { generateUUID, utf8Encode } from './Encoding';
import { HybridLogicalClock } from './HybridLogicalClock';
import { sha256HexParts } from './Sha256';
import { SyncEnvelope } from './SyncEnvelope';

export type SyncChannelKind = 'lan' | 'relay';
export type ReceiveSource = 'realtime' | 'backfill';
export type ChannelState = 'connected' | 'waiting' | 'off';

export interface RelayFetchOptions { since?: number; limit?: number; }
export interface SyncRuntimeStatus {
  lanEnabled: boolean; lanConnected: boolean; lanState: ChannelState;
  relayEnabled: boolean; relayConnected: boolean; relayState: ChannelState;
}
export interface SyncDeliveryReport {
  item: ClipItem; realtimeChannelUsed?: SyncChannelKind; realtimeChannelsUsed: SyncChannelKind[];
}
export interface SyncDiagnosticEvent {
  kind: 'decryptionFailed' | 'mediaReady' | 'mediaTransferFailed';
  senderDeviceID?: string; channel?: SyncChannelKind; itemID?: string; localFileName?: string; reason?: string;
}
export interface SyncTransport {
  readonly channel: SyncChannelKind;
  start(): Promise<void>;
  stop(): Promise<void>;
  isAvailable(): Promise<boolean>;
  send(envelope: SyncEnvelope): Promise<void>;
  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void;
  setOnAvailabilityChange?(handler?: (connected: boolean) => void): void;
}
export interface RelayBlobTransport {
  uploadEncryptedBlob(ciphertext: Uint8Array, roomID: string, blobID: string, roomAuthToken: string): Promise<void>;
  downloadEncryptedBlob(roomID: string, blobID: string, roomAuthToken: string): Promise<Uint8Array>;
  publishEnvelope(envelope: SyncEnvelope, roomAuthToken: string): Promise<void>;
  fetchRecentEnvelopes(roomID: string, deviceID: string, roomAuthToken: string, options?: RelayFetchOptions): Promise<SyncEnvelope[]>;
}
export interface MediaStorage {
  save(data: Uint8Array, id: string, fileExtension: string): Promise<string>;
  read(fileName: string): Promise<Uint8Array | undefined>;
  exists(fileName: string): Promise<boolean>;
  delete(fileName: string): Promise<void>;
  pruneOrphans(keepFileNames: Set<string>): Promise<void>;
}
export interface SyncCoordinatorConfig {
  deviceID: string; deviceName: string; store: ClipStore; mediaStore?: MediaStorage; crypto: E2EECrypto;
  lanTransport?: SyncTransport; relayTransport?: SyncTransport; blobClient?: RelayBlobTransport;
  lanEnabled?: boolean; relayEnabled?: boolean;
  onRemoteItemReceived?: (item: ClipItem, channel: SyncChannelKind, source?: ReceiveSource) => Promise<void> | void;
  onDiagnosticEvent?: (event: SyncDiagnosticEvent) => Promise<void> | void;
  onStatusChanged?: (status: SyncRuntimeStatus) => void;
}

export const normalizeClipboardText = (text: string): string => text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
export const computeNormalizedTextKey = (text: string): string => `text:${sha256HexParts([utf8Encode(normalizeClipboardText(text))])}`;
export const computeRawMediaKey = (data: Uint8Array): string => `media:${sha256HexParts([data])}`;

/** Bounded multi-entry TTL echo-suppression cache (default 30s, max 64 entries). */
export class EchoSuppressionCache {
  private readonly ttlMs: number;
  private readonly maxEntries: number;
  private readonly entries = new Map<string, number>();

  constructor(ttlMs = 30_000, maxEntries = 64) {
    this.ttlMs = Math.max(1, ttlMs);
    this.maxEntries = Math.max(1, maxEntries);
  }

  recordKey(key: string, nowMs = Date.now()): void {
    const k = key.trim().toLowerCase();
    if (!k) return;
    this.entries.forEach((exp, entryKey) => { if (exp <= nowMs) this.entries.delete(entryKey); });
    this.entries.delete(k);
    this.entries.set(k, nowMs + this.ttlMs);
    while (this.entries.size > this.maxEntries) {
      const oldest = this.entries.keys().next().value;
      if (oldest === undefined) break;
      this.entries.delete(oldest);
    }
  }

  recordHash(hash: string, nowMs = Date.now()): void { const h = hash.trim().toLowerCase(); if (h) this.recordKey(`hash:${h}`, nowMs); }
  recordText(text: string, contentHash?: string, nowMs = Date.now()): void {
    this.recordKey(computeNormalizedTextKey(text), nowMs);
    this.recordHash(computeClipHash('text', text), nowMs);
    const kind = classifyText(text).kind;
    if (kind !== 'text') this.recordHash(computeClipHash(kind, text), nowMs);
    if (contentHash) this.recordHash(contentHash, nowMs);
  }
  recordMediaBytes(bytes: Uint8Array, contentHash?: string, nowMs = Date.now()): void {
    this.recordKey(computeRawMediaKey(bytes), nowMs);
    this.recordHash(computeClipHash('image', undefined, bytes), nowMs);
    if (contentHash) this.recordHash(contentHash, nowMs);
  }
  recordItem(item: ClipItem, nowMs = Date.now()): void {
    this.recordHash(item.contentHash, nowMs);
    if (item.text !== undefined) this.recordText(item.text, item.contentHash, nowMs);
    if (item.payloadData !== undefined) this.recordMediaBytes(item.payloadData, item.contentHash, nowMs);
  }

  hasKey(key: string, nowMs = Date.now()): boolean {
    if (this.entries.size === 0) return false;
    const k = key.trim().toLowerCase();
    const exp = k ? this.entries.get(k) : undefined;
    if (exp === undefined) return false;
    if (exp <= nowMs) { this.entries.delete(k); return false; }
    return true;
  }

  hasHash(hash: string, nowMs = Date.now()): boolean {
    const h = this.entries.size > 0 ? hash.trim().toLowerCase() : '';
    return h.length > 0 && this.hasKey(`hash:${h}`, nowMs);
  }
  hasText(text: string, nowMs = Date.now()): boolean { return this.entries.size > 0 && this.hasKey(computeNormalizedTextKey(text), nowMs); }
  hasMediaBytes(bytes: Uint8Array, contentHash?: string, nowMs = Date.now()): boolean {
    return this.entries.size > 0 && (
      (contentHash !== undefined && this.hasHash(contentHash, nowMs)) ||
      this.hasKey(computeRawMediaKey(bytes), nowMs) ||
      this.hasHash(computeClipHash('image', undefined, bytes), nowMs)
    );
  }
  hasItem(item: ClipItem, nowMs = Date.now()): boolean {
    return this.entries.size > 0 && (
      this.hasHash(item.contentHash, nowMs) ||
      (item.text !== undefined && this.hasText(item.text, nowMs)) ||
      (item.payloadData !== undefined && this.hasMediaBytes(item.payloadData, item.contentHash, nowMs))
    );
  }
  clear(): void { this.entries.clear(); }
}

export class InMemoryMediaStorage implements MediaStorage {
  private readonly files = new Map<string, Uint8Array>();

  async save(data: Uint8Array, id: string, fileExtension: string): Promise<string> {
    const fileName = `${id.toLowerCase()}.${fileExtension.replace(/^\./, '') || 'bin'}`;
    this.files.set(fileName, data.slice());
    return fileName;
  }
  async read(fileName: string): Promise<Uint8Array | undefined> { return this.files.get(fileName)?.slice(); }
  async exists(fileName: string): Promise<boolean> { return this.files.has(fileName); }
  async delete(fileName: string): Promise<void> { this.files.delete(fileName); }
  async pruneOrphans(keep: Set<string>): Promise<void> {
    this.files.forEach((_v, k) => { if (!keep.has(k)) this.files.delete(k); });
  }
}

const MIME_TO_EXT: Record<string, string> = {
  'image/png': 'png', 'image/jpeg': 'jpg', 'image/jpg': 'jpg', 'image/webp': 'webp',
  'image/heic': 'heic', 'image/gif': 'gif', 'video/mp4': 'mp4', 'video/quicktime': 'mov',
};

export function fileExtensionForMedia(kind: ClipContentKind, mimeType?: string, fileName?: string): string {
  if (fileName) {
    const dot = fileName.lastIndexOf('.');
    const ext = dot > 0 ? fileName.slice(dot + 1).toLowerCase().replace(/[^a-z0-9]/g, '') : '';
    if (ext.length > 0 && ext.length <= 8) return ext;
  }
  return MIME_TO_EXT[(mimeType ?? '').toLowerCase()] ?? (kind === 'image' ? 'jpg' : kind === 'video' ? 'mp4' : 'bin');
}

/** Orchestrates local persistence, E2EE, independent LAN/Relay routing, and encrypted media blobs. */
export class SyncCoordinator {
  static readonly INLINE_RELAY_THRESHOLD_BYTES = 384 * 1024;
  static readonly ECHO_SUPPRESSION_TTL_MS = 30_000;
  static readonly MAX_CLOCK_SKEW_MS = 5_000;
  static readonly DEFAULT_RELAY_PULL_LIMIT = 8;

  readonly deviceID: string;
  readonly deviceName: string;
  private readonly cfg: SyncCoordinatorConfig;
  private readonly mediaStore: MediaStorage;
  private readonly echoCache = new EchoSuppressionCache(SyncCoordinator.ECHO_SUPPRESSION_TTL_MS, 64);
  private readonly hlcClock: HybridLogicalClock;
  private readonly inFlightBlobDownloads = new Map<string, Promise<string | undefined>>();
  private lanEnabled: boolean;
  private relayEnabled: boolean;
  private isStopped = false;
  private lastRelayCursorMs?: number;

  constructor(config: SyncCoordinatorConfig) {
    this.cfg = config;
    this.deviceID = config.deviceID;
    this.deviceName = config.deviceName;
    this.mediaStore = config.mediaStore ?? new InMemoryMediaStorage();
    this.lanEnabled = config.lanEnabled ?? config.lanTransport !== undefined;
    this.relayEnabled = config.relayEnabled ?? config.relayTransport !== undefined;
    this.hlcClock = new HybridLogicalClock(config.deviceID);
  }

  setOnRemoteItemReceived(h?: (item: ClipItem, ch: SyncChannelKind, src?: ReceiveSource) => Promise<void> | void): void { this.cfg.onRemoteItemReceived = h; }
  setOnDiagnosticEvent(h?: (ev: SyncDiagnosticEvent) => Promise<void> | void): void { this.cfg.onDiagnosticEvent = h; }
  setOnStatusChanged(h?: (st: SyncRuntimeStatus) => void): void { this.cfg.onStatusChanged = h; }
  suppressLocalEcho(item: ClipItem, nowMs?: number): void { this.echoCache.recordItem(item, nowMs); }
  suppressLocalEchoText(text: string, hash?: string, nowMs?: number): void { this.echoCache.recordText(text, hash, nowMs); }
  suppressLocalEchoMedia(bytes: Uint8Array, hash?: string, nowMs?: number): void { this.echoCache.recordMediaBytes(bytes, hash, nowMs); }
  suppressLocalEchoHash(hash: string, nowMs?: number): void { this.echoCache.recordHash(hash, nowMs); }
  isEchoSuppressedText(text: string, nowMs?: number): boolean { return this.echoCache.hasText(text, nowMs); }
  isEchoSuppressedMedia(bytes: Uint8Array, hash?: string, nowMs?: number): boolean { return this.echoCache.hasMediaBytes(bytes, hash, nowMs); }
  isEchoSuppressed(item: ClipItem, nowMs?: number): boolean { return this.echoCache.hasItem(item, nowMs); }
  setLanEnabled(enabled: boolean): Promise<SyncRuntimeStatus> { return this.setChannelEnabled('lan', enabled); }
  setRelayEnabled(enabled: boolean): Promise<SyncRuntimeStatus> { return this.setChannelEnabled('relay', enabled); }
  readLocalMediaBytes(fileName: string): Promise<Uint8Array | undefined> { return this.mediaStore.read(fileName); }

  async runtimeStatus(): Promise<SyncRuntimeStatus> {
    const avail = await Promise.all([
      this.lanEnabled && this.cfg.lanTransport ? this.cfg.lanTransport.isAvailable() : Promise.resolve(false),
      this.relayEnabled && this.cfg.relayTransport ? this.cfg.relayTransport.isAvailable() : Promise.resolve(false),
    ]);
    return {
      lanEnabled: this.lanEnabled, lanConnected: avail[0], lanState: !this.lanEnabled ? 'off' : avail[0] ? 'connected' : 'waiting',
      relayEnabled: this.relayEnabled, relayConnected: avail[1], relayState: !this.relayEnabled ? 'off' : avail[1] ? 'connected' : 'waiting',
    };
  }

  async start(): Promise<void> {
    this.isStopped = false;
    await this.syncTransport(this.cfg.lanTransport, this.lanEnabled);
    await this.syncTransport(this.cfg.relayTransport, this.relayEnabled);
    await this.emitStatus();
  }

  async stop(): Promise<void> {
    this.isStopped = true;
    this.inFlightBlobDownloads.clear();
    await this.syncTransport(this.cfg.lanTransport, false);
    await this.syncTransport(this.cfg.relayTransport, false);
    await this.emitStatus();
  }

  private async setChannelEnabled(channel: SyncChannelKind, enabled: boolean): Promise<SyncRuntimeStatus> {
    if ((channel === 'lan' ? this.lanEnabled : this.relayEnabled) === enabled) return this.runtimeStatus();
    if (channel === 'lan') this.lanEnabled = enabled; else this.relayEnabled = enabled;
    await this.syncTransport(channel === 'lan' ? this.cfg.lanTransport : this.cfg.relayTransport, enabled && !this.isStopped);
    return this.emitStatus();
  }

  async captureLocalText(text: string, expiresAt?: Date): Promise<SyncDeliveryReport> {
    if (isExcludedSecretText(text)) {
      return { item: createClipItem({ kind: 'text', originDeviceID: this.deviceID, originDeviceName: this.deviceName, expiresAt }), realtimeChannelsUsed: [] };
    }
    const classified = classifyText(text);
    return this.captureLocalItem(createClipItem({
      kind: classified.kind, text, originDeviceID: this.deviceID, originDeviceName: this.deviceName, tags: classified.tags, expiresAt,
    }));
  }

  async captureLocalMedia(
    kind: ClipContentKind, data: Uint8Array, mimeType: string, fileName?: string,
    thumbnailData?: Uint8Array, tags: string[] = [], expiresAt?: Date
  ): Promise<SyncDeliveryReport> {
    const itemID = generateUUID();
    const contentHash = computeClipHash(kind, undefined, data);
    const item = createClipItem({
      id: itemID, kind, thumbnailData, mediaFileName: fileName, mediaMimeType: mimeType,
      mediaByteSize: data.length, contentHash, originDeviceID: this.deviceID, originDeviceName: this.deviceName, tags, expiresAt,
    });
    if (!canUseContent(item) || this.echoCache.hasMediaBytes(data, contentHash)) return { item, realtimeChannelsUsed: [] };
    const latestDup = await this.findLatestDuplicate(contentHash);
    if (latestDup) return { item: latestDup, realtimeChannelsUsed: [] };

    const savedName = await this.saveMediaBytes(item, data, itemID);
    item.localMediaFileName = savedName;
    item.mediaFileName = fileName ?? savedName;
    item.hlcTimestamp = this.hlcClock.tick(item.updatedAt);

    let outcome: UpsertOutcome;
    try { outcome = await this.cfg.store.upsert(item); } catch (err) { await this.mediaStore.delete(savedName); throw err; }
    if (this.isDuplicateOutcome(outcome, item.id)) {
      if (outcome.item.localMediaFileName !== savedName) await this.mediaStore.delete(savedName);
      return { item: outcome.item, realtimeChannelsUsed: [] };
    }

    let inline: Promise<SyncEnvelope> | undefined;
    const sealInline = (): Promise<SyncEnvelope> => {
      inline ??= this.cfg.crypto.seal(this.wireItem(outcome.item, data), this.deviceID);
      return inline;
    };
    const mediaRes = await Promise.all([
      this.sendMediaOverLAN(outcome.item, sealInline),
      this.sendMediaOverRelay(outcome.item, data, sealInline),
    ]);
    if (!mediaRes[1].sent && mediaRes[1].errorReason && canUseContent(item)) {
      await this.cfg.onDiagnosticEvent?.({ kind: 'mediaTransferFailed', itemID: item.id, reason: mediaRes[1].errorReason });
    }
    await this.pruneOrphanMediaFiles();
    return this.buildReport(outcome.item, mediaRes[0], mediaRes[1].sent);
  }

  async captureLocalItem(item: ClipItem): Promise<SyncDeliveryReport> {
    if (!canUseContent(item) || this.echoCache.hasItem(item)) return { item, realtimeChannelsUsed: [] };
    const latestDup = await this.findLatestDuplicate(item.contentHash, item.id);
    if (latestDup) return { item: latestDup, realtimeChannelsUsed: [] };

    const stamped = cloneClipItem(item);
    stamped.hlcTimestamp = this.advanceHLC(stamped.hlcTimestamp, new Date(Math.max(Date.now(), stamped.updatedAt.getTime())));
    const outcome = await this.cfg.store.upsert(stamped);
    if (this.isDuplicateOutcome(outcome, stamped.id)) return { item: outcome.item, realtimeChannelsUsed: [] };

    const sent = await this.broadcastEnvelope(
      await this.cfg.crypto.seal(this.wireItem(outcome.item, outcome.item.payloadData), this.deviceID), outcome.item
    );
    return this.buildReport(outcome.item, sent[0], sent[1]);
  }

  async togglePinAndSync(id: string): Promise<ClipItem | undefined> {
    const now = new Date();
    const existing = await this.cfg.store.item(id, false, now);
    if (!existing || !canUseContent(existing, now)) return undefined;
    const persisted = (await this.cfg.store.upsert(makeToggledPinItem(existing, now, this.advanceHLC(existing.hlcTimestamp, now)), now)).item;
    const envelope = await this.cfg.crypto.seal(this.wireItem(persisted, undefined), this.deviceID);
    envelope.isBackfill = true;
    await this.broadcastEnvelope(envelope, persisted);
    return persisted;
  }

  async deleteAndSync(id: string): Promise<void> {
    const now = new Date();
    const existing = await this.cfg.store.item(id, true, now);
    const base = existing ?? createClipItem({ id, kind: 'text', originDeviceID: this.deviceID, originDeviceName: this.deviceName, createdAt: now, updatedAt: now });
    const tomb = makeClipTombstone(base, now, this.advanceHLC(existing?.hlcTimestamp, now));
    if ((await this.cfg.store.upsert(tomb, now)).kind === 'ignoredDuplicate') return;
    if (existing?.localMediaFileName) await this.mediaStore.delete(existing.localMediaFileName);
    await this.broadcastEnvelope(await this.cfg.crypto.seal(tomb, this.deviceID), tomb);
  }

  async handleIncoming(env: SyncEnvelope, ch: SyncChannelKind, downloadRemoteMedia = true, source: ReceiveSource = 'realtime'): Promise<ClipItem | undefined> {
    return (await this.processIncomingEnvelope(env, ch, downloadRemoteMedia, true, source)).item;
  }

  async handleIncomingBatch(envelopes: SyncEnvelope[], ch: SyncChannelKind, source: ReceiveSource = 'backfill', downloadRemoteMedia = true): Promise<ClipItem[]> {
    const imported: ClipItem[] = [];
    let newest: ClipItem | undefined;
    for (const env of envelopes) {
      if (this.isStopped) break;
      const res = await this.processIncomingEnvelope(env, ch, downloadRemoteMedia, false, source);
      if (res.item) {
        imported.push(res.item);
        if (res.wasInserted && (!newest || res.item.createdAt.getTime() >= newest.createdAt.getTime())) newest = res.item;
      }
    }
    if (newest && !this.isStopped && canUseContent(newest)) await this.cfg.onRemoteItemReceived?.(newest, ch, source);
    return imported;
  }

  async pullRecentFromRelay(options?: RelayFetchOptions): Promise<ClipItem[]> {
    if (!this.relayEnabled || !this.cfg.blobClient || this.isStopped) return [];
    const creds = await this.cfg.crypto.sessionCredentials();
    const envelopes = await this.cfg.blobClient.fetchRecentEnvelopes(creds.roomID, this.deviceID, creds.roomAuthToken, {
      since: options?.since ?? this.lastRelayCursorMs, limit: options?.limit ?? SyncCoordinator.DEFAULT_RELAY_PULL_LIMIT,
    });
    return this.handleIncomingBatch(envelopes, 'relay', 'backfill');
  }

  async ensureLocalMediaFileName(item: ClipItem): Promise<string | undefined> {
    if (!canUseContent(item) || !hasBinaryMedia(item)) return undefined;
    if (item.localMediaFileName && (await this.mediaStore.exists(item.localMediaFileName))) return item.localMediaFileName;
    return item.remoteBlobID ? this.downloadAndAttachBlob(item, item.remoteBlobID) : undefined;
  }

  async pruneOrphanMediaFiles(): Promise<void> {
    const keep = new Set<string>();
    for (const item of await this.cfg.store.list()) if (item.localMediaFileName) keep.add(item.localMediaFileName);
    await this.mediaStore.pruneOrphans(keep);
  }

  private async processIncomingEnvelope(
    envelope: SyncEnvelope, channel: SyncChannelKind, downloadRemoteMedia: boolean, notifyCallback: boolean, source: ReceiveSource
  ): Promise<{ item?: ClipItem; wasInserted: boolean }> {
    if (this.isStopped || envelope.senderDeviceID === this.deviceID) return { wasInserted: false };
    let expectedRoomID: string;
    try { expectedRoomID = await this.cfg.crypto.deriveRoomID(); } catch { return { wasInserted: false }; }
    if (envelope.roomID.toLowerCase() !== expectedRoomID.toLowerCase()) return { wasInserted: false };

    if (channel === 'relay') {
      const bounded = Math.min(envelope.sentAt.getTime(), Date.now());
      if (this.lastRelayCursorMs === undefined || bounded > this.lastRelayCursorMs) this.lastRelayCursorMs = bounded;
    }

    let item: ClipItem;
    try { item = await this.cfg.crypto.open(envelope); }
    catch {
      await this.cfg.onDiagnosticEvent?.({ kind: 'decryptionFailed', senderDeviceID: envelope.senderDeviceID, channel });
      return { wasInserted: false };
    }

    const now = new Date();
    const maxAllowedMs = now.getTime() + SyncCoordinator.MAX_CLOCK_SKEW_MS;
    if (item.createdAt.getTime() > maxAllowedMs) item.createdAt = new Date(maxAllowedMs);
    if (item.hlcTimestamp) this.hlcClock.receive(item.hlcTimestamp, now);

    if (isDeletedClipItem(item)) {
      item.localMediaFileName = item.payloadData = item.thumbnailData = undefined;
      item.isPinned = false;
      const prev = await this.cfg.store.item(item.id, false, now);
      let outcome: UpsertOutcome;
      try { outcome = await this.cfg.store.upsert(item, now); } catch { return { wasInserted: false }; }
      if (outcome.kind === 'ignoredDuplicate') return { wasInserted: false };
      if (prev?.localMediaFileName) await this.mediaStore.delete(prev.localMediaFileName);
      if (notifyCallback && !this.isStopped) await this.cfg.onRemoteItemReceived?.(outcome.item, channel, source);
      return { item: this.isStopped ? undefined : outcome.item, wasInserted: true };
    }

    if (!canUseContent(item) || (item.originDeviceID === this.deviceID && !(await this.cfg.store.item(item.id, false, now)))) {
      return { wasInserted: false };
    }

    item.localMediaFileName = undefined;
    let savedFile: string | undefined, rawMedia: Uint8Array | undefined;
    if (hasBinaryMedia(item) && item.payloadData !== undefined) {
      if (!matchesMediaHash(item, item.payloadData) || !canUseContent(item)) return { wasInserted: false };
      rawMedia = item.payloadData;
      savedFile = await this.saveMediaBytes(item, rawMedia);
      item.localMediaFileName = savedFile;
      item.mediaByteSize = rawMedia.length;
      item.payloadData = undefined;
    }

    let outcome: UpsertOutcome;
    try { if (!canUseContent(item)) throw new Error('expired'); outcome = await this.cfg.store.upsert(item); }
    catch { if (savedFile) await this.mediaStore.delete(savedFile); return { wasInserted: false }; }

    if (!isDeletedClipItem(outcome.item)) {
      this.echoCache.recordItem(outcome.item);
      if (rawMedia) this.echoCache.recordMediaBytes(rawMedia, outcome.item.contentHash);
    }

    if (outcome.kind === 'ignoredDuplicate') {
      const existing = outcome.item;
      const same = existing.kind === item.kind && existing.contentHash.toLowerCase() === item.contentHash.toLowerCase();
      if (savedFile) {
        if (!isDeletedClipItem(existing) && same && canUseContent(existing) && !existing.localMediaFileName && item.mediaByteSize !== undefined) {
          const attached = await this.cfg.store.attachLocalMedia(existing, savedFile, item.mediaByteSize);
          if (attached) {
            await this.cfg.onDiagnosticEvent?.({ kind: 'mediaReady', itemID: attached.id, localFileName: savedFile });
            return { item: canUseContent(attached) && !this.isStopped ? attached : undefined, wasInserted: false };
          }
        }
        await this.mediaStore.delete(savedFile);
      }
      return { item: !isDeletedClipItem(existing) && same && canUseContent(existing) && !this.isStopped ? existing : undefined, wasInserted: false };
    }

    const saved = outcome.item;
    if (!canUseContent(saved) || this.isStopped) return { wasInserted: false };
    const wasInserted = outcome.kind === 'inserted';
    if (notifyCallback) await this.cfg.onRemoteItemReceived?.(saved, channel, !wasInserted && envelope.isBackfill === true ? 'backfill' : source);
    if (downloadRemoteMedia && !isDeletedClipItem(saved) && hasBinaryMedia(saved) && !saved.localMediaFileName && saved.remoteBlobID) {
      await this.downloadAndAttachBlob(saved, saved.remoteBlobID);
    }
    return { item: canUseContent(saved) && !this.isStopped ? saved : undefined, wasInserted };
  }

  private async downloadAndAttachBlob(item: ClipItem, blobID: string): Promise<string | undefined> {
    const existing = this.inFlightBlobDownloads.get(item.id);
    if (existing) return existing;
    const task = this.executeBlobDownload(item, blobID);
    this.inFlightBlobDownloads.set(item.id, task);
    try { return await task; } finally { if (this.inFlightBlobDownloads.get(item.id) === task) this.inFlightBlobDownloads.delete(item.id); }
  }

  private async executeBlobDownload(item: ClipItem, blobID: string): Promise<string | undefined> {
    if (this.isStopped || !this.cfg.blobClient || !canUseContent(item) || !hasBinaryMedia(item)) return undefined;
    try {
      const creds = await this.cfg.crypto.sessionCredentials();
      const encrypted = await this.cfg.blobClient.downloadEncryptedBlob(creds.roomID, blobID, creds.roomAuthToken);
      if (this.isStopped || !canUseContent(item)) return undefined;
      const plaintext = await this.cfg.crypto.openBlob(encrypted, E2EECrypto.blobAAD(creds.roomID, blobID));
      if (!matchesMediaHash(item, plaintext)) {
        await this.cfg.onDiagnosticEvent?.({ kind: 'mediaTransferFailed', itemID: item.id, reason: '媒体哈希校验失败，已拒绝写入' });
        return undefined;
      }
      const savedName = await this.saveMediaBytes(item, plaintext);
      if (!(await this.cfg.store.attachLocalMedia(item, savedName, plaintext.length))) {
        await this.mediaStore.delete(savedName);
        return undefined;
      }
      this.echoCache.recordMediaBytes(plaintext, item.contentHash);
      await this.cfg.onDiagnosticEvent?.({ kind: 'mediaReady', itemID: item.id, localFileName: savedName });
      return savedName;
    } catch (err) {
      await this.cfg.onDiagnosticEvent?.({ kind: 'mediaTransferFailed', itemID: item.id, reason: err instanceof Error ? err.message : 'Blob download failed' });
      return undefined;
    }
  }

  private saveMediaBytes(item: ClipItem, data: Uint8Array, id = generateUUID()): Promise<string> {
    return this.mediaStore.save(data, id, fileExtensionForMedia(item.kind, item.mediaMimeType, item.mediaFileName));
  }

  private async findLatestDuplicate(contentHash: string, excludeId?: string): Promise<ClipItem | undefined> {
    const latest = this.cfg.store.latestActiveItem
      ? await this.cfg.store.latestActiveItem()
      : (await this.cfg.store.list()).reduce<ClipItem | undefined>(
          (best, cur) => (!best || cur.createdAt.getTime() > best.createdAt.getTime() ? cur : best), undefined
        );
    if (!latest || latest.contentHash.toLowerCase() !== contentHash.toLowerCase()) return undefined;
    return excludeId && latest.id.toLowerCase() === excludeId.toLowerCase() ? undefined : latest;
  }

  private wireItem(item: ClipItem, payloadData?: Uint8Array): ClipItem {
    const copy = cloneClipItem(item);
    copy.localMediaFileName = undefined;
    copy.payloadData = payloadData;
    return copy;
  }

  private advanceHLC(existingHLC: string | undefined, now: Date): string {
    if (existingHLC) this.hlcClock.receive(existingHLC, now);
    return this.hlcClock.tick(now);
  }

  private isDuplicateOutcome(outcome: UpsertOutcome, expectedID: string): boolean {
    return outcome.kind === 'ignoredDuplicate' || (outcome.kind === 'updated' && outcome.item.id.toLowerCase() !== expectedID.toLowerCase());
  }

  private buildReport(item: ClipItem, lanOk: boolean, relayOk: boolean): SyncDeliveryReport {
    const channels: SyncChannelKind[] = [];
    if (lanOk) channels.push('lan');
    if (relayOk) channels.push('relay');
    return { item, realtimeChannelUsed: channels[0], realtimeChannelsUsed: channels };
  }

  private async syncTransport(t: SyncTransport | undefined, active: boolean): Promise<void> {
    if (!t) return;
    if (!active) { t.setOnEnvelope(undefined); await t.stop(); return; }
    t.setOnEnvelope((env) => { void this.handleIncoming(env, t.channel); });
    t.setOnAvailabilityChange?.(() => { void this.emitStatus(); });
    try { await t.start(); } catch { /* retry in background */ }
  }

  private broadcastEnvelope(env: SyncEnvelope, item: ClipItem): Promise<[boolean, boolean]> {
    return Promise.all([this.sendEnvelopeOverLAN(env, item), this.sendEnvelopeOverRelay(env, item)]);
  }

  private async canSendLAN(item: ClipItem): Promise<boolean> {
    return this.lanEnabled && !!this.cfg.lanTransport && canUseContent(item) && (await this.cfg.lanTransport.isAvailable());
  }

  private async sendEnvelopeOverLAN(env: SyncEnvelope, item: ClipItem): Promise<boolean> {
    if (!(await this.canSendLAN(item))) return false;
    try { await this.cfg.lanTransport!.send(env); return true; } catch { return false; }
  }

  private async sendEnvelopeOverRelay(env: SyncEnvelope, item: ClipItem, authToken?: string): Promise<boolean> {
    if (!this.relayEnabled || !canUseContent(item)) return false;
    if (this.cfg.relayTransport && (await this.cfg.relayTransport.isAvailable())) {
      try { await this.cfg.relayTransport.send(env); return true; } catch { /* fallback to HTTP /publish */ }
    }
    if (this.cfg.blobClient && canUseContent(item)) {
      try { await this.cfg.blobClient.publishEnvelope(env, authToken ?? (await this.cfg.crypto.deriveRoomAuthToken())); return true; }
      catch { return false; }
    }
    return false;
  }

  private async sendMediaOverLAN(item: ClipItem, sealInline: () => Promise<SyncEnvelope>): Promise<boolean> {
    if (!(await this.canSendLAN(item))) return false;
    try { await this.cfg.lanTransport!.send(await sealInline()); return true; }
    catch { return false; }
  }

  private async sendMediaOverRelay(item: ClipItem, data: Uint8Array, sealInline: () => Promise<SyncEnvelope>): Promise<{ sent: boolean; errorReason?: string }> {
    if (!this.relayEnabled || !canUseContent(item)) return { sent: false };
    const wsAvail = this.cfg.relayTransport ? await this.cfg.relayTransport.isAvailable() : false;
    if (!wsAvail && !this.cfg.blobClient) return { sent: false };
    try {
      let envelope: SyncEnvelope;
      let token: string | undefined;
      if (data.length <= SyncCoordinator.INLINE_RELAY_THRESHOLD_BYTES) {
        envelope = await sealInline();
      } else if (this.cfg.blobClient) {
        const creds = await this.cfg.crypto.sessionCredentials();
        const blobID = item.id.toLowerCase();
        const encrypted = await this.cfg.crypto.sealBlob(data, E2EECrypto.blobAAD(creds.roomID, blobID));
        if (!canUseContent(item)) return { sent: false };
        await this.cfg.blobClient.uploadEncryptedBlob(encrypted, creds.roomID, blobID, creds.roomAuthToken);
        const relayItem = this.wireItem(item, undefined);
        relayItem.remoteBlobID = blobID;
        envelope = await this.cfg.crypto.seal(relayItem, this.deviceID);
        if (envelope.roomID !== creds.roomID) return { sent: false };
        token = creds.roomAuthToken;
      } else {
        return { sent: false, errorReason: 'Relay blob client not configured for large media' };
      }
      const sent = await this.sendEnvelopeOverRelay(envelope, item, token);
      return sent ? { sent: true } : { sent: false, errorReason: 'Relay 未连接' };
    } catch (err) {
      return { sent: false, errorReason: err instanceof Error ? err.message : 'Relay 媒体发送失败' };
    }
  }

  private async emitStatus(): Promise<SyncRuntimeStatus> {
    const status = await this.runtimeStatus();
    this.cfg.onStatusChanged?.(status);
    return status;
  }
}
