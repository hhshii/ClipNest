import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo } from '@kit.CoreFileKit';
import { ClipContentKind } from '../core/ClipItem';

export interface PickedMediaPayload {
  kind: ClipContentKind;
  data: Uint8Array;
  fileName: string;
  mimeType: string;
}

interface MediaTypeInfo { kind: ClipContentKind; mimeType: string; }

const EXT_MEDIA: Record<string, MediaTypeInfo> = {
  png: { kind: 'image', mimeType: 'image/png' }, webp: { kind: 'image', mimeType: 'image/webp' },
  gif: { kind: 'image', mimeType: 'image/gif' }, heic: { kind: 'image', mimeType: 'image/heic' },
  heif: { kind: 'image', mimeType: 'image/heic' }, jpg: { kind: 'image', mimeType: 'image/jpeg' },
  jpeg: { kind: 'image', mimeType: 'image/jpeg' }, mp4: { kind: 'video', mimeType: 'video/mp4' },
  m4v: { kind: 'video', mimeType: 'video/mp4' }, mov: { kind: 'video', mimeType: 'video/quicktime' },
};

/** Zero-permission photo & video picker backed by `@kit.MediaLibraryKit` and `@kit.CoreFileKit`. */
export class MediaPickerBridge {
  async pickPhotosOrVideos(maxSelectNumber: number = 5): Promise<PickedMediaPayload[]> {
    const options = new photoAccessHelper.PhotoSelectOptions();
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
    options.maxSelectNumber = maxSelectNumber;
    const res = await new photoAccessHelper.PhotoViewPicker().select(options);
    const out: PickedMediaPayload[] = [];
    for (const uri of res.photoUris ?? []) {
      const payload = await this.readUriPayload(uri);
      if (payload) out.push(payload);
    }
    return out;
  }

  async readUriPayload(uri: string): Promise<PickedMediaPayload | undefined> {
    if (!uri) return undefined;
    const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const stat = fileIo.statSync(file.fd);
      if (stat.size <= 0) return undefined;
      const buffer = new ArrayBuffer(stat.size);
      fileIo.readSync(file.fd, buffer);
      const raw = uri.slice(uri.lastIndexOf('/') + 1);
      let fileName = raw || 'media.bin';
      try { fileName = decodeURIComponent(raw) || 'media.bin'; } catch { /* keep raw */ }
      const dot = fileName.lastIndexOf('.');
      const entry = dot >= 0 ? EXT_MEDIA[fileName.slice(dot + 1).toLowerCase()] : undefined;
      return {
        kind: entry ? entry.kind : 'file',
        data: new Uint8Array(buffer),
        fileName,
        mimeType: entry ? entry.mimeType : 'application/octet-stream',
      };
    } finally {
      fileIo.closeSync(file);
    }
  }
}
