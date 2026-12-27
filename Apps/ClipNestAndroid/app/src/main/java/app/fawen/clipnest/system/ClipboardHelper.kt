package app.fawen.clipnest.system

import android.content.*
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.provider.OpenableColumns
import androidx.core.content.FileProvider
import androidx.core.graphics.scale
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.sync.EchoSuppressionCache
import java.io.ByteArrayOutputStream
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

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

class ClipboardHelper(
    private val context: Context,
    private val echoCache: EchoSuppressionCache = EchoSuppressionCache(ECHO_GUARD_TTL_MS, ECHO_GUARD_MAX_ENTRIES)
) {
    private val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager

    fun readPrimary(): ClipboardReadResult {
        val clip = clipboard?.takeIf { it.hasPrimaryClip() }?.primaryClip?.takeIf { it.itemCount > 0 }
            ?: return ClipboardReadResult.Empty
        val item = clip.getItemAt(0)
        item.uri?.let { uri ->
            val mime = context.contentResolver.getType(uri).orEmpty()
            if (mime.startsWith("image/") || mime.startsWith("video/")) return ClipboardReadResult.MediaUri(uri)
        }
        return item.coerceToText(context)?.toString()?.takeIf { it.isNotBlank() }
            ?.let(ClipboardReadResult::Text) ?: ClipboardReadResult.Empty
    }

    fun readTextForAutoCapture(): String? =
        (readPrimary() as? ClipboardReadResult.Text)?.text?.takeUnless { echoCache.hasText(it) }

    fun copyText(text: String, label: String = "ClipNest", isSensitive: Boolean = false, contentHash: String? = null) {
        val manager = clipboard ?: return
        echoCache.recordText(text, contentHash)
        val clip = ClipData.newPlainText(label, text)
        if (isSensitive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
        }
        manager.setPrimaryClip(clip)
    }

    suspend fun copyMediaFile(file: File, label: String = "ClipNest Media", contentHash: String? = null) {
        val manager = clipboard ?: return
        val uri = withContext(Dispatchers.IO) {
            echoCache.recordFile(file, contentHash)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        }
        manager.setPrimaryClip(ClipData.newUri(context.contentResolver, label, uri))
    }

    fun readMediaFromUri(uri: Uri, maxBytes: Int = MAX_MEDIA_BYTES): ReadMediaPayload? {
        val resolver = context.contentResolver
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        val kind = when {
            mime.startsWith("image/") -> ClipContentKind.IMAGE
            mime.startsWith("video/") -> ClipContentKind.VIDEO
            else -> ClipContentKind.FILE
        }
        val bytes = resolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                total += n
                if (total > maxBytes) return null
                out.write(buf, 0, n)
            }
            out.toByteArray()
        }?.takeIf { it.isNotEmpty() } ?: return null
        val thumb = when (kind) {
            ClipContentKind.IMAGE -> runCatching { decodeSampledBitmap(bytes, 320)?.compressJpeg(76) }.getOrNull()
            ClipContentKind.VIDEO -> buildVideoThumbnail(uri)
            else -> null
        }
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull()
        return ReadMediaPayload(kind, bytes, thumb, name, mime)
    }

    private fun buildVideoThumbnail(uri: Uri): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            val frame = retriever.getFrameAtTime(0) ?: return null
            val w = frame.width.coerceAtLeast(1)
            val scaled = frame.scale(320.coerceAtMost(w), (320 * frame.height / w).coerceAtLeast(1))
            if (scaled !== frame) frame.recycle()
            scaled.compressJpeg(72)
        } catch (_: Exception) {
            null
        } finally {
            runCatching { retriever.release() }
        }
    }

    private fun Bitmap.compressJpeg(quality: Int): ByteArray =
        ByteArrayOutputStream().also { compress(Bitmap.CompressFormat.JPEG, quality, it); recycle() }.toByteArray()

    companion object {
        const val MAX_MEDIA_BYTES = 16 * 1024 * 1024
        const val ECHO_GUARD_TTL_MS = EchoSuppressionCache.DEFAULT_TTL_MS
        const val ECHO_GUARD_MAX_ENTRIES = EchoSuppressionCache.DEFAULT_MAX_ENTRIES

        internal fun decodeSampledBitmap(bytes: ByteArray, maxDim: Int): Bitmap? {
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            var sample = 1
            while (opts.outWidth / sample > maxDim || opts.outHeight / sample > maxDim) sample *= 2
            return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
        }
    }
}
