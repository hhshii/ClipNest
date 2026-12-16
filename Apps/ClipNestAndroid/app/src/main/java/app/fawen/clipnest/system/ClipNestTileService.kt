package app.fawen.clipnest.system

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.ui.QuickCaptureActivity

/**
 * Android Quick Settings Tile for 1-tap clipboard capture & E2EE sync directly from the notification shade.
 */
class ClipNestTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        refreshTile()
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(this, QuickCaptureActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pendingIntent = PendingIntent.getActivity(
                this,
                42,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }

    private fun refreshTile() {
        val tile = qsTile ?: return
        val app = application as? ClipNestApplication
        val coordinator = app?.syncCoordinator
        val relayState = coordinator?.relayState?.value
        val fp = coordinator?.roomFingerprint?.value ?: ""

        tile.label = "剪存同步"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle = when (relayState) {
                RelayConnectionState.CONNECTED -> "在线 #$fp"
                RelayConnectionState.CONNECTING, RelayConnectionState.RECONNECTING -> "连接中"
                else -> "轻点同步剪贴板"
            }
        }
        tile.state = if (relayState == RelayConnectionState.CONNECTED) {
            Tile.STATE_ACTIVE
        } else {
            Tile.STATE_INACTIVE
        }
        tile.updateTile()
    }
}
