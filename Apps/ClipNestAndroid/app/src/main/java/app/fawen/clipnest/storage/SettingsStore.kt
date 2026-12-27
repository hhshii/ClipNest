package app.fawen.clipnest.storage

import android.content.Context
import android.os.Build
import androidx.core.content.edit
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncSettings
import kotlinx.serialization.encodeToString
import java.util.UUID

class SettingsStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun loadSettings(): SyncSettings = prefs.getString(KEY_SYNC_SETTINGS, null)
        ?.let { runCatching { ClipNestJson.json.decodeFromString(SyncSettings.serializer(), it) }.getOrNull() }
        ?: SyncSettings()

    fun saveSettings(settings: SyncSettings) = prefs.edit {
        putString(KEY_SYNC_SETTINGS, ClipNestJson.json.encodeToString(settings))
    }

    fun getOrCreateDeviceId(): String = prefs.getString(KEY_DEVICE_ID, null)?.takeIf { it.isNotBlank() }
        ?: "android-${UUID.randomUUID().toString().lowercase()}".also { prefs.edit { putString(KEY_DEVICE_ID, it) } }

    fun defaultDeviceName(): String {
        val mfr = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            model.isEmpty() -> "Android"
            mfr.isNotEmpty() && !model.startsWith(mfr, true) -> "${mfr.replaceFirstChar(Char::uppercase)} $model"
            else -> model
        }
    }

    companion object {
        private const val PREFS_NAME = "clipnest_settings_v1"
        private const val KEY_SYNC_SETTINGS = "sync_settings_json"
        private const val KEY_DEVICE_ID = "device_id"
    }
}
