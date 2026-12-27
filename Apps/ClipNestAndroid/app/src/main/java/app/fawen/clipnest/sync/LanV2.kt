package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.crypto.LanSessionCredentials
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.encodeToString
import java.io.*
import java.math.BigInteger
import java.net.*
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
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

sealed class LanFrameCodecException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class EmptyFrame : LanFrameCodecException("LAN frame payload is empty")
    class FrameTooLarge(val size: Int, val maxSize: Int) : LanFrameCodecException("LAN frame size $size exceeds limit $maxSize")
    class IncompleteHeader(val actualBytes: Int) : LanFrameCodecException("Incomplete LAN frame header: $actualBytes bytes")
    class IncompletePayload(val expectedBytes: Int, val actualBytes: Int) : LanFrameCodecException("Incomplete LAN frame payload: expected $expectedBytes, got $actualBytes")
    class InvalidPayload(cause: Throwable? = null) : LanFrameCodecException("Invalid SyncEnvelope payload in LAN frame", cause)
}

/** 4-byte big-endian length-prefixed framing codec matching Swift `LANFrameCodec.swift`. */
object LanFrameCodec {
    const val HEADER_BYTE_COUNT = 4
    const val MAX_FRAME_SIZE = 100 * 1024 * 1024

    fun encode(envelope: SyncEnvelope, maxFrameSize: Int = MAX_FRAME_SIZE) =
        encodePayload(ClipNestJson.json.encodeToString(envelope).toByteArray(), maxFrameSize)

    fun encodePayload(payload: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): ByteArray {
        validateLength(payload.size, maxFrameSize)
        return ByteBuffer.allocate(HEADER_BYTE_COUNT + payload.size).order(ByteOrder.BIG_ENDIAN).putInt(payload.size).put(payload).array()
    }

    fun decodeHeader(header: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): Int {
        if (header.size != HEADER_BYTE_COUNT) throw LanFrameCodecException.IncompleteHeader(header.size)
        return ByteBuffer.wrap(header).order(ByteOrder.BIG_ENDIAN).int.also { validateLength(it, maxFrameSize) }
    }

    fun decodePayload(payload: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): SyncEnvelope {
        validateLength(payload.size, maxFrameSize)
        return runCatching { ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), payload.toString(Charsets.UTF_8)) }
            .getOrElse { throw LanFrameCodecException.InvalidPayload(it) }
    }

    fun decodeFrame(frame: ByteArray, maxFrameSize: Int = MAX_FRAME_SIZE): SyncEnvelope {
        if (frame.size < HEADER_BYTE_COUNT) throw LanFrameCodecException.IncompleteHeader(frame.size)
        val len = decodeHeader(frame.copyOfRange(0, HEADER_BYTE_COUNT), maxFrameSize)
        val avail = frame.size - HEADER_BYTE_COUNT
        if (avail < len) throw LanFrameCodecException.IncompletePayload(len, avail)
        return decodePayload(frame.copyOfRange(HEADER_BYTE_COUNT, HEADER_BYTE_COUNT + len), maxFrameSize)
    }

    fun extractFrames(buffer: ByteArrayOutputStream, maxFrameSize: Int = MAX_FRAME_SIZE): List<SyncEnvelope> {
        val raw = buffer.toByteArray()
        val envelopes = mutableListOf<SyncEnvelope>()
        var offset = 0
        while (raw.size - offset >= HEADER_BYTE_COUNT) {
            val len = decodeHeader(raw.copyOfRange(offset, offset + HEADER_BYTE_COUNT), maxFrameSize)
            val total = HEADER_BYTE_COUNT + len
            if (raw.size - offset < total) break
            envelopes.add(decodePayload(raw.copyOfRange(offset + HEADER_BYTE_COUNT, offset + total), maxFrameSize))
            offset += total
        }
        if (offset > 0) {
            buffer.reset()
            if (offset < raw.size) buffer.write(raw, offset, raw.size - offset)
        }
        return envelopes
    }

    private fun validateLength(length: Int, maxFrameSize: Int) {
        if (length <= 0) throw LanFrameCodecException.EmptyFrame()
        if (length > maxFrameSize) throw LanFrameCodecException.FrameTooLarge(length, maxFrameSize)
    }
}

class LanV2Exception(message: String, cause: Throwable? = null) : Exception(message, cause)

/** Cross-platform authenticated forward-secret LAN protocol (`CNL2`: P-256 ECDH + PSK HMAC + AES-256-GCM). */
object LanV2Protocol {
    val MAGIC: ByteArray = byteArrayOf(0x43, 0x4E, 0x4C, 0x32)
    const val VERSION: Byte = 0x02
    const val PUBLIC_KEY_BYTES = 65
    const val NONCE_BYTES = 32
    const val MAC_BYTES = 32
    const val HELLO_BYTES = 4 + 1 + PUBLIC_KEY_BYTES + NONCE_BYTES + MAC_BYTES // 134
    const val GCM_TAG_BYTES = 16
    const val MAX_CIPHERTEXT_FRAME_SIZE = LanFrameCodec.MAX_FRAME_SIZE + GCM_TAG_BYTES

    private val rng = SecureRandom()
    private val p256Spec: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
            .getParameterSpec(ECParameterSpec::class.java)
    }

    data class ClientHelloState(val keyPair: KeyPair, val publicKeyX963: ByteArray, val clientNonce: ByteArray, val wireMessage: ByteArray)
    data class ServerHandshakeResult(val serverHelloWire: ByteArray, val session: LanV2Session)

    fun generateEphemeralKeyPair(): KeyPair =
        KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1"), rng) }.generateKeyPair()

    fun randomBytes(count: Int) = ByteArray(count).also(rng::nextBytes)

    fun makeClientHello(psk: ByteArray, keyPair: KeyPair = generateEphemeralKeyPair(), clientNonce: ByteArray = randomBytes(NONCE_BYTES)): ClientHelloState {
        if (clientNonce.size != NONCE_BYTES) throw LanV2Exception("Invalid client nonce")
        val pub = encodeUncompressedPublicKey(keyPair.public as ECPublicKey)
        val mac = E2EECrypto.hmacSha256(psk, "clipnest.lan.v2.c2s".toByteArray(), pub, clientNonce)
        return ClientHelloState(keyPair, pub, clientNonce, packHello(pub, clientNonce, mac))
    }

    fun processClientHello(
        clientHelloWire: ByteArray, psk: ByteArray,
        serverKeyPair: KeyPair = generateEphemeralKeyPair(), serverNonce: ByteArray = randomBytes(NONCE_BYTES)
    ): ServerHandshakeResult {
        if (serverNonce.size != NONCE_BYTES) throw LanV2Exception("Invalid server nonce")
        val (clientPub, clientNonce, clientAuth) = parseHello(clientHelloWire)
        verifyAuth(clientAuth, psk, "clipnest.lan.v2.c2s", "CNL2 client PSK auth failed", clientPub, clientNonce)
        val serverPub = encodeUncompressedPublicKey(serverKeyPair.public as ECPublicKey)
        val transcript = transcript(clientPub, clientNonce, serverPub, serverNonce)
        val serverAuth = E2EECrypto.hmacSha256(psk, "clipnest.lan.v2.s2c".toByteArray(), transcript)
        return ServerHandshakeResult(packHello(serverPub, serverNonce, serverAuth), deriveSession(ecdh(serverKeyPair, decodeUncompressedPublicKey(clientPub)), psk, transcript, false))
    }

    fun finishClientHandshake(clientState: ClientHelloState, serverHelloWire: ByteArray, psk: ByteArray): LanV2Session {
        val (serverPub, serverNonce, serverAuth) = parseHello(serverHelloWire)
        val transcript = transcript(clientState.publicKeyX963, clientState.clientNonce, serverPub, serverNonce)
        verifyAuth(serverAuth, psk, "clipnest.lan.v2.s2c", "CNL2 server PSK auth failed", transcript)
        return deriveSession(ecdh(clientState.keyPair, decodeUncompressedPublicKey(serverPub)), psk, transcript, true)
    }

    private fun verifyAuth(actual: ByteArray, psk: ByteArray, label: String, error: String, vararg parts: ByteArray) {
        if (!MessageDigest.isEqual(actual, E2EECrypto.hmacSha256(psk, label.toByteArray(), *parts))) throw LanV2Exception(error)
    }

    private fun packHello(pub: ByteArray, nonce: ByteArray, mac: ByteArray) =
        ByteBuffer.allocate(HELLO_BYTES).put(MAGIC).put(VERSION).put(pub).put(nonce).put(mac).array()

    private fun parseHello(wire: ByteArray): Triple<ByteArray, ByteArray, ByteArray> {
        if (wire.size != HELLO_BYTES || !wire.copyOfRange(0, 4).contentEquals(MAGIC) || wire[4] != VERSION) throw LanV2Exception("Invalid CNL2 hello")
        val pub = wire.copyOfRange(5, 70)
        if (pub[0] != 0x04.toByte()) throw LanV2Exception("Invalid P-256 public key")
        return Triple(pub, wire.copyOfRange(70, 102), wire.copyOfRange(102, HELLO_BYTES))
    }

    private fun transcript(cPub: ByteArray, cNonce: ByteArray, sPub: ByteArray, sNonce: ByteArray) =
        ByteBuffer.allocate(5 + 2 * (PUBLIC_KEY_BYTES + NONCE_BYTES)).put(MAGIC).put(VERSION).put(cPub).put(cNonce).put(sPub).put(sNonce).array()

    private fun deriveSession(shared: ByteArray, psk: ByteArray, transcript: ByteArray, isClient: Boolean): LanV2Session {
        val ikm = shared + psk
        val salt = MessageDigest.getInstance("SHA-256").digest(transcript)
        fun kdf(info: String, len: Int) = E2EECrypto.hkdfSha256(ikm, salt, info.toByteArray(), len)
        val c2sK = kdf("clipnest.lan.v2.key.c2s", 32); val s2cK = kdf("clipnest.lan.v2.key.s2c", 32)
        val c2sIv = kdf("clipnest.lan.v2.iv.c2s", 4); val s2cIv = kdf("clipnest.lan.v2.iv.s2c", 4)
        return if (isClient) LanV2Session(c2sK, c2sIv, s2cK, s2cIv) else LanV2Session(s2cK, s2cIv, c2sK, c2sIv)
    }

    private fun ecdh(kp: KeyPair, peer: ECPublicKey) = KeyAgreement.getInstance("ECDH").run {
        init(kp.private); doPhase(peer, true); normalize32(generateSecret())
    }

    fun encodeUncompressedPublicKey(key: ECPublicKey) = ByteBuffer.allocate(PUBLIC_KEY_BYTES)
        .put(0x04.toByte()).put(normalize32(key.w.affineX.toByteArray())).put(normalize32(key.w.affineY.toByteArray())).array()

    fun decodeUncompressedPublicKey(bytes: ByteArray): ECPublicKey {
        if (bytes.size != PUBLIC_KEY_BYTES || bytes[0] != 0x04.toByte()) throw LanV2Exception("Invalid P-256 public key")
        val spec = ECPublicKeySpec(ECPoint(BigInteger(1, bytes.copyOfRange(1, 33)), BigInteger(1, bytes.copyOfRange(33, 65))), p256Spec)
        return runCatching { KeyFactory.getInstance("EC").generatePublic(spec) as ECPublicKey }
            .getOrElse { throw LanV2Exception("Failed to decode P-256 public key", it) }
    }

    private fun normalize32(raw: ByteArray) = when {
        raw.size == 32 -> raw
        raw.size == 33 && raw[0] == 0.toByte() -> raw.copyOfRange(1, 33)
        raw.size < 32 -> ByteArray(32).also { System.arraycopy(raw, 0, it, 32 - raw.size, raw.size) }
        else -> throw LanV2Exception("Unexpected P-256 length: ${raw.size}")
    }
}

class LanV2Session(sendKey: ByteArray, private val sendNonceBase: ByteArray, recvKey: ByteArray, private val recvNonceBase: ByteArray) {
    private val sendLock = Any()
    private val recvLock = Any()
    private val sendKeySpec = SecretKeySpec(sendKey, "AES")
    private val recvKeySpec = SecretKeySpec(recvKey, "AES")
    private val sendCipher = Cipher.getInstance("AES/GCM/NoPadding")
    private val recvCipher = Cipher.getInstance("AES/GCM/NoPadding")
    private var sendSeq = 0L
    private var recvSeq = 0L

    fun sealFramedRecord(plaintext: ByteArray): ByteArray {
        if (plaintext.isEmpty() || plaintext.size > LanFrameCodec.MAX_FRAME_SIZE) throw LanV2Exception("Invalid plaintext length: ${plaintext.size}")
        synchronized(sendLock) {
            if (sendSeq == Long.MAX_VALUE) throw LanV2Exception("CNL2 send sequence exhausted")
            val ct = crypt(sendCipher, Cipher.ENCRYPT_MODE, sendKeySpec, sendNonceBase, sendSeq++, plaintext.size, plaintext)
            return ByteBuffer.allocate(4 + ct.size).order(ByteOrder.BIG_ENDIAN).putInt(ct.size).put(ct).array()
        }
    }

    fun openRecordBody(body: ByteArray): ByteArray {
        if (body.size <= LanV2Protocol.GCM_TAG_BYTES || body.size > LanV2Protocol.MAX_CIPHERTEXT_FRAME_SIZE) {
            throw LanV2Exception("Invalid CNL2 frame length: ${body.size}")
        }
        synchronized(recvLock) {
            if (recvSeq == Long.MAX_VALUE) throw LanV2Exception("CNL2 recv sequence exhausted")
            return runCatching {
                crypt(recvCipher, Cipher.DECRYPT_MODE, recvKeySpec, recvNonceBase, recvSeq++, body.size - LanV2Protocol.GCM_TAG_BYTES, body)
            }.getOrElse { throw LanV2Exception("CNL2 decryption failed", it) }
        }
    }

    private fun crypt(cipher: Cipher, mode: Int, key: SecretKeySpec, base: ByteArray, seq: Long, len: Int, input: ByteArray): ByteArray {
        val nonce = ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).put(base, 0, 4).putLong(seq).array()
        val aad = ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).putLong(seq).putInt(len).array()
        cipher.init(mode, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        return cipher.doFinal(input)
    }
}

class LanV2Transport(
    private val credentials: LanSessionCredentials,
    private val onPeerReady: (suspend () -> Unit)? = null
) {
    private data class PeerSession(
        val id: String, val peerKey: String, val socket: Socket, val output: OutputStream,
        val cipher: LanV2Session, val writeLock: Any = Any(), var readerJob: Job? = null
    )

    private val running = AtomicBoolean(false)
    private var scope: CoroutineScope? = null
    private var serverSocket: ServerSocket? = null
    private val sessionsById = ConcurrentHashMap<String, PeerSession>()
    private val peerKeyToSessionId = ConcurrentHashMap<String, String>()
    private val connectingPeerKeys = ConcurrentHashMap.newKeySet<String>()

    private val _incoming = MutableSharedFlow<SyncEnvelope>(extraBufferCapacity = 64)
    val incoming: SharedFlow<SyncEnvelope> = _incoming
    private val _connectedPeerCount = MutableStateFlow(0)
    val connectedPeerCount: StateFlow<Int> = _connectedPeerCount

    val listeningPort: Int get() = serverSocket?.localPort ?: 0
    val isAvailable: Boolean get() = sessionsById.isNotEmpty()

    fun start(): Int {
        if (!running.compareAndSet(false, true)) return listeningPort
        val activeScope = CoroutineScope(SupervisorJob() + Dispatchers.IO).also { scope = it }
        val server = ServerSocket(0).also { serverSocket = it }
        activeScope.launch {
            while (running.get() && isActive) {
                val client = runCatching { server.accept() }.getOrNull() ?: break
                activeScope.launch { handleInbound(client) }
            }
        }
        return server.localPort
    }

    fun stop() {
        running.set(false)
        runCatching { serverSocket?.close() }
        serverSocket = null
        sessionsById.keys.toList().forEach(::removeSession)
        connectingPeerKeys.clear()
        scope?.cancel()
        scope = null
        _connectedPeerCount.value = 0
    }

    fun connectAsync(host: String, port: Int, peerKey: String = "$host:$port") {
        if (!running.get() || host.isBlank() || port <= 0 || peerKeyToSessionId.containsKey(peerKey) ||
            sessionsById.size >= 16 || !connectingPeerKeys.add(peerKey)
        ) return
        scope?.launch {
            try { handshakeOutbound(host, port, peerKey) } catch (_: Exception) {}
            finally { connectingPeerKeys.remove(peerKey) }
        }
    }

    suspend fun connect(host: String, port: Int) = withContext(Dispatchers.IO) {
        if (!running.get()) throw LanV2Exception("LanV2Transport is not running")
        val peerKey = "$host:$port"
        if (!peerKeyToSessionId.containsKey(peerKey)) handshakeOutbound(host, port, peerKey)
    }

    suspend fun send(envelope: SyncEnvelope): Boolean = withContext(Dispatchers.IO) {
        val active = sessionsById.values.toList()
        if (active.isEmpty() || !envelope.roomID.equals(credentials.roomID, true)) return@withContext false
        val payload = ClipNestJson.json.encodeToString(envelope).toByteArray()
        coroutineScope {
            active.map { s ->
                async(Dispatchers.IO) {
                    runCatching {
                        synchronized(s.writeLock) { s.output.write(s.cipher.sealFramedRecord(payload)); s.output.flush() }
                        true
                    }.getOrElse { removeSession(s.id); false }
                }
            }.awaitAll().any { it }
        }
    }

    private fun handshakeOutbound(host: String, port: Int, peerKey: String) {
        val socket = Socket()
        openSession(socket, peerKey, rethrow = true, beforeStreams = { socket.connect(InetSocketAddress(host, port), 4_000) }) { input, output ->
            val state = LanV2Protocol.makeClientHello(credentials.preSharedKey)
            output.write(state.wireMessage); output.flush()
            LanV2Protocol.finishClientHandshake(state, ByteArray(LanV2Protocol.HELLO_BYTES).also(input::readFully), credentials.preSharedKey)
        }
    }

    private fun handleInbound(socket: Socket) {
        if (!running.get() || sessionsById.size >= 16) { runCatching { socket.close() }; return }
        val peerKey = "inbound:${socket.inetAddress?.hostAddress ?: "unknown"}:${socket.port}"
        openSession(socket, peerKey, rethrow = false) { input, output ->
            val res = LanV2Protocol.processClientHello(ByteArray(LanV2Protocol.HELLO_BYTES).also(input::readFully), credentials.preSharedKey)
            output.write(res.serverHelloWire); output.flush()
            res.session
        }
    }

    private fun openSession(
        socket: Socket, peerKey: String, rethrow: Boolean,
        beforeStreams: () -> Unit = {}, handshake: (DataInputStream, OutputStream) -> LanV2Session
    ) {
        try {
            socket.tcpNoDelay = true; socket.keepAlive = true; socket.soTimeout = 5_000
            beforeStreams()
            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()
            val cipher = handshake(input, output)
            socket.soTimeout = 0
            registerSession(peerKey, socket, input, output, cipher)
        } catch (e: Exception) {
            runCatching { socket.close() }
            if (rethrow) throw e
        }
    }

    private fun registerSession(peerKey: String, socket: Socket, input: DataInputStream, output: OutputStream, cipher: LanV2Session) {
        if (!running.get()) { runCatching { socket.close() }; return }
        val id = UUID.randomUUID().toString()
        val session = PeerSession(id, peerKey, socket, output, cipher)
        sessionsById[id] = session
        peerKeyToSessionId[peerKey] = id
        _connectedPeerCount.value = sessionsById.size
        session.readerJob = scope?.launch {
            try {
                while (running.get() && isActive) {
                    val len = input.readInt()
                    if (len <= LanV2Protocol.GCM_TAG_BYTES || len > LanV2Protocol.MAX_CIPHERTEXT_FRAME_SIZE) break
                    val body = ByteArray(len).also(input::readFully)
                    val env = ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), cipher.openRecordBody(body).toString(Charsets.UTF_8))
                    if (!env.roomID.equals(credentials.roomID, true)) break
                    _incoming.emit(env)
                }
            } catch (_: EOFException) {} catch (_: Exception) {}
            finally { removeSession(id) }
        }
        onPeerReady?.let { cb -> scope?.launch { runCatching { cb() } } }
    }

    private fun removeSession(id: String) {
        val removed = sessionsById.remove(id) ?: return
        peerKeyToSessionId.remove(removed.peerKey, id)
        removed.readerJob?.cancel()
        runCatching { removed.socket.close() }
        _connectedPeerCount.value = sessionsById.size
    }
}
