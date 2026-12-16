package app.fawen.clipnest.sync

import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.serialization.encodeToString
import java.io.ByteArrayOutputStream

sealed class LanFrameCodecException(message: String) : Exception(message) {
    class EmptyFrame : LanFrameCodecException("LAN frame payload is empty")
    class FrameTooLarge(val size: Int, val maxSize: Int) :
        LanFrameCodecException("LAN frame size $size exceeds limit $maxSize")
    class IncompleteHeader(val actualBytes: Int) :
        LanFrameCodecException("Incomplete LAN frame header: $actualBytes bytes")
    class IncompletePayload(val expectedBytes: Int, val actualBytes: Int) :
        LanFrameCodecException("Incomplete LAN frame payload: expected $expectedBytes, got $actualBytes")
    class InvalidPayload(cause: Throwable? = null) :
        LanFrameCodecException("Invalid SyncEnvelope payload in LAN frame")
}

/**
 * 4-byte big-endian length-prefixed framing codec matching Swift `LANFrameCodec.swift`.
 */
object LanFrameCodec {
    const val HEADER_BYTE_COUNT = 4
    const val MAX_FRAME_SIZE = 100 * 1024 * 1024 // 100 MiB matching Swift LANFrameCodec

    fun encode(envelope: SyncEnvelope, maxFrameSize: Int = MAX_FRAME_SIZE): ByteArray {
        val payload = ClipNestJson.json.encodeToString(envelope).toByteArray(Charsets.UTF_8)
        return encodePayload(payload, maxFrameSize)
    }

    fun encodePayload(payload: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): ByteArray {
        if (payload.isEmpty()) throw LanFrameCodecException.EmptyFrame()
        if (payload.size > maxFrameSize) throw LanFrameCodecException.FrameTooLarge(payload.size, maxFrameSize)

        val len = payload.size
        val framed = ByteArray(HEADER_BYTE_COUNT + len)
        framed[0] = ((len ushr 24) and 0xFF).toByte()
        framed[1] = ((len ushr 16) and 0xFF).toByte()
        framed[2] = ((len ushr 8) and 0xFF).toByte()
        framed[3] = (len and 0xFF).toByte()
        System.arraycopy(payload, 0, framed, HEADER_BYTE_COUNT, len)
        return framed
    }

    fun decodeHeader(header: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): Int {
        if (header.size != HEADER_BYTE_COUNT) {
            throw LanFrameCodecException.IncompleteHeader(header.size)
        }
        val b0 = header[0].toInt() and 0xFF
        val b1 = header[1].toInt() and 0xFF
        val b2 = header[2].toInt() and 0xFF
        val b3 = header[3].toInt() and 0xFF
        val length = (b0 shl 24) or (b1 shl 16) or (b2 shl 8) or b3
        if (length <= 0) throw LanFrameCodecException.EmptyFrame()
        if (length > maxFrameSize) throw LanFrameCodecException.FrameTooLarge(length, maxFrameSize)
        return length
    }

    fun decodePayload(payload: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): SyncEnvelope {
        if (payload.isEmpty()) throw LanFrameCodecException.EmptyFrame()
        if (payload.size > maxFrameSize) throw LanFrameCodecException.FrameTooLarge(payload.size, maxFrameSize)
        return try {
            ClipNestJson.json.decodeFromString(
                SyncEnvelope.serializer(),
                payload.toString(Charsets.UTF_8)
            )
        } catch (e: Exception) {
            throw LanFrameCodecException.InvalidPayload(e)
        }
    }

    fun decodeFrame(frame: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): SyncEnvelope {
        if (frame.size < HEADER_BYTE_COUNT) {
            throw LanFrameCodecException.IncompleteHeader(frame.size)
        }
        val payloadLen = decodeHeader(frame.copyOfRange(0, HEADER_BYTE_COUNT), maxFrameSize)
        val available = frame.size - HEADER_BYTE_COUNT
        if (available < payloadLen) {
            throw LanFrameCodecException.IncompletePayload(payloadLen, available)
        }
        return decodePayload(frame.copyOfRange(HEADER_BYTE_COUNT, HEADER_BYTE_COUNT + payloadLen), maxFrameSize)
    }

    fun extractFrames(
        buffer: ByteArrayOutputStream,
        maxFrameSize: Int = MAX_FRAME_SIZE
    ): List<SyncEnvelope> {
        val raw = buffer.toByteArray()
        val envelopes = mutableListOf<SyncEnvelope>()
        var offset = 0
        while (raw.size - offset >= HEADER_BYTE_COUNT) {
            val payloadLen = decodeHeader(raw.copyOfRange(offset, offset + HEADER_BYTE_COUNT), maxFrameSize)
            val totalLen = HEADER_BYTE_COUNT + payloadLen
            if (raw.size - offset < totalLen) break
            val payload = raw.copyOfRange(offset + HEADER_BYTE_COUNT, offset + totalLen)
            envelopes.add(decodePayload(payload, maxFrameSize))
            offset += totalLen
        }
        if (offset > 0) {
            buffer.reset()
            if (offset < raw.size) {
                buffer.write(raw, offset, raw.size - offset)
            }
        }
        return envelopes
    }
}
