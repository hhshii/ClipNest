/** Pure ArkTS-strict encoding & byte utilities shared by HarmonyOS NEXT and Bun tests. */

const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const B64_LUT = new Int16Array(128).fill(-1);
for (let i = 0; i < B64.length; i++) B64_LUT[B64.charCodeAt(i)] = i;
const HEX_LUT = Array.from({ length: 256 }, (_v, i) => i.toString(16).padStart(2, '0'));

export function utf8Encode(text: string): Uint8Array {
  const out = new Uint8Array(text.length * 3);
  let pos = 0;
  for (let i = 0; i < text.length; i++) {
    let cp = text.charCodeAt(i);
    if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < text.length) {
      const lo = text.charCodeAt(i + 1);
      if (lo >= 0xdc00 && lo <= 0xdfff) { cp = ((cp - 0xd800) << 10) + (lo - 0xdc00) + 0x10000; i++; }
    }
    if (cp < 0x80) {
      out[pos++] = cp;
    } else if (cp < 0x800) {
      out[pos++] = 0xc0 | (cp >> 6); out[pos++] = 0x80 | (cp & 0x3f);
    } else if (cp < 0x10000) {
      out[pos++] = 0xe0 | (cp >> 12); out[pos++] = 0x80 | ((cp >> 6) & 0x3f); out[pos++] = 0x80 | (cp & 0x3f);
    } else {
      out[pos++] = 0xf0 | (cp >> 18); out[pos++] = 0x80 | ((cp >> 12) & 0x3f);
      out[pos++] = 0x80 | ((cp >> 6) & 0x3f); out[pos++] = 0x80 | (cp & 0x3f);
    }
  }
  return out.slice(0, pos);
}

export function utf8Decode(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; ) {
    const b0 = bytes[i++];
    if (b0 < 0x80) out += String.fromCharCode(b0);
    else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
      out += String.fromCharCode(((b0 & 0x1f) << 6) | (bytes[i++] & 0x3f));
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
      out += String.fromCharCode(((b0 & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f));
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
      const cp = (((b0 & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f)) - 0x10000;
      out += String.fromCharCode(0xd800 | (cp >> 10), 0xdc00 | (cp & 0x3ff));
    } else out += '\uFFFD';
  }
  return out;
}

export function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i++) out += HEX_LUT[bytes[i]];
  return out;
}

const hexNibble = (c: number): number =>
  c >= 48 && c <= 57 ? c - 48 : c >= 65 && c <= 70 ? c - 55 : c >= 97 && c <= 102 ? c - 87 : -1;

export function hexToBytes(hex: string): Uint8Array {
  const s = hex.trim();
  if (s.length % 2 !== 0) throw new Error('Invalid hex string length');
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < s.length; i += 2) {
    const hi = hexNibble(s.charCodeAt(i));
    const lo = hexNibble(s.charCodeAt(i + 1));
    if (hi < 0 || lo < 0) throw new Error('Invalid hex character');
    out[i / 2] = (hi << 4) | lo;
  }
  return out;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let out = '';
  let i = 0;
  for (; i + 2 < bytes.length; i += 3) {
    const t = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out += B64[(t >> 18) & 0x3f] + B64[(t >> 12) & 0x3f] + B64[(t >> 6) & 0x3f] + B64[t & 0x3f];
  }
  const rem = bytes.length - i;
  if (rem === 1) {
    out += B64[(bytes[i] >> 2) & 0x3f] + B64[(bytes[i] << 4) & 0x3f] + '==';
  } else if (rem === 2) {
    out += B64[(bytes[i] >> 2) & 0x3f] + B64[((bytes[i] & 0x03) << 4) | ((bytes[i + 1] >> 4) & 0x0f)] +
      B64[(bytes[i + 1] << 2) & 0x3f] + '=';
  }
  return out;
}

function b64Val(code: number): number {
  if (code < 0 || code >= 128 || B64_LUT[code] < 0) throw new Error('Invalid Base64 character');
  return B64_LUT[code];
}

export function base64ToBytes(input: string): Uint8Array {
  const s = input.replace(/[\r\n\t ]+/g, '');
  if (s.length === 0) return new Uint8Array(0);
  if (s.length % 4 !== 0) throw new Error('Invalid Base64 length');
  const pad = s.endsWith('==') ? 2 : s.endsWith('=') ? 1 : 0;
  const out = new Uint8Array((s.length / 4) * 3 - pad);
  let pos = 0;
  for (let i = 0; i < s.length; i += 4) {
    const last = i + 4 === s.length;
    const c2Pad = last && s.charCodeAt(i + 2) === 61;
    const c3Pad = last && s.charCodeAt(i + 3) === 61;
    if (c2Pad && !c3Pad) throw new Error('Invalid Base64 padding');
    const t = (b64Val(s.charCodeAt(i)) << 18) | (b64Val(s.charCodeAt(i + 1)) << 12) |
      ((c2Pad ? 0 : b64Val(s.charCodeAt(i + 2))) << 6) | (c3Pad ? 0 : b64Val(s.charCodeAt(i + 3)));
    out[pos++] = (t >> 16) & 0xff;
    if (!c2Pad) out[pos++] = (t >> 8) & 0xff;
    if (!c3Pad) out[pos++] = t & 0xff;
  }
  return out;
}

export function concatBytes(parts: Uint8Array[]): Uint8Array {
  let total = 0;
  for (const p of parts) total += p.length;
  const res = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) { res.set(p, offset); offset += p.length; }
  return res;
}

export function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

export function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  if (bytes.buffer instanceof ArrayBuffer && bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength) {
    return bytes.buffer;
  }
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

export const formatIso8601UTC = (date: Date): string => date.toISOString().slice(0, 19) + 'Z';

export function parseIso8601Date(value: string): Date {
  const ms = Date.parse(value);
  if (Number.isNaN(ms)) throw new Error(`Invalid ISO-8601 date: ${value}`);
  return new Date(ms);
}

export function generateUUID(randomBytesProvider?: (length: number) => Uint8Array): string {
  const bytes = randomBytesProvider ? randomBytesProvider(16) : fallbackRandomBytes(16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const h = bytesToHex(bytes).toUpperCase();
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`;
}

function fallbackRandomBytes(length: number): Uint8Array {
  const bytes = new Uint8Array(length);
  if (globalThis.crypto && typeof globalThis.crypto.getRandomValues === 'function') {
    return globalThis.crypto.getRandomValues(bytes);
  }
  for (let i = 0; i < length; i++) bytes[i] = Math.floor(Math.random() * 256) & 0xff;
  return bytes;
}
