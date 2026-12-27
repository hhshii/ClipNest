import { Want } from '@kit.AbilityKit';

export interface IncomingSharePayload {
  kind: 'text' | 'mediaUri';
  text?: string;
  uris?: string[];
}

const SHARE_ACTIONS = new Set<string>([
  'ohos.want.action.sendData', 'ohos.want.action.viewData', 'ohos.want.action.sendMultipleData',
]);

/** Extracts shared text, URLs, images, or videos from HarmonyOS `Want` intents. */
export function parseShareWant(want?: Want): IncomingSharePayload | undefined {
  if (!want || !SHARE_ACTIONS.has(want.action ?? '')) return undefined;
  const params = want.parameters as Record<string, object | string | string[]> | undefined;
  if (params) {
    const sharedText = params['ability.params.streamText'] ?? params['text'] ?? params['content'];
    if (typeof sharedText === 'string' && sharedText.trim()) return { kind: 'text', text: sharedText };
    const stream = params['ability.params.stream'];
    if (Array.isArray(stream)) {
      const uris: string[] = [];
      for (const u of stream) { if (typeof u === 'string' && u.length > 0) uris.push(u); }
      if (uris.length > 0) return { kind: 'mediaUri', uris };
    }
  }
  if (want.uri) {
    return /^https?:\/\//i.test(want.uri) ? { kind: 'text', text: want.uri } : { kind: 'mediaUri', uris: [want.uri] };
  }
  return undefined;
}
