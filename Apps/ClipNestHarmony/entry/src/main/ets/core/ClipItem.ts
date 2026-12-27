import {
  base64ToBytes, bytesToBase64, formatIso8601UTC, generateUUID, parseIso8601Date, utf8Encode,
} from './Encoding';
import { sha256HexParts } from './Sha256';

export type ClipContentKind = 'text' | 'url' | 'image' | 'video' | 'color' | 'file';

export const SYNC_KEY_PREFIX = 'clipnest-key:';
export const PAIRING_URI_PREFIX = 'clipnest-pair://';
export const KDF2_SALT_PREFIX = 'clipnest-kdf2:';
export const SYNC_KEY_PASTEBOARD_LIFETIME_MS = 120_000;

const SECRET_PREFIXES = [SYNC_KEY_PREFIX, PAIRING_URI_PREFIX, KDF2_SALT_PREFIX];
const VALID_KINDS = new Set<string>(['text', 'url', 'image', 'video', 'color', 'file']);

export interface ClipItemMeta {
  text?: string; payloadData?: Uint8Array; thumbnailData?: Uint8Array;
  mediaFileName?: string; mediaMimeType?: string; mediaByteSize?: number;
  remoteBlobID?: string; localMediaFileName?: string;
  expiresAt?: Date; deletedAt?: Date; hlcTimestamp?: string;
}

export interface ClipItemInit extends ClipItemMeta {
  id?: string; kind: ClipContentKind; contentHash?: string;
  originDeviceID: string; originDeviceName: string;
  isPinned?: boolean; tags?: string[]; createdAt?: Date; updatedAt?: Date;
}

export interface ClipItem extends ClipItemMeta {
  id: string; kind: ClipContentKind; contentHash: string;
  originDeviceID: string; originDeviceName: string;
  isPinned: boolean; tags: string[]; createdAt: Date; updatedAt: Date;
}

export interface RawClipItemJSON {
  id?: string; kind?: string; text?: string; payloadData?: string; thumbnailData?: string;
  mediaFileName?: string; mediaMimeType?: string; mediaByteSize?: number;
  remoteBlobID?: string; localMediaFileName?: string; contentHash?: string;
  originDeviceID?: string; originDeviceName?: string; isPinned?: boolean; tags?: string[];
  createdAt?: string; updatedAt?: string; expiresAt?: string; deletedAt?: string; hlcTimestamp?: string;
}

const cloneDate = (d?: Date): Date | undefined => (d ? new Date(d.getTime()) : undefined);

export function createClipItem(init: ClipItemInit): ClipItem {
  const createdAt = init.createdAt ? new Date(init.createdAt.getTime()) : new Date();
  const updatedAt = init.updatedAt ? new Date(init.updatedAt.getTime()) : new Date(createdAt.getTime());
  return {
    id: init.id ?? generateUUID(), kind: init.kind,
    contentHash: init.contentHash ?? computeClipHash(init.kind, init.text, init.payloadData),
    originDeviceID: init.originDeviceID, originDeviceName: init.originDeviceName,
    isPinned: init.isPinned ?? false, tags: init.tags ? init.tags.slice() : [], createdAt, updatedAt,
    text: init.text, payloadData: init.payloadData, thumbnailData: init.thumbnailData,
    mediaFileName: init.mediaFileName, mediaMimeType: init.mediaMimeType,
    mediaByteSize: init.mediaByteSize ?? init.payloadData?.length,
    remoteBlobID: init.remoteBlobID, localMediaFileName: init.localMediaFileName,
    expiresAt: cloneDate(init.expiresAt), deletedAt: cloneDate(init.deletedAt), hlcTimestamp: init.hlcTimestamp,
  };
}

export function cloneClipItem(item: ClipItem): ClipItem {
  return createClipItem({
    id: item.id, kind: item.kind, text: item.text,
    payloadData: item.payloadData?.slice(), thumbnailData: item.thumbnailData?.slice(),
    mediaFileName: item.mediaFileName, mediaMimeType: item.mediaMimeType, mediaByteSize: item.mediaByteSize,
    remoteBlobID: item.remoteBlobID, localMediaFileName: item.localMediaFileName,
    contentHash: item.contentHash, originDeviceID: item.originDeviceID, originDeviceName: item.originDeviceName,
    isPinned: item.isPinned, tags: item.tags, createdAt: item.createdAt, updatedAt: item.updatedAt,
    expiresAt: item.expiresAt, deletedAt: item.deletedAt, hlcTimestamp: item.hlcTimestamp,
  });
}

export function makeClipTombstone(base: ClipItem, now: Date, hlcTimestamp: string): ClipItem {
  return createClipItem({
    id: base.id, kind: base.kind, contentHash: base.contentHash,
    mediaFileName: base.mediaFileName, mediaMimeType: base.mediaMimeType, mediaByteSize: base.mediaByteSize,
    originDeviceID: base.originDeviceID, originDeviceName: base.originDeviceName,
    isPinned: false, tags: [], createdAt: base.createdAt,
    updatedAt: new Date(Math.max(now.getTime(), base.updatedAt.getTime() + 1)), deletedAt: now, hlcTimestamp,
  });
}

export function makeToggledPinItem(existing: ClipItem, now: Date, hlcTimestamp: string): ClipItem {
  const updated = cloneClipItem(existing);
  updated.isPinned = !updated.isPinned;
  updated.updatedAt = new Date(Math.max(now.getTime(), existing.updatedAt.getTime() + 1));
  updated.hlcTimestamp = hlcTimestamp;
  return updated;
}

export const isDeletedClipItem = (item: ClipItem): boolean => item.deletedAt !== undefined;
export const hasBinaryMedia = (item: ClipItem): boolean =>
  item.kind === 'image' || item.kind === 'video' || item.kind === 'file';

export function computeClipHash(kind: ClipContentKind, text?: string, payloadData?: Uint8Array): string {
  const parts: Uint8Array[] = [utf8Encode(kind)];
  if (text !== undefined) parts.push(utf8Encode(text));
  if (payloadData !== undefined) parts.push(payloadData);
  return sha256HexParts(parts);
}

export function isExcludedSecretText(text: string): boolean {
  const trimmed = text.trimStart();
  return SECRET_PREFIXES.some((p) => trimmed.slice(0, p.length).toLowerCase() === p);
}

export const canUseContent = (item: ClipItem, now = new Date()): boolean =>
  (item.expiresAt === undefined || item.expiresAt.getTime() > now.getTime()) &&
  (item.text === undefined || !isExcludedSecretText(item.text));

export function matchesMediaHash(item: ClipItem, data: Uint8Array): boolean {
  const expected = item.contentHash.toLowerCase();
  return computeClipHash(item.kind, item.text, data).toLowerCase() === expected ||
    (item.kind === 'image' && item.text !== undefined && computeClipHash(item.kind, undefined, data).toLowerCase() === expected);
}

/** Canonical sorted-key JSON with ISO-8601 UTC dates, byte-identical to Swift `JSONEncoder`. */
export function serializeClipItemJSON(item: ClipItem): string {
  const out: string[] = [];
  const s = (k: string, v?: string): void => { if (v !== undefined) out.push(`"${k}":${JSON.stringify(v)}`); };
  const d = (k: string, v?: Date): void => { if (v !== undefined) out.push(`"${k}":${JSON.stringify(formatIso8601UTC(v))}`); };
  const b = (k: string, v?: Uint8Array): void => { if (v !== undefined) out.push(`"${k}":${JSON.stringify(bytesToBase64(v))}`); };
  s('contentHash', item.contentHash); d('createdAt', item.createdAt); d('deletedAt', item.deletedAt);
  d('expiresAt', item.expiresAt); s('hlcTimestamp', item.hlcTimestamp); s('id', item.id);
  out.push(`"isPinned":${item.isPinned ? 'true' : 'false'}`); s('kind', item.kind);
  s('localMediaFileName', item.localMediaFileName);
  if (item.mediaByteSize !== undefined) out.push(`"mediaByteSize":${Math.trunc(item.mediaByteSize)}`);
  s('mediaFileName', item.mediaFileName); s('mediaMimeType', item.mediaMimeType);
  s('originDeviceID', item.originDeviceID); s('originDeviceName', item.originDeviceName);
  b('payloadData', item.payloadData); s('remoteBlobID', item.remoteBlobID);
  out.push(`"tags":${JSON.stringify(item.tags)}`); s('text', item.text);
  b('thumbnailData', item.thumbnailData); d('updatedAt', item.updatedAt);
  return `{${out.join(',')}}`;
}

export const deserializeClipItemJSON = (json: string): ClipItem => parseRawClipItem(JSON.parse(json) as RawClipItemJSON);

export function parseRawClipItem(raw: RawClipItemJSON): ClipItem {
  if (
    typeof raw.id !== 'string' || typeof raw.kind !== 'string' || !VALID_KINDS.has(raw.kind) ||
    typeof raw.contentHash !== 'string' || typeof raw.originDeviceID !== 'string' ||
    typeof raw.originDeviceName !== 'string' || typeof raw.isPinned !== 'boolean' ||
    !Array.isArray(raw.tags) || typeof raw.createdAt !== 'string' || typeof raw.updatedAt !== 'string'
  ) {
    throw new Error('Invalid ClipItem JSON payload');
  }
  const str = (v?: string): string | undefined => (typeof v === 'string' ? v : undefined);
  const bin = (v?: string): Uint8Array | undefined => (typeof v === 'string' ? base64ToBytes(v) : undefined);
  const dt = (v?: string): Date | undefined => (typeof v === 'string' ? parseIso8601Date(v) : undefined);
  const tags: string[] = [];
  for (const t of raw.tags) { if (typeof t === 'string') tags.push(t); }
  return createClipItem({
    id: raw.id, kind: raw.kind as ClipContentKind, text: str(raw.text),
    payloadData: bin(raw.payloadData), thumbnailData: bin(raw.thumbnailData),
    mediaFileName: str(raw.mediaFileName), mediaMimeType: str(raw.mediaMimeType),
    mediaByteSize: typeof raw.mediaByteSize === 'number' ? raw.mediaByteSize : undefined,
    remoteBlobID: str(raw.remoteBlobID), localMediaFileName: str(raw.localMediaFileName),
    contentHash: raw.contentHash, originDeviceID: raw.originDeviceID, originDeviceName: raw.originDeviceName,
    isPinned: raw.isPinned, tags,
    createdAt: parseIso8601Date(raw.createdAt), updatedAt: parseIso8601Date(raw.updatedAt),
    expiresAt: dt(raw.expiresAt), deletedAt: dt(raw.deletedAt), hlcTimestamp: str(raw.hlcTimestamp),
  });
}

export function formatMediaSize(byteSize?: number): string | undefined {
  if (byteSize === undefined || byteSize <= 0) return undefined;
  return byteSize >= 1_000_000 ? `${(byteSize / 1_000_000).toFixed(1)} MB` : `${Math.max(1, Math.round(byteSize / 1_000))} KB`;
}

export function displayPreview(item: ClipItem): string {
  const trimmed = item.text?.trim();
  if (trimmed) return trimmed;
  const size = formatMediaSize(item.mediaByteSize ?? item.payloadData?.length);
  if (item.kind === 'image') return size ? `[图片 · ${size}]` : '[图片]';
  if (item.kind === 'video') { const n = item.mediaFileName ?? '视频'; return size ? `[${n} · ${size}]` : `[${n}]`; }
  if (item.kind === 'file') return item.mediaFileName ?? '[文件]';
  return item.kind === 'color' ? '[颜色]' : item.kind === 'url' ? '[链接]' : '[空文本]';
}
