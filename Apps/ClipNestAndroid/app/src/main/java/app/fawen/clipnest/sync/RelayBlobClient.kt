package app.fawen.clipnest.sync

import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.util.concurrent.TimeUnit

sealed class RelayBlobException(message: String) : IOException(message) {
    class InvalidBaseUrl : RelayBlobException("Invalid Relay base URL")
    class HttpStatus(val code: Int) : RelayBlobException("Relay HTTP error $code")
    class DisallowedRedirect(val location: String) :
        RelayBlobException("Blocked unsafe redirect to $location")
}

/**
 * HTTP client for Relay endpoints:
 * - `PUT /blob/:room/:blobID`
 * - `GET /blob/:room/:blobID`
 * - `POST /publish?room=...&device=...`
 * - `GET /recent?room=...&device=...`
 *
 * Uses `X-ClipNest-Room-Auth` header and strict redirect validation matching Swift `RelayBlobClient.swift`.
 */
class RelayBlobClient private constructor(
    val validatedEndpoint: RelayEndpoint.ValidatedUrl,
    private val defaultRoomAuthToken: String?,
    private val httpClient: OkHttpClient
) {
    private val httpBaseUrl = validatedEndpoint.toHttpBaseUrl()

    @Serializable
    private data class RecentResponse(
        val ok: Boolean = false,
        val envelopes: List<SyncEnvelope> = emptyList()
    )

    suspend fun uploadEncryptedBlob(
        ciphertext: ByteArray,
        roomID: String,
        blobID: String,
        roomAuthToken: String? = null
    ) = withContext(Dispatchers.IO) {
        val url = httpBaseUrl.newBuilder()
            .addPathSegment("blob")
            .addPathSegment(roomID)
            .addPathSegment(blobID)
            .build()
        val request = Request.Builder()
            .url(url)
            .put(ciphertext.toRequestBody(OCTET_STREAM))
            .applyAuth(roomAuthToken ?: defaultRoomAuthToken)
            .build()
        executeWithSafeRedirects(request) { response ->
            if (!response.isSuccessful) {
                throw RelayBlobException.HttpStatus(response.code)
            }
        }
    }

    suspend fun downloadEncryptedBlob(
        roomID: String,
        blobID: String,
        roomAuthToken: String? = null
    ): ByteArray = withContext(Dispatchers.IO) {
        val url = httpBaseUrl.newBuilder()
            .addPathSegment("blob")
            .addPathSegment(roomID)
            .addPathSegment(blobID)
            .build()
        val request = Request.Builder()
            .url(url)
            .get()
            .applyAuth(roomAuthToken ?: defaultRoomAuthToken)
            .build()
        executeWithSafeRedirects(request) { response ->
            if (!response.isSuccessful) {
                throw RelayBlobException.HttpStatus(response.code)
            }
            response.body?.bytes() ?: ByteArray(0)
        }
    }

    suspend fun publishEnvelope(
        envelope: SyncEnvelope,
        roomAuthToken: String? = null
    ) = withContext(Dispatchers.IO) {
        val url = httpBaseUrl.newBuilder()
            .addPathSegment("publish")
            .addQueryParameter("room", envelope.roomID)
            .addQueryParameter("device", envelope.senderDeviceID)
            .build()
        val body = ClipNestJson.json.encodeToString(envelope)
            .toByteArray(Charsets.UTF_8)
            .toRequestBody(JSON_MEDIA_TYPE)
        val request = Request.Builder()
            .url(url)
            .post(body)
            .applyAuth(roomAuthToken ?: defaultRoomAuthToken)
            .build()
        executeWithSafeRedirects(request) { response ->
            if (!response.isSuccessful) {
                throw RelayBlobException.HttpStatus(response.code)
            }
        }
    }

    suspend fun fetchRecentEnvelopes(
        roomID: String,
        deviceID: String,
        roomAuthToken: String? = null,
        sinceMs: Long? = null,
        limit: Int? = null
    ): List<SyncEnvelope> = withContext(Dispatchers.IO) {
        val urlBuilder = httpBaseUrl.newBuilder()
            .addPathSegment("recent")
            .addQueryParameter("room", roomID)
            .addQueryParameter("device", deviceID)
        if (sinceMs != null && sinceMs >= 0L) {
            urlBuilder.addQueryParameter("since", sinceMs.toString())
        }
        if (limit != null && limit >= 1) {
            urlBuilder.addQueryParameter("limit", limit.toString())
        }
        val url = urlBuilder.build()
        val request = Request.Builder()
            .url(url)
            .get()
            .applyAuth(roomAuthToken ?: defaultRoomAuthToken)
            .build()
        executeWithSafeRedirects(request) { response ->
            if (!response.isSuccessful) {
                throw RelayBlobException.HttpStatus(response.code)
            }
            val raw = response.body?.string().orEmpty()
            val decoded = ClipNestJson.json.decodeFromString(RecentResponse.serializer(), raw)
            decoded.envelopes
        }
    }

    private fun Request.Builder.applyAuth(token: String?): Request.Builder {
        val trimmed = token?.trim()
        if (!trimmed.isNullOrEmpty()) {
            header(ROOM_AUTH_HEADER, trimmed)
        }
        return this
    }

    private fun <T> executeWithSafeRedirects(
        initialRequest: Request,
        handler: (okhttp3.Response) -> T
    ): T {
        var currentRequest = initialRequest
        var redirects = 0
        while (true) {
            httpClient.newCall(currentRequest).execute().use { response ->
                if (response.isRedirect && redirects < 3) {
                    val location = response.header("Location")
                        ?: return handler(response)
                    val targetUrl = currentRequest.url.resolve(location)
                        ?: throw RelayBlobException.DisallowedRedirect(location)
                    if (!RelayEndpoint.allowsRedirect(currentRequest.url.toString(), targetUrl.toString())) {
                        throw RelayBlobException.DisallowedRedirect(targetUrl.toString())
                    }
                    currentRequest = currentRequest.newBuilder().url(targetUrl).build()
                    redirects++
                } else {
                    return handler(response)
                }
            }
        }
    }

    companion object {
        const val ROOM_AUTH_HEADER = "X-ClipNest-Room-Auth"
        private val OCTET_STREAM = "application/octet-stream".toMediaType()
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()

        fun create(
            relayBaseUrl: String,
            roomAuthToken: String? = null,
            baseClient: OkHttpClient = defaultClient()
        ): RelayBlobClient? {
            val validated = RelayEndpoint.validate(relayBaseUrl) ?: return null
            val safeClient = baseClient.newBuilder()
                .followRedirects(false)
                .followSslRedirects(false)
                .build()
            return RelayBlobClient(validated, roomAuthToken, safeClient)
        }

        private fun defaultClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(120, TimeUnit.SECONDS)
            .writeTimeout(120, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
    }
}
