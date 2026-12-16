import { pasteboard } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { computeClipHash } from '../core/ClipItem';

export interface ClipboardReadResult {
  kind: 'text' | 'image' | 'empty';
  text?: string;
  imageBytes?: Uint8Array;
  mimeType?: string;
}

/**
 * HarmonyOS NEXT system clipboard bridge (`@kit.BasicServicesKit` `pasteboard`).
 *
 * Reading from `pasteboard.getSystemPasteboard()` is invoked inside HarmonyOS's
 * `PasteButton` Security Component `onClick` callback, which grants temporary
 * clipboard read authorization with ZERO restricted permissions (`READ_PASTEBOARD` not required).
 */
export class ClipboardBridge {
  private lastWrittenHash?: string;

  /**
   * Reads the current system pasteboard text or PixelMap image.
   * Call from `PasteButton.onClick` when `result === PasteButtonOnClickResult.SUCCESS`.
   */
  async readSystemClipboard(): Promise<ClipboardReadResult> {
    const sysBoard = pasteboard.getSystemPasteboard();
    const data = await sysBoard.getData();

    if (data.hasType(pasteboard.MIMETYPE_TEXT_PLAIN)) {
      const primaryText = data.getPrimaryText();
      if (primaryText && primaryText.length > 0) {
        return { kind: 'text', text: primaryText };
      }
    }

    if (data.hasType(pasteboard.MIMETYPE_PIXELMAP)) {
      const pixelMap = data.getPrimaryPixelMap();
      if (pixelMap) {
        const packer = image.createImagePacker();
        try {
          const packed = await packer.packing(pixelMap, {
            format: 'image/jpeg',
            quality: 88,
          });
          return {
            kind: 'image',
            imageBytes: new Uint8Array(packed),
            mimeType: 'image/jpeg',
          };
        } finally {
          packer.release().catch(() => {});
        }
      }
    }

    if (data.hasType(pasteboard.MIMETYPE_TEXT_URI)) {
      const uri = data.getPrimaryUri();
      if (uri && uri.length > 0) {
        return { kind: 'text', text: uri };
      }
    }

    return { kind: 'empty' };
  }

  /**
   * Writes plain text into the HarmonyOS system pasteboard and records its hash for echo suppression.
   */
  async writeText(text: string): Promise<void> {
    this.lastWrittenHash = computeClipHash('text', text);
    const sysBoard = pasteboard.getSystemPasteboard();
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    await sysBoard.setData(data);
  }

  /**
   * Writes an encoded image (JPEG/PNG/WebP) into the HarmonyOS system pasteboard as a PixelMap.
   */
  async writeImageBytes(bytes: Uint8Array): Promise<void> {
    this.lastWrittenHash = computeClipHash('image', undefined, bytes);
    const source = image.createImageSource(
      bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
    );
    try {
      const pixelMap = await source.createPixelMap();
      const sysBoard = pasteboard.getSystemPasteboard();
      const data = pasteboard.createData(pasteboard.MIMETYPE_PIXELMAP, pixelMap);
      await sysBoard.setData(data);
    } finally {
      source.release().catch(() => {});
    }
  }

  isRecentSelfWrite(contentHash: string): boolean {
    return this.lastWrittenHash !== undefined && this.lastWrittenHash === contentHash;
  }
}
