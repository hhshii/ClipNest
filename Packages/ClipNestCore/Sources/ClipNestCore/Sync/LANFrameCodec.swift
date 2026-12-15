import Foundation

public enum LANFrameCodecError: Error, Equatable, Sendable {
    case emptyFrame
    case frameTooLarge(size: Int, maxSize: Int)
    case incompleteHeader(actualBytes: Int)
    case incompletePayload(expectedBytes: Int, actualBytes: Int)
    case invalidPayload
}

/// Length-prefixed binary framing codec for `SyncEnvelope` over TCP streams.
/// Wire format: 4-byte big-endian UInt32 payload length followed by UTF-8 JSON `SyncEnvelope` bytes.
public enum LANFrameCodec {
    public static let headerByteCount: Int = 4
    /// 100 MiB maximum frame payload safety cap for local Wi-Fi images & videos.
    public static let maxFrameSize: Int = 100 * 1024 * 1024

    public static func encode(
        _ envelope: SyncEnvelope,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try encoder.encode(envelope)
        return try encodePayload(payload, maxFrameSize: maxFrameSize)
    }

    public static func encodePayload(
        _ payload: Data,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> Data {
        guard !payload.isEmpty else {
            throw LANFrameCodecError.emptyFrame
        }
        guard payload.count <= maxFrameSize, payload.count <= Int(UInt32.max) else {
            throw LANFrameCodecError.frameTooLarge(size: payload.count, maxSize: maxFrameSize)
        }

        let length = UInt32(payload.count)
        var framed = Data(capacity: headerByteCount + payload.count)
        framed.append(UInt8((length >> 24) & 0xFF))
        framed.append(UInt8((length >> 16) & 0xFF))
        framed.append(UInt8((length >> 8) & 0xFF))
        framed.append(UInt8(length & 0xFF))
        framed.append(payload)
        return framed
    }

    public static func decodeHeader(
        _ headerData: Data,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> Int {
        guard headerData.count == headerByteCount else {
            throw LANFrameCodecError.incompleteHeader(actualBytes: headerData.count)
        }

        let start = headerData.startIndex
        let b0 = UInt32(headerData[start])
        let b1 = UInt32(headerData[headerData.index(start, offsetBy: 1)])
        let b2 = UInt32(headerData[headerData.index(start, offsetBy: 2)])
        let b3 = UInt32(headerData[headerData.index(start, offsetBy: 3)])
        let bodyLength = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)

        guard bodyLength > 0 else {
            throw LANFrameCodecError.emptyFrame
        }
        guard bodyLength <= maxFrameSize else {
            throw LANFrameCodecError.frameTooLarge(size: bodyLength, maxSize: maxFrameSize)
        }
        return bodyLength
    }

    public static func decodePayload(
        _ payloadData: Data,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> SyncEnvelope {
        guard !payloadData.isEmpty else {
            throw LANFrameCodecError.emptyFrame
        }
        guard payloadData.count <= maxFrameSize else {
            throw LANFrameCodecError.frameTooLarge(size: payloadData.count, maxSize: maxFrameSize)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(SyncEnvelope.self, from: payloadData)
        } catch {
            throw LANFrameCodecError.invalidPayload
        }
    }

    public static func decodeFrame(
        _ frameData: Data,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> SyncEnvelope {
        guard frameData.count >= headerByteCount else {
            throw LANFrameCodecError.incompleteHeader(actualBytes: frameData.count)
        }

        let start = frameData.startIndex
        let headerEnd = frameData.index(start, offsetBy: headerByteCount)
        let payloadLength = try decodeHeader(frameData[start..<headerEnd], maxFrameSize: maxFrameSize)
        let availablePayloadBytes = frameData.count - headerByteCount
        guard availablePayloadBytes >= payloadLength else {
            throw LANFrameCodecError.incompletePayload(
                expectedBytes: payloadLength,
                actualBytes: availablePayloadBytes
            )
        }

        let payloadEnd = frameData.index(headerEnd, offsetBy: payloadLength)
        return try decodePayload(frameData[headerEnd..<payloadEnd], maxFrameSize: maxFrameSize)
    }

    /// Consumes as many complete frames as possible from a streaming byte buffer.
    public static func extractFrames(
        from buffer: inout Data,
        maxFrameSize: Int = LANFrameCodec.maxFrameSize
    ) throws -> [SyncEnvelope] {
        var envelopes: [SyncEnvelope] = []
        while buffer.count >= headerByteCount {
            let start = buffer.startIndex
            let headerEnd = buffer.index(start, offsetBy: headerByteCount)
            let payloadLength = try decodeHeader(buffer[start..<headerEnd], maxFrameSize: maxFrameSize)
            let totalFrameLength = headerByteCount + payloadLength
            guard buffer.count >= totalFrameLength else {
                break
            }
            let payloadEnd = buffer.index(headerEnd, offsetBy: payloadLength)
            let envelope = try decodePayload(buffer[headerEnd..<payloadEnd], maxFrameSize: maxFrameSize)
            envelopes.append(envelope)
            buffer.removeFirst(totalFrameLength)
        }
        return envelopes
    }
}
