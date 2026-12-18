package app.fawen.clipnest.sync

import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

enum class RelayConnectionState {
    OFF,
    CONNECTING,
    CONNECTED,
    RECONNECTING
}

sealed class IncomingRelayFrame {
    data class Envelope(val envelope: SyncEnvelope) : IncomingRelayFrame()
    data object Pong : IncomingRelayFrame()
    data object Ignored : IncomingRelayFrame()
}

/**
 * OkHttp WebSocket Relay transport matching Swift `RelayTransport.swift`:
 * - Connects to `/ws?room=<roomID>&device=<deviceID>` with `X-ClipNest-Room-Auth` header
 * - Periodic JSON `{"type":"ping"}` keepalive (25s default) and `{"type":"pong"}` liveness check
 * - Exponential backoff auto-reconnect (1s -> 30s cap)
 */
class RelayTransport(
    private val baseUrl: String,
    private val roomID: String,
    private val deviceID: String,
    private val roomAuthToken: String? = null,
    private val okHttpClient: OkHttpClient = defaultWebSocketClient(),
    private val pingIntervalMs: Long = 25_000L,
    private val initialReconnectDelayMs: Long = 1_000L,
    private val maxReconnectDelayMs: Long = 30_000L
) {
    @Serializable
    private data class ControlFrame(val type: String)

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val running = AtomicBoolean(false)
    private val reconnectAttempt = AtomicInteger(0)
    private val unansweredPings = AtomicInteger(0)
    private val lastSeenSentAtMs = AtomicLong(0L)

    private val _connectionState = MutableStateFlow(RelayConnectionState.OFF)
    val connectionState: StateFlow<RelayConnectionState> = _connectionState.asStateFlow()

    private val _incoming = MutableSharedFlow<SyncEnvelope>(extraBufferCapacity = 64)
    val incoming: SharedFlow<SyncEnvelope> = _incoming.asSharedFlow()

    @Volatile
    private var activeWebSocket: WebSocket? = null
    private var pingJob: Job? = null
    private var reconnectJob: Job? = null

    val isConnected: Boolean
        get() = _connectionState.value == RelayConnectionState.CONNECTED && activeWebSocket != null

    fun start() {
        val validated = RelayEndpoint.validate(baseUrl)
            ?: throw IllegalArgumentException("Invalid Relay URL: $baseUrl")
        if (!running.compareAndSet(false, true)) return
        reconnectAttempt.set(0)
        connectNow(validated, isReconnect = false)
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) {
            _connectionState.value = RelayConnectionState.OFF
            return
        }
        pingJob?.cancel()
        pingJob = null
        reconnectJob?.cancel()
        reconnectJob = null
        val ws = activeWebSocket
        activeWebSocket = null
        ws?.close(1001, "Client stopped")
        _connectionState.value = RelayConnectionState.OFF
    }

    fun send(envelope: SyncEnvelope): Boolean {
        val ws = activeWebSocket ?: return false
        if (_connectionState.value != RelayConnectionState.CONNECTED) return false
        val encoded = ClipNestJson.json.encodeToString(envelope).toByteArray(Charsets.UTF_8)
        val ok = ws.send(encoded.toByteString())
        if (ok) {
            reconnectAttempt.set(0)
        }
        return ok
    }

    private fun connectNow(validated: RelayEndpoint.ValidatedUrl, isReconnect: Boolean) {
        if (!running.get()) return
        _connectionState.value = if (isReconnect) RelayConnectionState.RECONNECTING else RelayConnectionState.CONNECTING
        unansweredPings.set(0)

        val sinceCursor = lastSeenSentAtMs.get().takeIf { it > 0L }
        val wsUrl = validated.toWebSocketUrl(
            roomID = roomID,
            deviceID = deviceID,
            sinceMs = sinceCursor,
            replayLimit = DEFAULT_REPLAY_LIMIT
        )
        val reqBuilder = Request.Builder().url(wsUrl)
        val trimmedAuth = roomAuthToken?.trim()
        if (!trimmedAuth.isNullOrEmpty()) {
            reqBuilder.header(RelayBlobClient.ROOM_AUTH_HEADER, trimmedAuth)
        }

        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (!running.get() || activeWebSocket !== webSocket) {
                    webSocket.close(1001, "Stale socket")
                    return
                }
                reconnectAttempt.set(0)
                unansweredPings.set(0)
                _connectionState.value = RelayConnectionState.CONNECTED
                startPingLoop(webSocket)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (activeWebSocket !== webSocket) return
                handleFrame(parseIncomingText(text))
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                if (activeWebSocket !== webSocket) return
                handleFrame(parseIncomingBytes(bytes.toByteArray()))
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                handleDisconnect(webSocket, validated)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                handleDisconnect(webSocket, validated)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                handleDisconnect(webSocket, validated)
            }
        }

        val ws = okHttpClient.newWebSocket(reqBuilder.build(), listener)
        activeWebSocket = ws
    }

    private fun handleFrame(frame: IncomingRelayFrame) {
        unansweredPings.set(0)
        when (frame) {
            is IncomingRelayFrame.Envelope -> {
                reconnectAttempt.set(0)
                val boundedSentMs = minOf(frame.envelope.sentAt.toEpochMilli(), System.currentTimeMillis())
                lastSeenSentAtMs.updateAndGet { prev -> maxOf(prev, boundedSentMs) }
                _incoming.tryEmit(frame.envelope)
            }
            IncomingRelayFrame.Pong -> {
                reconnectAttempt.set(0)
            }
            IncomingRelayFrame.Ignored -> Unit
        }
    }

    private fun startPingLoop(webSocket: WebSocket) {
        pingJob?.cancel()
        if (pingIntervalMs <= 0L) return
        pingJob = scope.launch {
            while (isActive && running.get() && activeWebSocket === webSocket) {
                delay(pingIntervalMs)
                if (!running.get() || activeWebSocket !== webSocket) break
                val missed = unansweredPings.getAndIncrement()
                if (missed >= 2) {
                    webSocket.cancel()
                    break
                }
                val sent = webSocket.send(PING_FRAME_TEXT)
                if (!sent) {
                    webSocket.cancel()
                    break
                }
            }
        }
    }

    private fun handleDisconnect(webSocket: WebSocket, validated: RelayEndpoint.ValidatedUrl) {
        if (activeWebSocket !== webSocket) return
        activeWebSocket = null
        pingJob?.cancel()
        pingJob = null

        if (!running.get()) {
            _connectionState.value = RelayConnectionState.OFF
            return
        }

        _connectionState.value = RelayConnectionState.RECONNECTING
        val attempt = reconnectAttempt.getAndIncrement()
        val backoffMs = reconnectDelayMs(attempt, initialReconnectDelayMs, maxReconnectDelayMs)
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            delay(backoffMs)
            if (running.get()) {
                connectNow(validated, isReconnect = true)
            }
        }
    }

    companion object {
        const val PING_FRAME_TEXT = """{"type":"ping"}"""
        const val DEFAULT_REPLAY_LIMIT = 5

        fun reconnectDelayMs(
            attempt: Int,
            initialMs: Long = 1_000L,
            maxMs: Long = 30_000L
        ): Long {
            val clamped = attempt.coerceIn(0, 16)
            val multiplier = 1L shl clamped
            val candidate = initialMs.coerceAtLeast(0L) * multiplier
            return candidate.coerceAtMost(maxMs.coerceAtLeast(initialMs))
        }

        fun parseIncomingText(text: String): IncomingRelayFrame =
            parseIncomingBytes(text.toByteArray(Charsets.UTF_8))

        fun parseIncomingBytes(data: ByteArray): IncomingRelayFrame {
            val utf8 = data.toString(Charsets.UTF_8)
            val control = runCatching {
                ClipNestJson.json.decodeFromString(ControlFrame.serializer(), utf8)
            }.getOrNull()
            if (control?.type == "pong") {
                return IncomingRelayFrame.Pong
            }
            val envelope = runCatching {
                ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), utf8)
            }.getOrNull()
            return if (envelope != null) {
                IncomingRelayFrame.Envelope(envelope)
            } else {
                IncomingRelayFrame.Ignored
            }
        }

        private fun defaultWebSocketClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
    }
}
