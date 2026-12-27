import {
  canUseContent, ClipItem, cloneClipItem, isDeletedClipItem, isExcludedSecretText,
  makeClipTombstone, makeToggledPinItem, parseRawClipItem, RawClipItemJSON, serializeClipItemJSON,
} from './ClipItem';
import { bytesEqual } from './Encoding';
import { compareHLCTimestamps, HybridLogicalClock } from './HybridLogicalClock';

export type UpsertOutcomeKind = 'inserted' | 'updated' | 'ignoredDuplicate';
export interface UpsertOutcome { kind: UpsertOutcomeKind; item: ClipItem; }
export interface ClipDeviceSummary { deviceID: string; deviceName: string; itemCount: number; lastSeenAt: Date; }

export interface ClipStore {
  upsert(item: ClipItem, now?: Date): Promise<UpsertOutcome>;
  updateLocalMedia(id: string, localMediaFileName: string, mediaByteSize: number, now?: Date): Promise<ClipItem | undefined>;
  attachLocalMedia(expected: ClipItem, localMediaFileName: string, mediaByteSize: number, now?: Date): Promise<ClipItem | undefined>;
  list(limit?: number, query?: string, pinnedOnly?: boolean, now?: Date, originDeviceID?: string): Promise<ClipItem[]>;
  latestActiveItem?(now?: Date): Promise<ClipItem | undefined>;
  listDevices(now?: Date): Promise<ClipDeviceSummary[]>;
  item(id: string, includeDeleted?: boolean, now?: Date): Promise<ClipItem | undefined>;
  togglePin(id: string, now?: Date): Promise<ClipItem | undefined>;
  delete(id: string, now?: Date): Promise<void>;
  pruneExpired(now?: Date, maxUnpinnedItems?: number): Promise<void>;
}

/** In-memory clip store with cross-device deduplication, HLC/tombstone convergence & origin preservation. */
export class InMemoryClipStore implements ClipStore {
  static readonly RECENT_DEDUP_WINDOW_MS = 30_000;
  static readonly TOMBSTONE_RETENTION_MS = 7 * 24 * 60 * 60 * 1000;

  private items: ClipItem[] = [];
  private readonly maxUnpinnedItems: number;
  private readonly clock = new HybridLogicalClock('harmony-store');
  private pendingSave: Promise<void> = Promise.resolve();
  private onMutated?: (items: ClipItem[]) => Promise<void> | void;

  constructor(initialItems: ClipItem[] = [], maxUnpinnedItems = 200) {
    this.maxUnpinnedItems = Math.max(0, maxUnpinnedItems);
    this.loadItems(initialItems);
  }

  setMutationHook(hook?: (items: ClipItem[]) => Promise<void> | void): void { this.onMutated = hook; }
  exportSnapshotJSON(items: ClipItem[] = this.items): string { return `[${items.map(serializeClipItemJSON).join(',')}]`; }
  async listDevices(now = new Date()): Promise<ClipDeviceSummary[]> { return summarizeClipDevices(this.items, now); }
  async pruneExpired(now = new Date(), maxUnpinned = this.maxUnpinnedItems): Promise<void> {
    if (this.pruneInPlace(now, maxUnpinned)) await this.notifyMutated();
  }

  loadItems(rawItems: ClipItem[]): void {
    const byId = new Map<string, ClipItem>();
    for (const cand of rawItems) {
      if (!isDeletedClipItem(cand) && cand.text !== undefined && isExcludedSecretText(cand.text)) continue;
      const key = cand.id.toLowerCase();
      const existing = byId.get(key);
      if (!existing || isNewerClipItem(cand, existing)) {
        byId.set(key, existing ? preserveOrigin(existing, cand) : cloneClipItem(cand));
      }
    }
    this.items = Array.from(byId.values()).sort(compareClipItems);
  }

  importSnapshotJSON(json: string): void {
    const trimmed = json.trim();
    if (!trimmed) { this.items = []; return; }
    const parsed = JSON.parse(trimmed) as RawClipItemJSON[];
    if (!Array.isArray(parsed)) return;
    const loaded: ClipItem[] = [];
    for (const raw of parsed) { try { loaded.push(parseRawClipItem(raw)); } catch { /* skip corrupt */ } }
    this.loadItems(loaded);
  }

  async upsert(item: ClipItem, now = new Date()): Promise<UpsertOutcome> {
    const incomingDeleted = isDeletedClipItem(item);
    if (!incomingDeleted && !canUseContent(item, now)) return { kind: 'ignoredDuplicate', item: cloneClipItem(item) };
    if (item.hlcTimestamp) this.clock.receive(item.hlcTimestamp, now);

    const existingIdx = this.findIndexById(item.id);
    if (existingIdx >= 0) {
      const existing = this.items[existingIdx];
      if (isDeletedClipItem(existing) || !isExpired(existing, now)) {
        if (!isNewerClipItem(item, existing)) return { kind: 'ignoredDuplicate', item: cloneClipItem(existing) };
        return { kind: 'updated', item: await this.commitAndNotify(preserveOrigin(existing, item), existingIdx, now) };
      }
    }

    if (incomingDeleted) {
      return { kind: 'inserted', item: await this.commitAndNotify(cloneClipItem(item), existingIdx >= 0 ? existingIdx : undefined, now) };
    }

    const hashLower = item.contentHash.toLowerCase();
    let recentSameIdx = -1;
    let latestIdx = -1;
    for (let i = 0; i < this.items.length; i++) {
      const cur = this.items[i];
      if (isSuppressedByTombstone(item, cur)) return { kind: 'ignoredDuplicate', item: cloneClipItem(cur) };
      if (isDeletedClipItem(cur) || isExpired(cur, now)) continue;
      if (cur.contentHash.toLowerCase() === hashLower &&
          Math.abs(cur.createdAt.getTime() - item.createdAt.getTime()) < InMemoryClipStore.RECENT_DEDUP_WINDOW_MS &&
          (recentSameIdx < 0 || isEarlierCanonical(cur, this.items[recentSameIdx]))) {
        recentSameIdx = i;
      }
      if (latestIdx < 0 || cur.createdAt.getTime() > this.items[latestIdx].createdAt.getTime() ||
          (cur.createdAt.getTime() === this.items[latestIdx].createdAt.getTime() && isEarlierCanonical(cur, this.items[latestIdx]))) {
        latestIdx = i;
      }
    }

    if (recentSameIdx >= 0) return this.resolveCanonicalDuplicate(recentSameIdx, item, now);
    if (latestIdx >= 0) {
      const latest = this.items[latestIdx];
      if (latest.originDeviceID.trim().length > 0 && latest.originDeviceID === item.originDeviceID &&
          item.createdAt.getTime() >= latest.createdAt.getTime() && latest.contentHash.toLowerCase() === hashLower) {
        return { kind: 'ignoredDuplicate', item: cloneClipItem(latest) };
      }
    }
    return { kind: 'inserted', item: await this.commitAndNotify(cloneClipItem(item), existingIdx >= 0 ? existingIdx : undefined, now) };
  }

  async item(id: string, includeDeleted = false, now = new Date()): Promise<ClipItem | undefined> {
    const idx = this.findIndexById(id, includeDeleted ? undefined : now);
    return idx < 0 ? undefined : cloneClipItem(this.items[idx]);
  }

  async updateLocalMedia(id: string, fileName: string, byteSize: number, now = new Date()): Promise<ClipItem | undefined> {
    const idx = this.findIndexById(id, now);
    return idx < 0 ? undefined : this.saveLocalMediaAt(idx, fileName, byteSize, now);
  }

  async attachLocalMedia(expected: ClipItem, fileName: string, byteSize: number, now = new Date()): Promise<ClipItem | undefined> {
    const idx = this.findIndexById(expected.id);
    if (idx < 0) return undefined;
    const cur = this.items[idx];
    if (isDeletedClipItem(cur) || cur.kind !== expected.kind || cur.localMediaFileName !== undefined ||
        cur.contentHash.toLowerCase() !== expected.contentHash.toLowerCase() || !canUseContent(cur, now)) {
      return undefined;
    }
    return this.saveLocalMediaAt(idx, fileName, byteSize, now);
  }

  async list(limit?: number, query?: string, pinnedOnly = false, now = new Date(), originDeviceID?: string): Promise<ClipItem[]> {
    const needle = query?.trim().toLowerCase() ?? '', origin = originDeviceID?.trim() ?? '';
    const max = limit !== undefined && limit > 0 ? limit : this.items.length;
    const out: ClipItem[] = [];
    for (const item of this.items) {
      if (pinnedOnly && !item.isPinned) break;
      if (isDeletedClipItem(item) || !canUseContent(item, now)) continue;
      if ((origin && item.originDeviceID !== origin) || (needle && !matchesSearch(item, needle))) continue;
      out.push(cloneClipItem(item));
      if (out.length >= max) break;
    }
    return out;
  }

  async latestActiveItem(now = new Date()): Promise<ClipItem | undefined> {
    let best: ClipItem | undefined;
    for (const item of this.items) {
      if (isDeletedClipItem(item) || !canUseContent(item, now)) continue;
      if (!best || item.createdAt.getTime() > best.createdAt.getTime()) best = item;
      if (!item.isPinned) break;
    }
    return best ? cloneClipItem(best) : undefined;
  }

  async togglePin(id: string, now = new Date()): Promise<ClipItem | undefined> {
    const idx = this.findIndexById(id, now);
    if (idx < 0) return undefined;
    const cur = this.items[idx];
    if (cur.hlcTimestamp) this.clock.receive(cur.hlcTimestamp, now);
    return this.commitAndNotify(makeToggledPinItem(cur, now, this.clock.tick(now)), idx, now);
  }

  async delete(id: string, now = new Date()): Promise<void> {
    const idx = this.findIndexById(id);
    if (idx < 0 || isDeletedClipItem(this.items[idx])) return;
    const cur = this.items[idx];
    if (cur.hlcTimestamp) this.clock.receive(cur.hlcTimestamp, now);
    await this.commitAndNotify(makeClipTombstone(cur, now, this.clock.tick(now)), idx, now, false);
  }

  private findIndexById(id: string, activeAt?: Date): number {
    const target = id.toLowerCase();
    return this.items.findIndex(
      (it) => it.id.toLowerCase() === target && (!activeAt || (!isDeletedClipItem(it) && !isExpired(it, activeAt)))
    );
  }

  private async saveLocalMediaAt(idx: number, fileName: string, byteSize: number, now: Date): Promise<ClipItem> {
    const updated = cloneClipItem(this.items[idx]);
    updated.localMediaFileName = fileName;
    updated.mediaByteSize = byteSize;
    updated.updatedAt = new Date(now.getTime());
    this.items[idx] = updated;
    await this.notifyMutated();
    return cloneClipItem(updated);
  }

  private async commitAndNotify(item: ClipItem, removeIdx: number | undefined, now: Date, prune = true): Promise<ClipItem> {
    this.replaceAndSort(item, removeIdx);
    if (isDeletedClipItem(item) && item.contentHash.trim()) {
      const tombID = item.id.toLowerCase();
      this.items = this.items.filter((c) => c.id.toLowerCase() === tombID || !isSuppressedByTombstone(c, item));
    }
    if (prune) this.pruneInPlace(now, this.maxUnpinnedItems);
    await this.notifyMutated();
    return cloneClipItem(item);
  }

  private pruneInPlace(now: Date, maxUnpinned: number): boolean {
    const cap = Math.max(0, maxUnpinned);
    let unpinned = 0;
    const kept = this.items.filter((item) =>
      item.deletedAt !== undefined
        ? now.getTime() - item.deletedAt.getTime() < InMemoryClipStore.TOMBSTONE_RETENTION_MS
        : canUseContent(item, now) && (item.isPinned || ++unpinned <= cap)
    );
    if (kept.length === this.items.length) return false;
    this.items = kept;
    return true;
  }

  private replaceAndSort(item: ClipItem, removeIndex?: number): void {
    if (removeIndex !== undefined && removeIndex >= 0) this.items.splice(removeIndex, 1);
    let lo = 0, hi = this.items.length;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (compareClipItems(item, this.items[mid]) < 0) hi = mid; else lo = mid + 1;
    }
    this.items.splice(lo, 0, item);
  }

  private async resolveCanonicalDuplicate(existingIdx: number, candidate: ClipItem, now: Date): Promise<UpsertOutcome> {
    const existing = this.items[existingIdx];
    const incomingWins = isEarlierCanonical(candidate, existing);
    const winner = incomingWins ? candidate : existing;
    const loser = incomingWins ? existing : candidate;
    const merged = cloneClipItem(winner);
    if (!merged.originDeviceID.trim() && loser.originDeviceID.trim()) merged.originDeviceID = loser.originDeviceID;
    if (!merged.originDeviceName.trim() && loser.originDeviceName.trim()) merged.originDeviceName = loser.originDeviceName;
    if (loser.isPinned) merged.isPinned = true;
    mergeFallbackMediaMeta(merged, loser);
    if (merged.tags.length === 0 && loser.tags.length > 0) merged.tags = loser.tags.slice();
    return incomingWins || !equalMergedMetadata(merged, existing)
      ? { kind: 'updated', item: await this.commitAndNotify(merged, existingIdx, now) }
      : { kind: 'ignoredDuplicate', item: cloneClipItem(existing) };
  }

  private async notifyMutated(): Promise<void> {
    const save = this.onMutated;
    if (!save) return;
    const snapshot = this.items.map(cloneClipItem);
    const current = this.pendingSave.then(() => save(snapshot));
    this.pendingSave = current.catch(() => {});
    await current;
  }
}

export function summarizeClipDevices(items: ClipItem[], now = new Date()): ClipDeviceSummary[] {
  const byDevice = new Map<string, ClipDeviceSummary>();
  for (const item of items) {
    if (isDeletedClipItem(item) || !canUseContent(item, now)) continue;
    const deviceID = item.originDeviceID.trim();
    if (!deviceID) continue;
    const ts = Math.max(item.createdAt.getTime(), item.updatedAt.getTime());
    const cur = byDevice.get(deviceID);
    if (!cur) {
      byDevice.set(deviceID, { deviceID, deviceName: item.originDeviceName.trim() || deviceID, itemCount: 1, lastSeenAt: new Date(ts) });
    } else {
      cur.itemCount += 1;
      if (ts > cur.lastSeenAt.getTime()) {
        cur.lastSeenAt = new Date(ts);
        if (item.originDeviceName.trim()) cur.deviceName = item.originDeviceName;
      }
    }
  }
  return Array.from(byDevice.values()).sort(
    (a, b) => (b.lastSeenAt.getTime() - a.lastSeenAt.getTime()) || a.deviceID.localeCompare(b.deviceID)
  );
}

const compareClipItems = (a: ClipItem, b: ClipItem): number =>
  a.isPinned !== b.isPinned ? (a.isPinned ? -1 : 1) : b.createdAt.getTime() - a.createdAt.getTime();

function isNewerClipItem(cand: ClipItem, exist: ClipItem): boolean {
  const cHLC = cand.hlcTimestamp || undefined, eHLC = exist.hlcTimestamp || undefined;
  if (cHLC && eHLC) { const cmp = compareHLCTimestamps(cHLC, eHLC); if (cmp !== 0) return cmp > 0; }
  else { const diff = cand.updatedAt.getTime() - exist.updatedAt.getTime(); if (diff !== 0) return diff > 0; }
  if (isDeletedClipItem(cand) !== isDeletedClipItem(exist)) return isDeletedClipItem(cand);
  if (!!cHLC !== !!eHLC) return !!cHLC;
  return cand.isPinned !== exist.isPinned ? cand.isPinned : false;
}

function mergeFallbackMediaMeta(target: ClipItem, fallback: ClipItem): void {
  target.localMediaFileName = target.localMediaFileName ?? fallback.localMediaFileName;
  target.mediaByteSize = target.mediaByteSize ?? fallback.mediaByteSize;
  target.remoteBlobID = target.remoteBlobID ?? fallback.remoteBlobID;
  if ((!target.thumbnailData || target.thumbnailData.length === 0) && fallback.thumbnailData?.length) {
    target.thumbnailData = fallback.thumbnailData.slice();
  }
}

function preserveOrigin(existing: ClipItem, incoming: ClipItem): ClipItem {
  const saved = cloneClipItem(incoming);
  if (isDeletedClipItem(existing)) return saved;
  if (existing.originDeviceID.trim()) saved.originDeviceID = existing.originDeviceID;
  if (existing.originDeviceName.trim()) saved.originDeviceName = existing.originDeviceName;
  if (!isDeletedClipItem(saved) && existing.contentHash.toLowerCase() === saved.contentHash.toLowerCase()) {
    mergeFallbackMediaMeta(saved, existing);
    if (saved.kind === 'image' && !saved.text?.trim() && existing.text?.trim()) saved.text = existing.text;
  }
  return saved;
}

function isSuppressedByTombstone(active: ClipItem, tomb: ClipItem): boolean {
  return !isDeletedClipItem(active) && tomb.deletedAt !== undefined && tomb.contentHash.trim().length > 0 &&
    active.contentHash.toLowerCase() === tomb.contentHash.toLowerCase() &&
    Math.abs(active.createdAt.getTime() - tomb.createdAt.getTime()) < InMemoryClipStore.RECENT_DEDUP_WINDOW_MS &&
    active.createdAt.getTime() <= tomb.deletedAt.getTime();
}

function isEarlierCanonical(cand: ClipItem, exist: ClipItem): boolean {
  const diff = cand.createdAt.getTime() - exist.createdAt.getTime();
  if (diff !== 0) return diff < 0;
  const cOrg = cand.originDeviceID.trim(), eOrg = exist.originDeviceID.trim();
  if (cOrg !== eOrg) return cOrg.length > 0 && (eOrg.length === 0 || cOrg < eOrg);
  return cand.id.toLowerCase() < exist.id.toLowerCase();
}

function equalMergedMetadata(a: ClipItem, b: ClipItem): boolean {
  return a.id.toLowerCase() === b.id.toLowerCase() && a.originDeviceID === b.originDeviceID &&
    a.originDeviceName === b.originDeviceName && a.isPinned === b.isPinned &&
    a.createdAt.getTime() === b.createdAt.getTime() && a.localMediaFileName === b.localMediaFileName &&
    a.remoteBlobID === b.remoteBlobID && a.mediaByteSize === b.mediaByteSize &&
    a.tags.length === b.tags.length && a.tags.every((t, i) => t === b.tags[i]) &&
    bytesEqual(a.thumbnailData ?? new Uint8Array(0), b.thumbnailData ?? new Uint8Array(0));
}

const isExpired = (item: ClipItem, now: Date): boolean =>
  item.expiresAt !== undefined && item.expiresAt.getTime() <= now.getTime();

export const matchesSearch = (item: ClipItem, lowerNeedle: string): boolean =>
  item.text?.toLowerCase().includes(lowerNeedle) === true ||
  item.mediaFileName?.toLowerCase().includes(lowerNeedle) === true ||
  item.originDeviceName.toLowerCase().includes(lowerNeedle) ||
  item.tags.some((tag) => tag.toLowerCase().includes(lowerNeedle));
