package app.fawen.clipnest.model

import kotlinx.serialization.Serializable
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.Locale
import java.util.UUID

enum class SyncChannelKind { LAN, RELAY }

@Serializable
data class SyncSettings(
    val isLanEnabled: Boolean = true,
    val isRelayEnabled: Boolean = DEFAULT_RELAY_URL.isNotBlank(),
    val relayBaseUrl: String = DEFAULT_RELAY_URL,
    val autoCaptureOnForeground: Boolean = true,
    val autoCleanTrackingUrls: Boolean = true,
    val maxHistoryCount: Int = DEFAULT_MAX_HISTORY_COUNT
) {
    companion object {
        const val DEFAULT_RELAY_URL = ""
        const val RELAY_URL_PLACEHOLDER = "wss://your-relay.workers.dev"
        const val DEFAULT_MAX_HISTORY_COUNT = 500
        const val BONJOUR_SERVICE_TYPE = "_clipnest._tcp"
    }
}

@Serializable
data class SyncEnvelope(
    val version: Int = CURRENT_VERSION,
    val messageID: String = UUID.randomUUID().toString().uppercase(Locale.US),
    val roomID: String,
    val senderDeviceID: String,
    @Serializable(with = IsoInstantSerializer::class) val sentAt: Instant = Instant.now().truncatedTo(ChronoUnit.SECONDS),
    @Serializable(with = Base64ByteArraySerializer::class) val ciphertext: ByteArray,
    val isBackfill: Boolean? = null
) {
    val isLanPullRequest: Boolean get() = ciphertext.isEmpty()

    override fun equals(other: Any?) = this === other || (other is SyncEnvelope &&
        version == other.version && messageID.equals(other.messageID, true) && roomID == other.roomID &&
        senderDeviceID == other.senderDeviceID && sentAt == other.sentAt &&
        ciphertext.contentEquals(other.ciphertext) && (isBackfill == true) == (other.isBackfill == true))

    override fun hashCode(): Int {
        var r = version
        r = 31 * r + messageID.lowercase(Locale.US).hashCode()
        r = 31 * r + roomID.hashCode()
        r = 31 * r + senderDeviceID.hashCode()
        r = 31 * r + sentAt.hashCode()
        return 31 * r + ciphertext.contentHashCode()
    }

    companion object {
        const val CURRENT_VERSION = 1
        fun lanPullRequest(roomID: String, senderDeviceID: String) =
            SyncEnvelope(roomID = roomID, senderDeviceID = senderDeviceID, ciphertext = ByteArray(0))
    }
}

/** Lexicographically sortable HLC timestamp (`<13-digit-ms>-<4-hex-counter>-<deviceID>`). */
data class HLCTimestamp(val physicalMs: Long, val counter: Int, val deviceID: String) : Comparable<HLCTimestamp> {
    val rawValue: String
        get() = "${physicalMs.coerceAtLeast(0L).toString().padStart(13, '0')}-${(counter and 0xFFFF).toString(16).padStart(4, '0')}-$deviceID"

    override fun compareTo(other: HLCTimestamp) = when {
        physicalMs != other.physicalMs -> physicalMs.compareTo(other.physicalMs)
        counter != other.counter -> counter.compareTo(other.counter)
        else -> deviceID.compareTo(other.deviceID)
    }

    override fun toString() = rawValue

    companion object {
        fun parse(rawValue: String): HLCTimestamp? {
            val d1 = rawValue.indexOf('-')
            val d2 = if (d1 > 0) rawValue.indexOf('-', d1 + 1) else -1
            if (d2 <= d1 + 1 || d2 + 1 >= rawValue.length) return null
            val ms = rawValue.substring(0, d1).toLongOrNull()?.takeIf { it >= 0L } ?: return null
            val cnt = rawValue.substring(d1 + 1, d2).toIntOrNull(16)?.takeIf { it in 0..0xFFFF } ?: return null
            return HLCTimestamp(ms, cnt, rawValue.substring(d2 + 1))
        }
    }
}

class HybridLogicalClock(deviceID: String) {
    private val normalizedDeviceID = deviceID.ifBlank { "unknown" }
    private var lastPhysicalMs = 0L
    private var counter = 0

    fun tick(now: Instant = Instant.now()): String {
        val ms = now.toEpochMilli().coerceAtLeast(0L)
        if (ms > lastPhysicalMs) { lastPhysicalMs = ms; counter = 0 } else advance(lastPhysicalMs, counter)
        return HLCTimestamp(lastPhysicalMs, counter, normalizedDeviceID).rawValue
    }

    fun receive(remoteRaw: String, now: Instant = Instant.now()): String {
        val remote = HLCTimestamp.parse(remoteRaw) ?: return tick(now)
        val ms = now.toEpochMilli().coerceAtLeast(0L)
        val maxP = maxOf(ms, lastPhysicalMs, remote.physicalMs)
        when {
            maxP == lastPhysicalMs && maxP == remote.physicalMs -> advance(maxP, maxOf(counter, remote.counter))
            maxP == lastPhysicalMs -> advance(maxP, counter)
            maxP == remote.physicalMs -> advance(maxP, remote.counter)
            else -> { lastPhysicalMs = ms; counter = 0 }
        }
        return HLCTimestamp(lastPhysicalMs, counter, normalizedDeviceID).rawValue
    }

    private fun advance(basePhysical: Long, baseCounter: Int) {
        if (baseCounter < 0xFFFF) { lastPhysicalMs = basePhysical; counter = baseCounter + 1 }
        else { lastPhysicalMs = basePhysical + 1L; counter = 0 }
    }

    companion object {
        fun compare(lhs: String, rhs: String): Int {
            val a = HLCTimestamp.parse(lhs)
            val b = HLCTimestamp.parse(rhs)
            return if (a != null && b != null) a.compareTo(b) else lhs.compareTo(rhs)
        }
    }
}
