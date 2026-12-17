package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.crypto.LanSessionCredentials
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.encodeToString
import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.*
import java.security.interfaces.ECPublicKey
import java.security.spec.*
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class LanV2Exception(message: String, cause: Throwable? = null) : Exception(message, cause)

/**
 * Cross-platform authenticated & forward-secret LAN protocol (`CNL2`):
 * P-256 ECDH + HMAC-SHA256 PSK auth + HKDF-SHA256 keys + framed AES-256-GCM records.
 * Byte-for-byte compatible with Apple Swift, Go, and HarmonyOS.
 */
object LanV2Protocol {
    val MAGIC: ByteArray = byteArrayOf(0x43, 0x4E, 0x4C, 0x32)
    const val VERSION: Byte = 0x02
    const val PUBLIC_KEY_BYTES = 65
    const val NONCE_BYTES = 32
    const val MAC_BYTES = 32
    const val HELLO_BYTES = 4 + 1 + PUBLIC_KEY_BYTES + NONCE_BYTES + MAC_BYTES // 134
    const val GCM_TAG_BYTES = 16
    const val MAX_CIPHERTEXT_FRAME_SIZE = LanFrameCodec.MAX_FRAME_SIZE + GCM_TAG_BYTES

    private val C2S_AUTH = "clipnest.lan.v2.c2s".toByteArray(Charsets.UTF_8)
    private val S2C_AUTH = "clipnest.lan.v2.s2c".toByteArray(Charsets.UTF_8)
    private val C2S_KEY = "clipnest.lan.v2.key.c2s".toByteArray(Charsets.UTF_8)
    private val S2C_KEY = "clipnest.lan.v2.key.s2c".toByteArray(Charsets.UTF_8)
    private val C2S_IV = "clipnest.lan.v2.iv.c2s".toByteArray(Charsets.UTF_8)
    private val S2C_IV = "clipnest.lan.v2.iv.s2c".toByteArray(Charsets.UTF_8)

    private val rng = SecureRandom()
    private val p256Spec: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
            .getParameterSpec(ECParameterSpec::class.java)
    }

    data class ClientHelloState(
        val keyPair: KeyPair,
        val publicKeyX963: ByteArray,
        val clientNonce: ByteArray,
        val wireMessage: ByteArray
    )

    data class ServerHandshakeResult(val serverHelloWire: ByteArray, val session: LanV2Session)

    fun generateEphemeralKeyPair(): KeyPair = KeyPairGenerator.getInstance("EC")
        .apply { initialize(ECGenParameterSpec("secp256r1"), rng) }.generateKeyPair()

    fun randomBytes(count: Int): ByteArray = ByteArray(count).also { rng.nextBytes(it) }

    fun makeClientHello(
        psk: ByteArray,
        keyPair: KeyPair = generateEphemeralKeyPair(),
        clientNonce: ByteArray = randomBytes(NONCE_BYTES)
    ): ClientHelloState {
        if (clientNonce.size != NONCE_BYTES) throw LanV2Exception("Invalid client nonce")
        val pub = encodeUncompressedPublicKey(keyPair.public as ECPublicKey)
        val mac = hmac(psk, C2S_AUTH, pub, clientNonce)
        return ClientHelloState(keyPair, pub, clientNonce, packHello(pub, clientNonce, mac))
    }

    fun processClientHello(
        clientHelloWire: ByteArray,
        psk: ByteArray,
        serverKeyPair: KeyPair = generateEphemeralKeyPair(),
        serverNonce: ByteArray = randomBytes(NONCE_BYTES)
    ): ServerHandshakeResult {
        if (serverNonce.size != NONCE_BYTES) throw LanV2Exception("Invalid server nonce")
        val (clientPub, clientNonce, clientAuth) = parseHello(clientHelloWire)
        if (!MessageDigest.isEqual(clientAuth, hmac(psk, C2S_AUTH, clientPub, clientNonce))) {
            throw LanV2Exception("CNL2 client PSK auth failed")
        }
        val peerKey = decodeUncompressedPublicKey(clientPub)
        val serverPub = encodeUncompressedPublicKey(serverKeyPair.public as ECPublicKey)
        val transcript = transcript(clientPub, clientNonce, serverPub, serverNonce)
        val serverAuth = hmac(psk, S2C_AUTH, transcript)
        val shared = ecdh(serverKeyPair, peerKey)
        return ServerHandshakeResult(packHello(serverPub, serverNonce, serverAuth), deriveSession(shared, psk, transcript, false))
    }

    fun finishClientHandshake(clientState: ClientHelloState, serverHelloWire: ByteArray, psk: ByteArray): LanV2Session {
        val (serverPub, serverNonce, serverAuth) = parseHello(serverHelloWire)
        val transcript = transcript(clientState.publicKeyX963, clientState.clientNonce, serverPub, serverNonce)
        if (!MessageDigest.isEqual(serverAuth, hmac(psk, S2C_AUTH, transcript))) {
            throw LanV2Exception("CNL2 server PSK auth failed")
        }
        return deriveSession(ecdh(clientState.keyPair, decodeUncompressedPublicKey(serverPub)), psk, transcript, true)
    }

    private fun packHello(pub: ByteArray, nonce: ByteArray, mac: ByteArray): ByteArray = ByteArray(HELLO_BYTES).apply {
        System.arraycopy(MAGIC, 0, this, 0, 4); this[4] = VERSION
        System.arraycopy(pub, 0, this, 5, PUBLIC_KEY_BYTES)
        System.arraycopy(nonce, 0, this, 70, NONCE_BYTES)
        System.arraycopy(mac, 0, this, 102, MAC_BYTES)
    }

    private fun parseHello(wire: ByteArray): Triple<ByteArray, ByteArray, ByteArray> {
        if (wire.size != HELLO_BYTES || wire[0] != MAGIC[0] || wire[1] != MAGIC[1] ||
            wire[2] != MAGIC[2] || wire[3] != MAGIC[3] || wire[4] != VERSION
        ) throw LanV2Exception("Invalid CNL2 hello")
        val pub = wire.copyOfRange(5, 70)
        if (pub[0] != 0x04.toByte()) throw LanV2Exception("Invalid P-256 public key")
        return Triple(pub, wire.copyOfRange(70, 102), wire.copyOfRange(102, HELLO_BYTES))
    }

    private fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256"))
        for (p in parts) update(p)
        doFinal()
    }

    private fun transcript(cPub: ByteArray, cNonce: ByteArray, sPub: ByteArray, sNonce: ByteArray): ByteArray =
        ByteArray(5 + 2 * (PUBLIC_KEY_BYTES + NONCE_BYTES)).apply {
            System.arraycopy(MAGIC, 0, this, 0, 4); this[4] = VERSION
            System.arraycopy(cPub, 0, this, 5, PUBLIC_KEY_BYTES)
            System.arraycopy(cNonce, 0, this, 70, NONCE_BYTES)
            System.arraycopy(sPub, 0, this, 102, PUBLIC_KEY_BYTES)
            System.arraycopy(sNonce, 0, this, 167, NONCE_BYTES)
        }

    private fun deriveSession(shared: ByteArray, psk: ByteArray, transcript: ByteArray, isClient: Boolean): LanV2Session {
        val ikm = shared + psk
        val salt = MessageDigest.getInstance("SHA-256").digest(transcript)
        val c2sKey = E2EECrypto.hkdfSha256(ikm, salt, C2S_KEY, 32)
        val s2cKey = E2EECrypto.hkdfSha256(ikm, salt, S2C_KEY, 32)
        val c2sIV = E2EECrypto.hkdfSha256(ikm, salt, C2S_IV, 4)
        val s2cIV = E2EECrypto.hkdfSha256(ikm, salt, S2C_IV, 4)
        return LanV2Session(
            if (isClient) c2sKey else s2cKey, if (isClient) c2sIV else s2cIV,
            if (isClient) s2cKey else c2sKey, if (isClient) s2cIV else c2sIV
        )
    }

    private fun ecdh(kp: KeyPair, peer: ECPublicKey): ByteArray = KeyAgreement.getInstance("ECDH").run {
        init(kp.private); doPhase(peer, true); normalize32(generateSecret())
    }

    fun encodeUncompressedPublicKey(key: ECPublicKey): ByteArray = ByteArray(PUBLIC_KEY_BYTES).apply {
        this[0] = 0x04
        System.arraycopy(normalize32(key.w.affineX.toByteArray()), 0, this, 1, 32)
        System.arraycopy(normalize32(key.w.affineY.toByteArray()), 0, this, 33, 32)
    }

    fun decodeUncompressedPublicKey(bytes: ByteArray): ECPublicKey {
        if (bytes.size != PUBLIC_KEY_BYTES || bytes[0] != 0x04.toByte()) throw LanV2Exception("Invalid P-256 public key")
        val spec = ECPublicKeySpec(ECPoint(BigInteger(1, bytes.copyOfRange(1, 33)), BigInteger(1, bytes.copyOfRange(33, 65))), p256Spec)
        return runCatching { KeyFactory.getInstance("EC").generatePublic(spec) as ECPublicKey }
            .getOrElse { throw LanV2Exception("Failed to decode P-256 public key", it) }
    }

    private fun normalize32(raw: ByteArray): ByteArray = when {
        raw.size == 32 -> raw
        raw.size == 33 && raw[0] == 0.toByte() -> raw.copyOfRange(1, 33)
        raw.size < 32 -> ByteArray(32).also { System.arraycopy(raw, 0, it, 32 - raw.size, raw.size) }
        else -> throw LanV2Exception("Unexpected P-256 length: ${raw.size}")
    }
}

class LanV2Session(
    sendKey: ByteArray,
    private val sendNonceBase: ByteArray,
    recvKey: ByteArray,
    private val recvNonceBase: ByteArray
) {
    private val sendLock = Any()
    private val recvLock = Any()
    private val sendKeySpec = SecretKeySpec(sendKey, "AES")
    private val recvKeySpec = SecretKeySpec(recvKey, "AES")
    private val sendCipher = Cipher.getInstance("AES/GCM/NoPadding")
    private val recvCipher = Cipher.getInstance("AES/GCM/NoPadding")
    private var sendSeq = 0L
    private var recvSeq = 0L

    fun sealFramedRecord(plaintext: ByteArray): ByteArray {
        if (plaintext.isEmpty() || plaintext.size > LanFrameCodec.MAX_FRAME_SIZE) {
            throw LanV2Exception("Invalid plaintext length: ${plaintext.size}")
        }
        synchronized(sendLock) {
            if (sendSeq == Long.MAX_VALUE) throw LanV2Exception("CNL2 send sequence exhausted")
            val seq = sendSeq++
            sendCipher.init(Cipher.ENCRYPT_MODE, sendKeySpec, GCMParameterSpec(128, nonce(sendNonceBase, seq)))
            sendCipher.updateAAD(aad(seq, plaintext.size))
            val ct = sendCipher.doFinal(plaintext)
            return ByteBuffer.allocate(4 + ct.size).order(ByteOrder.BIG_ENDIAN).putInt(ct.size).put(ct).array()
        }
    }

    fun openRecordBody(body: ByteArray): ByteArray {
        if (body.size <= LanV2Protocol.GCM_TAG_BYTES || body.size > LanV2Protocol.MAX_CIPHERTEXT_FRAME_SIZE) {
            throw LanV2Exception("Invalid CNL2 frame length: ${body.size}")
        }
        synchronized(recvLock) {
            if (recvSeq == Long.MAX_VALUE) throw LanV2Exception("CNL2 recv sequence exhausted")
            val seq = recvSeq++
            recvCipher.init(Cipher.DECRYPT_MODE, recvKeySpec, GCMParameterSpec(128, nonce(recvNonceBase, seq)))
            recvCipher.updateAAD(aad(seq, body.size - LanV2Protocol.GCM_TAG_BYTES))
            return try { recvCipher.doFinal(body) } catch (e: Exception) { throw LanV2Exception("CNL2 decryption failed", e) }
        }
    }

    private fun nonce(base: ByteArray, seq: Long): ByteArray =
        ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).put(base, 0, 4).putLong(seq).array()

    private fun aad(seq: Long, len: Int): ByteArray =
        ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).putLong(seq).putInt(len).array()
}

class LanV2Transport(
    private val deviceID: String,
    private val credentials: LanSessionCredentials,
    private val onPeerReady: (suspend () -> Unit)? = null
) {
    private data class PeerSession(
        val id: String,
        val peerKey: String,
        val socket: Socket,
        val output: OutputStream,
        val cipher: LanV2Session,
        val writeLock: Any = Any(),
        var readerJob: Job? = null
    )

    private val running = AtomicBoolean(false)
    private var scope: CoroutineScope? = null
    private var serverSocket: ServerSocket? = null
    private val sessionsById = ConcurrentHashMap<String, PeerSession>()
    private val peerKeyToSessionId = ConcurrentHashMap<String, String>()
    private val connectingPeerKeys = ConcurrentHashMap.newKeySet<String>()

    private val _incoming = MutableSharedFlow<SyncEnvelope>(extraBufferCapacity = 64)
    val incoming: SharedFlow<SyncEnvelope> = _incoming.asSharedFlow()
    private val _connectedPeerCount = MutableStateFlow(0)
    val connectedPeerCount: StateFlow<Int> = _connectedPeerCount.asStateFlow()

    val listeningPort: Int get() = serverSocket?.localPort ?: 0
    val isAvailable: Boolean get() = sessionsById.isNotEmpty()

    fun start(): Int {
        if (!running.compareAndSet(false, true)) return listeningPort
        val activeScope = CoroutineScope(SupervisorJob() + Dispatchers.IO).also { scope = it }
        val server = ServerSocket(0).also { serverSocket = it }
        activeScope.launch {
            while (running.get() && isActive) {
                val client = try { server.accept() } catch (_: Exception) { break }
                activeScope.launch { handleInbound(client) }
            }
        }
        return server.localPort
    }

    fun stop() {
        running.set(false)
        runCatching { serverSocket?.close() }; serverSocket = null
        sessionsById.keys.toList().forEach(::removeSession)
        connectingPeerKeys.clear()
        scope?.cancel(); scope = null
        _connectedPeerCount.value = 0
    }

    fun connectAsync(host: String, port: Int, peerKey: String = "$host:$port") {
        if (!running.get() || host.isBlank() || port <= 0 || peerKeyToSessionId.containsKey(peerKey) ||
            sessionsById.size >= MAX_CONNECTIONS || !connectingPeerKeys.add(peerKey)
        ) return
        scope?.launch {
            try { handshakeOutbound(host, port, peerKey) } catch (_: Exception) {} finally { connectingPeerKeys.remove(peerKey) }
        }
    }

    suspend fun connect(host: String, port: Int): Unit = withContext(Dispatchers.IO) {
        if (!running.get()) throw LanV2Exception("LanV2Transport is not running")
        val peerKey = "$host:$port"
        if (!peerKeyToSessionId.containsKey(peerKey)) handshakeOutbound(host, port, peerKey)
    }

    suspend fun send(envelope: SyncEnvelope): Boolean = withContext(Dispatchers.IO) {
        val active = sessionsById.values.toList()
        if (active.isEmpty() || !envelope.roomID.equals(credentials.roomID, ignoreCase = true)) return@withContext false
        val payload = ClipNestJson.json.encodeToString(envelope).toByteArray(Charsets.UTF_8)
        coroutineScope {
            active.map { s ->
                async(Dispatchers.IO) {
                    try {
                        val framed = s.cipher.sealFramedRecord(payload)
                        synchronized(s.writeLock) { s.output.write(framed); s.output.flush() }
                        true
                    } catch (_: Exception) {
                        removeSession(s.id); false
                    }
                }
            }.awaitAll().any { it }
        }
    }

    private fun configureSocket(socket: Socket) {
        socket.tcpNoDelay = true
        socket.keepAlive = true
        socket.soTimeout = HANDSHAKE_TIMEOUT_MS
    }

    private fun handshakeOutbound(host: String, port: Int, peerKey: String) {
        val socket = Socket()
        try {
            configureSocket(socket)
            socket.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()
            val state = LanV2Protocol.makeClientHello(credentials.preSharedKey)
            output.write(state.wireMessage); output.flush()
            val serverHello = ByteArray(LanV2Protocol.HELLO_BYTES).also { input.readFully(it) }
            val cipher = LanV2Protocol.finishClientHandshake(state, serverHello, credentials.preSharedKey)
            socket.soTimeout = 0
            registerSession(peerKey, socket, input, output, cipher)
        } catch (e: Exception) {
            runCatching { socket.close() }; throw e
        }
    }

    private fun handleInbound(socket: Socket) {
        if (!running.get() || sessionsById.size >= MAX_CONNECTIONS) { runCatching { socket.close() }; return }
        val peerKey = "inbound:${socket.inetAddress?.hostAddress ?: "unknown"}:${socket.port}"
        try {
            configureSocket(socket)
            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()
            val clientHello = ByteArray(LanV2Protocol.HELLO_BYTES).also { input.readFully(it) }
            val result = LanV2Protocol.processClientHello(clientHello, credentials.preSharedKey)
            output.write(result.serverHelloWire); output.flush()
            socket.soTimeout = 0
            registerSession(peerKey, socket, input, output, result.session)
        } catch (_: Exception) {
            runCatching { socket.close() }
        }
    }

    private fun registerSession(peerKey: String, socket: Socket, input: DataInputStream, output: OutputStream, cipher: LanV2Session) {
        if (!running.get()) { runCatching { socket.close() }; return }
        val id = UUID.randomUUID().toString()
        val session = PeerSession(id, peerKey, socket, output, cipher)
        sessionsById[id] = session; peerKeyToSessionId[peerKey] = id
        _connectedPeerCount.value = sessionsById.size

        session.readerJob = scope?.launch {
            try {
                while (running.get() && isActive) {
                    val len = input.readInt()
                    if (len <= LanV2Protocol.GCM_TAG_BYTES || len > LanV2Protocol.MAX_CIPHERTEXT_FRAME_SIZE) break
                    val body = ByteArray(len).also { input.readFully(it) }
                    val env = ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), cipher.openRecordBody(body).toString(Charsets.UTF_8))
                    if (!env.roomID.equals(credentials.roomID, ignoreCase = true)) break
                    _incoming.emit(env)
                }
            } catch (_: EOFException) {
            } catch (_: Exception) {
            } finally {
                removeSession(id)
            }
        }
        onPeerReady?.let { cb -> scope?.launch { runCatching { cb() } } }
    }

    private fun removeSession(id: String) {
        val removed = sessionsById.remove(id) ?: return
        if (peerKeyToSessionId[removed.peerKey] == id) peerKeyToSessionId.remove(removed.peerKey)
        removed.readerJob?.cancel()
        runCatching { removed.socket.close() }
        _connectedPeerCount.value = sessionsById.size
    }

    companion object {
        private const val MAX_CONNECTIONS = 16
        private const val CONNECT_TIMEOUT_MS = 4_000
        private const val HANDSHAKE_TIMEOUT_MS = 5_000
    }
}
