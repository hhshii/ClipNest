package app.fawen.clipnest.sync

import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import okhttp3.*
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.net.URI
import java.util.Locale
import java.util.concurrent.TimeUnit

/** Strict Relay URL validator matching Swift `RelayEndpoint.swift` plus shared OkHttp base client. */
object RelayEndpoint {
    internal val sharedOkHttpClient: OkHttpClient by lazy {
        OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).followRedirects(false).followSslRedirects(false).build()
    }

    data class ValidatedUrl(val scheme: String, val host: String, val port: Int?, val rawUri: URI) {
        val isSecure: Boolean get() = scheme == "wss" || scheme == "https"
        val effectivePort: Int get() = port ?: if (isSecure) 443 else 80

        private fun baseHttpBuilder() = HttpUrl.Builder()
            .scheme(if (isSecure) "https" else "http")
            .host(host.removeSurrounding("[", "]"))
            .apply { if (port != null) port(port) }

        fun toWebSocketUrl(roomID: String, deviceID: String, sinceMs: Long? = null, replayLimit: Int? = null): String {
            val httpScheme = if (isSecure) "https" else "http"
            val wsScheme = if (isSecure) "wss" else "ws"
            val built = baseHttpBuilder().addPathSegment("ws")
                .addQueryParameter("room", roomID.trim()).addQueryParameter("device", deviceID.trim())
                .apply {
                    if (sinceMs != null && sinceMs >= 0L) addQueryParameter("since", sinceMs.toString())
                    if (replayLimit != null && replayLimit >= 1) addQueryParameter("replay_limit", replayLimit.toString())
                }.build().toString()
            return wsScheme + built.removePrefix(httpScheme)
        }

        fun toHttpBaseUrl(): HttpUrl = baseHttpBuilder().build()
    }

    fun validate(text: String): ValidatedUrl? {
        val uri = text.trim().takeIf { it.isNotEmpty() }?.let { runCatching { URI(it) }.getOrNull() } ?: return null
        val scheme = uri.scheme?.lowercase(Locale.US) ?: return null
        if (uri.rawUserInfo != null) return null
        val host = uri.host?.lowercase(Locale.US)?.takeIf { it.isNotEmpty() } ?: return null
        when (scheme) {
            "wss", "https" -> Unit
            "ws", "http" -> if (!isLoopback(host)) return null
            else -> return null
        }
        return ValidatedUrl(scheme, host, uri.port.takeIf { it > 0 }, uri)
    }

    fun isValid(text: String) = validate(text) != null

    fun allowsRedirect(originalUrl: String, redirectedUrl: String): Boolean {
        val a = validate(originalUrl) ?: return false
        val b = validate(redirectedUrl) ?: return false
        return a.host == b.host && a.isSecure == b.isSecure && a.effectivePort == b.effectivePort
    }

    fun isLoopback(rawHost: String): Boolean {
        val host = rawHost.lowercase(Locale.US)
        if (host == "localhost" || host == "[::1]" || host == "::1") return true
        val octets = host.split('.')
        return octets.size == 4 && octets[0] == "127" &&
            octets.all { o -> o.toIntOrNull()?.let { it in 0..255 && it.toString() == o } == true }
    }
}

sealed class RelayBlobException(message: String) : IOException(message) {
    class InvalidBaseUrl : RelayBlobException("Invalid Relay base URL")
    class HttpStatus(val code: Int) : RelayBlobException("Relay HTTP error $code")
    class DisallowedRedirect(val location: String) : RelayBlobException("Blocked unsafe redirect to $location")
}

/** HTTP client for Relay `/blob`, `/publish`, and `/recent` endpoints with safe redirect validation. */
class RelayBlobClient private constructor(
    val validatedEndpoint: RelayEndpoint.ValidatedUrl,
    private val defaultRoomAuthToken: String?,
    private val httpClient: OkHttpClient
) {
    private val httpBaseUrl = validatedEndpoint.toHttpBaseUrl()

    @Serializable
    private data class RecentResponse(val ok: Boolean = false, val envelopes: List<SyncEnvelope> = emptyList())

    suspend fun uploadEncryptedBlob(ciphertext: ByteArray, roomID: String, blobID: String, roomAuthToken: String? = null) =
        execute(blobUrl(roomID, blobID), roomAuthToken, { put(ciphertext.toRequestBody(OCTET_STREAM)) }) {}

    suspend fun downloadEncryptedBlob(roomID: String, blobID: String, roomAuthToken: String? = null): ByteArray =
        execute(blobUrl(roomID, blobID), roomAuthToken) { it.body?.bytes() ?: ByteArray(0) }

    suspend fun publishEnvelope(envelope: SyncEnvelope, roomAuthToken: String? = null) {
        val url = httpBaseUrl.newBuilder().addPathSegment("publish")
            .addQueryParameter("room", envelope.roomID).addQueryParameter("device", envelope.senderDeviceID).build()
        val body = ClipNestJson.json.encodeToString(envelope).toByteArray().toRequestBody(JSON_MEDIA_TYPE)
        execute(url, roomAuthToken, { post(body) }) {}
    }

    suspend fun fetchRecentEnvelopes(
        roomID: String, deviceID: String, roomAuthToken: String? = null, sinceMs: Long? = null, limit: Int? = null
    ): List<SyncEnvelope> {
        val url = httpBaseUrl.newBuilder().addPathSegment("recent")
            .addQueryParameter("room", roomID).addQueryParameter("device", deviceID)
            .apply {
                if (sinceMs != null && sinceMs >= 0L) addQueryParameter("since", sinceMs.toString())
                if (limit != null && limit >= 1) addQueryParameter("limit", limit.toString())
            }.build()
        return execute(url, roomAuthToken) { resp ->
            ClipNestJson.json.decodeFromString(RecentResponse.serializer(), resp.body?.string().orEmpty()).envelopes
        }
    }

    private fun blobUrl(roomID: String, blobID: String) =
        httpBaseUrl.newBuilder().addPathSegment("blob").addPathSegment(roomID).addPathSegment(blobID).build()

    private suspend fun <T> execute(
        url: HttpUrl, roomAuthToken: String?,
        configure: Request.Builder.() -> Request.Builder = { get() }, handler: (Response) -> T
    ): T = withContext(Dispatchers.IO) {
        var current = Request.Builder().url(url).configure().apply {
            (roomAuthToken ?: defaultRoomAuthToken)?.trim()?.takeIf { it.isNotEmpty() }?.let { header(ROOM_AUTH_HEADER, it) }
        }.build()
        var redirects = 0
        while (true) {
            httpClient.newCall(current).execute().use { response ->
                val location = if (response.isRedirect && redirects < 3) response.header("Location") else null
                if (location == null) {
                    if (!response.isSuccessful) throw RelayBlobException.HttpStatus(response.code)
                    return@withContext handler(response)
                }
                val target = current.url.resolve(location) ?: throw RelayBlobException.DisallowedRedirect(location)
                if (!RelayEndpoint.allowsRedirect(current.url.toString(), target.toString())) {
                    throw RelayBlobException.DisallowedRedirect(target.toString())
                }
                current = current.newBuilder().url(target).build()
                redirects++
            }
        }
        error("Unreachable")
    }

    companion object {
        const val ROOM_AUTH_HEADER = "X-ClipNest-Room-Auth"
        private val OCTET_STREAM = "application/octet-stream".toMediaType()
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()

        fun create(relayBaseUrl: String, roomAuthToken: String? = null, baseClient: OkHttpClient = RelayEndpoint.sharedOkHttpClient): RelayBlobClient? {
            val validated = RelayEndpoint.validate(relayBaseUrl) ?: return null
            val safeClient = baseClient.newBuilder().readTimeout(120, TimeUnit.SECONDS).writeTimeout(120, TimeUnit.SECONDS)
                .followRedirects(false).followSslRedirects(false).build()
            return RelayBlobClient(validated, roomAuthToken, safeClient)
        }
    }
}
