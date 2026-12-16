import { concatBytes, utf8Decode, utf8Encode } from './Encoding';
import { deserializeSyncEnvelopeJSON, serializeSyncEnvelopeJSON, SyncEnvelope } from './SyncEnvelope';

export type LANFrameCodecErrorCode =
  | 'emptyFrame'
  | 'frameTooLarge'
  | 'incompleteHeader'
  | 'incompletePayload'
  | 'invalidPayload';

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

/**
 * Length-prefixed binary framing codec for `SyncEnvelope` over TCP streams.
 * Wire format: 4-byte big-endian UInt32 payload length followed by UTF-8 JSON `SyncEnvelope` bytes.
 * Matches Swift `LANFrameCodec.swift` 100%.
 */
export class LANFrameCodec {
  static readonly HEADER_BYTE_COUNT: number = 4;
  /** 100 MiB safety cap for local Wi-Fi images & videos. */
  static readonly MAX_FRAME_SIZE: number = 100 * 1024 * 1024;

  static encode(
    envelope: SyncEnvelope,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): Uint8Array {
    const payload = utf8Encode(serializeSyncEnvelopeJSON(envelope));
    return LANFrameCodec.encodePayload(payload, maxFrameSize);
  }

  static encodePayload(
    payload: Uint8Array,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): Uint8Array {
    if (payload.length === 0) {
      throw new LANFrameCodecError('emptyFrame', 'Frame payload cannot be empty');
    }
    if (payload.length > maxFrameSize || payload.length > 0xffffffff) {
      throw new LANFrameCodecError(
        'frameTooLarge',
        `Frame payload (${payload.length} bytes) exceeds max size (${maxFrameSize} bytes)`
      );
    }

    const header = new Uint8Array(LANFrameCodec.HEADER_BYTE_COUNT);
    const len = payload.length >>> 0;
    header[0] = (len >>> 24) & 0xff;
    header[1] = (len >>> 16) & 0xff;
    header[2] = (len >>> 8) & 0xff;
    header[3] = len & 0xff;
    return concatBytes([header, payload]);
  }

  static decodeHeader(
    headerData: Uint8Array,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): number {
    if (headerData.length !== LANFrameCodec.HEADER_BYTE_COUNT) {
      throw new LANFrameCodecError(
        'incompleteHeader',
        `Expected ${LANFrameCodec.HEADER_BYTE_COUNT} header bytes, got ${headerData.length}`
      );
    }
    const bodyLength =
      (((headerData[0] << 24) >>> 0) |
        (headerData[1] << 16) |
        (headerData[2] << 8) |
        headerData[3]) >>>
      0;

    if (bodyLength === 0) {
      throw new LANFrameCodecError('emptyFrame', 'Frame body length cannot be zero');
    }
    if (bodyLength > maxFrameSize) {
      throw new LANFrameCodecError(
        'frameTooLarge',
        `Frame body length (${bodyLength}) exceeds max size (${maxFrameSize})`
      );
    }
    return bodyLength;
  }

  static decodePayload(
    payloadData: Uint8Array,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): SyncEnvelope {
    if (payloadData.length === 0) {
      throw new LANFrameCodecError('emptyFrame', 'Frame payload cannot be empty');
    }
    if (payloadData.length > maxFrameSize) {
      throw new LANFrameCodecError(
        'frameTooLarge',
        `Frame payload (${payloadData.length}) exceeds max size (${maxFrameSize})`
      );
    }
    try {
      const json = utf8Decode(payloadData);
      return deserializeSyncEnvelopeJSON(json);
    } catch {
      throw new LANFrameCodecError('invalidPayload', 'Failed to decode SyncEnvelope JSON');
    }
  }

  static decodeFrame(
    frameData: Uint8Array,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): SyncEnvelope {
    if (frameData.length < LANFrameCodec.HEADER_BYTE_COUNT) {
      throw new LANFrameCodecError(
        'incompleteHeader',
        `Expected at least ${LANFrameCodec.HEADER_BYTE_COUNT} bytes, got ${frameData.length}`
      );
    }
    const header = frameData.subarray(0, LANFrameCodec.HEADER_BYTE_COUNT);
    const payloadLength = LANFrameCodec.decodeHeader(header, maxFrameSize);
    const available = frameData.length - LANFrameCodec.HEADER_BYTE_COUNT;
    if (available < payloadLength) {
      throw new LANFrameCodecError(
        'incompletePayload',
        `Expected ${payloadLength} payload bytes, got ${available}`
      );
    }
    const payload = frameData.subarray(
      LANFrameCodec.HEADER_BYTE_COUNT,
      LANFrameCodec.HEADER_BYTE_COUNT + payloadLength
    );
    return LANFrameCodec.decodePayload(payload, maxFrameSize);
  }

  /**
   * Consumes as many complete frames as possible from a streaming byte buffer.
   */
  static extractFrames(
    buffer: Uint8Array,
    maxFrameSize: number = LANFrameCodec.MAX_FRAME_SIZE
  ): ExtractFramesResult {
    const envelopes: SyncEnvelope[] = [];
    let offset = 0;

    while (buffer.length - offset >= LANFrameCodec.HEADER_BYTE_COUNT) {
      const header = buffer.subarray(offset, offset + LANFrameCodec.HEADER_BYTE_COUNT);
      const payloadLength = LANFrameCodec.decodeHeader(header, maxFrameSize);
      const totalFrameLength = LANFrameCodec.HEADER_BYTE_COUNT + payloadLength;
      if (buffer.length - offset < totalFrameLength) {
        break;
      }
      const payload = buffer.subarray(
        offset + LANFrameCodec.HEADER_BYTE_COUNT,
        offset + totalFrameLength
      );
      envelopes.push(LANFrameCodec.decodePayload(payload, maxFrameSize));
      offset += totalFrameLength;
    }

    return {
      envelopes,
      remaining: offset === 0 ? buffer : buffer.slice(offset),
    };
  }
}
