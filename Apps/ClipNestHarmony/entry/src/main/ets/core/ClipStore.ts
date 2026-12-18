import {
  canUseContent,
  ClipItem,
  cloneClipItem,
  deserializeClipItemJSON,
  isExcludedSecretText,
  serializeClipItemJSON,
} from './ClipItem';

export type UpsertOutcomeKind = 'inserted' | 'updated' | 'ignoredDuplicate';

export interface UpsertOutcome {
  kind: UpsertOutcomeKind;
  item: ClipItem;
}

export interface ClipDeviceSummary {
  deviceID: string;
  deviceName: string;
  itemCount: number;
  lastSeenAt: Date;
}

export interface ClipStore {
  upsert(item: ClipItem, now?: Date): Promise<UpsertOutcome>;
  updateLocalMedia(
    id: string,
    localMediaFileName: string,
    mediaByteSize: number,
    now?: Date
  ): Promise<ClipItem | undefined>;
  attachLocalMedia(
    expected: ClipItem,
    localMediaFileName: string,
    mediaByteSize: number,
    now?: Date
  ): Promise<ClipItem | undefined>;
  list(
    limit?: number,
    query?: string,
    pinnedOnly?: boolean,
    now?: Date,
    originDeviceID?: string
  ): Promise<ClipItem[]>;
  listDevices(now?: Date): Promise<ClipDeviceSummary[]>;
  togglePin(id: string, now?: Date): Promise<ClipItem | undefined>;
  delete(id: string): Promise<void>;
  pruneExpired(now?: Date, maxUnpinnedItems?: number): Promise<void>;
}

/**
 * In-memory clip history store with cross-device deduplication & origin preservation:
 * - Rejects excluded secret strings (`clipnest-key:...`) & expired items
 * - Deduplicates by UUID (updating only when `updatedAt` is strictly newer while preserving original non-empty origin),
 *   by newest `contentHash`, and across all devices by `contentHash` within a 30-second window (preserving earliest creator)
 * - Orders pinned items first, then descending by `createdAt`
 * - Supports full-text search across `text`, `tags`, and `originDeviceName`, plus `originDeviceID` filtering
 * - Supports JSON snapshot export/import for `@kit.ArkData` persistence
 */
export class InMemoryClipStore implements ClipStore {
  static readonly RECENT_DEDUP_WINDOW_MS: number = 30_000;
  private items: ClipItem[] = [];
  private readonly maxUnpinnedItems: number;
  private onMutated?: (items: ClipItem[]) => Promise<void> | void;

  constructor(initialItems: ClipItem[] = [], maxUnpinnedItems: number = 200) {
    this.maxUnpinnedItems = Math.max(0, maxUnpinnedItems);
    this.loadItems(initialItems);
  }

  setMutationHook(hook?: (items: ClipItem[]) => Promise<void> | void): void {
    this.onMutated = hook;
  }

  loadItems(rawItems: ClipItem[]): void {
    const byId = new Map<string, ClipItem>();
    for (let i = 0; i < rawItems.length; i++) {
      const candidate = rawItems[i];
      if (candidate.text !== undefined && isExcludedSecretText(candidate.text)) {
        continue;
      }
      const existing = byId.get(candidate.id);
      if (!existing || candidate.updatedAt.getTime() > existing.updatedAt.getTime()) {
        byId.set(candidate.id, cloneClipItem(candidate));
      }
    }
    const list: ClipItem[] = [];
    byId.forEach((value) => {
      list.push(value);
    });
    list.sort(compareClipItems);
    this.items = list;
  }

  exportSnapshotJSON(): string {
    const encoded: string[] = [];
    for (let i = 0; i < this.items.length; i++) {
      encoded.push(serializeClipItemJSON(this.items[i]));
    }
    return `[${encoded.join(',')}]`;
  }

  importSnapshotJSON(json: string): void {
    const trimmed = json.trim();
    if (trimmed.length === 0) {
      this.items = [];
      return;
    }
    const parsed = JSON.parse(trimmed) as object[];
    if (!Array.isArray(parsed)) {
      return;
    }
    const loaded: ClipItem[] = [];
    for (let i = 0; i < parsed.length; i++) {
      try {
        loaded.push(deserializeClipItemJSON(JSON.stringify(parsed[i])));
      } catch {
        // Ignore corrupted historical record
      }
    }
    this.loadItems(loaded);
  }

  async upsert(item: ClipItem, now: Date = new Date()): Promise<UpsertOutcome> {
    if (!canUseContent(item, now)) {
      return { kind: 'ignoredDuplicate', item: cloneClipItem(item) };
    }

    const existingIdx = this.items.findIndex((it) => it.id === item.id);
    if (existingIdx >= 0 && !isExpired(this.items[existingIdx], now)) {
      const existing = this.items[existingIdx];
      if (item.updatedAt.getTime() <= existing.updatedAt.getTime()) {
        return { kind: 'ignoredDuplicate', item: cloneClipItem(existing) };
      }
      const saved = cloneClipItem(item);
      // Preserve original non-empty creator metadata on same-UUID updates.
      if (existing.originDeviceID.trim().length > 0) {
        saved.originDeviceID = existing.originDeviceID;
      }
      if (existing.originDeviceName.trim().length > 0) {
        saved.originDeviceName = existing.originDeviceName;
      }
      this.replaceAndSort(saved, existingIdx);
      this.pruneInPlace(now, this.maxUnpinnedItems);
      await this.notifyMutated();
      return { kind: 'updated', item: cloneClipItem(saved) };
    }

    // Deduplicate against the newest non-expired item overall (pinned or unpinned).
    const latestIdx = this.findLatestVisibleIndex(now);
    if (latestIdx >= 0 && this.items[latestIdx].contentHash === item.contentHash) {
      const resolved = await this.resolveCanonicalDuplicate(latestIdx, item, now);
      return { kind: 'ignoredDuplicate', item: cloneClipItem(resolved) };
    }

    // Cross-device deduplication for same contentHash within 30 seconds,
    // preserving the earliest creator (`createdAt`, tie-break `originDeviceID`).
    const recentSameIdx = this.items.findIndex((existing) => {
      if (isExpired(existing, now)) {
        return false;
      }
      if (existing.contentHash !== item.contentHash) {
        return false;
      }
      const diffMs = Math.abs(existing.createdAt.getTime() - item.createdAt.getTime());
      return diffMs < InMemoryClipStore.RECENT_DEDUP_WINDOW_MS;
    });
    if (recentSameIdx >= 0) {
      const resolved = await this.resolveCanonicalDuplicate(recentSameIdx, item, now);
      return { kind: 'ignoredDuplicate', item: cloneClipItem(resolved) };
    }

    const saved = cloneClipItem(item);
    this.replaceAndSort(saved, existingIdx >= 0 ? existingIdx : undefined);
    this.pruneInPlace(now, this.maxUnpinnedItems);
    await this.notifyMutated();
    return { kind: 'inserted', item: cloneClipItem(saved) };
  }

  async updateLocalMedia(
    id: string,
    localMediaFileName: string,
    mediaByteSize: number,
    now: Date = new Date()
  ): Promise<ClipItem | undefined> {
    const idx = this.items.findIndex((it) => it.id === id && !isExpired(it, now));
    if (idx < 0) {
      return undefined;
    }
    const updated = cloneClipItem(this.items[idx]);
    updated.localMediaFileName = localMediaFileName;
    updated.mediaByteSize = mediaByteSize;
    updated.updatedAt = new Date(now.getTime());
    this.items[idx] = updated;
    await this.notifyMutated();
    return cloneClipItem(updated);
  }

  async attachLocalMedia(
    expected: ClipItem,
    localMediaFileName: string,
    mediaByteSize: number,
    now: Date = new Date()
  ): Promise<ClipItem | undefined> {
    const idx = this.items.findIndex((it) => it.id === expected.id);
    if (idx < 0) {
      return undefined;
    }
    const current = this.items[idx];
    if (
      current.kind !== expected.kind ||
      current.contentHash !== expected.contentHash ||
      current.localMediaFileName !== undefined ||
      !canUseContent(current, now)
    ) {
      return undefined;
    }
    const updated = cloneClipItem(current);
    updated.localMediaFileName = localMediaFileName;
    updated.mediaByteSize = mediaByteSize;
    updated.updatedAt = new Date(now.getTime());
    this.items[idx] = updated;
    await this.notifyMutated();
    return cloneClipItem(updated);
  }

  async list(
    limit?: number,
    query?: string,
    pinnedOnly: boolean = false,
    now: Date = new Date(),
    originDeviceID?: string
  ): Promise<ClipItem[]> {
    const trimmedQuery = query ? query.trim().toLowerCase() : '';
    const hasQuery = trimmedQuery.length > 0;
    const trimmedOrigin = originDeviceID ? originDeviceID.trim() : '';
    const hasOriginFilter = trimmedOrigin.length > 0;
    const maxResults = limit !== undefined && limit > 0 ? limit : this.items.length;

    const result: ClipItem[] = [];
    for (let i = 0; i < this.items.length; i++) {
      const item = this.items[i];
      if (pinnedOnly && !item.isPinned) {
        break;
      }
      if (!canUseContent(item, now)) {
        continue;
      }
      if (hasOriginFilter && item.originDeviceID !== trimmedOrigin) {
        continue;
      }
      if (hasQuery && !matchesSearch(item, trimmedQuery)) {
        continue;
      }
      result.push(cloneClipItem(item));
      if (result.length >= maxResults) {
        break;
      }
    }
    return result;
  }

  async listDevices(now: Date = new Date()): Promise<ClipDeviceSummary[]> {
    const byDevice = new Map<string, ClipDeviceSummary>();
    for (let i = 0; i < this.items.length; i++) {
      const item = this.items[i];
      if (!canUseContent(item, now)) {
        continue;
      }
      const deviceID = item.originDeviceID.trim();
      if (deviceID.length === 0) {
        continue;
      }
      const itemTimeMs = Math.max(item.createdAt.getTime(), item.updatedAt.getTime());
      const existing = byDevice.get(deviceID);
      if (!existing) {
        const displayName = item.originDeviceName.trim().length > 0 ? item.originDeviceName : deviceID;
        byDevice.set(deviceID, {
          deviceID,
          deviceName: displayName,
          itemCount: 1,
          lastSeenAt: new Date(itemTimeMs),
        });
      } else {
        existing.itemCount += 1;
        if (itemTimeMs > existing.lastSeenAt.getTime()) {
          existing.lastSeenAt = new Date(itemTimeMs);
          if (item.originDeviceName.trim().length > 0) {
            existing.deviceName = item.originDeviceName;
          }
        }
      }
    }
    const summaries: ClipDeviceSummary[] = [];
    byDevice.forEach((value) => {
      summaries.push({
        deviceID: value.deviceID,
        deviceName: value.deviceName,
        itemCount: value.itemCount,
        lastSeenAt: new Date(value.lastSeenAt.getTime()),
      });
    });
    summaries.sort((lhs, rhs) => {
      const diff = rhs.lastSeenAt.getTime() - lhs.lastSeenAt.getTime();
      if (diff !== 0) {
        return diff;
      }
      return lhs.deviceID.localeCompare(rhs.deviceID);
    });
    return summaries;
  }

  async togglePin(id: string, now: Date = new Date()): Promise<ClipItem | undefined> {
    const idx = this.items.findIndex((it) => it.id === id && !isExpired(it, now));
    if (idx < 0) {
      return undefined;
    }
    const updated = cloneClipItem(this.items[idx]);
    updated.isPinned = !updated.isPinned;
    updated.updatedAt = new Date(now.getTime());
    this.replaceAndSort(updated, idx);
    await this.notifyMutated();
    return cloneClipItem(updated);
  }

  async delete(id: string): Promise<void> {
    const idx = this.items.findIndex((it) => it.id === id);
    if (idx >= 0) {
      this.items.splice(idx, 1);
      await this.notifyMutated();
    }
  }

  async pruneExpired(
    now: Date = new Date(),
    maxUnpinnedItems: number = this.maxUnpinnedItems
  ): Promise<void> {
    const changed = this.pruneInPlace(now, maxUnpinnedItems);
    if (changed) {
      await this.notifyMutated();
    }
  }

  private pruneInPlace(now: Date, maxUnpinned: number): boolean {
    const cap = Math.max(0, maxUnpinned);
    let unpinnedSeen = 0;
    const kept: ClipItem[] = [];
    let changed = false;

    for (let i = 0; i < this.items.length; i++) {
      const item = this.items[i];
      if (!canUseContent(item, now)) {
        changed = true;
        continue;
      }
      if (item.isPinned) {
        kept.push(item);
      } else {
        unpinnedSeen += 1;
        if (unpinnedSeen <= cap) {
          kept.push(item);
        } else {
          changed = true;
        }
      }
    }
    if (changed) {
      this.items = kept;
    }
    return changed;
  }

  private replaceAndSort(item: ClipItem, removeIndex?: number): void {
    if (removeIndex !== undefined && removeIndex >= 0 && removeIndex < this.items.length) {
      this.items.splice(removeIndex, 1);
    }
    this.items.push(item);
    this.items.sort(compareClipItems);
  }

  private async resolveCanonicalDuplicate(
    existingIdx: number,
    candidate: ClipItem,
    _now: Date
  ): Promise<ClipItem> {
    const existing = this.items[existingIdx];
    const diffMs = Math.abs(existing.createdAt.getTime() - candidate.createdAt.getTime());
    if (
      diffMs < InMemoryClipStore.RECENT_DEDUP_WINDOW_MS &&
      isEarlierCreator(candidate, existing)
    ) {
      const updated = cloneClipItem(existing);
      if (candidate.originDeviceID.trim().length > 0) {
        updated.originDeviceID = candidate.originDeviceID;
      }
      if (candidate.originDeviceName.trim().length > 0) {
        updated.originDeviceName = candidate.originDeviceName;
      }
      updated.createdAt = new Date(candidate.createdAt.getTime());
      if (!updated.remoteBlobID && candidate.remoteBlobID) {
        updated.remoteBlobID = candidate.remoteBlobID;
      }
      if (!updated.thumbnailData && candidate.thumbnailData) {
        updated.thumbnailData = candidate.thumbnailData.slice();
      }
      this.replaceAndSort(updated, existingIdx);
      await this.notifyMutated();
      return updated;
    }
    return existing;
  }

  private findLatestVisibleIndex(now: Date): number {
    let newestIdx = -1;
    for (let i = 0; i < this.items.length; i++) {
      const candidate = this.items[i];
      if (isExpired(candidate, now)) {
        continue;
      }
      if (
        newestIdx < 0 ||
        candidate.createdAt.getTime() > this.items[newestIdx].createdAt.getTime()
      ) {
        newestIdx = i;
      }
    }
    return newestIdx;
  }

  private async notifyMutated(): Promise<void> {
    if (this.onMutated) {
      await this.onMutated(this.items.map(cloneClipItem));
    }
  }
}

function compareClipItems(lhs: ClipItem, rhs: ClipItem): number {
  if (lhs.isPinned !== rhs.isPinned) {
    return lhs.isPinned ? -1 : 1;
  }
  return rhs.createdAt.getTime() - lhs.createdAt.getTime();
}

function isEarlierCreator(candidate: ClipItem, existing: ClipItem): boolean {
  const candTs = candidate.createdAt.getTime();
  const existTs = existing.createdAt.getTime();
  if (candTs !== existTs) {
    return candTs < existTs;
  }
  if (candidate.originDeviceID.trim().length === 0) {
    return false;
  }
  if (existing.originDeviceID.trim().length === 0) {
    return true;
  }
  return candidate.originDeviceID < existing.originDeviceID;
}

function isExpired(item: ClipItem, now: Date): boolean {
  return item.expiresAt !== undefined && item.expiresAt.getTime() <= now.getTime();
}

function matchesSearch(item: ClipItem, lowerNeedle: string): boolean {
  if (item.text !== undefined && item.text.toLowerCase().includes(lowerNeedle)) {
    return true;
  }
  if (item.originDeviceName.toLowerCase().includes(lowerNeedle)) {
    return true;
  }
  for (let i = 0; i < item.tags.length; i++) {
    if (item.tags[i].toLowerCase().includes(lowerNeedle)) {
      return true;
    }
  }
  return false;
}
