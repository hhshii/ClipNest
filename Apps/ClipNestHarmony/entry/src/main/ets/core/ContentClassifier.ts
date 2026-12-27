import { ClipContentKind } from './ClipItem';

export interface ClassificationResult {
  kind: ClipContentKind;
  tags: string[];
}

const TRACKING_PARAMS = new Set<string>([
  'fbclid', 'gclid', 'spm', 'vd_source', 'share_source',
  'share_medium', 'share_plat', 'share_from', 'from_spmid', 'xsec_source',
]);

/** Classifies clipboard text into kind (`url`, `color`, `text`) and smart tags. */
export function classifyText(text: string): ClassificationResult {
  const trimmed = text.trim();
  const tags: string[] = [];
  let kind: ClipContentKind = 'text';
  if (isStandaloneURL(trimmed)) { kind = 'url'; tags.push('url'); }
  else if (isHexColor(trimmed)) { kind = 'color'; tags.push('color'); }
  if (/^\d{4,8}$/.test(trimmed)) tags.push('code');
  if (trimmed.includes('@') && /[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/.test(trimmed)) tags.push('email');
  if (/https?:\/\/\S+/.test(trimmed) && !tags.includes('url')) tags.push('url');
  return { kind, tags };
}

/** Strips common analytics & social tracking query parameters from http/https URLs. */
export function cleanTrackingParameters(urlString: string): string {
  const trimmed = urlString.trim();
  if (!/^https?:\/\//i.test(trimmed)) return trimmed;
  const start = trimmed.indexOf('?');
  const hash = trimmed.indexOf('#');
  if (start < 0 || (hash >= 0 && hash < start)) return trimmed;
  const end = hash < 0 ? trimmed.length : hash;
  const pairs = trimmed.slice(start + 1, end).split('&');
  const kept = pairs.filter((pair) => {
    const eq = pair.indexOf('=');
    const raw = eq < 0 ? pair : pair.slice(0, eq);
    let name = raw;
    try { name = decodeURIComponent(raw); } catch { /* preserve malformed */ }
    const lower = name.toLowerCase();
    return !lower.startsWith('utm_') && !TRACKING_PARAMS.has(lower);
  });
  if (kept.length === pairs.length) return trimmed;
  const query = kept.join('&');
  return trimmed.slice(0, start) + (query.length > 0 ? `?${query}` : '') + trimmed.slice(end);
}

export const isStandaloneURL = (text: string): boolean =>
  text.length > 0 && !/\s/.test(text) && /^https?:\/\/[^/?#]+/i.test(text);

export const isHexColor = (text: string): boolean => /^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$/.test(text);
