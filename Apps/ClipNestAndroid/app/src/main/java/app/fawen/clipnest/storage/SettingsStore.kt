package app.fawen.clipnest.storage

import android.content.Context
import android.os.Build
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncSettings
import kotlinx.serialization.encodeToString
import java.util.UUID

class SettingsStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun loadSettings(): SyncSettings {
        val raw = prefs.getString(KEY_SYNC_SETTINGS, null) ?: return SyncSettings()
        return runCatching {
            ClipNestJson.json.decodeFromString(SyncSettings.serializer(), raw)
        }.getOrDefault(SyncSettings())
    }

    fun saveSettings(settings: SyncSettings) {
        val encoded = ClipNestJson.json.encodeToString(settings)
        prefs.edit().putString(KEY_SYNC_SETTINGS, encoded).apply()
    }

    fun getOrCreateDeviceId(): String {
        val existing = prefs.getString(KEY_DEVICE_ID, null)
        if (!existing.isNullOrBlank()) return existing
        val generated = "android-${UUID.randomUUID().toString().lowercase()}"
        prefs.edit().putString(KEY_DEVICE_ID, generated).apply()
        return generated
    }

    fun defaultDeviceName(): String {
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            model.isEmpty() -> "Android"
            manufacturer.isNotEmpty() && !model.startsWith(manufacturer, ignoreCase = true) ->
                "${manufacturer.replaceFirstChar { it.uppercase() }} $model"
            else -> model
        }
    }

    companion object {
        private const val PREFS_NAME = "clipnest_settings_v1"
        private const val KEY_SYNC_SETTINGS = "sync_settings_json"
        private const val KEY_DEVICE_ID = "device_id"
    }
}
