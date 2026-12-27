import { pasteboard } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { toArrayBuffer } from '../core/Encoding';
import { EchoSuppressionCache } from '../core/SyncCoordinator';

export interface ClipboardReadResult {
  kind: 'text' | 'image' | 'empty';
  text?: string;
  imageBytes?: Uint8Array;
  mimeType?: string;
}

/** HarmonyOS NEXT pasteboard bridge invoked from `PasteButton` for zero-permission reads. */
export class ClipboardBridge {
  private readonly selfWriteCache = new EchoSuppressionCache(30_000, 64);

  async readSystemClipboard(): Promise<ClipboardReadResult> {
    const data = await pasteboard.getSystemPasteboard().getData();
    if (data.hasType(pasteboard.MIMETYPE_TEXT_PLAIN)) {
      const text = data.getPrimaryText();
      if (text) return { kind: 'text', text };
    }
    if (data.hasType(pasteboard.MIMETYPE_PIXELMAP)) {
      const pixelMap = data.getPrimaryPixelMap();
      if (pixelMap) {
        const packer = image.createImagePacker();
        try {
          const packed = await packer.packing(pixelMap, { format: 'image/jpeg', quality: 88 });
          return { kind: 'image', imageBytes: new Uint8Array(packed), mimeType: 'image/jpeg' };
        } finally {
          packer.release().catch(() => {});
          pixelMap.release().catch(() => {});
        }
      }
    }
    if (data.hasType(pasteboard.MIMETYPE_TEXT_URI)) {
      const uri = data.getPrimaryUri();
      if (uri) return { kind: 'text', text: uri };
    }
    return { kind: 'empty' };
  }

  async writeText(text: string, contentHash?: string): Promise<void> {
    this.selfWriteCache.recordText(text, contentHash);
    await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
  }

  async writeImageBytes(bytes: Uint8Array, contentHash?: string): Promise<void> {
    this.selfWriteCache.recordMediaBytes(bytes, contentHash);
    const source = image.createImageSource(toArrayBuffer(bytes));
    try {
      const pixelMap = await source.createPixelMap();
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pixelMap));
    } finally {
      source.release().catch(() => {});
    }
  }

  isRecentSelfWrite(contentHash: string): boolean { return this.selfWriteCache.hasHash(contentHash); }
  isRecentSelfWriteText(text: string): boolean { return this.selfWriteCache.hasText(text); }
  isRecentSelfWriteImage(bytes: Uint8Array, contentHash?: string): boolean { return this.selfWriteCache.hasMediaBytes(bytes, contentHash); }
}
