import { utf8Decode } from './Encoding';
import { parseRawSyncEnvelope, RawSyncEnvelopeJSON, SyncEnvelope } from './SyncEnvelope';

export const DEFAULT_RELAY_URL = '';
export const RELAY_URL_PLACEHOLDER = 'wss://your-relay.workers.dev';
export const RELAY_ROOM_AUTH_HEADER = 'X-ClipNest-Room-Auth';
export const RELAY_PING_FRAME_TEXT = '{"type":"ping"}';

export interface ParsedRelayEndpoint {
  scheme: 'wss' | 'https' | 'ws' | 'http';
  host: string;
  port?: number;
  path: string;
  normalizedURL: string;
}

export interface IncomingRelayFrame {
  kind: 'envelope' | 'pong' | 'ignored';
  envelope?: SyncEnvelope;
}

interface RelayFramePayload extends RawSyncEnvelopeJSON {
  type?: string;
}

const isSecure = (s: 'wss' | 'https' | 'ws' | 'http'): boolean => s === 'https' || s === 'wss';

/** Validates and normalizes a Relay URL (`wss`/`https` public, `ws`/`http` strict loopback only). */
export function parseRelayEndpoint(input: string): ParsedRelayEndpoint | undefined {
  const m = /^(wss|https|ws|http):\/\/([^/?#\s@]+)(\/[^?#]*)?(?:[?#].*)?$/i.exec(input.trim());
  if (!m) return undefined;
  const scheme = m[1].toLowerCase() as 'wss' | 'https' | 'ws' | 'http';
  const am = /^(\[[^\]]+\]|[^:[\]]+)(?::(\d+))?$/.exec(m[2]);
  if (!am) return undefined;

  const host = am[1].toLowerCase();
  let port: number | undefined;
  if (am[2] !== undefined) {
    const n = Number(am[2]);
    if (!Number.isInteger(n) || n < 1 || n > 65535) return undefined;
    port = n;
  }
  if (!isSecure(scheme) && !isLoopbackHost(host)) return undefined;

  const path = m[3] ?? '';
  const portSuffix = port !== undefined ? `:${port}` : '';
  return { scheme, host, port, path, normalizedURL: `${scheme}://${host}${portSuffix}${path}` };
}

export const validateRelayBaseURL = (text: string): string | undefined => parseRelayEndpoint(text)?.normalizedURL;

export function isLoopbackHost(host: string): boolean {
  const lower = host.toLowerCase();
  if (lower === 'localhost' || lower === '[::1]' || lower === '::1') return true;
  const octets = lower.split('.');
  return octets.length === 4 && octets[0] === '127' &&
    octets.every((o) => /^\d+$/.test(o) && Number(o) <= 255 && String(Number(o)) === o);
}

export function allowsRelayRedirect(originalURL: string, redirectedURL: string): boolean {
  const orig = parseRelayEndpoint(originalURL);
  const next = parseRelayEndpoint(redirectedURL);
  if (!orig || !next || orig.host !== next.host || isSecure(orig.scheme) !== isSecure(next.scheme)) return false;
  const defPort = isSecure(orig.scheme) ? 443 : 80;
  return (orig.port ?? defPort) === (next.port ?? defPort);
}

function originOf(parsed: ParsedRelayEndpoint, sec: string, plain: string): string {
  return `${isSecure(parsed.scheme) ? sec : plain}://${parsed.host}${parsed.port !== undefined ? `:${parsed.port}` : ''}`;
}

const addParam = (url: string, key: string, val: number | undefined, min: number): string =>
  val !== undefined && Number.isFinite(val) && val >= min ? `${url}&${key}=${Math.trunc(val)}` : url;

export function makeWebSocketURL(baseURL: string, roomID: string, deviceID: string, since?: number, replayLimit?: number): string {
  const parsed = parseRelayEndpoint(baseURL);
  const room = roomID.trim(), device = deviceID.trim();
  if (!parsed || !room || !device) throw new Error('Invalid Relay WebSocket endpoint parameters');
  let url = `${originOf(parsed, 'wss', 'ws')}/ws?room=${encodeURIComponent(room)}&device=${encodeURIComponent(device)}`;
  return addParam(addParam(url, 'since', since, 0), 'replay_limit', replayLimit, 1);
}

export function makeHTTPBaseURL(baseURL: string): string {
  const parsed = parseRelayEndpoint(baseURL);
  if (!parsed) throw new Error('Invalid Relay HTTP base URL');
  return originOf(parsed, 'https', 'http');
}

export const makePublishURL = (baseURL: string, roomID: string, deviceID: string): string =>
  `${makeHTTPBaseURL(baseURL)}/publish?room=${encodeURIComponent(roomID.trim())}&device=${encodeURIComponent(deviceID.trim())}`;

export function makeRecentURL(baseURL: string, roomID: string, deviceID: string, since?: number, limit?: number): string {
  const base = `${makeHTTPBaseURL(baseURL)}/recent?room=${encodeURIComponent(roomID.trim())}&device=${encodeURIComponent(deviceID.trim())}`;
  return addParam(addParam(base, 'since', since, 0), 'limit', limit, 1);
}

export const makeBlobURL = (baseURL: string, roomID: string, blobID: string): string =>
  `${makeHTTPBaseURL(baseURL)}/blob/${encodeURIComponent(roomID.trim())}/${encodeURIComponent(blobID.trim())}`;

/** Exponential backoff `min(initial * 2^clamp(attempt, 0..16), max)`. */
export function reconnectDelayMs(attempt: number, initialMs: number = 1000, maxMs: number = 30000): number {
  const safeInit = Math.max(0, initialMs);
  return Math.min(safeInit * (1 << Math.max(0, Math.min(Math.trunc(attempt), 16))), Math.max(safeInit, maxMs));
}

export function parseIncomingRelayFrame(raw: string | Uint8Array): IncomingRelayFrame {
  try {
    const parsed = JSON.parse(typeof raw === 'string' ? raw : utf8Decode(raw)) as RelayFramePayload;
    if (parsed && parsed.type === 'pong') return { kind: 'pong' };
    return { kind: 'envelope', envelope: parseRawSyncEnvelope(parsed) };
  } catch {
    return { kind: 'ignored' };
  }
}
