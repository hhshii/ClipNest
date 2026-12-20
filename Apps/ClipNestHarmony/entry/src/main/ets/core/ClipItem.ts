import {
  base64ToBytes,
  bytesToBase64,
  formatIso8601UTC,
  generateUUID,
  parseIso8601Date,
  utf8Encode,
} from './Encoding';
import { sha256HexParts } from './Sha256';

export type ClipContentKind = 'text' | 'url' | 'image' | 'video' | 'color' | 'file';

export const SYNC_KEY_PREFIX: string = 'clipnest-key:';
export const PAIRING_URI_PREFIX: string = 'clipnest-pair://';
export const KDF2_SALT_PREFIX: string = 'clipnest-kdf2:';
export const SYNC_KEY_PASTEBOARD_LIFETIME_MS: number = 120_000;

const EXCLUDED_SECRET_PREFIXES: string[] = [
  SYNC_KEY_PREFIX,
  PAIRING_URI_PREFIX,
  KDF2_SALT_PREFIX,
];

export interface ClipItemInit {
  id?: string;
  kind: ClipContentKind;
  text?: string;
  payloadData?: Uint8Array;
  thumbnailData?: Uint8Array;
  mediaFileName?: string;
  mediaMimeType?: string;
  mediaByteSize?: number;
  remoteBlobID?: string;
  localMediaFileName?: string;
  contentHash?: string;
  originDeviceID: string;
  originDeviceName: string;
  isPinned?: boolean;
  tags?: string[];
  createdAt?: Date;
  updatedAt?: Date;
  expiresAt?: Date;
  deletedAt?: Date;
  hlcTimestamp?: string;
}

export interface ClipItem {
  id: string;
  kind: ClipContentKind;
  text?: string;
  payloadData?: Uint8Array;
  thumbnailData?: Uint8Array;
  mediaFileName?: string;
  mediaMimeType?: string;
  mediaByteSize?: number;
  remoteBlobID?: string;
  localMediaFileName?: string;
  contentHash: string;
  originDeviceID: string;
  originDeviceName: string;
  isPinned: boolean;
  tags: string[];
  createdAt: Date;
  updatedAt: Date;
  expiresAt?: Date;
  deletedAt?: Date;
  hlcTimestamp?: string;
}

interface RawClipItemJSON {
  id?: string;
  kind?: string;
  text?: string;
  payloadData?: string;
  thumbnailData?: string;
  mediaFileName?: string;
  mediaMimeType?: string;
  mediaByteSize?: number;
  remoteBlobID?: string;
  localMediaFileName?: string;
  contentHash?: string;
  originDeviceID?: string;
  originDeviceName?: string;
  isPinned?: boolean;
  tags?: string[];
  createdAt?: string;
  updatedAt?: string;
  expiresAt?: string;
  deletedAt?: string;
  hlcTimestamp?: string;
}

const VALID_KINDS: string[] = ['text', 'url', 'image', 'video', 'color', 'file'];

export function createClipItem(init: ClipItemInit): ClipItem {
  const createdAt = init.createdAt ? new Date(init.createdAt.getTime()) : new Date();
  const updatedAt = init.updatedAt ? new Date(init.updatedAt.getTime()) : new Date(createdAt.getTime());
  const contentHash =
    init.contentHash !== undefined
      ? init.contentHash
      : computeClipHash(init.kind, init.text, init.payloadData);

  const item: ClipItem = {
    id: init.id ?? generateUUID(),
    kind: init.kind,
    contentHash,
    originDeviceID: init.originDeviceID,
    originDeviceName: init.originDeviceName,
    isPinned: init.isPinned ?? false,
    tags: init.tags ? init.tags.slice() : [],
    createdAt,
    updatedAt,
  };

  if (init.text !== undefined) {
    item.text = init.text;
  }
  if (init.payloadData !== undefined) {
    item.payloadData = init.payloadData;
  }
  if (init.thumbnailData !== undefined) {
    item.thumbnailData = init.thumbnailData;
  }
  if (init.mediaFileName !== undefined) {
    item.mediaFileName = init.mediaFileName;
  }
  if (init.mediaMimeType !== undefined) {
    item.mediaMimeType = init.mediaMimeType;
  }
  if (init.mediaByteSize !== undefined) {
    item.mediaByteSize = init.mediaByteSize;
  } else if (init.payloadData !== undefined) {
    item.mediaByteSize = init.payloadData.length;
  }
  if (init.remoteBlobID !== undefined) {
    item.remoteBlobID = init.remoteBlobID;
  }
  if (init.localMediaFileName !== undefined) {
    item.localMediaFileName = init.localMediaFileName;
  }
  if (init.expiresAt !== undefined) {
    item.expiresAt = new Date(init.expiresAt.getTime());
  }
  if (init.deletedAt !== undefined) {
    item.deletedAt = new Date(init.deletedAt.getTime());
  }
  if (init.hlcTimestamp !== undefined) {
    item.hlcTimestamp = init.hlcTimestamp;
  }

  return item;
}

export function cloneClipItem(item: ClipItem): ClipItem {
  return createClipItem({
    id: item.id,
    kind: item.kind,
    text: item.text,
    payloadData: item.payloadData ? item.payloadData.slice() : undefined,
    thumbnailData: item.thumbnailData ? item.thumbnailData.slice() : undefined,
    mediaFileName: item.mediaFileName,
    mediaMimeType: item.mediaMimeType,
    mediaByteSize: item.mediaByteSize,
    remoteBlobID: item.remoteBlobID,
    localMediaFileName: item.localMediaFileName,
    contentHash: item.contentHash,
    originDeviceID: item.originDeviceID,
    originDeviceName: item.originDeviceName,
    isPinned: item.isPinned,
    tags: item.tags.slice(),
    createdAt: item.createdAt,
    updatedAt: item.updatedAt,
    expiresAt: item.expiresAt,
    deletedAt: item.deletedAt,
    hlcTimestamp: item.hlcTimestamp,
  });
}

export function isDeletedClipItem(item: ClipItem): boolean {
  return item.deletedAt !== undefined;
}

/**
 * Matches Swift `ClipItem.computeHash(kind:text:payloadData:)`:
 * `SHA256(UTF8(kind) || optional UTF8(text) || optional payloadData)` as lowercase hex.
 */
export function computeClipHash(
  kind: ClipContentKind,
  text?: string,
  payloadData?: Uint8Array
): string {
  const parts: Uint8Array[] = [utf8Encode(kind)];
  if (text !== undefined) {
    parts.push(utf8Encode(text));
  }
  if (payloadData !== undefined) {
    parts.push(payloadData);
  }
  return sha256HexParts(parts);
}

/**
 * Matches Swift `ClipItem.isExcludedSecretText(_:)`:
 * Rejects any clipboard text whose trimmed prefix matches `clipnest-key:` case-insensitively.
 */
export function isExcludedSecretText(text: string): boolean {
  const trimmed = text.trim();
  const lower = trimmed.toLowerCase();
  for (let i = 0; i < EXCLUDED_SECRET_PREFIXES.length; i++) {
    if (lower.startsWith(EXCLUDED_SECRET_PREFIXES[i])) {
      return true;
    }
  }
  return false;
}

export function canUseContent(item: ClipItem, now: Date = new Date()): boolean {
  if (item.expiresAt !== undefined && item.expiresAt.getTime() <= now.getTime()) {
    return false;
  }
  if (item.text !== undefined) {
    return !isExcludedSecretText(item.text);
  }
  return true;
}

export function hasBinaryMedia(item: ClipItem): boolean {
  return item.kind === 'image' || item.kind === 'video' || item.kind === 'file';
}

export function matchesMediaHash(item: ClipItem, data: Uint8Array): boolean {
  const expected = item.contentHash.toLowerCase();
  if (computeClipHash(item.kind, item.text, data).toLowerCase() === expected) {
    return true;
  }
  return (
    item.kind === 'image' &&
    item.text !== undefined &&
    computeClipHash(item.kind, undefined, data).toLowerCase() === expected
  );
}

/**
 * Serializes a `ClipItem` into canonical sorted-key JSON with ISO-8601 UTC dates,
 * byte-for-byte compatible with Swift `JSONEncoder` (`.iso8601`, `.sortedKeys`).
 */
export function serializeClipItemJSON(item: ClipItem): string {
  const entries: string[] = [];

  entries.push(`"contentHash":${JSON.stringify(item.contentHash)}`);
  entries.push(`"createdAt":${JSON.stringify(formatIso8601UTC(item.createdAt))}`);
  if (item.deletedAt !== undefined) {
    entries.push(`"deletedAt":${JSON.stringify(formatIso8601UTC(item.deletedAt))}`);
  }
  if (item.expiresAt !== undefined) {
    entries.push(`"expiresAt":${JSON.stringify(formatIso8601UTC(item.expiresAt))}`);
  }
  if (item.hlcTimestamp !== undefined) {
    entries.push(`"hlcTimestamp":${JSON.stringify(item.hlcTimestamp)}`);
  }
  entries.push(`"id":${JSON.stringify(item.id)}`);
  entries.push(`"isPinned":${item.isPinned ? 'true' : 'false'}`);
  entries.push(`"kind":${JSON.stringify(item.kind)}`);
  if (item.localMediaFileName !== undefined) {
    entries.push(`"localMediaFileName":${JSON.stringify(item.localMediaFileName)}`);
  }
  if (item.mediaByteSize !== undefined) {
    entries.push(`"mediaByteSize":${Math.trunc(item.mediaByteSize)}`);
  }
  if (item.mediaFileName !== undefined) {
    entries.push(`"mediaFileName":${JSON.stringify(item.mediaFileName)}`);
  }
  if (item.mediaMimeType !== undefined) {
    entries.push(`"mediaMimeType":${JSON.stringify(item.mediaMimeType)}`);
  }
  entries.push(`"originDeviceID":${JSON.stringify(item.originDeviceID)}`);
  entries.push(`"originDeviceName":${JSON.stringify(item.originDeviceName)}`);
  if (item.payloadData !== undefined) {
    entries.push(`"payloadData":${JSON.stringify(bytesToBase64(item.payloadData))}`);
  }
  if (item.remoteBlobID !== undefined) {
    entries.push(`"remoteBlobID":${JSON.stringify(item.remoteBlobID)}`);
  }
  entries.push(`"tags":${JSON.stringify(item.tags)}`);
  if (item.text !== undefined) {
    entries.push(`"text":${JSON.stringify(item.text)}`);
  }
  if (item.thumbnailData !== undefined) {
    entries.push(`"thumbnailData":${JSON.stringify(bytesToBase64(item.thumbnailData))}`);
  }
  entries.push(`"updatedAt":${JSON.stringify(formatIso8601UTC(item.updatedAt))}`);

  return `{${entries.join(',')}}`;
}

export function deserializeClipItemJSON(json: string): ClipItem {
  const raw = JSON.parse(json) as RawClipItemJSON;
  return parseRawClipItem(raw);
}

export function parseRawClipItem(raw: RawClipItemJSON): ClipItem {
  if (
    typeof raw.id !== 'string' ||
    typeof raw.kind !== 'string' ||
    !VALID_KINDS.includes(raw.kind) ||
    typeof raw.contentHash !== 'string' ||
    typeof raw.originDeviceID !== 'string' ||
    typeof raw.originDeviceName !== 'string' ||
    typeof raw.isPinned !== 'boolean' ||
    !Array.isArray(raw.tags) ||
    typeof raw.createdAt !== 'string' ||
    typeof raw.updatedAt !== 'string'
  ) {
    throw new Error('Invalid ClipItem JSON payload');
  }

  const tags: string[] = [];
  for (let i = 0; i < raw.tags.length; i++) {
    const tag = raw.tags[i];
    if (typeof tag === 'string') {
      tags.push(tag);
    }
  }

  return createClipItem({
    id: raw.id,
    kind: raw.kind as ClipContentKind,
    text: typeof raw.text === 'string' ? raw.text : undefined,
    payloadData: typeof raw.payloadData === 'string' ? base64ToBytes(raw.payloadData) : undefined,
    thumbnailData: typeof raw.thumbnailData === 'string' ? base64ToBytes(raw.thumbnailData) : undefined,
    mediaFileName: typeof raw.mediaFileName === 'string' ? raw.mediaFileName : undefined,
    mediaMimeType: typeof raw.mediaMimeType === 'string' ? raw.mediaMimeType : undefined,
    mediaByteSize: typeof raw.mediaByteSize === 'number' ? raw.mediaByteSize : undefined,
    remoteBlobID: typeof raw.remoteBlobID === 'string' ? raw.remoteBlobID : undefined,
    localMediaFileName: typeof raw.localMediaFileName === 'string' ? raw.localMediaFileName : undefined,
    contentHash: raw.contentHash,
    originDeviceID: raw.originDeviceID,
    originDeviceName: raw.originDeviceName,
    isPinned: raw.isPinned,
    tags,
    createdAt: parseIso8601Date(raw.createdAt),
    updatedAt: parseIso8601Date(raw.updatedAt),
    expiresAt: typeof raw.expiresAt === 'string' ? parseIso8601Date(raw.expiresAt) : undefined,
    deletedAt: typeof raw.deletedAt === 'string' ? parseIso8601Date(raw.deletedAt) : undefined,
    hlcTimestamp: typeof raw.hlcTimestamp === 'string' ? raw.hlcTimestamp : undefined,
  });
}

export function formatMediaSize(byteSize?: number): string | undefined {
  if (byteSize === undefined || byteSize <= 0) {
    return undefined;
  }
  if (byteSize >= 1000 * 1000) {
    const mb = byteSize / (1000 * 1000);
    return `${mb.toFixed(1)} MB`;
  }
  const kb = Math.max(1, Math.round(byteSize / 1000));
  return `${kb} KB`;
}

export function displayPreview(item: ClipItem): string {
  if (item.text !== undefined) {
    const trimmed = item.text.trim();
    if (trimmed.length > 0) {
      return trimmed;
    }
  }
  const size = formatMediaSize(item.mediaByteSize ?? item.payloadData?.length);
  switch (item.kind) {
    case 'image':
      return size ? `[图片 · ${size}]` : '[图片]';
    case 'video': {
      const name = item.mediaFileName ?? '视频';
      return size ? `[${name} · ${size}]` : `[${name}]`;
    }
    case 'file':
      return item.mediaFileName ?? '[文件]';
    case 'color':
      return '[颜色]';
    case 'url':
      return '[链接]';
    case 'text':
      return '[空文本]';
  }
}
