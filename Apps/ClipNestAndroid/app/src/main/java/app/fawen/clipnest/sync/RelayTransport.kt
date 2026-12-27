package app.fawen.clipnest.sync

import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import okhttp3.*
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.*

enum class RelayConnectionState { OFF, CONNECTING, CONNECTED, RECONNECTING }

sealed class IncomingRelayFrame {
    data class Envelope(val envelope: SyncEnvelope) : IncomingRelayFrame()
    data object Pong : IncomingRelayFrame()
    data object Ignored : IncomingRelayFrame()
}

/** OkHttp WebSocket Relay transport with keepalive ping/pong and exponential backoff auto-reconnect. */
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
    @Serializable private data class ControlFrame(val type: String)

    private val running = AtomicBoolean(false)
    private val reconnectAttempt = AtomicInteger(0)
    private val unansweredPings = AtomicInteger(0)
    private val lastSeenSentAtMs = AtomicLong(0L)
    private val connectionGen = AtomicLong(0L)
    private var scope: CoroutineScope? = null
    @Volatile private var activeWebSocket: WebSocket? = null
    private var pingJob: Job? = null
    private var reconnectJob: Job? = null

    private val _connectionState = MutableStateFlow(RelayConnectionState.OFF); val connectionState: StateFlow<RelayConnectionState> = _connectionState
    private val _incoming = MutableSharedFlow<SyncEnvelope>(extraBufferCapacity = 64); val incoming: SharedFlow<SyncEnvelope> = _incoming
    val isConnected: Boolean get() = _connectionState.value == RelayConnectionState.CONNECTED && activeWebSocket != null

    fun start() {
        val validated = RelayEndpoint.validate(baseUrl) ?: throw IllegalArgumentException("Invalid Relay URL: $baseUrl")
        if (!running.compareAndSet(false, true)) return
        scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        reconnectAttempt.set(0)
        connectNow(validated, false)
    }

    fun stop() {
        connectionGen.incrementAndGet()
        val wasRunning = running.getAndSet(false)
        pingJob?.cancel(); pingJob = null; reconnectJob?.cancel(); reconnectJob = null
        activeWebSocket?.close(1001, "Client stopped"); activeWebSocket = null
        if (wasRunning) { scope?.cancel(); scope = null }
        _connectionState.value = RelayConnectionState.OFF
    }

    fun send(envelope: SyncEnvelope): Boolean {
        val ws = activeWebSocket.takeIf { _connectionState.value == RelayConnectionState.CONNECTED } ?: return false
        return ws.send(ClipNestJson.json.encodeToString(envelope).toByteArray().toByteString()).also { if (it) reconnectAttempt.set(0) }
    }

    private fun connectNow(validated: RelayEndpoint.ValidatedUrl, isReconnect: Boolean) {
        if (!running.get()) return
        val gen = connectionGen.incrementAndGet()
        _connectionState.value = if (isReconnect) RelayConnectionState.RECONNECTING else RelayConnectionState.CONNECTING
        unansweredPings.set(0)
        val wsUrl = validated.toWebSocketUrl(roomID, deviceID, lastSeenSentAtMs.get().takeIf { it > 0L }, DEFAULT_REPLAY_LIMIT)
        val request = Request.Builder().url(wsUrl).apply {
            roomAuthToken?.trim()?.takeIf { it.isNotEmpty() }?.let { header(RelayBlobClient.ROOM_AUTH_HEADER, it) }
        }.build()
        activeWebSocket = okHttpClient.newWebSocket(request, object : WebSocketListener() {
            private fun isCurrent() = running.get() && connectionGen.get() == gen
            override fun onOpen(ws: WebSocket, response: Response) {
                if (!isCurrent()) { ws.close(1001, "Stale socket"); return }
                activeWebSocket = ws; reconnectAttempt.set(0); unansweredPings.set(0)
                _connectionState.value = RelayConnectionState.CONNECTED
                startPingLoop(ws, gen)
            }
            override fun onMessage(ws: WebSocket, text: String) { if (isCurrent()) handleFrame(parseIncomingText(text)) }
            override fun onMessage(ws: WebSocket, bytes: ByteString) { if (isCurrent()) handleFrame(parseIncomingBytes(bytes.toByteArray())) }
            override fun onClosing(ws: WebSocket, code: Int, reason: String) { ws.close(1000, null); handleDisconnect(gen, validated) }
            override fun onClosed(ws: WebSocket, code: Int, reason: String) = handleDisconnect(gen, validated)
            override fun onFailure(ws: WebSocket, t: Throwable, response: Response?) = handleDisconnect(gen, validated)
        })
    }

    private fun handleFrame(frame: IncomingRelayFrame) {
        unansweredPings.set(0)
        when (frame) {
            is IncomingRelayFrame.Envelope -> {
                reconnectAttempt.set(0)
                val bounded = minOf(frame.envelope.sentAt.toEpochMilli(), System.currentTimeMillis())
                lastSeenSentAtMs.updateAndGet { maxOf(it, bounded) }
                _incoming.tryEmit(frame.envelope)
            }
            IncomingRelayFrame.Pong -> reconnectAttempt.set(0)
            IncomingRelayFrame.Ignored -> Unit
        }
    }

    private fun startPingLoop(ws: WebSocket, gen: Long) {
        pingJob?.cancel()
        if (pingIntervalMs <= 0L) return
        pingJob = scope?.launch {
            while (isActive && running.get() && connectionGen.get() == gen) {
                delay(pingIntervalMs)
                if (!running.get() || connectionGen.get() != gen) break
                if (unansweredPings.getAndIncrement() >= 2 || !ws.send(PING_FRAME_TEXT)) { ws.cancel(); break }
            }
        }
    }

    private fun handleDisconnect(gen: Long, validated: RelayEndpoint.ValidatedUrl) {
        if (connectionGen.get() != gen) return
        activeWebSocket = null; pingJob?.cancel(); pingJob = null
        if (!running.get()) { _connectionState.value = RelayConnectionState.OFF; return }
        _connectionState.value = RelayConnectionState.RECONNECTING
        val backoff = reconnectDelayMs(reconnectAttempt.getAndIncrement(), initialReconnectDelayMs, maxReconnectDelayMs)
        reconnectJob?.cancel()
        reconnectJob = scope?.launch {
            delay(backoff)
            if (running.get() && connectionGen.get() == gen) connectNow(validated, true)
        }
    }

    companion object {
        const val PING_FRAME_TEXT = """{"type":"ping"}"""
        const val DEFAULT_REPLAY_LIMIT = 5
        fun reconnectDelayMs(attempt: Int, initialMs: Long = 1_000L, maxMs: Long = 30_000L) =
            (initialMs.coerceAtLeast(0L) * (1L shl attempt.coerceIn(0, 16))).coerceAtMost(maxMs.coerceAtLeast(initialMs))
        fun parseIncomingBytes(data: ByteArray) = parseIncomingText(data.toString(Charsets.UTF_8))
        fun parseIncomingText(text: String): IncomingRelayFrame {
            if ("\"type\"" in text && runCatching { ClipNestJson.json.decodeFromString(ControlFrame.serializer(), text) }.getOrNull()?.type == "pong") {
                return IncomingRelayFrame.Pong
            }
            return runCatching { ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), text) }.getOrNull()
                ?.let(IncomingRelayFrame::Envelope) ?: IncomingRelayFrame.Ignored
        }
        private fun defaultWebSocketClient() = RelayEndpoint.sharedOkHttpClient.newBuilder()
            .readTimeout(0, TimeUnit.MILLISECONDS).writeTimeout(30, TimeUnit.SECONDS).build()
    }
}
