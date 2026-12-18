package app.fawen.clipnest.sync

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.net.URI
import java.util.Locale

/**
 * Strict Relay URL validator matching Swift `RelayEndpoint.swift`:
 * - Allows `wss://` and `https://` for any valid host
 * - Allows `ws://` and `http://` ONLY for loopback (`localhost`, `::1`, `[::1]`, `127.x.x.x`)
 * - Rejects embedded userinfo (`user:pass@host`)
 * - Allows redirects only to the same host, port, and security level
 */
object RelayEndpoint {

    data class ValidatedUrl(
        val scheme: String,
        val host: String,
        val port: Int?,
        val rawUri: URI
    ) {
        val isSecure: Boolean
            get() = scheme == "wss" || scheme == "https"

        val effectivePort: Int
            get() = port ?: if (isSecure) 443 else 80

        fun toWebSocketUrl(
            roomID: String,
            deviceID: String,
            sinceMs: Long? = null,
            replayLimit: Int? = null
        ): String {
            val wsScheme = if (isSecure) "wss" else "ws"
            val httpScheme = if (isSecure) "https" else "http"
            val builder = HttpUrl.Builder()
                .scheme(httpScheme)
                .host(host.removeSurrounding("[", "]"))
                .addPathSegment("ws")
                .addQueryParameter("room", roomID.trim())
                .addQueryParameter("device", deviceID.trim())
            if (sinceMs != null && sinceMs >= 0L) {
                builder.addQueryParameter("since", sinceMs.toString())
            }
            if (replayLimit != null && replayLimit >= 1) {
                builder.addQueryParameter("replay_limit", replayLimit.toString())
            }
            if (port != null) {
                builder.port(port)
            }
            val built = builder.build().toString()
            return wsScheme + built.removePrefix(httpScheme)
        }

        fun toHttpBaseUrl(): HttpUrl {
            val httpScheme = if (isSecure) "https" else "http"
            val builder = HttpUrl.Builder()
                .scheme(httpScheme)
                .host(host.removeSurrounding("[", "]"))
            if (port != null) {
                builder.port(port)
            }
            return builder.build()
        }
    }

    fun validate(text: String): ValidatedUrl? {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return null
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase(Locale.US) ?: return null
        if (uri.rawUserInfo != null) return null

        val host = uri.host?.lowercase(Locale.US) ?: return null
        if (host.isEmpty()) return null

        when (scheme) {
            "wss", "https" -> Unit
            "ws", "http" -> if (!isLoopback(host)) return null
            else -> return null
        }

        val port = if (uri.port > 0) uri.port else null
        return ValidatedUrl(scheme = scheme, host = host, port = port, rawUri = uri)
    }

    fun isValid(text: String): Boolean = validate(text) != null

    fun allowsRedirect(originalUrl: String, redirectedUrl: String): Boolean {
        val original = validate(originalUrl) ?: return false
        val redirected = validate(redirectedUrl) ?: return false
        return original.host == redirected.host &&
            original.isSecure == redirected.isSecure &&
            original.effectivePort == redirected.effectivePort
    }

    fun isLoopback(rawHost: String): Boolean {
        val host = rawHost.lowercase(Locale.US)
        if (host == "localhost" || host == "[::1]" || host == "::1") return true
        val octets = host.split('.')
        if (octets.size != 4 || octets[0] != "127") return false
        return octets.all { octet ->
            val v = octet.toIntOrNull() ?: return@all false
            v in 0..255 && v.toString() == octet
        }
    }

    fun httpUrlOf(rawUrl: String): HttpUrl? {
        val normalized = when {
            rawUrl.startsWith("wss://", ignoreCase = true) -> "https://" + rawUrl.substring(6)
            rawUrl.startsWith("ws://", ignoreCase = true) -> "http://" + rawUrl.substring(5)
            else -> rawUrl
        }
        return normalized.toHttpUrlOrNull()
    }
}
