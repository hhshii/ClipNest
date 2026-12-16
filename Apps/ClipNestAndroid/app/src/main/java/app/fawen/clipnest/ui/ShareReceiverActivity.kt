package app.fawen.clipnest.ui

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import app.fawen.clipnest.ClipNestApplication
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Android Share Sheet receiver (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`) for text, URLs, images, and videos.
 */
class ShareReceiverActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleShareIntent(intent)
    }

    private fun handleShareIntent(intent: Intent?) {
        val app = application as ClipNestApplication
        val action = intent?.action
        val mime = intent?.type.orEmpty()

        app.appScope.launch {
            val message = when (action) {
                Intent.ACTION_SEND -> handleSingleSend(app, intent, mime)
                Intent.ACTION_SEND_MULTIPLE -> handleMultipleSend(app, intent)
                else -> "不支持的分享内容"
            }
            withContext(Dispatchers.Main) {
                Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
                finish()
            }
        }
    }

    private suspend fun handleSingleSend(
        app: ClipNestApplication,
        intent: Intent,
        mime: String
    ): String {
        if (mime.startsWith("text/")) {
            val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
                ?: intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            if (!sharedText.isNullOrBlank()) {
                val report = app.syncCoordinator.captureLocalText(sharedText)
                return when {
                    report.skippedReason != null -> report.skippedReason
                    report.sentViaRelay -> "已通过分享加密同步到剪存"
                    else -> "已保存到剪存"
                }
            }
        }

        val uri = extractStreamUri(intent)
        if (uri != null) {
            val media = app.clipboardHelper.readMediaFromUri(uri)
                ?: return "媒体无法读取或超过 16 MB 限制"
            val report = app.syncCoordinator.captureLocalMedia(
                kind = media.kind,
                data = media.bytes,
                thumbnailData = media.thumbnailBytes,
                fileName = media.fileName,
                mimeType = media.mimeType
            )
            return when {
                report.sentViaRelay -> "媒体已加密同步到剪存"
                report.skippedReason != null -> report.skippedReason
                else -> "媒体已保存到剪存"
            }
        }
        return "未检测到可同步的分享内容"
    }

    private suspend fun handleMultipleSend(app: ClipNestApplication, intent: Intent): String {
        val uris = extractMultipleStreamUris(intent)
        if (uris.isEmpty()) return "未检测到可同步的媒体"
        var success = 0
        for (uri in uris.take(8)) {
            val media = app.clipboardHelper.readMediaFromUri(uri) ?: continue
            app.syncCoordinator.captureLocalMedia(
                kind = media.kind,
                data = media.bytes,
                thumbnailData = media.thumbnailBytes,
                fileName = media.fileName,
                mimeType = media.mimeType
            )
            success++
        }
        return if (success > 0) "已加密同步 $success 项媒体到剪存" else "媒体无法读取"
    }

    private fun extractStreamUri(intent: Intent): Uri? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }
    }

    private fun extractMultipleStreamUris(intent: Intent): List<Uri> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
        }
    }
}
