import { ClipContentKind } from './ClipItem';

export interface ClassificationResult {
  kind: ClipContentKind;
  tags: string[];
}

const TRACKING_PARAM_PREFIXES: string[] = ['utm_'];
const TRACKING_PARAM_EXACT: Set<string> = new Set<string>([
  'fbclid',
  'gclid',
  'spm',
  'vd_source',
  'share_source',
  'share_medium',
  'share_plat',
  'share_from',
  'from_spmid',
  'xsec_source',
]);

/**
 * Classifies clipboard text into kind (`url`, `color`, `text`) and smart tags
 * (`url`, `color`, `code`, `email`), matching Swift `ContentClassifier.swift`.
 */
export function classifyText(text: string): ClassificationResult {
  const trimmed = text.trim();
  const tags: string[] = [];
  let kind: ClipContentKind = 'text';

  if (isStandaloneURL(trimmed)) {
    kind = 'url';
    tags.push('url');
  } else if (isHexColor(trimmed)) {
    kind = 'color';
    tags.push('color');
  }

  if (/^\d{4,8}$/.test(trimmed)) {
    tags.push('code');
  }
  if (
    trimmed.includes('@') &&
    /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/.test(trimmed)
  ) {
    tags.push('email');
  }
  if (/https?:\/\/\S+/.test(trimmed) && !tags.includes('url')) {
    tags.push('url');
  }

  return { kind, tags };
}

/**
 * Strips common analytics & social tracking query parameters from http/https URLs.
 */
export function cleanTrackingParameters(urlString: string): string {
  const trimmed = urlString.trim();
  if (!/^https?:\/\//i.test(trimmed)) {
    return trimmed;
  }

  const hashIdx = trimmed.indexOf('#');
  const withoutFragment = hashIdx >= 0 ? trimmed.slice(0, hashIdx) : trimmed;
  const fragment = hashIdx >= 0 ? trimmed.slice(hashIdx) : '';

  const queryIdx = withoutFragment.indexOf('?');
  if (queryIdx < 0) {
    return trimmed;
  }

  const base = withoutFragment.slice(0, queryIdx);
  const rawQuery = withoutFragment.slice(queryIdx + 1);
  if (rawQuery.length === 0) {
    return trimmed;
  }

  const pairs = rawQuery.split('&');
  const kept: string[] = [];
  for (let i = 0; i < pairs.length; i++) {
    const pair = pairs[i];
    if (pair.length === 0) {
      continue;
    }
    const eqIdx = pair.indexOf('=');
    const rawKey = eqIdx >= 0 ? pair.slice(0, eqIdx) : pair;
    let decodedKey = rawKey;
    try {
      decodedKey = decodeURIComponent(rawKey);
    } catch {
      decodedKey = rawKey;
    }
    const lowerKey = decodedKey.toLowerCase();
    if (TRACKING_PARAM_EXACT.has(lowerKey)) {
      continue;
    }
    let hasTrackingPrefix = false;
    for (let j = 0; j < TRACKING_PARAM_PREFIXES.length; j++) {
      if (lowerKey.startsWith(TRACKING_PARAM_PREFIXES[j])) {
        hasTrackingPrefix = true;
        break;
      }
    }
    if (!hasTrackingPrefix) {
      kept.push(pair);
    }
  }

  if (kept.length === 0) {
    return `${base}${fragment}`;
  }
  return `${base}?${kept.join('&')}${fragment}`;
}

export function isStandaloneURL(text: string): boolean {
  if (text.length === 0 || /\s/.test(text)) {
    return false;
  }
  const match = /^https?:\/\/([^/?#]+)/i.exec(text);
  return match !== null && match[1].length > 0;
}

export function isHexColor(text: string): boolean {
  return /^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$/.test(text);
}
