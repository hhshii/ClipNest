package app.fawen.clipnest.ui

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import app.fawen.clipnest.ClipNestApplication

/** Android Share Sheet receiver (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`) for text, URLs, images, and videos. */
class ShareReceiverActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val shareIntent = intent
        runAsyncToastAndFinish { app ->
            when (shareIntent?.action) {
                Intent.ACTION_SEND -> handleSingleSend(app, shareIntent, shareIntent.type.orEmpty())
                Intent.ACTION_SEND_MULTIPLE -> handleMultipleSend(app, shareIntent)
                else -> "不支持的分享内容"
            }
        }
    }

    private suspend fun handleSingleSend(app: ClipNestApplication, intent: Intent, mime: String): String {
        if (mime.startsWith("text/")) {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT) ?: intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            if (!text.isNullOrBlank()) {
                val r = app.syncCoordinator.captureLocalText(text)
                return r.skippedReason ?: if (r.delivered) "已通过分享加密同步到剪存" else "已保存到剪存"
            }
        }
        val uri = extractStreamUri(intent) ?: return "未检测到可同步的分享内容"
        val media = app.clipboardHelper.readMediaFromUri(uri) ?: return "媒体无法读取或超过 16 MB 限制"
        val r = app.syncCoordinator.captureLocalMedia(media)
        return when { r.delivered -> "媒体已加密同步到剪存"; r.skippedReason != null -> r.skippedReason; else -> "媒体已保存到剪存" }
    }

    private suspend fun handleMultipleSend(app: ClipNestApplication, intent: Intent): String {
        val uris = extractMultipleStreamUris(intent).ifEmpty { return "未检测到可同步的媒体" }
        val count = uris.take(8).count { uri ->
            val media = app.clipboardHelper.readMediaFromUri(uri) ?: return@count false
            app.syncCoordinator.captureLocalMedia(media); true
        }
        return if (count > 0) "已加密同步 $count 项媒体到剪存" else "媒体无法读取"
    }

    @Suppress("DEPRECATION")
    private fun extractStreamUri(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else intent.getParcelableExtra(Intent.EXTRA_STREAM)

    @Suppress("DEPRECATION")
    private fun extractMultipleStreamUris(intent: Intent): List<Uri> =
        (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)).orEmpty()
}
