import { utf8Decode, utf8Encode } from './Encoding';
import { deserializeSyncEnvelopeJSON, serializeSyncEnvelopeJSON, SyncEnvelope } from './SyncEnvelope';

export type LANFrameCodecErrorCode = 'emptyFrame' | 'frameTooLarge' | 'incompleteHeader' | 'incompletePayload' | 'invalidPayload';

export class LANFrameCodecError extends Error {
  readonly code: LANFrameCodecErrorCode;
  constructor(code: LANFrameCodecErrorCode, message: string) {
    super(message);
    this.name = 'LANFrameCodecError';
    this.code = code;
  }
}

export interface ExtractFramesResult {
  envelopes: SyncEnvelope[];
  remaining: Uint8Array;
}

/** 4-byte big-endian UInt32 length-prefixed JSON `SyncEnvelope` framing codec over TCP streams. */
export class LANFrameCodec {
  static readonly HEADER_BYTE_COUNT = 4;
  static readonly MAX_FRAME_SIZE = 100 * 1024 * 1024;

  static encode(envelope: SyncEnvelope, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): Uint8Array {
    return LANFrameCodec.encodePayload(utf8Encode(serializeSyncEnvelopeJSON(envelope)), maxFrameSize);
  }

  static encodePayload(payload: Uint8Array, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): Uint8Array {
    LANFrameCodec.assertLength(payload.length, maxFrameSize);
    const out = new Uint8Array(4 + payload.length);
    new DataView(out.buffer).setUint32(0, payload.length >>> 0, false);
    out.set(payload, 4);
    return out;
  }

  static decodeHeader(headerData: Uint8Array, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): number {
    if (headerData.length !== 4) {
      throw new LANFrameCodecError('incompleteHeader', `Expected 4 header bytes, got ${headerData.length}`);
    }
    const len = new DataView(headerData.buffer, headerData.byteOffset, 4).getUint32(0, false);
    LANFrameCodec.assertLength(len, maxFrameSize);
    return len;
  }

  static decodePayload(payloadData: Uint8Array, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): SyncEnvelope {
    LANFrameCodec.assertLength(payloadData.length, maxFrameSize);
    try { return deserializeSyncEnvelopeJSON(utf8Decode(payloadData)); }
    catch { throw new LANFrameCodecError('invalidPayload', 'Failed to decode SyncEnvelope JSON'); }
  }

  static decodeFrame(frameData: Uint8Array, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): SyncEnvelope {
    if (frameData.length < 4) {
      throw new LANFrameCodecError('incompleteHeader', `Expected at least 4 bytes, got ${frameData.length}`);
    }
    const len = LANFrameCodec.decodeHeader(frameData.subarray(0, 4), maxFrameSize);
    if (frameData.length - 4 < len) {
      throw new LANFrameCodecError('incompletePayload', `Expected ${len} payload bytes, got ${frameData.length - 4}`);
    }
    return LANFrameCodec.decodePayload(frameData.subarray(4, 4 + len), maxFrameSize);
  }

  static extractFrames(buffer: Uint8Array, maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE): ExtractFramesResult {
    const envelopes: SyncEnvelope[] = [];
    let offset = 0;
    while (buffer.length - offset >= 4) {
      const len = LANFrameCodec.decodeHeader(buffer.subarray(offset, offset + 4), maxFrameSize);
      if (buffer.length - offset < 4 + len) break;
      envelopes.push(LANFrameCodec.decodePayload(buffer.subarray(offset + 4, offset + 4 + len), maxFrameSize));
      offset += 4 + len;
    }
    return { envelopes, remaining: offset === 0 ? buffer : buffer.slice(offset) };
  }

  private static assertLength(len: number, maxFrameSize: number): void {
    if (len === 0) throw new LANFrameCodecError('emptyFrame', 'Frame payload cannot be empty');
    if (len > maxFrameSize || len > 0xffffffff) {
      throw new LANFrameCodecError('frameTooLarge', `Frame size (${len}) exceeds max (${maxFrameSize})`);
    }
  }
}
