@file:OptIn(ExperimentalSerializationApi::class)

package app.fawen.clipnest.model

import app.fawen.clipnest.crypto.E2EECrypto.Companion.toHexLower
import kotlinx.serialization.*
import kotlinx.serialization.descriptors.*
import kotlinx.serialization.encoding.*
import kotlinx.serialization.json.Json
import java.security.MessageDigest
import java.time.*
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.*

object ClipNestJson {
    val json: Json = Json { encodeDefaults = true; explicitNulls = false; ignoreUnknownKeys = true }
}

object Base64ByteArraySerializer : KSerializer<ByteArray> {
    override val descriptor = PrimitiveSerialDescriptor("Base64ByteArray", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: ByteArray) = encoder.encodeString(Base64.getEncoder().encodeToString(value))
    override fun deserialize(decoder: Decoder): ByteArray = Base64.getDecoder().decode(decoder.decodeString().trim())
}

object IsoInstantSerializer : KSerializer<Instant> {
    override val descriptor = PrimitiveSerialDescriptor("IsoInstant", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: Instant) =
        encoder.encodeString(DateTimeFormatter.ISO_INSTANT.format(value.truncatedTo(ChronoUnit.SECONDS)))
    override fun deserialize(decoder: Decoder): Instant =
        decoder.decodeString().trim().let { raw -> runCatching { Instant.parse(raw) }.getOrElse { OffsetDateTime.parse(raw).toInstant() } }
}

@Serializable
enum class ClipContentKind(val rawValue: String) {
    @SerialName("text") TEXT("text"),
    @SerialName("url") URL("url"),
    @SerialName("image") IMAGE("image"),
    @SerialName("video") VIDEO("video"),
    @SerialName("color") COLOR("color"),
    @SerialName("file") FILE("file")
}

@Serializable
data class ClipItem(
    val id: String = UUID.randomUUID().toString().uppercase(Locale.US),
    val kind: ClipContentKind,
    val text: String? = null,
    @Serializable(with = Base64ByteArraySerializer::class) val payloadData: ByteArray? = null,
    @Serializable(with = Base64ByteArraySerializer::class) val thumbnailData: ByteArray? = null,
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
    @Serializable(with = IsoInstantSerializer::class) val createdAt: Instant = Instant.now().truncatedTo(ChronoUnit.SECONDS),
    @Serializable(with = IsoInstantSerializer::class) val updatedAt: Instant = createdAt,
    @Serializable(with = IsoInstantSerializer::class) val expiresAt: Instant? = null,
    @Serializable(with = IsoInstantSerializer::class) val deletedAt: Instant? = null,
    val hlcTimestamp: String? = null
) {
    val isDeleted: Boolean get() = deletedAt != null
    val hasBinaryMedia: Boolean get() = kind == ClipContentKind.IMAGE || kind == ClipContentKind.VIDEO || kind == ClipContentKind.FILE

    fun canUseContent(now: Instant = Instant.now()) =
        (expiresAt == null || expiresAt.isAfter(now)) && (text == null || !isExcludedSecretText(text))

    fun matchesSearch(query: String) = query.isEmpty() ||
        text?.contains(query, true) == true || mediaFileName?.contains(query, true) == true ||
        originDeviceName.contains(query, true) || tags.any { it.contains(query, true) }

    fun matchesMediaHash(data: ByteArray) =
        computeHash(kind, text, data).equals(contentHash, true) ||
            (kind == ClipContentKind.IMAGE && text != null && computeHash(kind, null, data).equals(contentHash, true))

    internal fun asTombstone(now: Instant, updatedAt: Instant, hlcTimestamp: String) = copy(
        text = null, payloadData = null, thumbnailData = null, localMediaFileName = null, remoteBlobID = null,
        isPinned = false, tags = emptyList(), expiresAt = null, deletedAt = now, updatedAt = updatedAt, hlcTimestamp = hlcTimestamp
    )

    val formattedMediaSize: String?
        get() = (mediaByteSize ?: payloadData?.size)?.takeIf { it > 0 }?.let { b ->
            when {
                b >= 1_000_000 -> String.format(Locale.US, "%.1f MB", b / 1_000_000.0)
                b >= 1_000 -> String.format(Locale.US, "%.0f KB", b / 1_000.0)
                else -> "$b B"
            }
        }

    val displayPreview: String
        get() = text?.trim()?.takeIf { it.isNotEmpty() } ?: when (kind) {
            ClipContentKind.IMAGE -> formattedMediaSize?.let { "[图片 · $it]" } ?: "[图片]"
            ClipContentKind.VIDEO -> (mediaFileName ?: "视频").let { n -> formattedMediaSize?.let { "[$n · $it]" } ?: "[$n]" }
            ClipContentKind.FILE -> mediaFileName ?: "[文件]"
            ClipContentKind.COLOR -> "[颜色]"
            ClipContentKind.URL -> "[链接]"
            ClipContentKind.TEXT -> "[空文本]"
        }

    override fun equals(other: Any?) = this === other || (other is ClipItem &&
        id.equals(other.id, true) && kind == other.kind && text == other.text &&
        payloadData.contentEquals(other.payloadData) && thumbnailData.contentEquals(other.thumbnailData) &&
        mediaFileName == other.mediaFileName && mediaMimeType == other.mediaMimeType && mediaByteSize == other.mediaByteSize &&
        remoteBlobID == other.remoteBlobID && localMediaFileName == other.localMediaFileName && contentHash == other.contentHash &&
        originDeviceID == other.originDeviceID && originDeviceName == other.originDeviceName && isPinned == other.isPinned &&
        tags == other.tags && createdAt == other.createdAt && updatedAt == other.updatedAt &&
        expiresAt == other.expiresAt && deletedAt == other.deletedAt && hlcTimestamp == other.hlcTimestamp)

    override fun hashCode(): Int {
        var r = id.lowercase(Locale.US).hashCode()
        r = 31 * r + kind.hashCode(); r = 31 * r + (text?.hashCode() ?: 0)
        r = 31 * r + (payloadData?.contentHashCode() ?: 0); r = 31 * r + (thumbnailData?.contentHashCode() ?: 0)
        r = 31 * r + contentHash.hashCode(); r = 31 * r + isPinned.hashCode()
        r = 31 * r + updatedAt.hashCode(); r = 31 * r + (deletedAt?.hashCode() ?: 0)
        return 31 * r + (hlcTimestamp?.hashCode() ?: 0)
    }

    companion object {
        const val SYNC_KEY_PREFIX = "clipnest-key:"
        const val PAIRING_URI_PREFIX = "clipnest-pair://"
        const val KDF2_SALT_PREFIX = "clipnest-kdf2:"
        private val EXCLUDED_SECRET_PREFIXES = listOf(SYNC_KEY_PREFIX, PAIRING_URI_PREFIX, KDF2_SALT_PREFIX)

        fun isExcludedSecretText(text: String) =
            text.trimStart().let { t -> EXCLUDED_SECRET_PREFIXES.any { t.startsWith(it, true) } }

        fun computeHash(kind: ClipContentKind, text: String?, payloadData: ByteArray?) =
            MessageDigest.getInstance("SHA-256").run {
                update(kind.rawValue.toByteArray())
                text?.let { update(it.toByteArray()) }
                payloadData?.let(::update)
                digest().toHexLower()
            }
    }
}
