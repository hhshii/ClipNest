@file:OptIn(ExperimentalSerializationApi::class)

package app.fawen.clipnest.model

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import java.security.MessageDigest
import java.time.Instant
import java.time.OffsetDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Base64
import java.util.Locale
import java.util.UUID

object ClipNestJson {
    val json: Json = Json {
        encodeDefaults = true
        explicitNulls = false
        ignoreUnknownKeys = true
    }
}

object Base64ByteArraySerializer : KSerializer<ByteArray> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("Base64ByteArray", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: ByteArray) {
        encoder.encodeString(Base64.getEncoder().encodeToString(value))
    }

    override fun deserialize(decoder: Decoder): ByteArray {
        val raw = decoder.decodeString().trim()
        return Base64.getDecoder().decode(raw)
    }
}

object IsoInstantSerializer : KSerializer<Instant> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("IsoInstant", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: Instant) {
        encoder.encodeString(DateTimeFormatter.ISO_INSTANT.format(value.truncatedTo(ChronoUnit.SECONDS)))
    }

    override fun deserialize(decoder: Decoder): Instant {
        val raw = decoder.decodeString().trim()
        return try {
            Instant.parse(raw)
        } catch (_: Exception) {
            OffsetDateTime.parse(raw).toInstant()
        }
    }
}

@Serializable
enum class ClipContentKind(val rawValue: String) {
    @SerialName("text")
    TEXT("text"),

    @SerialName("url")
    URL("url"),

    @SerialName("image")
    IMAGE("image"),

    @SerialName("video")
    VIDEO("video"),

    @SerialName("color")
    COLOR("color"),

    @SerialName("file")
    FILE("file");
}

@Serializable
data class ClipItem(
    val id: String = UUID.randomUUID().toString().uppercase(Locale.US),
    val kind: ClipContentKind,
    val text: String? = null,
    @Serializable(with = Base64ByteArraySerializer::class)
    val payloadData: ByteArray? = null,
    @Serializable(with = Base64ByteArraySerializer::class)
    val thumbnailData: ByteArray? = null,
    val mediaFileName: String? = null,
    val mediaMimeType: String? = null,
    val mediaByteSize: Int? = payloadData?.size,
    val remoteBlobID: String? = null,
    val localMediaFileName: String? = null,
    val contentHash: String = computeHash(kind, text, payloadData),
    val originDeviceID: String,
    val originDeviceName: String,
    val isPinned: Boolean = false,
    val tags: List<String> = emptyList(),
    @Serializable(with = IsoInstantSerializer::class)
    val createdAt: Instant = Instant.now().truncatedTo(ChronoUnit.SECONDS),
    @Serializable(with = IsoInstantSerializer::class)
    val updatedAt: Instant = createdAt,
    @Serializable(with = IsoInstantSerializer::class)
    val expiresAt: Instant? = null,
    @Serializable(with = IsoInstantSerializer::class)
    val deletedAt: Instant? = null,
    val hlcTimestamp: String? = null
) {
    val isDeleted: Boolean
        get() = deletedAt != null

    val hasBinaryMedia: Boolean
        get() = kind == ClipContentKind.IMAGE || kind == ClipContentKind.VIDEO || kind == ClipContentKind.FILE

    fun canUseContent(now: Instant = Instant.now()): Boolean {
        if (expiresAt != null && !expiresAt.isAfter(now)) return false
        return text == null || !isExcludedSecretText(text)
    }

    fun matchesMediaHash(data: ByteArray): Boolean {
        if (computeHash(kind, text, data).equals(contentHash, ignoreCase = true)) {
            return true
        }
        return kind == ClipContentKind.IMAGE &&
            text != null &&
            computeHash(kind, null, data).equals(contentHash, ignoreCase = true)
    }

    val formattedMediaSize: String?
        get() {
            val bytes = mediaByteSize ?: payloadData?.size ?: return null
            if (bytes <= 0) return null
            return when {
                bytes >= 1_000_000 -> String.format(Locale.US, "%.1f MB", bytes / 1_000_000.0)
                bytes >= 1_000 -> String.format(Locale.US, "%.0f KB", bytes / 1_000.0)
                else -> "$bytes B"
            }
        }

    val displayPreview: String
        get() {
            val trimmed = text?.trim()
            if (!trimmed.isNullOrEmpty()) return trimmed
            return when (kind) {
                ClipContentKind.IMAGE -> formattedMediaSize?.let { "[图片 · $it]" } ?: "[图片]"
                ClipContentKind.VIDEO -> {
                    val name = mediaFileName ?: "视频"
                    formattedMediaSize?.let { "[$name · $it]" } ?: "[$name]"
                }
                ClipContentKind.FILE -> mediaFileName ?: "[文件]"
                ClipContentKind.COLOR -> "[颜色]"
                ClipContentKind.URL -> "[链接]"
                ClipContentKind.TEXT -> "[空文本]"
            }
        }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ClipItem) return false
        return id.equals(other.id, ignoreCase = true) &&
            kind == other.kind &&
            text == other.text &&
            payloadData.contentEquals(other.payloadData) &&
            thumbnailData.contentEquals(other.thumbnailData) &&
            mediaFileName == other.mediaFileName &&
            mediaMimeType == other.mediaMimeType &&
            mediaByteSize == other.mediaByteSize &&
            remoteBlobID == other.remoteBlobID &&
            localMediaFileName == other.localMediaFileName &&
            contentHash == other.contentHash &&
            originDeviceID == other.originDeviceID &&
            originDeviceName == other.originDeviceName &&
            isPinned == other.isPinned &&
            tags == other.tags &&
            createdAt == other.createdAt &&
            updatedAt == other.updatedAt &&
            expiresAt == other.expiresAt &&
            deletedAt == other.deletedAt &&
            hlcTimestamp == other.hlcTimestamp
    }

    override fun hashCode(): Int {
        var result = id.lowercase(Locale.US).hashCode()
        result = 31 * result + kind.hashCode()
        result = 31 * result + (text?.hashCode() ?: 0)
        result = 31 * result + (payloadData?.contentHashCode() ?: 0)
        result = 31 * result + (thumbnailData?.contentHashCode() ?: 0)
        result = 31 * result + contentHash.hashCode()
        result = 31 * result + isPinned.hashCode()
        result = 31 * result + updatedAt.hashCode()
        result = 31 * result + (deletedAt?.hashCode() ?: 0)
        result = 31 * result + (hlcTimestamp?.hashCode() ?: 0)
        return result
    }

    companion object {
        const val SYNC_KEY_PREFIX = "clipnest-key:"
        const val PAIRING_URI_PREFIX = "clipnest-pair://"
        const val KDF2_SALT_PREFIX = "clipnest-kdf2:"

        private val EXCLUDED_SECRET_PREFIXES = listOf(
            SYNC_KEY_PREFIX,
            PAIRING_URI_PREFIX,
            KDF2_SALT_PREFIX
        )

        fun isExcludedSecretText(text: String): Boolean {
            val trimmed = text.trim()
            return EXCLUDED_SECRET_PREFIXES.any { prefix ->
                trimmed.length >= prefix.length &&
                    trimmed.substring(0, prefix.length).lowercase(Locale.US) == prefix
            }
        }

        fun computeHash(
            kind: ClipContentKind,
            text: String?,
            payloadData: ByteArray?
        ): String {
            val digest = MessageDigest.getInstance("SHA-256")
            digest.update(kind.rawValue.toByteArray(Charsets.UTF_8))
            if (text != null) {
                digest.update(text.toByteArray(Charsets.UTF_8))
            }
            if (payloadData != null) {
                digest.update(payloadData)
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }
    }
}
