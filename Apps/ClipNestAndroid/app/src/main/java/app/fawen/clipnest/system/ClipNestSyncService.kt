package app.fawen.clipnest.system

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.MainActivity
import app.fawen.clipnest.R
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.ui.QuickCaptureActivity
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.combine

/** Foreground service keeping Relay & LAN sync alive with 1-tap notification actions. */
class ClipNestSyncService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var statusObserverJob: Job? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL_ID, "剪存同步服务", NotificationManager.IMPORTANCE_LOW).apply {
                description = "保持剪存端到端加密同步连接并提供通知栏一键同步按钮"; setShowBadge(false)
            })
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val app = application as ClipNestApplication
        when (intent?.action) {
            ACTION_STOP -> { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf(); return START_NOT_STICKY }
            ACTION_PULL_RECENT -> serviceScope.launch(Dispatchers.IO) { app.syncCoordinator.pullFromEnabledChannels() }
        }
        val notification = buildNotification("正在保持端到端加密同步通道…", app.syncCoordinator.roomFingerprint.value)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        else startForeground(NOTIFICATION_ID, notification)

        if (statusObserverJob == null) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val coord = app.syncCoordinator
            statusObserverJob = serviceScope.launch {
                combine(coord.relayState, coord.lanStatus, coord.roomFingerprint) { relay, lan, fp ->
                    val r = when (relay) {
                        RelayConnectionState.CONNECTED -> "Relay 已连接"
                        RelayConnectionState.CONNECTING -> "Relay 连接中"
                        RelayConnectionState.RECONNECTING -> "Relay 重连中"
                        RelayConnectionState.OFF -> "Relay 关闭"
                    }
                    val l = when { !lan.isEnabled -> "LAN 关闭"; lan.hasPeers -> "LAN 发现 ${lan.peers.size} 台"; else -> "LAN 发现中" }
                    "$r · $l" to fp
                }.collect { (text, fp) -> nm.notify(NOTIFICATION_ID, buildNotification(text, fp)) }
            }
        }
        return START_STICKY
    }

    private fun buildNotification(statusText: String, roomFingerprint: String): Notification {
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val openApp = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP), flags)
        val capture = PendingIntent.getActivity(this, 1, Intent(this, QuickCaptureActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION), flags)
        val pull = PendingIntent.getService(this, 2, Intent(this, ClipNestSyncService::class.java).setAction(ACTION_PULL_RECENT), flags)
        return NotificationCompat.Builder(this, CHANNEL_ID).setSmallIcon(R.drawable.ic_clipnest_tile)
            .setContentTitle("剪存 ClipNest · #$roomFingerprint").setContentText(statusText)
            .setPriority(NotificationCompat.PRIORITY_LOW).setOngoing(true).setSilent(true)
            .setContentIntent(openApp).addAction(0, "同步剪贴板", capture).addAction(0, "拉取最新", pull).build()
    }

    override fun onDestroy() { statusObserverJob?.cancel(); serviceScope.cancel(); super.onDestroy() }
    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "clipnest_sync_service"
        const val NOTIFICATION_ID = 1001
        const val ACTION_START = "app.fawen.clipnest.action.START_SYNC"
        const val ACTION_STOP = "app.fawen.clipnest.action.STOP_SYNC"
        const val ACTION_PULL_RECENT = "app.fawen.clipnest.action.PULL_RECENT"
        fun start(context: Context) { runCatching { ContextCompat.startForegroundService(context, Intent(context, ClipNestSyncService::class.java).setAction(ACTION_START)) } }
        fun stop(context: Context) { runCatching { context.startService(Intent(context, ClipNestSyncService::class.java).setAction(ACTION_STOP)) } }
    }
}
