package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto.Companion.toHexLower
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import java.io.File
import java.security.MessageDigest
import java.util.Locale

/** Bounded TTL echo-suppression cache shared by ClipboardHelper and SyncCoordinator. */
class EchoSuppressionCache(
    private val ttlMs: Long = DEFAULT_TTL_MS,
    private val maxEntries: Int = DEFAULT_MAX_ENTRIES
) {
    private val lock = Any()
    private val entries = LinkedHashMap<String, Long>(maxEntries, 0.75f, false)

    fun recordItem(item: ClipItem, nowMs: Long = System.currentTimeMillis()) {
        recordHash(item.contentHash, nowMs)
        item.text?.let { recordText(it, item.contentHash, nowMs) }
        item.payloadData?.let { recordMedia(it, item.contentHash, nowMs) }
    }

    fun recordText(text: String, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordKey(normalizedTextKey(text), nowMs)
        recordHash(ClipItem.computeHash(ClipContentKind.TEXT, text, null), nowMs)
        val kind = ContentClassifier.classify(text).kind
        if (kind != ClipContentKind.TEXT) recordHash(ClipItem.computeHash(kind, text, null), nowMs)
        contentHash?.let { recordHash(it, nowMs) }
    }

    fun recordMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordKey(mediaBytesKey(bytes), nowMs)
        recordHash(ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes), nowMs)
        contentHash?.let { recordHash(it, nowMs) }
    }

    fun recordFile(file: File, contentHash: String?) {
        contentHash?.let { recordHash(it) }
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        recordKey("media:" + digest.digest().toHexLower(), System.currentTimeMillis())
    }

    fun recordHash(contentHash: String, nowMs: Long = System.currentTimeMillis()) {
        contentHash.trim().takeIf { it.isNotEmpty() }?.let { recordKey("hash:$it", nowMs) }
    }

    private fun isEmpty() = synchronized(lock) { entries.isEmpty() }
    fun hasText(text: String, nowMs: Long = System.currentTimeMillis()) = !isEmpty() && hasKey(normalizedTextKey(text), nowMs)
    fun hasHash(contentHash: String, nowMs: Long = System.currentTimeMillis()) = contentHash.isNotBlank() && hasKey("hash:${contentHash.trim()}", nowMs)
    fun hasMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) =
        !isEmpty() && ((!contentHash.isNullOrBlank() && hasHash(contentHash, nowMs)) ||
            hasKey(mediaBytesKey(bytes), nowMs) || hasHash(ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes), nowMs))
    fun hasItem(item: ClipItem, nowMs: Long = System.currentTimeMillis()) =
        hasHash(item.contentHash, nowMs) || (item.text != null && hasText(item.text, nowMs)) || (item.payloadData != null && hasMedia(item.payloadData, item.contentHash, nowMs))

    private fun recordKey(key: String, nowMs: Long) {
        val norm = key.trim().lowercase(Locale.US).ifEmpty { return }
        synchronized(lock) {
            entries.entries.removeIf { it.value <= nowMs }
            entries.remove(norm)
            entries[norm] = nowMs + ttlMs
            while (entries.size > maxEntries) entries.remove(entries.keys.firstOrNull() ?: break)
        }
    }

    private fun hasKey(key: String, nowMs: Long): Boolean {
        val norm = key.trim().lowercase(Locale.US).ifEmpty { return false }
        synchronized(lock) {
            val exp = entries[norm] ?: return false
            if (exp <= nowMs) { entries.remove(norm); return false }
            return true
        }
    }

    companion object {
        const val DEFAULT_TTL_MS = 30_000L
        const val DEFAULT_MAX_ENTRIES = 64
        fun normalizeClipboardText(text: String) = text.replace("\r\n", "\n").replace("\r", "\n")
        fun normalizedTextKey(text: String) = "text:${sha256Hex(normalizeClipboardText(text).toByteArray())}"
        fun mediaBytesKey(bytes: ByteArray) = "media:${sha256Hex(bytes)}"
        private fun sha256Hex(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).toHexLower()
    }
}
