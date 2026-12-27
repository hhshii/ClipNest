import Foundation

public enum LANFrameCodecError: Error, Equatable, Sendable {
    case emptyFrame, frameTooLarge(size: Int, maxSize: Int), incompleteHeader(actualBytes: Int)
    case incompletePayload(expectedBytes: Int, actualBytes: Int), invalidPayload
}

public enum LANFrameCodec {
    public static let headerByteCount = 4
    public static let maxFrameSize = 100 * 1024 * 1024

    public static func encode(_ envelope: SyncEnvelope, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> Data {
        try encodePayload(try SyncJSON.encoder.encode(envelope), maxFrameSize: maxFrameSize)
    }

    public static func encodePayload(_ payload: Data, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> Data {
        guard !payload.isEmpty else { throw LANFrameCodecError.emptyFrame }
        guard payload.count <= maxFrameSize, payload.count <= Int(UInt32.max) else {
            throw LANFrameCodecError.frameTooLarge(size: payload.count, maxSize: maxFrameSize)
        }
        var lenBE = UInt32(payload.count).bigEndian
        var framed = Data(capacity: headerByteCount + payload.count)
        withUnsafeBytes(of: &lenBE) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }

    public static func decodeHeader(_ headerData: Data, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> Int {
        guard headerData.count == headerByteCount else { throw LANFrameCodecError.incompleteHeader(actualBytes: headerData.count) }
        let s = headerData.startIndex
        let len = Int((UInt32(headerData[s]) << 24) | (UInt32(headerData[headerData.index(s, offsetBy: 1)]) << 16)
            | (UInt32(headerData[headerData.index(s, offsetBy: 2)]) << 8) | UInt32(headerData[headerData.index(s, offsetBy: 3)]))
        guard len > 0 else { throw LANFrameCodecError.emptyFrame }
        guard len <= maxFrameSize else { throw LANFrameCodecError.frameTooLarge(size: len, maxSize: maxFrameSize) }
        return len
    }

    public static func decodePayload(_ payloadData: Data, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> SyncEnvelope {
        guard !payloadData.isEmpty else { throw LANFrameCodecError.emptyFrame }
        guard payloadData.count <= maxFrameSize else { throw LANFrameCodecError.frameTooLarge(size: payloadData.count, maxSize: maxFrameSize) }
        do { return try SyncJSON.decoder.decode(SyncEnvelope.self, from: payloadData) }
        catch { throw LANFrameCodecError.invalidPayload }
    }

    public static func decodeFrame(_ frameData: Data, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> SyncEnvelope {
        guard frameData.count >= headerByteCount else { throw LANFrameCodecError.incompleteHeader(actualBytes: frameData.count) }
        let s = frameData.startIndex, hEnd = frameData.index(s, offsetBy: headerByteCount)
        let len = try decodeHeader(frameData[s..<hEnd], maxFrameSize: maxFrameSize)
        let avail = frameData.count - headerByteCount
        guard avail >= len else { throw LANFrameCodecError.incompletePayload(expectedBytes: len, actualBytes: avail) }
        return try decodePayload(frameData[hEnd..<frameData.index(hEnd, offsetBy: len)], maxFrameSize: maxFrameSize)
    }

    public static func extractFrames(from buffer: inout Data, maxFrameSize: Int = LANFrameCodec.maxFrameSize) throws -> [SyncEnvelope] {
        var envelopes: [SyncEnvelope] = []
        while buffer.count >= headerByteCount {
            let s = buffer.startIndex, hEnd = buffer.index(s, offsetBy: headerByteCount)
            let len = try decodeHeader(buffer[s..<hEnd], maxFrameSize: maxFrameSize)
            let total = headerByteCount + len
            guard buffer.count >= total else { break }
            envelopes.append(try decodePayload(buffer[hEnd..<buffer.index(hEnd, offsetBy: len)], maxFrameSize: maxFrameSize))
            buffer.removeFirst(total)
        }
        return envelopes
    }
}
