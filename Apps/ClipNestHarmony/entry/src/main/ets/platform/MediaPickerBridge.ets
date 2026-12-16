import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo } from '@kit.CoreFileKit';
import { ClipContentKind } from '../core/ClipItem';

export interface PickedMediaPayload {
  kind: ClipContentKind;
  data: Uint8Array;
  fileName: string;
  mimeType: string;
}

/**
 * HarmonyOS NEXT media picker using `@kit.MediaLibraryKit` (`photoAccessHelper.PhotoViewPicker`)
 * and `@kit.CoreFileKit` (`fileIo`) for zero-permission photo & video selection.
 */
export class MediaPickerBridge {
  async pickPhotosOrVideos(maxSelectNumber: number = 5): Promise<PickedMediaPayload[]> {
    const options = new photoAccessHelper.PhotoSelectOptions();
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
    options.maxSelectNumber = maxSelectNumber;

    const picker = new photoAccessHelper.PhotoViewPicker();
    const selectResult = await picker.select(options);
    const uris = selectResult.photoUris ?? [];
    const results: PickedMediaPayload[] = [];

    for (let i = 0; i < uris.length; i++) {
      const payload = await this.readUriPayload(uris[i]);
      if (payload) {
        results.push(payload);
      }
    }
    return results;
  }

  async readUriPayload(uri: string): Promise<PickedMediaPayload | undefined> {
    if (!uri || uri.length === 0) {
      return undefined;
    }
    const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const stat = fileIo.statSync(file.fd);
      if (stat.size <= 0) {
        return undefined;
      }
      const buffer = new ArrayBuffer(stat.size);
      fileIo.readSync(file.fd, buffer);

      const fileName = extractFileName(uri);
      const inferred = inferKindAndMime(fileName);
      return {
        kind: inferred.kind,
        data: new Uint8Array(buffer),
        fileName,
        mimeType: inferred.mimeType,
      };
    } finally {
      fileIo.closeSync(file);
    }
  }
}

function extractFileName(uri: string): string {
  const slashIdx = uri.lastIndexOf('/');
  const raw = slashIdx >= 0 ? uri.slice(slashIdx + 1) : uri;
  try {
    return decodeURIComponent(raw) || 'media.bin';
  } catch {
    return raw || 'media.bin';
  }
}

function inferKindAndMime(fileName: string): { kind: ClipContentKind; mimeType: string } {
  const lower = fileName.toLowerCase();
  if (lower.endsWith('.png')) {
    return { kind: 'image', mimeType: 'image/png' };
  }
  if (lower.endsWith('.webp')) {
    return { kind: 'image', mimeType: 'image/webp' };
  }
  if (lower.endsWith('.gif')) {
    return { kind: 'image', mimeType: 'image/gif' };
  }
  if (lower.endsWith('.heic') || lower.endsWith('.heif')) {
    return { kind: 'image', mimeType: 'image/heic' };
  }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return { kind: 'image', mimeType: 'image/jpeg' };
  }
  if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) {
    return { kind: 'video', mimeType: 'video/mp4' };
  }
  if (lower.endsWith('.mov')) {
    return { kind: 'video', mimeType: 'video/quicktime' };
  }
  return { kind: 'file', mimeType: 'application/octet-stream' };
}
