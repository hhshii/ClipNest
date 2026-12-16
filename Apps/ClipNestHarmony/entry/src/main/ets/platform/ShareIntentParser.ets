import { Want } from '@kit.AbilityKit';

export interface IncomingSharePayload {
  kind: 'text' | 'mediaUri';
  text?: string;
  uris?: string[];
}

/**
 * Extracts shared text, URLs, images, or videos from HarmonyOS `Want` intents
 * (`ohos.want.action.sendData` / `ohos.want.action.viewData` / `systemShare`).
 */
export function parseShareWant(want?: Want): IncomingSharePayload | undefined {
  if (!want) {
    return undefined;
  }
  const action = want.action ?? '';
  const isShareAction =
    action === 'ohos.want.action.sendData' ||
    action === 'ohos.want.action.viewData' ||
    action === 'ohos.want.action.sendMultipleData';

  if (!isShareAction) {
    return undefined;
  }

  const params = want.parameters as Record<string, object | string | string[]> | undefined;
  if (params) {
    const sharedText = params['ability.params.streamText'] ?? params['text'] ?? params['content'];
    if (typeof sharedText === 'string' && sharedText.trim().length > 0) {
      return { kind: 'text', text: sharedText };
    }
    const streamUris = params['ability.params.stream'];
    if (Array.isArray(streamUris) && streamUris.length > 0) {
      const uris: string[] = [];
      for (let i = 0; i < streamUris.length; i++) {
        const entry = streamUris[i];
        if (typeof entry === 'string' && entry.length > 0) {
          uris.push(entry);
        }
      }
      if (uris.length > 0) {
        return { kind: 'mediaUri', uris };
      }
    }
  }

  if (want.uri && want.uri.length > 0) {
    if (want.uri.startsWith('http://') || want.uri.startsWith('https://')) {
      return { kind: 'text', text: want.uri };
    }
    return { kind: 'mediaUri', uris: [want.uri] };
  }

  return undefined;
}
