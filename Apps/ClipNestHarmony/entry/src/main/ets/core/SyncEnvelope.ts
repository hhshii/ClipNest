import {
  base64ToBytes,
  bytesToBase64,
  formatIso8601UTC,
  generateUUID,
  parseIso8601Date,
} from './Encoding';

export const SYNC_ENVELOPE_CURRENT_VERSION: number = 1;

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

interface RawSyncEnvelopeJSON {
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
  if (init.isBackfill === true) {
    env.isBackfill = true;
  }
  return env;
}

/**
 * Serializes a `SyncEnvelope` into canonical sorted-key JSON with ISO-8601 UTC timestamp,
 * byte-for-byte compatible with Swift `JSONEncoder` (`.iso8601`, `.sortedKeys`).
 */
export function serializeSyncEnvelopeJSON(envelope: SyncEnvelope): string {
  const entries: string[] = [
    `"ciphertext":${JSON.stringify(bytesToBase64(envelope.ciphertext))}`,
  ];
  if (envelope.isBackfill === true) {
    entries.push(`"isBackfill":true`);
  }
  entries.push(`"messageID":${JSON.stringify(envelope.messageID)}`);
  entries.push(`"roomID":${JSON.stringify(envelope.roomID)}`);
  entries.push(`"senderDeviceID":${JSON.stringify(envelope.senderDeviceID)}`);
  entries.push(`"sentAt":${JSON.stringify(formatIso8601UTC(envelope.sentAt))}`);
  entries.push(`"version":${Math.trunc(envelope.version)}`);
  return `{${entries.join(',')}}`;
}

export function deserializeSyncEnvelopeJSON(json: string): SyncEnvelope {
  const raw = JSON.parse(json) as RawSyncEnvelopeJSON;
  return parseRawSyncEnvelope(raw);
}

export function parseRawSyncEnvelope(raw: RawSyncEnvelopeJSON): SyncEnvelope {
  if (
    typeof raw.version !== 'number' ||
    typeof raw.messageID !== 'string' ||
    typeof raw.roomID !== 'string' ||
    typeof raw.senderDeviceID !== 'string' ||
    typeof raw.sentAt !== 'string' ||
    typeof raw.ciphertext !== 'string'
  ) {
    throw new Error('Invalid SyncEnvelope JSON payload');
  }
  const env: SyncEnvelope = {
    version: raw.version,
    messageID: raw.messageID,
    roomID: raw.roomID,
    senderDeviceID: raw.senderDeviceID,
    sentAt: parseIso8601Date(raw.sentAt),
    ciphertext: base64ToBytes(raw.ciphertext),
  };
  if (raw.isBackfill === true) {
    env.isBackfill = true;
  }
  return env;
}
