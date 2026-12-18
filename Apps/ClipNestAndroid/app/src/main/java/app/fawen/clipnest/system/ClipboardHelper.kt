package app.fawen.clipnest.system

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.provider.OpenableColumns
import androidx.core.content.FileProvider
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest
import java.util.Locale

data class ReadMediaPayload(
    val kind: ClipContentKind,
    val bytes: ByteArray,
    val thumbnailBytes: ByteArray?,
    val fileName: String?,
    val mimeType: String
)

sealed class ClipboardReadResult {
    data class Text(val text: String) : ClipboardReadResult()
    data class MediaUri(val uri: Uri) : ClipboardReadResult()
    data object Empty : ClipboardReadResult()
}

class ClipboardHelper(private val context: Context) {
    private val clipboard: ClipboardManager? =
        context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager

    private val echoGuardLock = Any()
    private val recentSelfWrites = LinkedHashMap<String, Long>(64, 0.75f, false)

    fun readPrimary(): ClipboardReadResult {
        val manager = clipboard ?: return ClipboardReadResult.Empty
        if (!manager.hasPrimaryClip()) return ClipboardReadResult.Empty
        val clip = manager.primaryClip ?: return ClipboardReadResult.Empty
        if (clip.itemCount == 0) return ClipboardReadResult.Empty
        val item = clip.getItemAt(0)

        val uri = item.uri
        if (uri != null) {
            val mime = context.contentResolver.getType(uri).orEmpty()
            if (mime.startsWith("image/") || mime.startsWith("video/")) {
                return ClipboardReadResult.MediaUri(uri)
            }
        }

        val text = item.coerceToText(context)?.toString()
        if (!text.isNullOrBlank()) {
            return ClipboardReadResult.Text(text)
        }
        return ClipboardReadResult.Empty
    }

    fun readTextForAutoCapture(): String? {
        val result = readPrimary()
        if (result !is ClipboardReadResult.Text) return null
        if (isRecentSelfWriteText(result.text)) return null
        return result.text
    }

    fun recordWrittenText(text: String, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordEchoKey(normalizedTextKey(text), nowMs)
        recordEchoKey("hash:${ClipItem.computeHash(ClipContentKind.TEXT, text, null)}", nowMs)
        val classified = ContentClassifier.classify(text)
        if (classified.kind != ClipContentKind.TEXT) {
            recordEchoKey("hash:${ClipItem.computeHash(classified.kind, text, null)}", nowMs)
        }
        if (!contentHash.isNullOrBlank()) {
            recordEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
        }
    }

    fun recordWrittenMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordEchoKey(mediaBytesKey(bytes), nowMs)
        recordEchoKey("hash:${ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes)}", nowMs)
        if (!contentHash.isNullOrBlank()) {
            recordEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
        }
    }

    fun recordWrittenHash(contentHash: String, nowMs: Long = System.currentTimeMillis()) {
        if (contentHash.isNotBlank()) {
            recordEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
        }
    }

    fun isRecentSelfWriteText(text: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        return hasEchoKey(normalizedTextKey(text), nowMs)
    }

    fun isRecentSelfWriteMedia(
        bytes: ByteArray,
        contentHash: String? = null,
        nowMs: Long = System.currentTimeMillis()
    ): Boolean {
        if (hasEchoKey(mediaBytesKey(bytes), nowMs)) return true
        if (hasEchoKey("hash:${ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes)}", nowMs)) return true
        if (!contentHash.isNullOrBlank() && hasEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)) {
            return true
        }
        return false
    }

    fun isRecentSelfWriteHash(contentHash: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        if (contentHash.isBlank()) return false
        return hasEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
    }

    fun copyText(
        text: String,
        label: String = "ClipNest",
        isSensitive: Boolean = false,
        contentHash: String? = null
    ) {
        val manager = clipboard ?: return
        recordWrittenText(text, contentHash)
        val clip = ClipData.newPlainText(label, text)
        if (isSensitive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras = PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        manager.setPrimaryClip(clip)
    }

    fun copyMediaFile(file: File, label: String = "ClipNest Media", contentHash: String? = null) {
        val manager = clipboard ?: return
        if (!contentHash.isNullOrBlank()) {
            recordWrittenHash(contentHash)
        }
        if (file.exists() && file.length() in 1L..MAX_MEDIA_BYTES.toLong()) {
            runCatching { file.readBytes() }.getOrNull()?.let { bytes ->
                recordWrittenMedia(bytes, contentHash)
            }
        }
        val authority = "${context.packageName}.fileprovider"
        val uri = FileProvider.getUriForFile(context, authority, file)
        val clip = ClipData.newUri(context.contentResolver, label, uri)
        manager.setPrimaryClip(clip)
    }

    private fun recordEchoKey(key: String, nowMs: Long) {
        val normalized = key.trim().lowercase(Locale.US)
        if (normalized.isEmpty()) return
        synchronized(echoGuardLock) {
            pruneExpiredLocked(nowMs)
            recentSelfWrites.remove(normalized)
            recentSelfWrites[normalized] = nowMs + ECHO_GUARD_TTL_MS
            while (recentSelfWrites.size > ECHO_GUARD_MAX_ENTRIES) {
                val oldestKey = recentSelfWrites.keys.firstOrNull() ?: break
                recentSelfWrites.remove(oldestKey)
            }
        }
    }

    private fun hasEchoKey(key: String, nowMs: Long): Boolean {
        val normalized = key.trim().lowercase(Locale.US)
        if (normalized.isEmpty()) return false
        synchronized(echoGuardLock) {
            val expiresAt = recentSelfWrites[normalized] ?: return false
            if (expiresAt <= nowMs) {
                recentSelfWrites.remove(normalized)
                return false
            }
            return true
        }
    }

    private fun pruneExpiredLocked(nowMs: Long) {
        val it = recentSelfWrites.entries.iterator()
        while (it.hasNext()) {
            if (it.next().value <= nowMs) {
                it.remove()
            }
        }
    }

    fun readMediaFromUri(uri: Uri, maxBytes: Int = MAX_MEDIA_BYTES): ReadMediaPayload? {
        val resolver = context.contentResolver
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        val kind = when {
            mime.startsWith("image/") -> ClipContentKind.IMAGE
            mime.startsWith("video/") -> ClipContentKind.VIDEO
            else -> ClipContentKind.FILE
        }

        val fileName = queryDisplayName(uri)
        val bytes = resolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val read = input.read(buf)
                if (read <= 0) break
                total += read
                if (total > maxBytes) return null
                out.write(buf, 0, read)
            }
            out.toByteArray()
        } ?: return null

        if (bytes.isEmpty()) return null

        val thumbnail = when (kind) {
            ClipContentKind.IMAGE -> buildImageThumbnail(bytes)
            ClipContentKind.VIDEO -> buildVideoThumbnail(uri)
            else -> null
        }

        return ReadMediaPayload(
            kind = kind,
            bytes = bytes,
            thumbnailBytes = thumbnail,
            fileName = fileName,
            mimeType = mime
        )
    }

    private fun queryDisplayName(uri: Uri): String? {
        return runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else null
                }
        }.getOrNull()
    }

    private fun buildImageThumbnail(bytes: ByteArray): ByteArray? {
        return runCatching {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            val maxDim = maxOf(bounds.outWidth, bounds.outHeight).coerceAtLeast(1)
            val sampleSize = (maxDim / 320).coerceAtLeast(1)
            val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) ?: return null
            val out = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.JPEG, 76, out)
            bitmap.recycle()
            out.toByteArray()
        }.getOrNull()
    }

    private fun buildVideoThumbnail(uri: Uri): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            val frame = retriever.getFrameAtTime(0) ?: return null
            val scaled = Bitmap.createScaledBitmap(
                frame,
                320.coerceAtMost(frame.width.coerceAtLeast(1)),
                (320 * frame.height / frame.width.coerceAtLeast(1)).coerceAtLeast(1),
                true
            )
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 72, out)
            if (scaled !== frame) scaled.recycle()
            frame.recycle()
            out.toByteArray()
        } catch (_: Exception) {
            null
        } finally {
            runCatching { retriever.release() }
        }
    }

    companion object {
        const val MAX_MEDIA_BYTES = 16 * 1024 * 1024 // 16 MiB matching Relay SQLite cap
        const val ECHO_GUARD_TTL_MS = 30_000L
        const val ECHO_GUARD_MAX_ENTRIES = 64

        fun normalizeClipboardText(text: String): String =
            text.replace("\r\n", "\n").replace("\r", "\n")

        fun normalizedTextKey(text: String): String =
            "text:${sha256Hex(normalizeClipboardText(text).toByteArray(Charsets.UTF_8))}"

        fun mediaBytesKey(bytes: ByteArray): String = "media:${sha256Hex(bytes)}"

        private fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
