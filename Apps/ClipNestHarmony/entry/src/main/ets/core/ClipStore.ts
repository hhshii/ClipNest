import {
  canUseContent,
  ClipItem,
  cloneClipItem,
  deserializeClipItemJSON,
  isDeletedClipItem,
  isExcludedSecretText,
  serializeClipItemJSON,
} from './ClipItem';
import { compareHLCTimestamps, HybridLogicalClock } from './HybridLogicalClock';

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
  item(id: string, includeDeleted?: boolean, now?: Date): Promise<ClipItem | undefined>;
  togglePin(id: string, now?: Date): Promise<ClipItem | undefined>;
  delete(id: string, now?: Date): Promise<void>;
  pruneExpired(now?: Date, maxUnpinnedItems?: number): Promise<void>;
}

/**
 * In-memory clip history store with cross-device deduplication, HLC/tombstone convergence & origin preservation.
 */
export class InMemoryClipStore implements ClipStore {
  static readonly RECENT_DEDUP_WINDOW_MS: number = 30_000;
  static readonly TOMBSTONE_RETENTION_MS: number = 7 * 24 * 60 * 60 * 1000;
  private items: ClipItem[] = [];
  private readonly maxUnpinnedItems: number;
  private readonly clock: HybridLogicalClock = new HybridLogicalClock('harmony-store');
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
      if (
        !isDeletedClipItem(candidate) &&
        candidate.text !== undefined &&
        isExcludedSecretText(candidate.text)
      ) {
        continue;
      }
      const key = candidate.id.toLowerCase();
      const existing = byId.get(key);
      if (!existing || isNewerClipItem(candidate, existing)) {
        const saved = existing ? preserveOrigin(existing, candidate) : cloneClipItem(candidate);
        byId.set(key, saved);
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
    if (!isDeletedClipItem(item) && !canUseContent(item, now)) {
      return { kind: 'ignoredDuplicate', item: cloneClipItem(item) };
    }

    if (item.hlcTimestamp && item.hlcTimestamp.length > 0) {
      this.clock.receive(item.hlcTimestamp, now);
    }

    const itemIDLower = item.id.toLowerCase();
    const existingIdx = this.items.findIndex((it) => it.id.toLowerCase() === itemIDLower);
    if (existingIdx >= 0 && (isDeletedClipItem(this.items[existingIdx]) || !isExpired(this.items[existingIdx], now))) {
      const existing = this.items[existingIdx];
      if (!isNewerClipItem(item, existing)) {
        return { kind: 'ignoredDuplicate', item: cloneClipItem(existing) };
      }
      const saved = preserveOrigin(existing, item);
      this.replaceAndSort(saved, existingIdx);
      if (isDeletedClipItem(saved)) {
        this.purgeEchoesCoveredByTombstone(saved);
      }
      this.pruneInPlace(now, this.maxUnpinnedItems);
      await this.notifyMutated();
      return { kind: 'updated', item: cloneClipItem(saved) };
    }

    // Persist tombstones for unknown IDs so out-of-order older items cannot resurrect them,
    // and purge any pre-deletion cross-device echoes already stored within the 30s window.
    if (isDeletedClipItem(item)) {
      const saved = cloneClipItem(item);
      this.replaceAndSort(saved, existingIdx >= 0 ? existingIdx : undefined);
      this.purgeEchoesCoveredByTombstone(saved);
      this.pruneInPlace(now, this.maxUnpinnedItems);
      await this.notifyMutated();
      return { kind: 'inserted', item: cloneClipItem(saved) };
    }

    // Reject late-arriving pre-deletion echoes covered by an already-persisted tombstone.
    for (let i = 0; i < this.items.length; i++) {
      if (isSuppressedByTombstone(item, this.items[i])) {
        return { kind: 'ignoredDuplicate', item: cloneClipItem(this.items[i]) };
      }
    }

    // Cross-device & same-device deduplication within 30s window.
    // Pick the canonical earliest matching active item so merges are commutative regardless of order.
    const incomingHashLower = item.contentHash.toLowerCase();
    let recentSameIdx = -1;
    for (let i = 0; i < this.items.length; i++) {
      const existing = this.items[i];
      if (isDeletedClipItem(existing) || isExpired(existing, now)) {
        continue;
      }
      if (existing.contentHash.toLowerCase() !== incomingHashLower) {
        continue;
      }
      const diffMs = Math.abs(existing.createdAt.getTime() - item.createdAt.getTime());
      if (diffMs >= InMemoryClipStore.RECENT_DEDUP_WINDOW_MS) {
        continue;
      }
      if (recentSameIdx < 0 || isEarlierCanonical(existing, this.items[recentSameIdx])) {
        recentSameIdx = i;
      }
    }
    if (recentSameIdx >= 0) {
      return this.resolveCanonicalDuplicate(recentSameIdx, item, now);
    }

    // Same-origin consecutive top-of-history dedup (> 30s cold re-capture) without breaking cross-device associativity.
    const latestIdx = this.findLatestVisibleIndex(now);
    if (latestIdx >= 0) {
      const latest = this.items[latestIdx];
      if (
        latest.originDeviceID.trim().length > 0 &&
        latest.originDeviceID === item.originDeviceID &&
        item.createdAt.getTime() >= latest.createdAt.getTime() &&
        latest.contentHash.toLowerCase() === incomingHashLower
      ) {
        return { kind: 'ignoredDuplicate', item: cloneClipItem(latest) };
      }
    }

    const saved = cloneClipItem(item);
    this.replaceAndSort(saved, existingIdx >= 0 ? existingIdx : undefined);
    this.pruneInPlace(now, this.maxUnpinnedItems);
    await this.notifyMutated();
    return { kind: 'inserted', item: cloneClipItem(saved) };
  }

  private purgeEchoesCoveredByTombstone(tombstone: ClipItem): void {
    if (!isDeletedClipItem(tombstone) || tombstone.contentHash.trim().length === 0) {
      return;
    }
    const tombIDLower = tombstone.id.toLowerCase();
    this.items = this.items.filter(
      (candidate) =>
        candidate.id.toLowerCase() === tombIDLower || !isSuppressedByTombstone(candidate, tombstone)
    );
  }

  async item(
    id: string,
    includeDeleted: boolean = false,
    now: Date = new Date()
  ): Promise<ClipItem | undefined> {
    const idLower = id.toLowerCase();
    const found = this.items.find((it) => it.id.toLowerCase() === idLower);
    if (!found) {
      return undefined;
    }
    if (!includeDeleted && (isDeletedClipItem(found) || isExpired(found, now))) {
      return undefined;
    }
    return cloneClipItem(found);
  }

  async updateLocalMedia(
    id: string,
    localMediaFileName: string,
    mediaByteSize: number,
    now: Date = new Date()
  ): Promise<ClipItem | undefined> {
    const idLower = id.toLowerCase();
    const idx = this.items.findIndex(
      (it) => it.id.toLowerCase() === idLower && !isDeletedClipItem(it) && !isExpired(it, now)
    );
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
    const expectedIdLower = expected.id.toLowerCase();
    const idx = this.items.findIndex((it) => it.id.toLowerCase() === expectedIdLower);
    if (idx < 0) {
      return undefined;
    }
    const current = this.items[idx];
    if (
      isDeletedClipItem(current) ||
      current.kind !== expected.kind ||
      current.contentHash.toLowerCase() !== expected.contentHash.toLowerCase() ||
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
      if (isDeletedClipItem(item) || !canUseContent(item, now)) {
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
      if (isDeletedClipItem(item) || !canUseContent(item, now)) {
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
    const idLower = id.toLowerCase();
    const idx = this.items.findIndex(
      (it) => it.id.toLowerCase() === idLower && !isDeletedClipItem(it) && !isExpired(it, now)
    );
    if (idx < 0) {
      return undefined;
    }
    const existing = this.items[idx];
    if (existing.hlcTimestamp && existing.hlcTimestamp.length > 0) {
      this.clock.receive(existing.hlcTimestamp, now);
    }
    const updated = cloneClipItem(existing);
    updated.isPinned = !updated.isPinned;
    const nextUpdatedMs = Math.max(now.getTime(), existing.updatedAt.getTime() + 1);
    updated.updatedAt = new Date(nextUpdatedMs);
    updated.hlcTimestamp = this.clock.tick(now);
    this.replaceAndSort(updated, idx);
    await this.notifyMutated();
    return cloneClipItem(updated);
  }

  async delete(id: string, now: Date = new Date()): Promise<void> {
    const idLower = id.toLowerCase();
    const idx = this.items.findIndex((it) => it.id.toLowerCase() === idLower);
    if (idx < 0) {
      return;
    }
    const existing = this.items[idx];
    if (isDeletedClipItem(existing)) {
      return;
    }
    if (existing.hlcTimestamp && existing.hlcTimestamp.length > 0) {
      this.clock.receive(existing.hlcTimestamp, now);
    }
    const freshHLC = this.clock.tick(now);
    const nextUpdatedMs = Math.max(now.getTime(), existing.updatedAt.getTime() + 1);
    const tombstone = cloneClipItem(existing);
    tombstone.text = undefined;
    tombstone.payloadData = undefined;
    tombstone.thumbnailData = undefined;
    tombstone.localMediaFileName = undefined;
    tombstone.remoteBlobID = undefined;
    tombstone.isPinned = false;
    tombstone.tags = [];
    tombstone.expiresAt = undefined;
    tombstone.deletedAt = new Date(now.getTime());
    tombstone.updatedAt = new Date(nextUpdatedMs);
    tombstone.hlcTimestamp = freshHLC;
    this.replaceAndSort(tombstone, idx);
    await this.notifyMutated();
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
      if (isDeletedClipItem(item)) {
        if (
          item.deletedAt !== undefined &&
          now.getTime() - item.deletedAt.getTime() >= InMemoryClipStore.TOMBSTONE_RETENTION_MS
        ) {
          changed = true;
        } else {
          kept.push(item);
        }
        continue;
      }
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
    now: Date
  ): Promise<UpsertOutcome> {
    const existing = this.items[existingIdx];
    const incomingWins = isEarlierCanonical(candidate, existing);
    const winner = incomingWins ? candidate : existing;
    const loser = incomingWins ? existing : candidate;

    const merged = cloneClipItem(winner);
    if (merged.originDeviceID.trim().length === 0 && loser.originDeviceID.trim().length > 0) {
      merged.originDeviceID = loser.originDeviceID;
    }
    if (merged.originDeviceName.trim().length === 0 && loser.originDeviceName.trim().length > 0) {
      merged.originDeviceName = loser.originDeviceName;
    }
    if (loser.isPinned) {
      merged.isPinned = true;
    }
    if (merged.localMediaFileName === undefined && loser.localMediaFileName !== undefined) {
      merged.localMediaFileName = loser.localMediaFileName;
    }
    if (merged.remoteBlobID === undefined && loser.remoteBlobID !== undefined) {
      merged.remoteBlobID = loser.remoteBlobID;
    }
    if (merged.mediaByteSize === undefined && loser.mediaByteSize !== undefined) {
      merged.mediaByteSize = loser.mediaByteSize;
    }
    if (
      (merged.thumbnailData === undefined || merged.thumbnailData.length === 0) &&
      loser.thumbnailData !== undefined &&
      loser.thumbnailData.length > 0
    ) {
      merged.thumbnailData = loser.thumbnailData.slice();
    }
    if (merged.tags.length === 0 && loser.tags.length > 0) {
      merged.tags = loser.tags.slice();
    }

    if (incomingWins || !equalMergedMetadata(merged, existing)) {
      this.replaceAndSort(merged, existingIdx);
      this.pruneInPlace(now, this.maxUnpinnedItems);
      await this.notifyMutated();
      return { kind: 'updated', item: cloneClipItem(merged) };
    }
    return { kind: 'ignoredDuplicate', item: cloneClipItem(existing) };
  }

  private findLatestVisibleIndex(now: Date): number {
    let newestIdx = -1;
    for (let i = 0; i < this.items.length; i++) {
      const candidate = this.items[i];
      if (isDeletedClipItem(candidate) || isExpired(candidate, now)) {
        continue;
      }
      if (
        newestIdx < 0 ||
        candidate.createdAt.getTime() > this.items[newestIdx].createdAt.getTime() ||
        (candidate.createdAt.getTime() === this.items[newestIdx].createdAt.getTime() &&
          isEarlierCanonical(candidate, this.items[newestIdx]))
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

function isNewerClipItem(candidate: ClipItem, existing: ClipItem): boolean {
  const candHLC = candidate.hlcTimestamp && candidate.hlcTimestamp.length > 0 ? candidate.hlcTimestamp : undefined;
  const existHLC = existing.hlcTimestamp && existing.hlcTimestamp.length > 0 ? existing.hlcTimestamp : undefined;
  if (candHLC !== undefined && existHLC !== undefined) {
    const cmp = compareHLCTimestamps(candHLC, existHLC);
    if (cmp !== 0) {
      return cmp > 0;
    }
    const candDel = isDeletedClipItem(candidate);
    const existDel = isDeletedClipItem(existing);
    if (candDel !== existDel) {
      return candDel;
    }
    if (candidate.isPinned !== existing.isPinned) {
      return candidate.isPinned;
    }
    return false;
  }
  const candTs = candidate.updatedAt.getTime();
  const existTs = existing.updatedAt.getTime();
  if (candTs !== existTs) {
    return candTs > existTs;
  }
  const candDel = isDeletedClipItem(candidate);
  const existDel = isDeletedClipItem(existing);
  if (candDel !== existDel) {
    return candDel;
  }
  if (candHLC !== undefined && existHLC === undefined) {
    return true;
  }
  if (candHLC === undefined && existHLC !== undefined) {
    return false;
  }
  if (candidate.isPinned !== existing.isPinned) {
    return candidate.isPinned;
  }
  return false;
}

function preserveOrigin(existing: ClipItem, incoming: ClipItem): ClipItem {
  const saved = cloneClipItem(incoming);
  if (isDeletedClipItem(existing)) {
    return saved;
  }
  if (existing.originDeviceID.trim().length > 0) {
    saved.originDeviceID = existing.originDeviceID;
  }
  if (existing.originDeviceName.trim().length > 0) {
    saved.originDeviceName = existing.originDeviceName;
  }
  if (
    !isDeletedClipItem(saved) &&
    existing.contentHash.toLowerCase() === saved.contentHash.toLowerCase()
  ) {
    if (saved.localMediaFileName === undefined && existing.localMediaFileName !== undefined) {
      saved.localMediaFileName = existing.localMediaFileName;
    }
    if (saved.mediaByteSize === undefined && existing.mediaByteSize !== undefined) {
      saved.mediaByteSize = existing.mediaByteSize;
    }
    if (saved.remoteBlobID === undefined && existing.remoteBlobID !== undefined) {
      saved.remoteBlobID = existing.remoteBlobID;
    }
    if (
      (saved.thumbnailData === undefined || saved.thumbnailData.length === 0) &&
      existing.thumbnailData !== undefined &&
      existing.thumbnailData.length > 0
    ) {
      saved.thumbnailData = existing.thumbnailData.slice();
    }
    if (
      saved.kind === 'image' &&
      (saved.text === undefined || saved.text.trim().length === 0) &&
      existing.text !== undefined &&
      existing.text.trim().length > 0
    ) {
      saved.text = existing.text;
    }
  }
  return saved;
}

function isSuppressedByTombstone(activeItem: ClipItem, tombstone: ClipItem): boolean {
  if (
    isDeletedClipItem(activeItem) ||
    tombstone.deletedAt === undefined ||
    tombstone.contentHash.trim().length === 0
  ) {
    return false;
  }
  if (activeItem.contentHash.toLowerCase() !== tombstone.contentHash.toLowerCase()) {
    return false;
  }
  const diffMs = Math.abs(activeItem.createdAt.getTime() - tombstone.createdAt.getTime());
  if (diffMs >= InMemoryClipStore.RECENT_DEDUP_WINDOW_MS) {
    return false;
  }
  return activeItem.createdAt.getTime() <= tombstone.deletedAt.getTime();
}

function isEarlierCanonical(candidate: ClipItem, existing: ClipItem): boolean {
  const candTs = candidate.createdAt.getTime();
  const existTs = existing.createdAt.getTime();
  if (candTs !== existTs) {
    return candTs < existTs;
  }
  const candOrigin = candidate.originDeviceID.trim();
  const existOrigin = existing.originDeviceID.trim();
  if (candOrigin !== existOrigin) {
    if (candOrigin.length === 0) {
      return false;
    }
    if (existOrigin.length === 0) {
      return true;
    }
    return candOrigin < existOrigin;
  }
  return candidate.id.toLowerCase() < existing.id.toLowerCase();
}

function equalMergedMetadata(a: ClipItem, b: ClipItem): boolean {
  if (
    a.id.toLowerCase() !== b.id.toLowerCase() ||
    a.originDeviceID !== b.originDeviceID ||
    a.originDeviceName !== b.originDeviceName ||
    a.isPinned !== b.isPinned ||
    a.createdAt.getTime() !== b.createdAt.getTime() ||
    a.localMediaFileName !== b.localMediaFileName ||
    a.remoteBlobID !== b.remoteBlobID ||
    a.mediaByteSize !== b.mediaByteSize
  ) {
    return false;
  }
  const thumbA = a.thumbnailData;
  const thumbB = b.thumbnailData;
  if ((thumbA?.length ?? 0) !== (thumbB?.length ?? 0)) {
    return false;
  }
  if (thumbA && thumbB) {
    for (let i = 0; i < thumbA.length; i++) {
      if (thumbA[i] !== thumbB[i]) {
        return false;
      }
    }
  }
  if (a.tags.length !== b.tags.length) {
    return false;
  }
  for (let i = 0; i < a.tags.length; i++) {
    if (a.tags[i] !== b.tags[i]) {
      return false;
    }
  }
  return true;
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
