import Foundation
import Testing
@testable import ClipNestCore

@Suite("LANFrameCodec Tests")
struct LANFrameCodecTests {
    private func makeSampleEnvelope(payloadBytes: Int = 64) -> SyncEnvelope {
        SyncEnvelope(
            version: SyncEnvelope.currentVersion,
            messageID: UUID(),
            roomID: "0123456789abcdef0123456789abcdef",
            senderDeviceID: "mac-studio-1",
            sentAt: Date(timeIntervalSince1970: 1_750_000_000),
            ciphertext: Data(repeating: 0xAB, count: payloadBytes)
        )
    }

    @Test("Encodes and decodes SyncEnvelope with 4-byte big-endian length prefix")
    func encodeDecodeRoundTrip() throws {
        let envelope = makeSampleEnvelope(payloadBytes: 128)
        let framed = try LANFrameCodec.encode(envelope)

        #expect(framed.count > LANFrameCodec.headerByteCount)
        let declaredLength = try LANFrameCodec.decodeHeader(framed.prefix(LANFrameCodec.headerByteCount))
        #expect(declaredLength == framed.count - LANFrameCodec.headerByteCount)

        let decoded = try LANFrameCodec.decodeFrame(framed)
        #expect(decoded == envelope)
    }

    @Test("Rejects frames exceeding 20 MiB safety cap on encode and decode")
    func rejectsOversizedFrames() throws {
        let overLimit = LANFrameCodec.maxFrameSize + 1
        var oversizedHeader = Data(count: 4)
        let length = UInt32(overLimit)
        oversizedHeader[0] = UInt8((length >> 24) & 0xFF)
        oversizedHeader[1] = UInt8((length >> 16) & 0xFF)
        oversizedHeader[2] = UInt8((length >> 8) & 0xFF)
        oversizedHeader[3] = UInt8(length & 0xFF)

        #expect(throws: LANFrameCodecError.frameTooLarge(size: overLimit, maxSize: LANFrameCodec.maxFrameSize)) {
            _ = try LANFrameCodec.decodeHeader(oversizedHeader)
        }

        // Verify encoding also enforces the cap (using a small cap to keep unit test memory light, plus exact 20 MiB + 1 check).
        let envelope = makeSampleEnvelope(payloadBytes: 256)
        #expect {
            _ = try LANFrameCodec.encode(envelope, maxFrameSize: 64)
        } throws: { error in
            guard case LANFrameCodecError.frameTooLarge(_, let maxSize) = error else {
                return false
            }
            return maxSize == 64
        }

        let oversizedPayload = Data(count: overLimit)
        #expect(throws: LANFrameCodecError.frameTooLarge(size: overLimit, maxSize: LANFrameCodec.maxFrameSize)) {
            _ = try LANFrameCodec.encodePayload(oversizedPayload)
        }
    }

    @Test("Rejects empty, incomplete, and corrupted frames cleanly")
    func rejectsMalformedFrames() throws {
        #expect(throws: LANFrameCodecError.emptyFrame) {
            _ = try LANFrameCodec.decodeHeader(Data([0, 0, 0, 0]))
        }

        #expect(throws: LANFrameCodecError.incompleteHeader(actualBytes: 2)) {
            _ = try LANFrameCodec.decodeHeader(Data([0, 1]))
        }

        #expect(throws: LANFrameCodecError.emptyFrame) {
            _ = try LANFrameCodec.encodePayload(Data())
        }

        let valid = try LANFrameCodec.encode(makeSampleEnvelope())
        let truncated = valid.prefix(valid.count - 5)
        #expect {
            _ = try LANFrameCodec.decodeFrame(Data(truncated))
        } throws: { error in
            guard case LANFrameCodecError.incompletePayload = error else {
                return false
            }
            return true
        }

        let garbageFrame = try LANFrameCodec.encodePayload(Data("not-json".utf8))
        #expect(throws: LANFrameCodecError.invalidPayload) {
            _ = try LANFrameCodec.decodeFrame(garbageFrame)
        }
    }

    @Test("Extracts multiple concatenated and chunked frames from a streaming buffer")
    func extractsChunkedFrames() throws {
        let first = makeSampleEnvelope(payloadBytes: 32)
        let second = makeSampleEnvelope(payloadBytes: 48)
        let combined = try LANFrameCodec.encode(first) + LANFrameCodec.encode(second)

        let splitIndex = combined.count / 2
        var buffer = Data(combined.prefix(splitIndex))

        let batch1 = try LANFrameCodec.extractFrames(from: &buffer)
        #expect(batch1.count <= 1)

        buffer.append(combined.dropFirst(splitIndex))
        let batch2 = try LANFrameCodec.extractFrames(from: &buffer)

        let all = batch1 + batch2
        #expect(all == [first, second])
        #expect(buffer.isEmpty)
    }
}
