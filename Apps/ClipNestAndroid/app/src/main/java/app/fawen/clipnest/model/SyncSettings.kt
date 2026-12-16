package app.fawen.clipnest.model

import kotlinx.serialization.Serializable

enum class SyncChannelKind {
    LAN,
    RELAY
}

@Serializable
data class SyncSettings(
    val isLanEnabled: Boolean = true,
    val isRelayEnabled: Boolean = true,
    val relayBaseUrl: String = DEFAULT_RELAY_URL,
    val autoCaptureOnForeground: Boolean = true,
    val autoCleanTrackingUrls: Boolean = true,
    val maxHistoryCount: Int = DEFAULT_MAX_HISTORY_COUNT
) {
    companion object {
        const val DEFAULT_RELAY_URL = "wss://clipnest-relay.fawen.workers.dev"
        const val DEFAULT_MAX_HISTORY_COUNT = 500
        const val BONJOUR_SERVICE_TYPE = "_clipnest._tcp"
    }
}
