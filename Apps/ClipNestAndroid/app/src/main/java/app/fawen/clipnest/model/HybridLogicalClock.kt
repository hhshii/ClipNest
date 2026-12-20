package app.fawen.clipnest.model

import java.time.Instant

/**
 * Lexicographically sortable Hybrid Logical Clock (HLC) timestamp matching
 * Swift `ClipNestCore.HLCTimestamp`: `<13-digit-ms>-<4-hex-counter>-<deviceID>`.
 */
data class HLCTimestamp(
    val physicalMs: Long,
    val counter: Int,
    val deviceID: String
) : Comparable<HLCTimestamp> {

    val rawValue: String
        get() {
            val ms = physicalMs.coerceAtLeast(0L).toString().padStart(13, '0')
            val cnt = (counter and 0xFFFF).toString(16).padStart(4, '0')
            return "$ms-$cnt-$deviceID"
        }

    override fun compareTo(other: HLCTimestamp): Int {
        if (physicalMs != other.physicalMs) return physicalMs.compareTo(other.physicalMs)
        if (counter != other.counter) return counter.compareTo(other.counter)
        return deviceID.compareTo(other.deviceID)
    }

    override fun toString(): String = rawValue

    companion object {
        fun parse(rawValue: String): HLCTimestamp? {
            val firstDash = rawValue.indexOf('-')
            if (firstDash <= 0 || firstDash + 1 >= rawValue.length) return null
            val secondDash = rawValue.indexOf('-', startIndex = firstDash + 1)
            if (secondDash <= firstDash + 1 || secondDash + 1 >= rawValue.length) return null

            val msPart = rawValue.substring(0, firstDash)
            val counterPart = rawValue.substring(firstDash + 1, secondDash)
            val devicePart = rawValue.substring(secondDash + 1)
            if (devicePart.isEmpty()) return null

            val physicalMs = msPart.toLongOrNull() ?: return null
            if (physicalMs < 0L) return null
            val counter = counterPart.toIntOrNull(16) ?: return null
            if (counter < 0 || counter > 0xFFFF) return null

            return HLCTimestamp(physicalMs, counter, devicePart)
        }
    }
}

class HybridLogicalClock(deviceID: String) {
    private val normalizedDeviceID: String = deviceID.ifBlank { "unknown" }
    private var lastPhysicalMs: Long = 0L
    private var counter: Int = 0

    fun tick(now: Instant = Instant.now()): String {
        val physicalMs = now.toEpochMilli().coerceAtLeast(0L)
        if (physicalMs > lastPhysicalMs) {
            lastPhysicalMs = physicalMs
            counter = 0
        } else if (counter < MAX_COUNTER) {
            counter += 1
        } else {
            lastPhysicalMs += 1L
            counter = 0
        }
        return HLCTimestamp(lastPhysicalMs, counter, normalizedDeviceID).rawValue
    }

    fun receive(remoteRaw: String, now: Instant = Instant.now()): String {
        val remote = HLCTimestamp.parse(remoteRaw) ?: return tick(now)
        val physicalMs = now.toEpochMilli().coerceAtLeast(0L)
        val maxPhysical = maxOf(physicalMs, maxOf(lastPhysicalMs, remote.physicalMs))

        when {
            maxPhysical == lastPhysicalMs && maxPhysical == remote.physicalMs -> {
                val nextBase = maxOf(counter, remote.counter)
                if (nextBase < MAX_COUNTER) {
                    counter = nextBase + 1
                } else {
                    lastPhysicalMs = maxPhysical + 1L
                    counter = 0
                }
            }
            maxPhysical == lastPhysicalMs -> {
                if (counter < MAX_COUNTER) {
                    counter += 1
                } else {
                    lastPhysicalMs = maxPhysical + 1L
                    counter = 0
                }
            }
            maxPhysical == remote.physicalMs -> {
                lastPhysicalMs = maxPhysical
                if (remote.counter < MAX_COUNTER) {
                    counter = remote.counter + 1
                } else {
                    lastPhysicalMs = maxPhysical + 1L
                    counter = 0
                }
            }
            else -> {
                lastPhysicalMs = physicalMs
                counter = 0
            }
        }
        return HLCTimestamp(lastPhysicalMs, counter, normalizedDeviceID).rawValue
    }

    companion object {
        private const val MAX_COUNTER = 0xFFFF

        fun compare(lhs: String, rhs: String): Int {
            val a = HLCTimestamp.parse(lhs)
            val b = HLCTimestamp.parse(rhs)
            if (a != null && b != null) {
                return a.compareTo(b)
            }
            return lhs.compareTo(rhs)
        }
    }
}
