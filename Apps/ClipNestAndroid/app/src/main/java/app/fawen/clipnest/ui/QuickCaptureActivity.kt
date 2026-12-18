package app.fawen.clipnest.ui

import android.app.Activity
import android.os.Bundle
import android.widget.Toast
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.system.ClipboardReadResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Translucent zero-friction helper Activity launched by the Quick Settings Tile or Notification action.
 * Android 10+ requires window focus to read the system clipboard; once focused, this activity captures
 * the clipboard, encrypts & syncs it via SyncCoordinator, shows a brief Toast, and closes immediately.
 */
class QuickCaptureActivity : Activity() {
    private var captured = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || captured) return
        captured = true

        val app = application as ClipNestApplication
        val read = app.clipboardHelper.readPrimary()

        app.appScope.launch {
            val message = when (read) {
                is ClipboardReadResult.Text -> {
                    if (app.clipboardHelper.isRecentSelfWriteText(read.text) ||
                        app.syncCoordinator.isEchoSuppressedText(read.text)
                    ) {
                        "剪贴板内容刚同步，无需重复发送"
                    } else {
                        val report = app.syncCoordinator.captureLocalText(read.text)
                        when {
                            report.skippedReason != null -> report.skippedReason
                            report.delivered -> "已加密同步到剪存"
                            else -> "已保存到剪存（本地）"
                        }
                    }
                }
                is ClipboardReadResult.MediaUri -> {
                    val media = app.clipboardHelper.readMediaFromUri(read.uri)
                    if (media == null) {
                        "无法读取剪贴板媒体或超过 16 MB"
                    } else if (app.clipboardHelper.isRecentSelfWriteMedia(media.bytes) ||
                        app.syncCoordinator.isEchoSuppressedMedia(media.bytes)
                    ) {
                        "剪贴板媒体刚同步，无需重复发送"
                    } else {
                        val report = app.syncCoordinator.captureLocalMedia(
                            kind = media.kind,
                            data = media.bytes,
                            thumbnailData = media.thumbnailBytes,
                            fileName = media.fileName,
                            mimeType = media.mimeType
                        )
                        if (report.delivered) "媒体已加密同步到剪存" else (report.skippedReason ?: "媒体已保存到剪存")
                    }
                }
                ClipboardReadResult.Empty -> {
                    val pulled = app.syncCoordinator.pullFromEnabledChannels()
                    if (pulled > 0) "已从其他设备拉取 $pulled 条记录" else "剪贴板为空，暂无新同步内容"
                }
            }
            withContext(Dispatchers.Main) {
                Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
                finish()
            }
        }
    }
}
