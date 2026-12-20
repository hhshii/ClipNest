import {
  canUseContent,
  ClipContentKind,
  ClipItem,
  cloneClipItem,
  computeClipHash,
  createClipItem,
  hasBinaryMedia,
  isDeletedClipItem,
  isExcludedSecretText,
  matchesMediaHash,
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

export interface RelayFetchOptions {
  since?: number;
  limit?: number;
}

/**
 * Normalizes clipboard text line endings so echo detection matches across OS pasteboard conversions.
 */
export function normalizeClipboardText(text: string): string {
  return text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
}

export function computeNormalizedTextKey(text: string): string {
  const normalized = normalizeClipboardText(text);
  return `text:${sha256HexParts([utf8Encode(normalized)])}`;
}

export function computeRawMediaKey(data: Uint8Array): string {
  return `media:${sha256HexParts([data])}`;
}

/**
 * Bounded multi-entry TTL echo-suppression cache (default 30s, max 64 entries).
 * Entries remain valid for their full TTL window (not deleted on first read)
 * so repeated pasteboard callbacks or manual reads within the window never echo back.
 */
export class EchoSuppressionCache {
  private readonly ttlMs: number;
  private readonly maxEntries: number;
  private readonly entries: Map<string, number> = new Map<string, number>();

  constructor(ttlMs: number = 30_000, maxEntries: number = 64) {
    this.ttlMs = Math.max(1, ttlMs);
    this.maxEntries = Math.max(1, maxEntries);
  }

  recordKey(key: string, nowMs: number = Date.now()): void {
    const trimmed = key.trim().toLowerCase();
    if (trimmed.length === 0) {
      return;
    }
    this.pruneExpired(nowMs);
    if (this.entries.has(trimmed)) {
      this.entries.delete(trimmed);
    }
    this.entries.set(trimmed, nowMs + this.ttlMs);
    while (this.entries.size > this.maxEntries) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey === undefined) {
        break;
      }
      this.entries.delete(oldestKey);
    }
  }

  recordHash(contentHash: string, nowMs: number = Date.now()): void {
    const normalized = contentHash.trim().toLowerCase();
    if (normalized.length > 0) {
      this.recordKey(`hash:${normalized}`, nowMs);
    }
  }

  recordText(text: string, contentHash?: string, nowMs: number = Date.now()): void {
    this.recordKey(computeNormalizedTextKey(text), nowMs);
    this.recordHash(computeClipHash('text', text), nowMs);
    const classified = classifyText(text);
    if (classified.kind !== 'text') {
      this.recordHash(computeClipHash(classified.kind, text), nowMs);
    }
    if (contentHash) {
      this.recordHash(contentHash, nowMs);
    }
  }

  recordMediaBytes(bytes: Uint8Array, contentHash?: string, nowMs: number = Date.now()): void {
    this.recordKey(computeRawMediaKey(bytes), nowMs);
    this.recordHash(computeClipHash('image', undefined, bytes), nowMs);
    if (contentHash) {
      this.recordHash(contentHash, nowMs);
    }
  }

  recordItem(item: ClipItem, nowMs: number = Date.now()): void {
    this.recordHash(item.contentHash, nowMs);
    if (item.text !== undefined) {
      this.recordText(item.text, item.contentHash, nowMs);
    }
    if (item.payloadData !== undefined) {
      this.recordMediaBytes(item.payloadData, item.contentHash, nowMs);
    }
  }

  hasKey(key: string, nowMs: number = Date.now()): boolean {
    const trimmed = key.trim().toLowerCase();
    if (trimmed.length === 0) {
      return false;
    }
    const expiresAt = this.entries.get(trimmed);
    if (expiresAt === undefined) {
      return false;
    }
    if (expiresAt <= nowMs) {
      this.entries.delete(trimmed);
      return false;
    }
    return true;
  }

  hasHash(contentHash: string, nowMs: number = Date.now()): boolean {
    const normalized = contentHash.trim().toLowerCase();
    if (normalized.length === 0) {
      return false;
    }
    return this.hasKey(`hash:${normalized}`, nowMs);
  }

  hasText(text: string, nowMs: number = Date.now()): boolean {
    return this.hasKey(computeNormalizedTextKey(text), nowMs);
  }

  hasMediaBytes(bytes: Uint8Array, contentHash?: string, nowMs: number = Date.now()): boolean {
    if (this.hasKey(computeRawMediaKey(bytes), nowMs)) {
      return true;
    }
    if (this.hasHash(computeClipHash('image', undefined, bytes), nowMs)) {
      return true;
    }
    if (contentHash && this.hasHash(contentHash, nowMs)) {
      return true;
    }
    return false;
  }

  hasItem(item: ClipItem, nowMs: number = Date.now()): boolean {
    if (this.hasHash(item.contentHash, nowMs)) {
      return true;
    }
    if (item.text !== undefined && this.hasText(item.text, nowMs)) {
      return true;
    }
    if (item.payloadData !== undefined && this.hasMediaBytes(item.payloadData, item.contentHash, nowMs)) {
      return true;
    }
    return false;
  }

  clear(): void {
    this.entries.clear();
  }

  private pruneExpired(nowMs: number): void {
    const expired: string[] = [];
    this.entries.forEach((expiresAt, key) => {
      if (expiresAt <= nowMs) {
        expired.push(key);
      }
    });
    for (let i = 0; i < expired.length; i++) {
      this.entries.delete(expired[i]);
    }
  }
}

/**
 * 3-state indicator used by HarmonyOS header pills and settings:
 * - `connected`: enabled and actively connected to peers / relay (green)
 * - `waiting`: enabled, searching for peers or reconnecting (amber)
 * - `off`: disabled by user toggle (gray)
 */
export type ChannelState = 'connected' | 'waiting' | 'off';

export interface SyncRuntimeStatus {
  lanEnabled: boolean;
  lanConnected: boolean;
  lanState: ChannelState;
  relayEnabled: boolean;
  relayConnected: boolean;
  relayState: ChannelState;
}

export interface SyncDeliveryReport {
  item: ClipItem;
  realtimeChannelUsed?: SyncChannelKind;
  realtimeChannelsUsed: SyncChannelKind[];
}

export interface SyncDiagnosticEvent {
  kind: 'decryptionFailed' | 'mediaReady' | 'mediaTransferFailed';
  senderDeviceID?: string;
  channel?: SyncChannelKind;
  itemID?: string;
  localFileName?: string;
  reason?: string;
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
  uploadEncryptedBlob(
    ciphertext: Uint8Array,
    roomID: string,
    blobID: string,
    roomAuthToken: string
  ): Promise<void>;
  downloadEncryptedBlob(
    roomID: string,
    blobID: string,
    roomAuthToken: string
  ): Promise<Uint8Array>;
  publishEnvelope(envelope: SyncEnvelope, roomAuthToken: string): Promise<void>;
  fetchRecentEnvelopes(
    roomID: string,
    deviceID: string,
    roomAuthToken: string,
    options?: RelayFetchOptions
  ): Promise<SyncEnvelope[]>;
}

export interface MediaStorage {
  save(data: Uint8Array, id: string, fileExtension: string): Promise<string>;
  read(fileName: string): Promise<Uint8Array | undefined>;
  exists(fileName: string): Promise<boolean>;
  delete(fileName: string): Promise<void>;
  pruneOrphans(keepFileNames: Set<string>): Promise<void>;
}

export class InMemoryMediaStorage implements MediaStorage {
  private readonly files: Map<string, Uint8Array> = new Map<string, Uint8Array>();

  async save(data: Uint8Array, id: string, fileExtension: string): Promise<string> {
    const ext = fileExtension.startsWith('.') ? fileExtension.slice(1) : fileExtension;
    const safeExt = ext.length > 0 ? ext : 'bin';
    const fileName = `${id.toLowerCase()}.${safeExt}`;
    this.files.set(fileName, data.slice());
    return fileName;
  }

  async read(fileName: string): Promise<Uint8Array | undefined> {
    const data = this.files.get(fileName);
    return data ? data.slice() : undefined;
  }

  async exists(fileName: string): Promise<boolean> {
    return this.files.has(fileName);
  }

  async delete(fileName: string): Promise<void> {
    this.files.delete(fileName);
  }

  async pruneOrphans(keepFileNames: Set<string>): Promise<void> {
    const toDelete: string[] = [];
    this.files.forEach((_value, key) => {
      if (!keepFileNames.has(key)) {
        toDelete.push(key);
      }
    });
    for (let i = 0; i < toDelete.length; i++) {
      this.files.delete(toDelete[i]);
    }
  }
}

export function fileExtensionForMedia(
  kind: ClipContentKind,
  mimeType?: string,
  fileName?: string
): string {
  if (fileName) {
    const dot = fileName.lastIndexOf('.');
    if (dot > 0 && dot + 1 < fileName.length) {
      const ext = fileName.slice(dot + 1).toLowerCase().replace(/[^a-z0-9]/g, '');
      if (ext.length > 0 && ext.length <= 8) {
        return ext;
      }
    }
  }
  const mime = (mimeType ?? '').toLowerCase();
  if (mime === 'image/png') {
    return 'png';
  }
  if (mime === 'image/jpeg' || mime === 'image/jpg') {
    return 'jpg';
  }
  if (mime === 'image/webp') {
    return 'webp';
  }
  if (mime === 'image/heic') {
    return 'heic';
  }
  if (mime === 'image/gif') {
    return 'gif';
  }
  if (mime === 'video/mp4') {
    return 'mp4';
  }
  if (mime === 'video/quicktime') {
    return 'mov';
  }
  if (kind === 'image') {
    return 'jpg';
  }
  if (kind === 'video') {
    return 'mp4';
  }
  return 'bin';
}

export interface SyncCoordinatorConfig {
  deviceID: string;
  deviceName: string;
  store: ClipStore;
  mediaStore?: MediaStorage;
  crypto: E2EECrypto;
  lanTransport?: SyncTransport;
  relayTransport?: SyncTransport;
  blobClient?: RelayBlobTransport;
  lanEnabled?: boolean;
  relayEnabled?: boolean;
  onRemoteItemReceived?: (
    item: ClipItem,
    channel: SyncChannelKind,
    source?: ReceiveSource
  ) => Promise<void> | void;
  onDiagnosticEvent?: (event: SyncDiagnosticEvent) => Promise<void> | void;
  onStatusChanged?: (status: SyncRuntimeStatus) => void;
}

/**
 * Orchestrates local persistence, E2EE encryption, independent LAN/Relay channel routing,
 * encrypted Relay media blob offloading (> 384 KiB), and cross-channel deduplication.
 * Matches Swift `SyncCoordinator.swift` semantics.
 */
export class SyncCoordinator {
  /** Payloads > 384 KiB are offloaded to encrypted Relay blob storage with AAD authentication. */
  static readonly INLINE_RELAY_THRESHOLD_BYTES: number = 384 * 1024;
  static readonly ECHO_SUPPRESSION_TTL_MS: number = 30_000;
  static readonly MAX_CLOCK_SKEW_MS: number = 5_000;
  static readonly DEFAULT_RELAY_PULL_LIMIT: number = 8;

  readonly deviceID: string;
  readonly deviceName: string;

  private readonly store: ClipStore;
  private readonly mediaStore: MediaStorage;
  private readonly crypto: E2EECrypto;
  private lanTransport?: SyncTransport;
  private relayTransport?: SyncTransport;
  private blobClient?: RelayBlobTransport;

  private lanEnabled: boolean;
  private relayEnabled: boolean;
  private isStopped: boolean = false;

  private onRemoteItemReceived?: (
    item: ClipItem,
    channel: SyncChannelKind,
    source?: ReceiveSource
  ) => Promise<void> | void;
  private onDiagnosticEvent?: (event: SyncDiagnosticEvent) => Promise<void> | void;
  private onStatusChanged?: (status: SyncRuntimeStatus) => void;

  private readonly echoCache: EchoSuppressionCache = new EchoSuppressionCache(
    SyncCoordinator.ECHO_SUPPRESSION_TTL_MS,
    64
  );
  private readonly hlcClock: HybridLogicalClock;
  private lastRelayCursorMs?: number;

  private readonly inFlightBlobDownloads: Map<string, Promise<string | undefined>> = new Map<
    string,
    Promise<string | undefined>
  >();

  constructor(config: SyncCoordinatorConfig) {
    this.deviceID = config.deviceID;
    this.deviceName = config.deviceName;
    this.store = config.store;
    this.mediaStore = config.mediaStore ?? new InMemoryMediaStorage();
    this.crypto = config.crypto;
    this.lanTransport = config.lanTransport;
    this.relayTransport = config.relayTransport;
    this.blobClient = config.blobClient;
    this.lanEnabled = config.lanEnabled ?? config.lanTransport !== undefined;
    this.relayEnabled = config.relayEnabled ?? config.relayTransport !== undefined;
    this.onRemoteItemReceived = config.onRemoteItemReceived;
    this.onDiagnosticEvent = config.onDiagnosticEvent;
    this.onStatusChanged = config.onStatusChanged;
    this.hlcClock = new HybridLogicalClock(config.deviceID);
  }

  setOnRemoteItemReceived(
    handler?: (
      item: ClipItem,
      channel: SyncChannelKind,
      source?: ReceiveSource
    ) => Promise<void> | void
  ): void {
    this.onRemoteItemReceived = handler;
  }

  suppressLocalEcho(item: ClipItem, nowMs: number = Date.now()): void {
    this.echoCache.recordItem(item, nowMs);
  }

  suppressLocalEchoText(text: string, contentHash?: string, nowMs: number = Date.now()): void {
    this.echoCache.recordText(text, contentHash, nowMs);
  }

  suppressLocalEchoMedia(bytes: Uint8Array, contentHash?: string, nowMs: number = Date.now()): void {
    this.echoCache.recordMediaBytes(bytes, contentHash, nowMs);
  }

  suppressLocalEchoHash(contentHash: string, nowMs: number = Date.now()): void {
    this.echoCache.recordHash(contentHash, nowMs);
  }

  isEchoSuppressedText(text: string, nowMs: number = Date.now()): boolean {
    return this.echoCache.hasText(text, nowMs);
  }

  isEchoSuppressedMedia(bytes: Uint8Array, contentHash?: string, nowMs: number = Date.now()): boolean {
    return this.echoCache.hasMediaBytes(bytes, contentHash, nowMs);
  }

  isEchoSuppressed(item: ClipItem, nowMs: number = Date.now()): boolean {
    return this.echoCache.hasItem(item, nowMs);
  }

  setOnDiagnosticEvent(handler?: (event: SyncDiagnosticEvent) => Promise<void> | void): void {
    this.onDiagnosticEvent = handler;
  }

  setOnStatusChanged(handler?: (status: SyncRuntimeStatus) => void): void {
    this.onStatusChanged = handler;
  }

  async runtimeStatus(): Promise<SyncRuntimeStatus> {
    const lanConnected =
      this.lanEnabled && this.lanTransport !== undefined
        ? await this.lanTransport.isAvailable()
        : false;
    const relayConnected =
      this.relayEnabled && this.relayTransport !== undefined
        ? await this.relayTransport.isAvailable()
        : false;
    return {
      lanEnabled: this.lanEnabled,
      lanConnected,
      lanState: !this.lanEnabled ? 'off' : lanConnected ? 'connected' : 'waiting',
      relayEnabled: this.relayEnabled,
      relayConnected,
      relayState: !this.relayEnabled ? 'off' : relayConnected ? 'connected' : 'waiting',
    };
  }

  async start(): Promise<void> {
    this.isStopped = false;
    if (this.lanEnabled && this.lanTransport) {
      await this.startTransport(this.lanTransport);
    }
    if (this.relayEnabled && this.relayTransport) {
      await this.startTransport(this.relayTransport);
    }
    await this.emitStatus();
  }

  async stop(): Promise<void> {
    this.isStopped = true;
    this.inFlightBlobDownloads.clear();
    if (this.lanTransport) {
      this.lanTransport.setOnEnvelope(undefined);
      await this.lanTransport.stop();
    }
    if (this.relayTransport) {
      this.relayTransport.setOnEnvelope(undefined);
      await this.relayTransport.stop();
    }
    await this.emitStatus();
  }

  /**
   * Instant independent toggle for LAN channel.
   */
  async setLanEnabled(enabled: boolean): Promise<SyncRuntimeStatus> {
    if (this.lanEnabled === enabled) {
      return this.runtimeStatus();
    }
    this.lanEnabled = enabled;
    if (this.lanTransport) {
      if (enabled && !this.isStopped) {
        await this.startTransport(this.lanTransport);
      } else {
        this.lanTransport.setOnEnvelope(undefined);
        await this.lanTransport.stop();
      }
    }
    return this.emitStatus();
  }

  /**
   * Instant independent toggle for Relay channel.
   */
  async setRelayEnabled(enabled: boolean): Promise<SyncRuntimeStatus> {
    if (this.relayEnabled === enabled) {
      return this.runtimeStatus();
    }
    this.relayEnabled = enabled;
    if (this.relayTransport) {
      if (enabled && !this.isStopped) {
        await this.startTransport(this.relayTransport);
      } else {
        this.relayTransport.setOnEnvelope(undefined);
        await this.relayTransport.stop();
      }
    }
    return this.emitStatus();
  }

  async captureLocalText(text: string, expiresAt?: Date): Promise<SyncDeliveryReport> {
    if (isExcludedSecretText(text)) {
      const skipped = createClipItem({
        kind: 'text',
        originDeviceID: this.deviceID,
        originDeviceName: this.deviceName,
        expiresAt,
      });
      return { item: skipped, realtimeChannelsUsed: [] };
    }
    const classification = classifyText(text);
    const item = createClipItem({
      kind: classification.kind,
      text,
      originDeviceID: this.deviceID,
      originDeviceName: this.deviceName,
      tags: classification.tags,
      expiresAt,
    });
    if (this.echoCache.hasItem(item)) {
      return { item, realtimeChannelsUsed: [] };
    }
    return this.captureLocalItem(item);
  }

  async captureLocalMedia(
    kind: ClipContentKind,
    data: Uint8Array,
    mimeType: string,
    fileName?: string,
    thumbnailData?: Uint8Array,
    tags: string[] = [],
    expiresAt?: Date
  ): Promise<SyncDeliveryReport> {
    const itemID = generateUUID();
    const contentHash = computeClipHash(kind, undefined, data);

    const item = createClipItem({
      id: itemID,
      kind,
      payloadData: undefined,
      thumbnailData,
      mediaFileName: fileName,
      mediaMimeType: mimeType,
      mediaByteSize: data.length,
      contentHash,
      originDeviceID: this.deviceID,
      originDeviceName: this.deviceName,
      tags,
      expiresAt,
    });

    if (!canUseContent(item)) {
      return { item, realtimeChannelsUsed: [] };
    }

    if (this.echoCache.hasHash(contentHash) || this.echoCache.hasMediaBytes(data, contentHash)) {
      return { item, realtimeChannelsUsed: [] };
    }
    const latestMedia = await this.latestActiveItem();
    if (latestMedia && latestMedia.contentHash.toLowerCase() === contentHash.toLowerCase()) {
      return { item: latestMedia, realtimeChannelsUsed: [] };
    }

    const ext = fileExtensionForMedia(kind, mimeType, fileName);
    const savedLocalName = await this.mediaStore.save(data, itemID, ext);
    item.localMediaFileName = savedLocalName;
    item.mediaFileName = fileName ?? savedLocalName;
    item.hlcTimestamp = this.hlcClock.tick(item.updatedAt);

    let outcome: UpsertOutcome;
    try {
      outcome = await this.store.upsert(item);
    } catch (err) {
      await this.mediaStore.delete(savedLocalName);
      throw err;
    }

    if (outcome.kind === 'ignoredDuplicate') {
      await this.mediaStore.delete(savedLocalName);
      return { item: outcome.item, realtimeChannelsUsed: [] };
    }
    if (outcome.kind === 'updated' && outcome.item.id.toLowerCase() !== item.id.toLowerCase()) {
      if (outcome.item.localMediaFileName !== savedLocalName) {
        await this.mediaStore.delete(savedLocalName);
      }
      return { item: outcome.item, realtimeChannelsUsed: [] };
    }

    const lanPromise = this.sendMediaOverLAN(item, data);
    const relayPromise = this.sendMediaOverRelay(item, data);
    const results = await Promise.all([lanPromise, relayPromise]);
    const didLAN = results[0];
    const relayRes = results[1];

    const channelsUsed: SyncChannelKind[] = [];
    if (didLAN) {
      channelsUsed.push('lan');
    }
    if (relayRes.sent) {
      channelsUsed.push('relay');
    } else if (relayRes.errorReason && canUseContent(item)) {
      await this.emitDiagnostic({
        kind: 'mediaTransferFailed',
        itemID: item.id,
        reason: relayRes.errorReason,
      });
    }

    await this.pruneOrphanMediaFiles();

    return {
      item,
      realtimeChannelUsed: channelsUsed.length > 0 ? channelsUsed[0] : undefined,
      realtimeChannelsUsed: channelsUsed,
    };
  }

  async captureLocalItem(item: ClipItem): Promise<SyncDeliveryReport> {
    if (!canUseContent(item)) {
      return { item, realtimeChannelsUsed: [] };
    }

    if (this.echoCache.hasItem(item)) {
      return { item, realtimeChannelsUsed: [] };
    }
    const latest = await this.latestActiveItem();
    if (
      latest &&
      latest.id.toLowerCase() !== item.id.toLowerCase() &&
      latest.contentHash.toLowerCase() === item.contentHash.toLowerCase()
    ) {
      return { item: latest, realtimeChannelsUsed: [] };
    }

    const stamped = cloneClipItem(item);
    const tickAt = new Date(Math.max(Date.now(), stamped.updatedAt.getTime()));
    if (stamped.hlcTimestamp && stamped.hlcTimestamp.length > 0) {
      this.hlcClock.receive(stamped.hlcTimestamp, tickAt);
    }
    stamped.hlcTimestamp = this.hlcClock.tick(tickAt);

    const outcome = await this.store.upsert(stamped);
    if (
      outcome.kind === 'ignoredDuplicate' ||
      (outcome.kind === 'updated' && outcome.item.id.toLowerCase() !== stamped.id.toLowerCase())
    ) {
      return { item: outcome.item, realtimeChannelsUsed: [] };
    }

    const wireItem = cloneClipItem(outcome.item);
    wireItem.localMediaFileName = undefined;
    const envelope = await this.crypto.seal(wireItem, this.deviceID);

    const lanPromise = this.sendEnvelopeOverLAN(envelope, outcome.item);
    const relayPromise = this.sendEnvelopeOverRelay(envelope, outcome.item);
    const results = await Promise.all([lanPromise, relayPromise]);

    const channelsUsed: SyncChannelKind[] = [];
    if (results[0]) {
      channelsUsed.push('lan');
    }
    if (results[1]) {
      channelsUsed.push('relay');
    }

    return {
      item: outcome.item,
      realtimeChannelUsed: channelsUsed.length > 0 ? channelsUsed[0] : undefined,
      realtimeChannelsUsed: channelsUsed,
    };
  }

  async togglePinAndSync(id: string): Promise<ClipItem | undefined> {
    const now = new Date();
    const existing = await this.store.item(id, false, now);
    if (!existing || !canUseContent(existing, now)) {
      return undefined;
    }
    if (existing.hlcTimestamp && existing.hlcTimestamp.length > 0) {
      this.hlcClock.receive(existing.hlcTimestamp, now);
    }
    const freshHLC = this.hlcClock.tick(now);
    const updated = cloneClipItem(existing);
    updated.isPinned = !updated.isPinned;
    updated.updatedAt = new Date(Math.max(now.getTime(), existing.updatedAt.getTime() + 1));
    updated.hlcTimestamp = freshHLC;

    const outcome = await this.store.upsert(updated, now);
    const persisted = outcome.item;

    const wireItem = cloneClipItem(persisted);
    wireItem.localMediaFileName = undefined;
    wireItem.payloadData = undefined;
    const envelope = await this.crypto.seal(wireItem, this.deviceID);
    envelope.isBackfill = true;
    await Promise.all([
      this.sendEnvelopeOverLAN(envelope, persisted),
      this.sendEnvelopeOverRelay(envelope, persisted),
    ]);
    return persisted;
  }

  private async latestActiveItem(): Promise<ClipItem | undefined> {
    const active = await this.store.list();
    if (active.length === 0) {
      return undefined;
    }
    let best = active[0];
    for (let i = 1; i < active.length; i++) {
      if (active[i].createdAt.getTime() > best.createdAt.getTime()) {
        best = active[i];
      }
    }
    return best;
  }

  async deleteAndSync(id: string): Promise<void> {
    const now = new Date();
    const existing = await this.store.item(id, true, now);
    if (existing?.hlcTimestamp && existing.hlcTimestamp.length > 0) {
      this.hlcClock.receive(existing.hlcTimestamp, now);
    }
    const freshHLC = this.hlcClock.tick(now);
    const nextUpdatedMs = Math.max(now.getTime(), (existing?.updatedAt.getTime() ?? now.getTime()) + 1);
    const tombstone = existing
      ? cloneClipItem(existing)
      : createClipItem({
          id,
          kind: 'text',
          originDeviceID: this.deviceID,
          originDeviceName: this.deviceName,
          createdAt: now,
          updatedAt: now,
        });
    tombstone.text = undefined;
    tombstone.payloadData = undefined;
    tombstone.thumbnailData = undefined;
    tombstone.localMediaFileName = undefined;
    tombstone.remoteBlobID = undefined;
    tombstone.isPinned = false;
    tombstone.tags = [];
    tombstone.expiresAt = undefined;
    tombstone.deletedAt = now;
    tombstone.updatedAt = new Date(nextUpdatedMs);
    tombstone.hlcTimestamp = freshHLC;

    if (existing?.localMediaFileName) {
      await this.mediaStore.delete(existing.localMediaFileName);
    }
    await this.store.upsert(tombstone, now);

    const envelope = await this.crypto.seal(tombstone, this.deviceID);
    await Promise.all([
      this.sendEnvelopeOverLAN(envelope, tombstone),
      this.sendEnvelopeOverRelay(envelope, tombstone),
    ]);
  }

  async handleIncoming(
    envelope: SyncEnvelope,
    channel: SyncChannelKind,
    downloadRemoteMedia: boolean = true,
    source: ReceiveSource = 'realtime'
  ): Promise<ClipItem | undefined> {
    const processed = await this.processIncomingEnvelope(
      envelope,
      channel,
      downloadRemoteMedia,
      true,
      source
    );
    return processed.item;
  }

  async handleIncomingBatch(
    envelopes: SyncEnvelope[],
    channel: SyncChannelKind,
    source: ReceiveSource = 'backfill',
    downloadRemoteMedia: boolean = true
  ): Promise<ClipItem[]> {
    const imported: ClipItem[] = [];
    let newestInserted: ClipItem | undefined = undefined;

    for (let i = 0; i < envelopes.length; i++) {
      if (this.isStopped) {
        break;
      }
      const processed = await this.processIncomingEnvelope(
        envelopes[i],
        channel,
        downloadRemoteMedia,
        false,
        source
      );
      if (processed.item) {
        imported.push(processed.item);
        if (processed.wasInserted) {
          if (
            !newestInserted ||
            processed.item.createdAt.getTime() >= newestInserted.createdAt.getTime()
          ) {
            newestInserted = processed.item;
          }
        }
      }
    }

    if (
      newestInserted &&
      this.onRemoteItemReceived &&
      !this.isStopped &&
      canUseContent(newestInserted)
    ) {
      await this.onRemoteItemReceived(newestInserted, channel, source);
    }

    return imported;
  }

  private async processIncomingEnvelope(
    envelope: SyncEnvelope,
    channel: SyncChannelKind,
    downloadRemoteMedia: boolean,
    notifyCallback: boolean,
    source: ReceiveSource
  ): Promise<{ item?: ClipItem; wasInserted: boolean }> {
    if (this.isStopped || envelope.senderDeviceID === this.deviceID) {
      return { wasInserted: false };
    }

    let expectedRoomID: string;
    try {
      expectedRoomID = await this.crypto.deriveRoomID();
    } catch {
      return { wasInserted: false };
    }
    if (envelope.roomID.toLowerCase() !== expectedRoomID.toLowerCase()) {
      return { wasInserted: false };
    }

    if (channel === 'relay') {
      const boundedSentMs = Math.min(envelope.sentAt.getTime(), Date.now());
      if (this.lastRelayCursorMs === undefined || boundedSentMs > this.lastRelayCursorMs) {
        this.lastRelayCursorMs = boundedSentMs;
      }
    }

    let item: ClipItem;
    try {
      item = await this.crypto.open(envelope);
    } catch {
      await this.emitDiagnostic({
        kind: 'decryptionFailed',
        senderDeviceID: envelope.senderDeviceID,
        channel,
      });
      return { wasInserted: false };
    }

    // Clock-skew guard: clamp future createdAt to <= now + 5000ms.
    // Never clamp updatedAt so LWW ordering across out-of-order updates stays monotonic.
    const now = new Date();
    const maxAllowedMs = now.getTime() + SyncCoordinator.MAX_CLOCK_SKEW_MS;
    if (item.createdAt.getTime() > maxAllowedMs) {
      item.createdAt = new Date(maxAllowedMs);
    }

    if (item.hlcTimestamp && item.hlcTimestamp.length > 0) {
      this.hlcClock.receive(item.hlcTimestamp, now);
    }

    // Process tombstones BEFORE originDeviceID self-check because another device may delete
    // an item originally created by this device.
    if (isDeletedClipItem(item)) {
      item.localMediaFileName = undefined;
      item.payloadData = undefined;
      item.thumbnailData = undefined;
      item.isPinned = false;
      const previous = await this.store.item(item.id, false, now);
      let outcome: UpsertOutcome;
      try {
        outcome = await this.store.upsert(item, now);
      } catch {
        return { wasInserted: false };
      }
      if (outcome.kind === 'inserted' || outcome.kind === 'updated') {
        if (previous?.localMediaFileName) {
          await this.mediaStore.delete(previous.localMediaFileName);
        }
        if (notifyCallback && this.onRemoteItemReceived && !this.isStopped) {
          await this.onRemoteItemReceived(outcome.item, channel, source);
        }
        return {
          item: !this.isStopped ? outcome.item : undefined,
          wasInserted: true,
        };
      }
      return { wasInserted: false };
    }

    if (item.originDeviceID === this.deviceID) {
      if (!canUseContent(item)) {
        return { wasInserted: false };
      }
      const existingLocal = await this.store.item(item.id, false, now);
      if (!existingLocal) {
        return { wasInserted: false };
      }
    } else if (!canUseContent(item)) {
      return { wasInserted: false };
    }

    // Strip remote peer's local-only path to prevent path injection.
    item.localMediaFileName = undefined;

    let freshlySavedFileName: string | undefined = undefined;
    let rawMediaPayload: Uint8Array | undefined = undefined;
    if (hasBinaryMedia(item) && item.payloadData !== undefined) {
      if (!matchesMediaHash(item, item.payloadData) || !canUseContent(item)) {
        return { wasInserted: false };
      }
      rawMediaPayload = item.payloadData;
      const ext = fileExtensionForMedia(item.kind, item.mediaMimeType, item.mediaFileName);
      const savedName = await this.mediaStore.save(item.payloadData, generateUUID(), ext);
      item.localMediaFileName = savedName;
      item.mediaByteSize = item.payloadData.length;
      item.payloadData = undefined;
      freshlySavedFileName = savedName;
    }

    if (!canUseContent(item)) {
      if (freshlySavedFileName) {
        await this.mediaStore.delete(freshlySavedFileName);
      }
      return { wasInserted: false };
    }

    let outcome: UpsertOutcome;
    try {
      outcome = await this.store.upsert(item);
    } catch {
      if (freshlySavedFileName) {
        await this.mediaStore.delete(freshlySavedFileName);
      }
      return { wasInserted: false };
    }

    // Populate echo-suppression cache for any accepted active remote content.
    if (!isDeletedClipItem(outcome.item)) {
      this.echoCache.recordItem(outcome.item);
      if (rawMediaPayload) {
        this.echoCache.recordMediaBytes(rawMediaPayload, outcome.item.contentHash);
      }
    }

    if (outcome.kind === 'ignoredDuplicate') {
      const existing = outcome.item;
      const sameContent =
        existing.kind === item.kind &&
        existing.contentHash.toLowerCase() === item.contentHash.toLowerCase();
      if (freshlySavedFileName) {
        if (
          !isDeletedClipItem(existing) &&
          sameContent &&
          canUseContent(existing) &&
          existing.localMediaFileName === undefined &&
          item.mediaByteSize !== undefined
        ) {
          const updated = await this.store.attachLocalMedia(
            existing,
            freshlySavedFileName,
            item.mediaByteSize
          );
          if (updated) {
            await this.emitDiagnostic({
              kind: 'mediaReady',
              itemID: updated.id,
              localFileName: freshlySavedFileName,
            });
            return {
              item: canUseContent(updated) && !this.isStopped ? updated : undefined,
              wasInserted: false,
            };
          }
        }
        await this.mediaStore.delete(freshlySavedFileName);
      }
      return {
        item: !isDeletedClipItem(existing) && sameContent && canUseContent(existing) && !this.isStopped ? existing : undefined,
        wasInserted: false,
      };
    }

    if (outcome.kind === 'inserted') {
      const saved = outcome.item;
      if (!canUseContent(saved) || this.isStopped) {
        return { wasInserted: false };
      }
      if (notifyCallback && this.onRemoteItemReceived) {
        await this.onRemoteItemReceived(saved, channel, source);
      }
      if (
        downloadRemoteMedia &&
        hasBinaryMedia(saved) &&
        saved.localMediaFileName === undefined &&
        saved.remoteBlobID !== undefined
      ) {
        await this.downloadAndAttachBlob(saved, saved.remoteBlobID);
      }
      return {
        item: canUseContent(saved) && !this.isStopped ? saved : undefined,
        wasInserted: true,
      };
    }

    const updated = outcome.item;
    if (notifyCallback && this.onRemoteItemReceived && !this.isStopped && canUseContent(updated)) {
      const effectiveSource: ReceiveSource = envelope.isBackfill === true ? 'backfill' : source;
      await this.onRemoteItemReceived(updated, channel, effectiveSource);
    }
    if (
      downloadRemoteMedia &&
      !isDeletedClipItem(updated) &&
      hasBinaryMedia(updated) &&
      updated.localMediaFileName === undefined &&
      updated.remoteBlobID !== undefined
    ) {
      await this.downloadAndAttachBlob(updated, updated.remoteBlobID);
    }
    return {
      item: canUseContent(updated) && !this.isStopped ? updated : undefined,
      wasInserted: false,
    };
  }

  async pullRecentFromRelay(options?: RelayFetchOptions): Promise<ClipItem[]> {
    if (!this.relayEnabled || !this.blobClient || this.isStopped) {
      return [];
    }
    const creds = await this.crypto.sessionCredentials();
    const fetchOpts: RelayFetchOptions = {
      since: options?.since !== undefined ? options.since : this.lastRelayCursorMs,
      limit: options?.limit !== undefined ? options.limit : SyncCoordinator.DEFAULT_RELAY_PULL_LIMIT,
    };
    const envelopes = await this.blobClient.fetchRecentEnvelopes(
      creds.roomID,
      this.deviceID,
      creds.roomAuthToken,
      fetchOpts
    );
    return this.handleIncomingBatch(envelopes, 'relay', 'backfill');
  }

  async ensureLocalMediaFileName(item: ClipItem): Promise<string | undefined> {
    if (!canUseContent(item) || !hasBinaryMedia(item)) {
      return undefined;
    }
    if (item.localMediaFileName && (await this.mediaStore.exists(item.localMediaFileName))) {
      return item.localMediaFileName;
    }
    if (item.remoteBlobID) {
      return this.downloadAndAttachBlob(item, item.remoteBlobID);
    }
    return undefined;
  }

  async readLocalMediaBytes(fileName: string): Promise<Uint8Array | undefined> {
    return this.mediaStore.read(fileName);
  }

  async pruneOrphanMediaFiles(): Promise<void> {
    const items = await this.store.list();
    const keep = new Set<string>();
    for (let i = 0; i < items.length; i++) {
      const localName = items[i].localMediaFileName;
      if (localName) {
        keep.add(localName);
      }
    }
    await this.mediaStore.pruneOrphans(keep);
  }

  private async downloadAndAttachBlob(
    item: ClipItem,
    blobID: string
  ): Promise<string | undefined> {
    const existingTask = this.inFlightBlobDownloads.get(item.id);
    if (existingTask) {
      return existingTask;
    }

    const task = this.executeBlobDownload(item, blobID);
    this.inFlightBlobDownloads.set(item.id, task);
    try {
      return await task;
    } finally {
      if (this.inFlightBlobDownloads.get(item.id) === task) {
        this.inFlightBlobDownloads.delete(item.id);
      }
    }
  }

  private async executeBlobDownload(
    item: ClipItem,
    blobID: string
  ): Promise<string | undefined> {
    if (this.isStopped || !this.blobClient || !canUseContent(item) || !hasBinaryMedia(item)) {
      return undefined;
    }
    try {
      const creds = await this.crypto.sessionCredentials();
      const encrypted = await this.blobClient.downloadEncryptedBlob(
        creds.roomID,
        blobID,
        creds.roomAuthToken
      );
      if (this.isStopped || !canUseContent(item)) {
        return undefined;
      }
      const aad = E2EECrypto.blobAAD(creds.roomID, blobID);
      const plaintext = await this.crypto.openBlob(encrypted, aad);
      if (!matchesMediaHash(item, plaintext)) {
        await this.emitDiagnostic({
          kind: 'mediaTransferFailed',
          itemID: item.id,
          reason: '媒体哈希校验失败，已拒绝写入',
        });
        return undefined;
      }
      const ext = fileExtensionForMedia(item.kind, item.mediaMimeType, item.mediaFileName);
      const savedName = await this.mediaStore.save(plaintext, generateUUID(), ext);
      const updated = await this.store.attachLocalMedia(item, savedName, plaintext.length);
      if (!updated) {
        await this.mediaStore.delete(savedName);
        return undefined;
      }
      this.echoCache.recordMediaBytes(plaintext, item.contentHash);
      await this.emitDiagnostic({
        kind: 'mediaReady',
        itemID: item.id,
        localFileName: savedName,
      });
      return savedName;
    } catch (err) {
      const reason = err instanceof Error ? err.message : 'Blob download failed';
      await this.emitDiagnostic({
        kind: 'mediaTransferFailed',
        itemID: item.id,
        reason,
      });
      return undefined;
    }
  }

  private async startTransport(transport: SyncTransport): Promise<void> {
    transport.setOnEnvelope((envelope) => {
      void this.handleIncoming(envelope, transport.channel);
    });
    if (transport.setOnAvailabilityChange) {
      transport.setOnAvailabilityChange(() => {
        void this.emitStatus();
      });
    }
    try {
      await transport.start();
    } catch {
      // Transport may retry in background; status pill reflects 'waiting'.
    }
  }

  private async sendEnvelopeOverLAN(envelope: SyncEnvelope, item: ClipItem): Promise<boolean> {
    if (!this.lanEnabled || !this.lanTransport || !canUseContent(item)) {
      return false;
    }
    if (!(await this.lanTransport.isAvailable())) {
      return false;
    }
    try {
      await this.lanTransport.send(envelope);
      return true;
    } catch {
      return false;
    }
  }

  private async sendEnvelopeOverRelay(envelope: SyncEnvelope, item: ClipItem): Promise<boolean> {
    if (!this.relayEnabled || !canUseContent(item)) {
      return false;
    }
    if (this.relayTransport && (await this.relayTransport.isAvailable())) {
      try {
        await this.relayTransport.send(envelope);
        return true;
      } catch {
        // Fall through to HTTP POST /publish if WS fails mid-flight.
      }
    }
    if (this.blobClient && canUseContent(item)) {
      try {
        const token = await this.crypto.deriveRoomAuthToken();
        await this.blobClient.publishEnvelope(envelope, token);
        return true;
      } catch {
        return false;
      }
    }
    return false;
  }

  private async sendMediaOverLAN(item: ClipItem, data: Uint8Array): Promise<boolean> {
    if (!this.lanEnabled || !this.lanTransport || !canUseContent(item)) {
      return false;
    }
    if (!(await this.lanTransport.isAvailable())) {
      return false;
    }
    try {
      const lanItem = cloneClipItem(item);
      lanItem.payloadData = data;
      lanItem.localMediaFileName = undefined;
      const envelope = await this.crypto.seal(lanItem, this.deviceID);
      await this.lanTransport.send(envelope);
      return true;
    } catch {
      return false;
    }
  }

  private async sendMediaOverRelay(
    item: ClipItem,
    data: Uint8Array
  ): Promise<{ sent: boolean; errorReason?: string }> {
    if (!this.relayEnabled || !canUseContent(item)) {
      return { sent: false };
    }
    const wsAvailable =
      this.relayTransport !== undefined ? await this.relayTransport.isAvailable() : false;
    if (!wsAvailable && !this.blobClient) {
      return { sent: false };
    }

    try {
      const relayItem = cloneClipItem(item);
      relayItem.localMediaFileName = undefined;
      const creds = await this.crypto.sessionCredentials();

      if (data.length <= SyncCoordinator.INLINE_RELAY_THRESHOLD_BYTES) {
        relayItem.payloadData = data;
      } else if (this.blobClient) {
        const blobID = item.id.toLowerCase();
        const aad = E2EECrypto.blobAAD(creds.roomID, blobID);
        const encryptedBlob = await this.crypto.sealBlob(data, aad);
        if (!canUseContent(item)) {
          return { sent: false };
        }
        await this.blobClient.uploadEncryptedBlob(
          encryptedBlob,
          creds.roomID,
          blobID,
          creds.roomAuthToken
        );
        relayItem.payloadData = undefined;
        relayItem.remoteBlobID = blobID;
      } else {
        return { sent: false, errorReason: 'Relay blob client not configured for large media' };
      }

      const envelope = await this.crypto.seal(relayItem, this.deviceID);
      if (this.relayTransport && wsAvailable) {
        try {
          await this.relayTransport.send(envelope);
          return { sent: true };
        } catch {
          // Fall back to HTTP POST /publish
        }
      }
      if (this.blobClient && canUseContent(item)) {
        await this.blobClient.publishEnvelope(envelope, creds.roomAuthToken);
        return { sent: true };
      }
      return { sent: false, errorReason: 'Relay 未连接' };
    } catch (err) {
      const reason = err instanceof Error ? err.message : 'Relay 媒体发送失败';
      return { sent: false, errorReason: reason };
    }
  }

  private async emitDiagnostic(event: SyncDiagnosticEvent): Promise<void> {
    if (this.onDiagnosticEvent) {
      await this.onDiagnosticEvent(event);
    }
  }

  private async emitStatus(): Promise<SyncRuntimeStatus> {
    const status = await this.runtimeStatus();
    if (this.onStatusChanged) {
      this.onStatusChanged(status);
    }
    return status;
  }
}
