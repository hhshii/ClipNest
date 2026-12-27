package app.fawen.clipnest.ui

import android.app.Activity
import android.widget.Toast
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.system.ClipboardReadResult
import kotlinx.coroutines.*

/** Translucent 1-tap clipboard capture helper for Quick Settings Tile & Notification action. */
class QuickCaptureActivity : Activity() {
    private var captured = false

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || captured) return
        captured = true
        val app = application as ClipNestApplication
        val read = app.clipboardHelper.readPrimary()
        runAsyncToastAndFinish {
            when (read) {
                is ClipboardReadResult.Text -> when {
                    app.syncCoordinator.isEchoSuppressedText(read.text) -> "剪贴板内容刚同步，无需重复发送"
                    else -> app.syncCoordinator.captureLocalText(read.text).let { r ->
                        r.skippedReason ?: if (r.delivered) "已加密同步到剪存" else "已保存到剪存（本地）"
                    }
                }
                is ClipboardReadResult.MediaUri -> {
                    val media = app.clipboardHelper.readMediaFromUri(read.uri)
                    when {
                        media == null -> "无法读取剪贴板媒体或超过 16 MB"
                        app.syncCoordinator.isEchoSuppressedMedia(media.bytes) -> "剪贴板媒体刚同步，无需重复发送"
                        else -> app.syncCoordinator.captureLocalMedia(media).let { r ->
                            if (r.delivered) "媒体已加密同步到剪存" else (r.skippedReason ?: "媒体已保存到剪存")
                        }
                    }
                }
                ClipboardReadResult.Empty -> app.syncCoordinator.pullFromEnabledChannels().let { pulled ->
                    if (pulled > 0) "已从其他设备拉取 $pulled 条记录" else "剪贴板为空，暂无新同步内容"
                }
            }
        }
    }
}

internal fun Activity.runAsyncToastAndFinish(block: suspend (ClipNestApplication) -> String) {
    val app = application as ClipNestApplication
    app.appScope.launch {
        val message = block(app)
        withContext(Dispatchers.Main) {
            Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
            finish()
        }
    }
}
