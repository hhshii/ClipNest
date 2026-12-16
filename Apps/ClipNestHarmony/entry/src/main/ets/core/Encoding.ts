/**
 * Pure ArkTS-strict encoding & byte utilities (zero Node/DOM dependencies).
 * Shared by both HarmonyOS NEXT (ArkTS) and Bun test runtime.
 */

const BASE64_ALPHABET: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

const BASE64_LOOKUP: Int16Array = (() => {
  const table = new Int16Array(128);
  table.fill(-1);
  for (let i = 0; i < BASE64_ALPHABET.length; i++) {
    table[BASE64_ALPHABET.charCodeAt(i)] = i;
  }
  return table;
})();

const HEX_CHARS: string = '0123456789abcdef';

export function utf8Encode(text: string): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < text.length; i++) {
    let codePoint = text.charCodeAt(i);
    if (codePoint >= 0xd800 && codePoint <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        codePoint = ((codePoint - 0xd800) << 10) + (next - 0xdc00) + 0x10000;
        i++;
      }
    }
    if (codePoint < 0x80) {
      bytes.push(codePoint);
    } else if (codePoint < 0x800) {
      bytes.push(0xc0 | (codePoint >> 6));
      bytes.push(0x80 | (codePoint & 0x3f));
    } else if (codePoint < 0x10000) {
      bytes.push(0xe0 | (codePoint >> 12));
      bytes.push(0x80 | ((codePoint >> 6) & 0x3f));
      bytes.push(0x80 | (codePoint & 0x3f));
    } else {
      bytes.push(0xf0 | (codePoint >> 18));
      bytes.push(0x80 | ((codePoint >> 12) & 0x3f));
      bytes.push(0x80 | ((codePoint >> 6) & 0x3f));
      bytes.push(0x80 | (codePoint & 0x3f));
    }
  }
  return new Uint8Array(bytes);
}

export function utf8Decode(bytes: Uint8Array): string {
  const parts: string[] = [];
  let i = 0;
  while (i < bytes.length) {
    const b0 = bytes[i++];
    if (b0 < 0x80) {
      parts.push(String.fromCharCode(b0));
    } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
      const b1 = bytes[i++];
      const cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f);
      parts.push(String.fromCharCode(cp));
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      const cp = ((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f);
      parts.push(String.fromCharCode(cp));
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
      const b1 = bytes[i++];
      const b2 = bytes[i++];
      const b3 = bytes[i++];
      const cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
      const adjusted = cp - 0x10000;
      parts.push(String.fromCharCode(0xd800 | (adjusted >> 10), 0xdc00 | (adjusted & 0x3ff)));
    } else {
      parts.push('\uFFFD');
    }
  }
  return parts.join('');
}

export function bytesToHex(bytes: Uint8Array): string {
  const out: string[] = [];
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    out.push(HEX_CHARS[(b >> 4) & 0x0f]);
    out.push(HEX_CHARS[b & 0x0f]);
  }
  return out.join('');
}

export function hexToBytes(hex: string): Uint8Array {
  const cleaned = hex.trim();
  if (cleaned.length % 2 !== 0) {
    throw new Error('Invalid hex string length');
  }
  const out = new Uint8Array(cleaned.length / 2);
  for (let i = 0; i < cleaned.length; i += 2) {
    const hi = parseHexNibble(cleaned.charCodeAt(i));
    const lo = parseHexNibble(cleaned.charCodeAt(i + 1));
    if (hi < 0 || lo < 0) {
      throw new Error('Invalid hex character');
    }
    out[i / 2] = (hi << 4) | lo;
  }
  return out;
}

function parseHexNibble(code: number): number {
  if (code >= 48 && code <= 57) {
    return code - 48;
  }
  if (code >= 65 && code <= 70) {
    return code - 55;
  }
  if (code >= 97 && code <= 102) {
    return code - 87;
  }
  return -1;
}

export function bytesToBase64(bytes: Uint8Array): string {
  if (bytes.length === 0) {
    return '';
  }
  const out: string[] = [];
  let i = 0;
  for (; i + 2 < bytes.length; i += 3) {
    const triple = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out.push(
      BASE64_ALPHABET[(triple >> 18) & 0x3f],
      BASE64_ALPHABET[(triple >> 12) & 0x3f],
      BASE64_ALPHABET[(triple >> 6) & 0x3f],
      BASE64_ALPHABET[triple & 0x3f]
    );
  }
  const remaining = bytes.length - i;
  if (remaining === 1) {
    const b0 = bytes[i];
    out.push(
      BASE64_ALPHABET[(b0 >> 2) & 0x3f],
      BASE64_ALPHABET[(b0 << 4) & 0x3f],
      '=',
      '='
    );
  } else if (remaining === 2) {
    const b0 = bytes[i];
    const b1 = bytes[i + 1];
    out.push(
      BASE64_ALPHABET[(b0 >> 2) & 0x3f],
      BASE64_ALPHABET[((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0f)],
      BASE64_ALPHABET[(b1 << 2) & 0x3f],
      '='
    );
  }
  return out.join('');
}

export function base64ToBytes(input: string): Uint8Array {
  const cleaned = input.replace(/[\r\n\t ]+/g, '');
  if (cleaned.length === 0) {
    return new Uint8Array(0);
  }
  if (cleaned.length % 4 !== 0) {
    throw new Error('Invalid Base64 length');
  }

  let padding = 0;
  if (cleaned.endsWith('==')) {
    padding = 2;
  } else if (cleaned.endsWith('=')) {
    padding = 1;
  }

  const outputLength = (cleaned.length / 4) * 3 - padding;
  const output = new Uint8Array(outputLength);
  let outIndex = 0;

  for (let i = 0; i < cleaned.length; i += 4) {
    const c0 = decodeBase64Char(cleaned.charCodeAt(i), false);
    const c1 = decodeBase64Char(cleaned.charCodeAt(i + 1), false);
    const isLastBlock = i + 4 === cleaned.length;
    const c2Code = cleaned.charCodeAt(i + 2);
    const c3Code = cleaned.charCodeAt(i + 3);
    const c2Pad = isLastBlock && c2Code === 61;
    const c3Pad = isLastBlock && c3Code === 61;
    if (c2Pad && !c3Pad) {
      throw new Error('Invalid Base64 padding');
    }
    const c2 = c2Pad ? 0 : decodeBase64Char(c2Code, false);
    const c3 = c3Pad ? 0 : decodeBase64Char(c3Code, false);

    const triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
    output[outIndex++] = (triple >> 16) & 0xff;
    if (!c2Pad) {
      output[outIndex++] = (triple >> 8) & 0xff;
    }
    if (!c3Pad) {
      output[outIndex++] = triple & 0xff;
    }
  }
  return output;
}

function decodeBase64Char(code: number, allowPad: boolean): number {
  if (allowPad && code === 61) {
    return 0;
  }
  if (code < 0 || code >= 128) {
    throw new Error('Invalid Base64 character');
  }
  const value = BASE64_LOOKUP[code];
  if (value < 0) {
    throw new Error('Invalid Base64 character');
  }
  return value;
}

export function concatBytes(parts: Uint8Array[]): Uint8Array {
  let total = 0;
  for (let i = 0; i < parts.length; i++) {
    total += parts[i].length;
  }
  const result = new Uint8Array(total);
  let offset = 0;
  for (let i = 0; i < parts.length; i++) {
    result.set(parts[i], offset);
    offset += parts[i].length;
  }
  return result;
}

export function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

/**
 * Formats a Date into Swift-compatible ISO-8601 UTC format without fractional seconds:
 * `YYYY-MM-DDTHH:MM:SSZ`
 */
export function formatIso8601UTC(date: Date): string {
  const year = padZero(date.getUTCFullYear(), 4);
  const month = padZero(date.getUTCMonth() + 1, 2);
  const day = padZero(date.getUTCDate(), 2);
  const hours = padZero(date.getUTCHours(), 2);
  const minutes = padZero(date.getUTCMinutes(), 2);
  const seconds = padZero(date.getUTCSeconds(), 2);
  return `${year}-${month}-${day}T${hours}:${minutes}:${seconds}Z`;
}

export function parseIso8601Date(value: string): Date {
  const ms = Date.parse(value);
  if (Number.isNaN(ms)) {
    throw new Error(`Invalid ISO-8601 date: ${value}`);
  }
  return new Date(ms);
}

function padZero(value: number, width: number): string {
  let str = Math.floor(Math.abs(value)).toString();
  while (str.length < width) {
    str = '0' + str;
  }
  return str;
}

/**
 * Generates an RFC 4122 UUID v4 string (uppercase, matching Apple Foundation UUID.uuidString).
 */
export function generateUUID(randomBytesProvider?: (length: number) => Uint8Array): string {
  const bytes = randomBytesProvider ? randomBytesProvider(16) : fallbackRandomBytes(16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytesToHex(bytes).toUpperCase();
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

function fallbackRandomBytes(length: number): Uint8Array {
  const bytes = new Uint8Array(length);
  const maybeCrypto = (globalThis as Record<string, object | undefined>)['crypto'] as
    | { getRandomValues?: (arr: Uint8Array) => Uint8Array }
    | undefined;
  if (maybeCrypto && typeof maybeCrypto.getRandomValues === 'function') {
    maybeCrypto.getRandomValues(bytes);
    return bytes;
  }
  for (let i = 0; i < length; i++) {
    bytes[i] = Math.floor(Math.random() * 256) & 0xff;
  }
  return bytes;
}
