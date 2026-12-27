import { base64ToBytes, bytesToBase64, formatIso8601UTC, generateUUID, parseIso8601Date } from './Encoding';

export const SYNC_ENVELOPE_CURRENT_VERSION = 1;

export interface SyncEnvelopeInit {
  version?: number;
  messageID?: string;
  roomID: string;
  senderDeviceID: string;
  sentAt?: Date;
  ciphertext: Uint8Array;
  isBackfill?: boolean;
}

export interface SyncEnvelope {
  version: number;
  messageID: string;
  roomID: string;
  senderDeviceID: string;
  sentAt: Date;
  ciphertext: Uint8Array;
  isBackfill?: boolean;
}

export interface RawSyncEnvelopeJSON {
  version?: number;
  messageID?: string;
  roomID?: string;
  senderDeviceID?: string;
  sentAt?: string;
  ciphertext?: string;
  isBackfill?: boolean;
}

export function createSyncEnvelope(init: SyncEnvelopeInit): SyncEnvelope {
  const env: SyncEnvelope = {
    version: init.version ?? SYNC_ENVELOPE_CURRENT_VERSION,
    messageID: init.messageID ?? generateUUID(),
    roomID: init.roomID,
    senderDeviceID: init.senderDeviceID,
    sentAt: init.sentAt ? new Date(init.sentAt.getTime()) : new Date(),
    ciphertext: init.ciphertext,
  };
  if (init.isBackfill === true) env.isBackfill = true;
  return env;
}

/** Canonical sorted-key JSON with ISO-8601 UTC timestamp, byte-identical to Swift `JSONEncoder`. */
export function serializeSyncEnvelopeJSON(e: SyncEnvelope): string {
  const parts = [`"ciphertext":${JSON.stringify(bytesToBase64(e.ciphertext))}`];
  if (e.isBackfill === true) parts.push('"isBackfill":true');
  parts.push(
    `"messageID":${JSON.stringify(e.messageID)}`,
    `"roomID":${JSON.stringify(e.roomID)}`,
    `"senderDeviceID":${JSON.stringify(e.senderDeviceID)}`,
    `"sentAt":${JSON.stringify(formatIso8601UTC(e.sentAt))}`,
    `"version":${Math.trunc(e.version)}`
  );
  return `{${parts.join(',')}}`;
}

export const deserializeSyncEnvelopeJSON = (json: string): SyncEnvelope =>
  parseRawSyncEnvelope(JSON.parse(json) as RawSyncEnvelopeJSON);

export function parseRawSyncEnvelope(raw: RawSyncEnvelopeJSON): SyncEnvelope {
  if (
    typeof raw.version !== 'number' || typeof raw.messageID !== 'string' || typeof raw.roomID !== 'string' ||
    typeof raw.senderDeviceID !== 'string' || typeof raw.sentAt !== 'string' || typeof raw.ciphertext !== 'string'
  ) {
    throw new Error('Invalid SyncEnvelope JSON payload');
  }
  return createSyncEnvelope({
    version: raw.version,
    messageID: raw.messageID,
    roomID: raw.roomID,
    senderDeviceID: raw.senderDeviceID,
    sentAt: parseIso8601Date(raw.sentAt),
    ciphertext: base64ToBytes(raw.ciphertext),
    isBackfill: raw.isBackfill === true,
  });
}
