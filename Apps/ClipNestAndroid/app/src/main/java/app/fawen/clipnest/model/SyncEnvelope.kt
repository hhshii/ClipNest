package app.fawen.clipnest.model

import kotlinx.serialization.Serializable
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.Locale
import java.util.UUID

@Serializable
data class SyncEnvelope(
    val version: Int = CURRENT_VERSION,
    val messageID: String = UUID.randomUUID().toString().uppercase(Locale.US),
    val roomID: String,
    val senderDeviceID: String,
    @Serializable(with = IsoInstantSerializer::class)
    val sentAt: Instant = Instant.now().truncatedTo(ChronoUnit.SECONDS),
    @Serializable(with = Base64ByteArraySerializer::class)
    val ciphertext: ByteArray,
    val isBackfill: Boolean? = null
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SyncEnvelope) return false
        return version == other.version &&
            messageID.equals(other.messageID, ignoreCase = true) &&
            roomID == other.roomID &&
            senderDeviceID == other.senderDeviceID &&
            sentAt == other.sentAt &&
            ciphertext.contentEquals(other.ciphertext) &&
            (isBackfill == true) == (other.isBackfill == true)
    }

    override fun hashCode(): Int {
        var result = version
        result = 31 * result + messageID.lowercase(Locale.US).hashCode()
        result = 31 * result + roomID.hashCode()
        result = 31 * result + senderDeviceID.hashCode()
        result = 31 * result + sentAt.hashCode()
        result = 31 * result + ciphertext.contentHashCode()
        return result
    }

    val isLanPullRequest: Boolean
        get() = ciphertext.isEmpty()

    companion object {
        const val CURRENT_VERSION = 1

        fun lanPullRequest(roomID: String, senderDeviceID: String): SyncEnvelope = SyncEnvelope(
            version = CURRENT_VERSION,
            roomID = roomID,
            senderDeviceID = senderDeviceID,
            ciphertext = ByteArray(0)
        )
    }
}
