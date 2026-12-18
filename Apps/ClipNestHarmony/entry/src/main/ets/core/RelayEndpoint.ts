import { utf8Decode } from './Encoding';
import { deserializeSyncEnvelopeJSON, SyncEnvelope } from './SyncEnvelope';

export const DEFAULT_RELAY_URL: string = '';
export const RELAY_URL_PLACEHOLDER: string = 'wss://your-relay.workers.dev';
export const RELAY_ROOM_AUTH_HEADER: string = 'X-ClipNest-Room-Auth';
export const RELAY_PING_FRAME_TEXT: string = '{"type":"ping"}';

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

interface ControlFramePayload {
  type?: string;
}

/**
 * Validates and normalizes a ClipNest Relay endpoint URL.
 * Matches Swift `RelayEndpoint.swift` 100%:
 * - Allows `wss://` and `https://` for any non-empty host without userinfo.
 * - Allows cleartext `ws://` and `http://` ONLY for loopback (`localhost`, `::1`, `[::1]`, `127.0.0.0/8` with strict decimal octets).
 * - Rejects credentials (`user:pass@`), unknown schemes, empty hosts, and invalid ports.
 */
export function parseRelayEndpoint(input: string): ParsedRelayEndpoint | undefined {
  const trimmed = input.trim();
  if (trimmed.length === 0) {
    return undefined;
  }

  const schemeIdx = trimmed.indexOf('://');
  if (schemeIdx <= 0) {
    return undefined;
  }
  const rawScheme = trimmed.slice(0, schemeIdx).toLowerCase();
  if (rawScheme !== 'wss' && rawScheme !== 'https' && rawScheme !== 'ws' && rawScheme !== 'http') {
    return undefined;
  }

  const afterScheme = trimmed.slice(schemeIdx + 3);
  if (afterScheme.length === 0) {
    return undefined;
  }

  // Split authority from path / query / fragment
  let authorityEnd = afterScheme.length;
  for (let i = 0; i < afterScheme.length; i++) {
    const ch = afterScheme.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      authorityEnd = i;
      break;
    }
  }
  const authority = afterScheme.slice(0, authorityEnd);
  const rest = afterScheme.slice(authorityEnd);

  // Reject userinfo (`user@host` or `user:pass@host`)
  if (authority.includes('@') || authority.length === 0) {
    return undefined;
  }
  // Reject whitespace inside authority
  if (/\s/.test(authority)) {
    return undefined;
  }

  let host = '';
  let port: number | undefined = undefined;

  if (authority.startsWith('[')) {
    const closeIdx = authority.indexOf(']');
    if (closeIdx <= 1) {
      return undefined;
    }
    host = authority.slice(0, closeIdx + 1).toLowerCase();
    const afterBracket = authority.slice(closeIdx + 1);
    if (afterBracket.length > 0) {
      if (!afterBracket.startsWith(':')) {
        return undefined;
      }
      const parsedPort = parseStrictPort(afterBracket.slice(1));
      if (parsedPort === undefined) {
        return undefined;
      }
      port = parsedPort;
    }
  } else {
    const colonIdx = authority.indexOf(':');
    if (colonIdx >= 0) {
      // Multiple colons outside brackets is invalid
      if (authority.indexOf(':', colonIdx + 1) >= 0) {
        return undefined;
      }
      host = authority.slice(0, colonIdx).toLowerCase();
      const parsedPort = parseStrictPort(authority.slice(colonIdx + 1));
      if (parsedPort === undefined) {
        return undefined;
      }
      port = parsedPort;
    } else {
      host = authority.toLowerCase();
    }
  }

  if (host.length === 0) {
    return undefined;
  }

  if ((rawScheme === 'ws' || rawScheme === 'http') && !isLoopbackHost(host)) {
    return undefined;
  }

  // Extract path (ignoring query/fragment for base URL normalization)
  let pathEnd = rest.length;
  for (let i = 0; i < rest.length; i++) {
    const ch = rest.charAt(i);
    if (ch === '?' || ch === '#') {
      pathEnd = i;
      break;
    }
  }
  const path = rest.slice(0, pathEnd);
  const portSuffix = port !== undefined ? `:${port}` : '';
  const normalizedURL = `${rawScheme}://${host}${portSuffix}${path}`;

  return {
    scheme: rawScheme,
    host,
    port,
    path,
    normalizedURL,
  };
}

export function validateRelayBaseURL(text: string): string | undefined {
  const parsed = parseRelayEndpoint(text);
  return parsed ? parsed.normalizedURL : undefined;
}

export function isLoopbackHost(host: string): boolean {
  const lower = host.toLowerCase();
  if (lower === 'localhost' || lower === '[::1]' || lower === '::1') {
    return true;
  }
  const octets = lower.split('.');
  if (octets.length !== 4 || octets[0] !== '127') {
    return false;
  }
  for (let i = 0; i < 4; i++) {
    const octet = octets[i];
    if (!/^\d+$/.test(octet)) {
      return false;
    }
    const value = Number(octet);
    if (!Number.isInteger(value) || value < 0 || value > 255 || String(value) !== octet) {
      return false;
    }
  }
  return true;
}

export function allowsRelayRedirect(originalURL: string, redirectedURL: string): boolean {
  const original = parseRelayEndpoint(originalURL);
  const redirected = parseRelayEndpoint(redirectedURL);
  if (!original || !redirected) {
    return false;
  }
  if (original.host !== redirected.host) {
    return false;
  }
  const originalIsSecure = original.scheme === 'https' || original.scheme === 'wss';
  const redirectedIsSecure = redirected.scheme === 'https' || redirected.scheme === 'wss';
  if (originalIsSecure !== redirectedIsSecure) {
    return false;
  }
  const defaultPort = originalIsSecure ? 443 : 80;
  return (original.port ?? defaultPort) === (redirected.port ?? defaultPort);
}

export function makeWebSocketURL(
  baseURL: string,
  roomID: string,
  deviceID: string,
  since?: number,
  replayLimit?: number
): string {
  const trimmedRoom = roomID.trim();
  const trimmedDevice = deviceID.trim();
  const parsed = parseRelayEndpoint(baseURL);
  if (!parsed || trimmedRoom.length === 0 || trimmedDevice.length === 0) {
    throw new Error('Invalid Relay WebSocket endpoint parameters');
  }
  const wsScheme = parsed.scheme === 'https' || parsed.scheme === 'wss' ? 'wss' : 'ws';
  const portSuffix = parsed.port !== undefined ? `:${parsed.port}` : '';
  let url = `${wsScheme}://${parsed.host}${portSuffix}/ws?room=${encodeURIComponent(trimmedRoom)}&device=${encodeURIComponent(trimmedDevice)}`;
  if (since !== undefined && Number.isFinite(since) && since >= 0) {
    url += `&since=${Math.trunc(since)}`;
  }
  if (replayLimit !== undefined && Number.isFinite(replayLimit) && replayLimit >= 1) {
    url += `&replay_limit=${Math.trunc(replayLimit)}`;
  }
  return url;
}

export function makeHTTPBaseURL(baseURL: string): string {
  const parsed = parseRelayEndpoint(baseURL);
  if (!parsed) {
    throw new Error('Invalid Relay HTTP base URL');
  }
  const httpScheme = parsed.scheme === 'https' || parsed.scheme === 'wss' ? 'https' : 'http';
  const portSuffix = parsed.port !== undefined ? `:${parsed.port}` : '';
  return `${httpScheme}://${parsed.host}${portSuffix}`;
}

export function makePublishURL(baseURL: string, roomID: string, deviceID: string): string {
  const httpBase = makeHTTPBaseURL(baseURL);
  return `${httpBase}/publish?room=${encodeURIComponent(roomID.trim())}&device=${encodeURIComponent(deviceID.trim())}`;
}

export function makeRecentURL(
  baseURL: string,
  roomID: string,
  deviceID: string,
  since?: number,
  limit?: number
): string {
  const httpBase = makeHTTPBaseURL(baseURL);
  let url = `${httpBase}/recent?room=${encodeURIComponent(roomID.trim())}&device=${encodeURIComponent(deviceID.trim())}`;
  if (since !== undefined && Number.isFinite(since) && since >= 0) {
    url += `&since=${Math.trunc(since)}`;
  }
  if (limit !== undefined && Number.isFinite(limit) && limit >= 1) {
    url += `&limit=${Math.trunc(limit)}`;
  }
  return url;
}

export function makeBlobURL(baseURL: string, roomID: string, blobID: string): string {
  const httpBase = makeHTTPBaseURL(baseURL);
  return `${httpBase}/blob/${encodeURIComponent(roomID.trim())}/${encodeURIComponent(blobID.trim())}`;
}

/**
 * Matches Swift `RelayTransport.reconnectDelay(attempt:initial:max:)`:
 * Exponential backoff `min(initial * 2^clamp(attempt, 0..16), max)`.
 */
export function reconnectDelayMs(
  attempt: number,
  initialMs: number = 1000,
  maxMs: number = 30000
): number {
  const clamped = Math.max(0, Math.min(Math.trunc(attempt), 16));
  const multiplier = 1 << clamped;
  const safeInitial = Math.max(0, initialMs);
  const safeMax = Math.max(safeInitial, maxMs);
  return Math.min(safeInitial * multiplier, safeMax);
}

export function parseIncomingRelayFrame(raw: string | Uint8Array): IncomingRelayFrame {
  const text = typeof raw === 'string' ? raw : utf8Decode(raw);
  try {
    const parsed = JSON.parse(text) as ControlFramePayload;
    if (parsed && parsed.type === 'pong') {
      return { kind: 'pong' };
    }
  } catch {
    return { kind: 'ignored' };
  }
  try {
    const envelope = deserializeSyncEnvelopeJSON(text);
    return { kind: 'envelope', envelope };
  } catch {
    return { kind: 'ignored' };
  }
}

function parseStrictPort(portStr: string): number | undefined {
  if (portStr.length === 0 || !/^\d+$/.test(portStr)) {
    return undefined;
  }
  const port = Number(portStr);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    return undefined;
  }
  return port;
}
