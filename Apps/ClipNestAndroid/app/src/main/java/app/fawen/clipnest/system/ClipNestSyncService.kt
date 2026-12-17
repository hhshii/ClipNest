package app.fawen.clipnest.system

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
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
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

/**
 * Low-priority foreground service keeping E2EE Relay WebSocket & LAN NSD discovery alive
 * with a quick 1-tap clipboard capture notification action.
 */
class ClipNestSyncService : Service() {

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var statusObserverJob: Job? = null

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_PULL_RECENT -> {
                val app = application as ClipNestApplication
                serviceScope.launch(Dispatchers.IO) {
                    app.syncCoordinator.pullFromEnabledChannels()
                }
            }
        }

        val notification = buildNotification(
            statusText = "正在保持端到端加密同步通道…",
            roomFingerprint = (application as ClipNestApplication).syncCoordinator.roomFingerprint.value
        )

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }

        observeStatusUpdates()
        return START_STICKY
    }

    private fun observeStatusUpdates() {
        if (statusObserverJob != null) return
        val coordinator = (application as ClipNestApplication).syncCoordinator
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        statusObserverJob = serviceScope.launch {
            combine(
                coordinator.relayState,
                coordinator.lanStatus,
                coordinator.roomFingerprint
            ) { relay, lan, fp ->
                val relayPart = when (relay) {
                    RelayConnectionState.CONNECTED -> "Relay 已连接"
                    RelayConnectionState.CONNECTING -> "Relay 连接中"
                    RelayConnectionState.RECONNECTING -> "Relay 重连中"
                    RelayConnectionState.OFF -> "Relay 关闭"
                }
                val lanPart = when {
                    !lan.isEnabled -> "LAN 关闭"
                    lan.hasPeers -> "LAN 发现 ${lan.peers.size} 台"
                    else -> "LAN 发现中"
                }
                "$relayPart · $lanPart" to fp
            }.collect { (statusText, fp) ->
                nm.notify(NOTIFICATION_ID, buildNotification(statusText, fp))
            }
        }
    }

    private fun buildNotification(statusText: String, roomFingerprint: String): Notification {
        val openAppIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val quickCaptureIntent = PendingIntent.getActivity(
            this,
            1,
            Intent(this, QuickCaptureActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val pullIntent = PendingIntent.getService(
            this,
            2,
            Intent(this, ClipNestSyncService::class.java).setAction(ACTION_PULL_RECENT),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_clipnest_tile)
            .setContentTitle("剪存 ClipNest · #$roomFingerprint")
            .setContentText(statusText)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(openAppIntent)
            .addAction(0, "同步剪贴板", quickCaptureIntent)
            .addAction(0, "拉取最新", pullIntent)
            .build()
    }

    private fun ensureNotificationChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "剪存同步服务",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "保持剪存端到端加密同步连接并提供通知栏一键同步按钮"
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
    }

    override fun onDestroy() {
        statusObserverJob?.cancel()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "clipnest_sync_service"
        const val NOTIFICATION_ID = 1001
        const val ACTION_START = "app.fawen.clipnest.action.START_SYNC"
        const val ACTION_STOP = "app.fawen.clipnest.action.STOP_SYNC"
        const val ACTION_PULL_RECENT = "app.fawen.clipnest.action.PULL_RECENT"

        fun start(context: Context) {
            val intent = Intent(context, ClipNestSyncService::class.java).setAction(ACTION_START)
            runCatching {
                ContextCompat.startForegroundService(context, intent)
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, ClipNestSyncService::class.java).setAction(ACTION_STOP)
            runCatching { context.startService(intent) }
        }
    }
}
