package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.HybridLogicalClock
import app.fawen.clipnest.model.SyncChannelKind
import app.fawen.clipnest.model.SyncEnvelope
import app.fawen.clipnest.model.SyncSettings
import app.fawen.clipnest.storage.ClipDeviceSummary
import app.fawen.clipnest.storage.ClipStore
import app.fawen.clipnest.storage.MediaFileStore
import app.fawen.clipnest.storage.UpsertOutcome
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.File
import java.security.MessageDigest
import java.time.Instant
import java.util.Collections
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

enum class ReceiveSource {
    REALTIME,
    BACKFILL
}

sealed class SyncDiagnosticEvent {
    data class DecryptionFailed(val senderDeviceID: String, val channel: SyncChannelKind) : SyncDiagnosticEvent()
    data class MediaReady(val itemID: String, val localFileName: String) : SyncDiagnosticEvent()
    data class MediaTransferFailed(val itemID: String, val reason: String) : SyncDiagnosticEvent()
    data class RemoteItemReceived(
        val item: ClipItem,
        val channel: SyncChannelKind,
        val source: ReceiveSource = ReceiveSource.REALTIME
    ) : SyncDiagnosticEvent()
}

data class SyncDeliveryReport(
    val item: ClipItem,
    val sentViaLan: Boolean = false,
    val sentViaRelay: Boolean,
    val skippedReason: String? = null
) {
    val delivered: Boolean get() = sentViaLan || sentViaRelay
}

/**
 * Coordinates local storage, E2EE encryption/decryption, cross-platform `CNL2` LAN direct transport,
 * Relay WebSocket + HTTP blob/publish/recent, and NSD LAN discovery with instant channel toggling.
 */
class SyncCoordinator(
    val deviceID: String,
    val deviceName: String,
    private val store: ClipStore,
    private val mediaStore: MediaFileStore,
    val crypto: E2EECrypto,
    private val lanDiscovery: LanDiscoveryManager? = null,
    private val onSettingsPersisted: (SyncSettings) -> Unit = {}
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var lanTransport: LanV2Transport? = null
    private var lanCollectorJob: Job? = null
    private var lanPeerCountJob: Job? = null
    private var relayTransport: RelayTransport? = null
    private var relayCollectorJob: Job? = null
    private var relayStateJob: Job? = null
    private var blobClient: RelayBlobClient? = null
    private val inFlightBlobDownloads = ConcurrentHashMap<String, Job>()

    private val lanDeliveryCounter = AtomicInteger(0)
    private val lanActivityCounter = AtomicInteger(0)
    private val lastLanActivityMs = AtomicLong(0L)
    private val lastLanPullReplyMs = AtomicLong(0L)
    private val lastRelayCursorMs = AtomicLong(0L)

    // Consolidates LAN + Relay backfill arrivals during pullFromEnabledChannels() into one event.
    private val activePullBatchDepth = AtomicInteger(0)
    private val pullBatchLock = Any()
    private var pullBatchNewest: Pair<ClipItem, SyncChannelKind>? = null

    // Bounded multi-entry TTL echo-suppression cache (30s, max 64 entries).
    private val echoCacheLock = Any()
    private val echoCache = LinkedHashMap<String, Long>(64, 0.75f, false)

    private val hlcLock = Any()
    private val hlcClock = HybridLogicalClock(deviceID)

    // Bounded fast-path deduplication for multi-channel (LAN + Relay) arrival.
    private val completedMessageIDs = Collections.synchronizedMap(
        object : LinkedHashMap<String, Boolean>(256, 0.75f, false) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Boolean>?): Boolean = size > 512
        }
    )

    private val _settings = MutableStateFlow(SyncSettings())
    val settings: StateFlow<SyncSettings> = _settings.asStateFlow()

    private val _items = MutableStateFlow<List<ClipItem>>(emptyList())
    val items: StateFlow<List<ClipItem>> = _items.asStateFlow()

    private val _devices = MutableStateFlow<List<ClipDeviceSummary>>(emptyList())
    val devices: StateFlow<List<ClipDeviceSummary>> = _devices.asStateFlow()

    private val _relayState = MutableStateFlow(RelayConnectionState.OFF)
    val relayState: StateFlow<RelayConnectionState> = _relayState.asStateFlow()

    private val _lanStatus = MutableStateFlow(LanDiscoveryStatus())
    val lanStatus: StateFlow<LanDiscoveryStatus> = _lanStatus.asStateFlow()

    private val _roomFingerprint = MutableStateFlow(crypto.roomFingerprint())
    val roomFingerprint: StateFlow<String> = _roomFingerprint.asStateFlow()

    private val _keyMismatchWarning = MutableStateFlow(false)
    val keyMismatchWarning: StateFlow<Boolean> = _keyMismatchWarning.asStateFlow()

    private val _events = MutableSharedFlow<SyncDiagnosticEvent>(extraBufferCapacity = 32)
    val events: SharedFlow<SyncDiagnosticEvent> = _events.asSharedFlow()

    init {
        if (lanDiscovery != null) {
            scope.launch {
                lanDiscovery.status.collect { status ->
                    _lanStatus.value = status
                }
            }
        }
    }

    suspend fun start(initialSettings: SyncSettings) {
        _settings.value = initialSettings
        _roomFingerprint.value = crypto.roomFingerprint()
        reloadItems()
        applyChannels(initialSettings)
    }

    fun stop() {
        stopLan()
        stopRelay()
        inFlightBlobDownloads.values.forEach { it.cancel() }
        inFlightBlobDownloads.clear()
        completedMessageIDs.clear()
    }

    val lanListeningPort: Int
        get() = lanTransport?.listeningPort ?: 0

    suspend fun connectLanPeer(host: String, port: Int) {
        lanTransport?.connect(host, port)
            ?: throw LanV2Exception("LAN transport is not enabled")
    }

    fun updateSettings(transform: (SyncSettings) -> SyncSettings) {
        val updated = transform(_settings.value)
        _settings.value = updated
        onSettingsPersisted(updated)
        applyChannels(updated)
    }

    fun toggleLan(enabled: Boolean) {
        updateSettings { it.copy(isLanEnabled = enabled) }
    }

    fun toggleRelay(enabled: Boolean) {
        updateSettings { it.copy(isRelayEnabled = enabled) }
    }

    fun updateRelayUrl(url: String): Boolean {
        val trimmed = url.trim()
        if (!RelayEndpoint.isValid(trimmed)) return false
        updateSettings { it.copy(relayBaseUrl = trimmed) }
        return true
    }

    fun resetRelayUrl(): String {
        updateSettings { it.copy(relayBaseUrl = SyncSettings.DEFAULT_RELAY_URL) }
        return SyncSettings.DEFAULT_RELAY_URL
    }

    fun applyPassphrase(passphrase: String) {
        crypto.applyPassphrase(passphrase)
        onKeyChanged()
    }

    fun importSyncKey(keyText: String) {
        crypto.importMasterKeyBase64(keyText)
        onKeyChanged()
    }

    fun exportSyncKey(): String = crypto.exportSyncKeyString()

    private fun onKeyChanged() {
        _keyMismatchWarning.value = false
        completedMessageIDs.clear()
        _roomFingerprint.value = crypto.roomFingerprint()
        applyChannels(_settings.value)
        scope.launch { pullFromEnabledChannels() }
    }

    private fun applyChannels(current: SyncSettings) {
        val creds = runCatching { crypto.transportCredentials() }.getOrNull()

        // Cross-platform CNL2 LAN direct transport + NSD discovery toggle
        stopLan()
        if (current.isLanEnabled && creds != null) {
            val transport = LanV2Transport(
                deviceID = deviceID,
                credentials = creds.lan,
                onPeerReady = { sendLanPullRequestIfReady() }
            )
            val listenPort = runCatching { transport.start() }.getOrDefault(0)
            if (listenPort > 0) {
                lanTransport = transport
                lanCollectorJob = scope.launch {
                    transport.incoming.collect { envelope ->
                        handleIncoming(envelope, SyncChannelKind.LAN)
                    }
                }
                lanPeerCountJob = scope.launch {
                    transport.connectedPeerCount.collect { count ->
                        if (lanDiscovery != null) {
                            lanDiscovery.updateConnectedPeerCount(count)
                        } else {
                            _lanStatus.value = LanDiscoveryStatus(
                                isEnabled = true,
                                localRoomTag = creds.lan.roomTag,
                                connectedPeerCount = count,
                                statusNote = if (count > 0) {
                                    "局域网加密直连已就绪（$count 台设备）"
                                } else {
                                    "等待局域网同房间设备…"
                                }
                            )
                        }
                    }
                }
                lanDiscovery?.start(
                    deviceID = deviceID,
                    lanRoomTag = creds.lan.roomTag,
                    listenPort = listenPort
                ) { host, port, peerKey ->
                    transport.connectAsync(host, port, peerKey)
                }
            } else {
                transport.stop()
                _lanStatus.value = LanDiscoveryStatus(isEnabled = true, statusNote = "局域网监听启动失败")
            }
        } else if (lanDiscovery == null) {
            _lanStatus.value = LanDiscoveryStatus(isEnabled = false, statusNote = "局域网直连已关闭")
        }

        // Relay toggle
        stopRelay()
        if (current.isRelayEnabled && creds != null && RelayEndpoint.isValid(current.relayBaseUrl)) {
            blobClient = RelayBlobClient.create(
                relayBaseUrl = current.relayBaseUrl,
                roomAuthToken = creds.roomAuthToken
            )
            val transport = RelayTransport(
                baseUrl = current.relayBaseUrl,
                roomID = creds.roomID,
                deviceID = deviceID,
                roomAuthToken = creds.roomAuthToken
            )
            relayTransport = transport
            relayStateJob = scope.launch {
                transport.connectionState.collect { state ->
                    _relayState.value = state
                }
            }
            relayCollectorJob = scope.launch {
                transport.incoming.collect { envelope ->
                    handleIncoming(envelope, SyncChannelKind.RELAY)
                }
            }
            runCatching { transport.start() }
        } else {
            blobClient = null
            _relayState.value = RelayConnectionState.OFF
        }
    }

    private fun stopLan() {
        lanDiscovery?.stop()
        lanCollectorJob?.cancel()
        lanCollectorJob = null
        lanPeerCountJob?.cancel()
        lanPeerCountJob = null
        lanTransport?.stop()
        lanTransport = null
    }

    private fun stopRelay() {
        relayCollectorJob?.cancel()
        relayCollectorJob = null
        relayStateJob?.cancel()
        relayStateJob = null
        relayTransport?.stop()
        relayTransport = null
        _relayState.value = RelayConnectionState.OFF
    }

    suspend fun reloadItems(
        query: String? = null,
        pinnedOnly: Boolean = false,
        originDeviceID: String? = null
    ) {
        store.pruneExpired()
        _items.value = store.list(
            limit = _settings.value.maxHistoryCount,
            query = query,
            pinnedOnly = pinnedOnly,
            originDeviceID = originDeviceID
        )
        _devices.value = store.listDevices()
    }

    suspend fun listDevices(): List<ClipDeviceSummary> = store.listDevices()

    fun suppressLocalEcho(item: ClipItem, nowMs: Long = System.currentTimeMillis()) {
        recordEchoHash(item.contentHash, nowMs)
        item.text?.let { recordEchoText(it, item.contentHash, nowMs) }
        item.payloadData?.let { recordEchoMedia(it, item.contentHash, nowMs) }
    }

    fun suppressLocalEchoText(text: String, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordEchoText(text, contentHash, nowMs)
    }

    fun suppressLocalEchoMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) {
        recordEchoMedia(bytes, contentHash, nowMs)
    }

    fun suppressLocalEchoHash(contentHash: String, nowMs: Long = System.currentTimeMillis()) {
        recordEchoHash(contentHash, nowMs)
    }

    fun isEchoSuppressedText(text: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        return hasEchoKey(normalizedTextKey(text), nowMs)
    }

    fun isEchoSuppressedMedia(
        bytes: ByteArray,
        contentHash: String? = null,
        nowMs: Long = System.currentTimeMillis()
    ): Boolean {
        if (hasEchoKey(mediaBytesKey(bytes), nowMs)) return true
        if (hasEchoHash(ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes), nowMs)) return true
        if (!contentHash.isNullOrBlank() && hasEchoHash(contentHash, nowMs)) return true
        return false
    }

    fun isEchoSuppressed(item: ClipItem, nowMs: Long = System.currentTimeMillis()): Boolean {
        if (hasEchoHash(item.contentHash, nowMs)) return true
        if (item.text != null && isEchoSuppressedText(item.text, nowMs)) return true
        if (item.payloadData != null && isEchoSuppressedMedia(item.payloadData, item.contentHash, nowMs)) return true
        return false
    }

    private fun recordEchoKey(key: String, nowMs: Long) {
        val normalized = key.trim().lowercase(Locale.US)
        if (normalized.isEmpty()) return
        synchronized(echoCacheLock) {
            val it = echoCache.entries.iterator()
            while (it.hasNext()) {
                if (it.next().value <= nowMs) it.remove()
            }
            echoCache.remove(normalized)
            echoCache[normalized] = nowMs + ECHO_SUPPRESSION_TTL_MS
            while (echoCache.size > ECHO_SUPPRESSION_MAX_ENTRIES) {
                val oldest = echoCache.keys.firstOrNull() ?: break
                echoCache.remove(oldest)
            }
        }
    }

    private fun recordEchoHash(contentHash: String, nowMs: Long) {
        if (contentHash.isNotBlank()) {
            recordEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
        }
    }

    private fun recordEchoText(text: String, contentHash: String?, nowMs: Long) {
        recordEchoKey(normalizedTextKey(text), nowMs)
        recordEchoHash(ClipItem.computeHash(ClipContentKind.TEXT, text, null), nowMs)
        val classified = ContentClassifier.classify(text)
        if (classified.kind != ClipContentKind.TEXT) {
            recordEchoHash(ClipItem.computeHash(classified.kind, text, null), nowMs)
        }
        if (!contentHash.isNullOrBlank()) {
            recordEchoHash(contentHash, nowMs)
        }
    }

    private fun recordEchoMedia(bytes: ByteArray, contentHash: String?, nowMs: Long) {
        recordEchoKey(mediaBytesKey(bytes), nowMs)
        recordEchoHash(ClipItem.computeHash(ClipContentKind.IMAGE, null, bytes), nowMs)
        if (!contentHash.isNullOrBlank()) {
            recordEchoHash(contentHash, nowMs)
        }
    }

    private fun hasEchoKey(key: String, nowMs: Long): Boolean {
        val normalized = key.trim().lowercase(Locale.US)
        if (normalized.isEmpty()) return false
        synchronized(echoCacheLock) {
            val expiresAt = echoCache[normalized] ?: return false
            if (expiresAt <= nowMs) {
                echoCache.remove(normalized)
                return false
            }
            return true
        }
    }

    private fun hasEchoHash(contentHash: String, nowMs: Long): Boolean {
        if (contentHash.isBlank()) return false
        return hasEchoKey("hash:${contentHash.trim().lowercase(Locale.US)}", nowMs)
    }

    suspend fun captureLocalText(rawText: String): SyncDeliveryReport {
        if (ClipItem.isExcludedSecretText(rawText)) {
            val skipped = ClipItem(
                kind = ClipContentKind.TEXT,
                text = null,
                originDeviceID = deviceID,
                originDeviceName = deviceName
            )
            return SyncDeliveryReport(skipped, sentViaRelay = false, skippedReason = "已忽略 ClipNest 同步密钥文本")
        }
        val classification = ContentClassifier.classify(rawText)
        val finalText = if (classification.kind == ClipContentKind.URL && _settings.value.autoCleanTrackingUrls) {
            ContentClassifier.cleanTrackingParameters(rawText)
        } else {
            rawText
        }
        val item = ClipItem(
            kind = classification.kind,
            text = finalText,
            originDeviceID = deviceID,
            originDeviceName = deviceName,
            tags = classification.tags
        )
        if (isEchoSuppressedText(rawText) || isEchoSuppressed(item)) {
            return SyncDeliveryReport(item, sentViaLan = false, sentViaRelay = false, skippedReason = "内容刚同步，无需重复发送")
        }
        return captureLocalItem(item)
    }

    suspend fun captureLocalMedia(
        kind: ClipContentKind,
        data: ByteArray,
        thumbnailData: ByteArray? = null,
        fileName: String? = null,
        mimeType: String,
        tags: List<String> = emptyList()
    ): SyncDeliveryReport {
        val itemID = UUID.randomUUID().toString().uppercase(Locale.US)
        val hash = ClipItem.computeHash(kind, text = null, payloadData = data)
        if (isEchoSuppressedMedia(data, hash)) {
            val skipped = ClipItem(
                id = itemID,
                kind = kind,
                payloadData = null,
                thumbnailData = thumbnailData,
                mediaFileName = fileName,
                mediaMimeType = mimeType,
                mediaByteSize = data.size,
                contentHash = hash,
                originDeviceID = deviceID,
                originDeviceName = deviceName,
                tags = tags
            )
            return SyncDeliveryReport(skipped, sentViaLan = false, sentViaRelay = false, skippedReason = "媒体刚同步，无需重复发送")
        }
        latestActiveItem()?.let { latest ->
            if (latest.contentHash.equals(hash, ignoreCase = true)) {
                return SyncDeliveryReport(latest, sentViaLan = false, sentViaRelay = false, skippedReason = "已存在相同媒体")
            }
        }
        val ext = MediaFileStore.fileExtension(kind, mimeType, fileName)
        val savedLocalName = mediaStore.save(data, itemID, ext)

        val freshHlc = synchronized(hlcLock) { hlcClock.tick(Instant.now()) }
        val storedItem = ClipItem(
            id = itemID,
            kind = kind,
            payloadData = null,
            thumbnailData = thumbnailData,
            mediaFileName = fileName ?: savedLocalName,
            mediaMimeType = mimeType,
            mediaByteSize = data.size,
            localMediaFileName = savedLocalName,
            contentHash = hash,
            originDeviceID = deviceID,
            originDeviceName = deviceName,
            tags = tags,
            hlcTimestamp = freshHlc
        )

        val outcome = try {
            store.upsert(storedItem)
        } catch (e: Exception) {
            mediaStore.delete(savedLocalName)
            throw e
        }
        if (outcome is UpsertOutcome.IgnoredDuplicate) {
            mediaStore.delete(savedLocalName)
            reloadItems()
            return SyncDeliveryReport(outcome.existing, sentViaRelay = false, skippedReason = "已存在相同媒体")
        }
        if (outcome is UpsertOutcome.Updated && !outcome.item.id.equals(storedItem.id, ignoreCase = true)) {
            if (outcome.item.localMediaFileName != savedLocalName) {
                mediaStore.delete(savedLocalName)
            }
            reloadItems()
            return SyncDeliveryReport(outcome.item, sentViaRelay = false, skippedReason = "已存在相同媒体")
        }

        reloadItems()

        val activeLan = lanTransport
        val lanEnabled = _settings.value.isLanEnabled
        val relayEnabled = _settings.value.isRelayEnabled

        var sentViaLan = false
        var sentViaRelay = false
        var relayFailureReason: String? = null

        coroutineScope {
            val lanDeferred = async {
                if (!lanEnabled || activeLan == null || !activeLan.isAvailable) return@async false
                if (data.size > LanFrameCodec.MAX_FRAME_SIZE - 65_536) return@async false
                val lanItem = storedItem.copy(payloadData = data, localMediaFileName = null)
                val lanEnvelope = runCatching { crypto.seal(lanItem, deviceID) }.getOrNull() ?: return@async false
                activeLan.send(lanEnvelope)
            }

            val relayDeferred = async {
                if (!relayEnabled) return@async false
                val creds = crypto.sessionCredentials()
                val activeBlobClient = blobClient
                val wireItem = if (data.size <= INLINE_RELAY_THRESHOLD_BYTES) {
                    storedItem.copy(payloadData = data, localMediaFileName = null)
                } else if (activeBlobClient != null) {
                    val blobID = itemID.lowercase(Locale.US)
                    val aad = E2EECrypto.blobAAD(creds.roomID, blobID)
                    val encryptedBlob = crypto.sealBlob(data, aad)
                    try {
                        activeBlobClient.uploadEncryptedBlob(
                            ciphertext = encryptedBlob,
                            roomID = creds.roomID,
                            blobID = blobID,
                            roomAuthToken = creds.roomAuthToken
                        )
                        storedItem.copy(payloadData = null, remoteBlobID = blobID, localMediaFileName = null)
                    } catch (e: Exception) {
                        relayFailureReason = when {
                            e is RelayBlobException.HttpStatus && e.code == 413 -> "媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传"
                            e is RelayBlobException.HttpStatus && e.code == 429 -> "同步过于频繁，请稍后再试"
                            else -> e.message ?: "媒体上传失败"
                        }
                        null
                    }
                } else {
                    null
                }
                if (wireItem != null) {
                    val envelope = crypto.seal(wireItem, deviceID)
                    sendOverRelayOrPublish(envelope, creds.roomAuthToken)
                } else {
                    false
                }
            }

            sentViaLan = lanDeferred.await()
            sentViaRelay = relayDeferred.await()
        }

        if (!sentViaRelay && !sentViaLan && relayFailureReason != null) {
            _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(itemID, relayFailureReason!!))
            pruneOrphanMediaFiles()
            return SyncDeliveryReport(storedItem, sentViaLan = false, sentViaRelay = false, skippedReason = relayFailureReason)
        }

        pruneOrphanMediaFiles()
        return SyncDeliveryReport(storedItem, sentViaLan = sentViaLan, sentViaRelay = sentViaRelay)
    }

    suspend fun captureLocalItem(item: ClipItem): SyncDeliveryReport {
        if (!item.canUseContent()) {
            return SyncDeliveryReport(item, sentViaLan = false, sentViaRelay = false, skippedReason = "受保护内容不同步")
        }
        if (isEchoSuppressed(item)) {
            return SyncDeliveryReport(item, sentViaLan = false, sentViaRelay = false, skippedReason = "内容刚同步，无需重复发送")
        }
        latestActiveItem()?.let { latest ->
            if (!latest.id.equals(item.id, ignoreCase = true) &&
                latest.contentHash.equals(item.contentHash, ignoreCase = true)
            ) {
                return SyncDeliveryReport(latest, sentViaLan = false, sentViaRelay = false, skippedReason = "内容未变化")
            }
        }
        val tickAt = maxOf(Instant.now(), item.updatedAt)
        val stampedHlc = synchronized(hlcLock) {
            item.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { hlcClock.receive(it, tickAt) }
            hlcClock.tick(tickAt)
        }
        val stampedItem = item.copy(hlcTimestamp = stampedHlc)
        val outcome = store.upsert(stampedItem)
        reloadItems()
        if (outcome is UpsertOutcome.IgnoredDuplicate) {
            return SyncDeliveryReport(outcome.existing, sentViaLan = false, sentViaRelay = false, skippedReason = "内容未变化")
        }
        if (outcome is UpsertOutcome.Updated && !outcome.item.id.equals(stampedItem.id, ignoreCase = true)) {
            return SyncDeliveryReport(outcome.item, sentViaLan = false, sentViaRelay = false, skippedReason = "内容未变化")
        }

        val persisted = when (outcome) {
            is UpsertOutcome.Inserted -> outcome.item
            is UpsertOutcome.Updated -> outcome.item
            is UpsertOutcome.IgnoredDuplicate -> outcome.existing
        }

        val activeLan = lanTransport
        val lanEnabled = _settings.value.isLanEnabled
        val relayEnabled = _settings.value.isRelayEnabled
        if (!lanEnabled && !relayEnabled) {
            return SyncDeliveryReport(persisted, sentViaLan = false, sentViaRelay = false)
        }

        val wireItem = persisted.copy(localMediaFileName = null)
        val envelope = crypto.seal(wireItem, deviceID)
        var sentViaLan = false
        var sentViaRelay = false

        coroutineScope {
            val lanDeferred = async {
                if (lanEnabled && activeLan != null && activeLan.isAvailable) {
                    activeLan.send(envelope)
                } else {
                    false
                }
            }
            val relayDeferred = async {
                if (relayEnabled) {
                    val authToken = runCatching { crypto.deriveRoomAuthToken() }.getOrNull()
                    sendOverRelayOrPublish(envelope, authToken)
                } else {
                    false
                }
            }
            sentViaLan = lanDeferred.await()
            sentViaRelay = relayDeferred.await()
        }
        return SyncDeliveryReport(persisted, sentViaLan = sentViaLan, sentViaRelay = sentViaRelay)
    }

    private suspend fun sendOverRelayOrPublish(envelope: SyncEnvelope, authToken: String?): Boolean {
        val ws = relayTransport
        if (ws != null && ws.isConnected && ws.send(envelope)) {
            return true
        }
        val http = blobClient ?: return false
        return runCatching {
            http.publishEnvelope(envelope, authToken)
            true
        }.getOrDefault(false)
    }

    suspend fun pullFromEnabledChannels(): Int {
        activePullBatchDepth.incrementAndGet()
        return try {
            val total = coroutineScope {
                val lanDeferred = async { pullFromLanPeers() }
                val relayDeferred = async { pullRecentFromRelay(emitEvent = false) }
                lanDeferred.await() + relayDeferred.await()
            }
            total
        } finally {
            if (activePullBatchDepth.decrementAndGet() == 0) {
                val newest = synchronized(pullBatchLock) {
                    val winner = pullBatchNewest
                    pullBatchNewest = null
                    winner
                }
                if (newest != null) {
                    reloadItems()
                    _events.tryEmit(
                        SyncDiagnosticEvent.RemoteItemReceived(
                            item = newest.first,
                            channel = newest.second,
                            source = ReceiveSource.BACKFILL
                        )
                    )
                }
            }
        }
    }

    suspend fun pullFromLanPeers(responseTimeoutMs: Long = 400L): Int {
        val activeLan = lanTransport ?: return 0
        if (!_settings.value.isLanEnabled || !activeLan.isAvailable) return 0

        val beforeDelivered = lanDeliveryCounter.get()
        val beforeActivity = lanActivityCounter.get()
        sendLanPullRequestIfReady()

        val deadline = System.currentTimeMillis() + responseTimeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (lanActivityCounter.get() > beforeActivity &&
                System.currentTimeMillis() - lastLanActivityMs.get() >= 60L
            ) {
                break
            }
            delay(15L)
        }
        return (lanDeliveryCounter.get() - beforeDelivered).coerceAtLeast(0)
    }

    private suspend fun sendLanPullRequestIfReady() {
        val activeLan = lanTransport ?: return
        if (!activeLan.isAvailable) return
        val roomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return
        val request = SyncEnvelope.lanPullRequest(roomID = roomID, senderDeviceID = deviceID)
        runCatching { activeLan.send(request) }
    }

    private suspend fun replyToLanPullRequest() {
        val activeLan = lanTransport ?: return
        if (!activeLan.isAvailable) return
        val nowMs = System.currentTimeMillis()
        val prev = lastLanPullReplyMs.get()
        if (nowMs - prev < 200L) return
        lastLanPullReplyMs.set(nowMs)

        val recent = store.list(limit = null, query = null, pinnedOnly = false)
            .filter { !it.isPinned && it.canUseContent() }
            .sortedByDescending { it.createdAt }
            .take(MAX_LAN_PULL_REPLY_ITEMS)
            .reversed()

        for (item in recent) {
            var wireItem = item.copy(localMediaFileName = null)
            if (wireItem.hasBinaryMedia && wireItem.payloadData == null && item.localMediaFileName != null) {
                val file = mediaStore.fileFor(item.localMediaFileName)
                if (file != null && file.length() <= LanFrameCodec.MAX_FRAME_SIZE - 65_536) {
                    val raw = runCatching { file.readBytes() }.getOrNull()
                    if (raw != null) {
                        wireItem = wireItem.copy(payloadData = raw)
                    }
                }
            }
            val env = runCatching { crypto.seal(wireItem, deviceID) }.getOrNull() ?: continue
            runCatching { activeLan.send(env) }
        }
    }

    suspend fun pullRecentFromRelay(
        sinceMs: Long? = null,
        limit: Int = DEFAULT_RELAY_PULL_LIMIT,
        emitEvent: Boolean = true
    ): Int {
        if (!_settings.value.isRelayEnabled) return 0
        val client = blobClient ?: return 0
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return 0
        val effectiveSince = sinceMs ?: lastRelayCursorMs.get().takeIf { it > 0L }
        val envelopes = runCatching {
            client.fetchRecentEnvelopes(
                roomID = creds.roomID,
                deviceID = deviceID,
                roomAuthToken = creds.roomAuthToken,
                sinceMs = effectiveSince,
                limit = limit
            )
        }.getOrDefault(emptyList())
        val inserted = handleIncomingBatch(
            envelopes = envelopes,
            channel = SyncChannelKind.RELAY,
            source = ReceiveSource.BACKFILL,
            emitEvent = emitEvent
        )
        return inserted.size
    }

    suspend fun handleIncomingBatch(
        envelopes: List<SyncEnvelope>,
        channel: SyncChannelKind,
        source: ReceiveSource = ReceiveSource.BACKFILL,
        downloadRemoteMedia: Boolean = true,
        emitEvent: Boolean = true
    ): List<ClipItem> {
        val imported = mutableListOf<ClipItem>()
        var newestInserted: ClipItem? = null
        var needsReload = false

        for (envelope in envelopes) {
            val result = processIncomingEnvelope(
                envelope = envelope,
                channel = channel,
                downloadRemoteMedia = downloadRemoteMedia,
                reloadAfter = false,
                emitEvent = false,
                source = source
            )
            val saved = result.item
            if (saved != null) {
                imported.add(saved)
                needsReload = true
                if (result.wasInserted) {
                    if (newestInserted == null || !saved.createdAt.isBefore(newestInserted.createdAt)) {
                        newestInserted = saved
                    }
                }
            }
        }

        if (needsReload) {
            reloadItems()
        }
        if (newestInserted != null) {
            if (activePullBatchDepth.get() > 0) {
                recordPullBatchCandidate(newestInserted, channel)
            } else if (emitEvent) {
                _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(newestInserted, channel, source))
            }
        }
        return imported
    }

    suspend fun handleIncoming(
        envelope: SyncEnvelope,
        channel: SyncChannelKind,
        downloadRemoteMedia: Boolean = true,
        reloadAfter: Boolean = true,
        source: ReceiveSource = ReceiveSource.REALTIME
    ): ClipItem? {
        return processIncomingEnvelope(
            envelope = envelope,
            channel = channel,
            downloadRemoteMedia = downloadRemoteMedia,
            reloadAfter = reloadAfter,
            emitEvent = true,
            source = source
        ).item
    }

    private data class IncomingResult(val item: ClipItem?, val wasInserted: Boolean)

    private fun recordPullBatchCandidate(item: ClipItem, channel: SyncChannelKind) {
        synchronized(pullBatchLock) {
            val current = pullBatchNewest
            if (current == null || !item.createdAt.isBefore(current.first.createdAt)) {
                pullBatchNewest = item to channel
            }
        }
    }

    private suspend fun processIncomingEnvelope(
        envelope: SyncEnvelope,
        channel: SyncChannelKind,
        downloadRemoteMedia: Boolean,
        reloadAfter: Boolean,
        emitEvent: Boolean,
        source: ReceiveSource
    ): IncomingResult {
        if (envelope.senderDeviceID == deviceID) return IncomingResult(null, false)
        val expectedRoomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return IncomingResult(null, false)
        if (!envelope.roomID.equals(expectedRoomID, ignoreCase = true)) return IncomingResult(null, false)

        if (channel == SyncChannelKind.LAN && envelope.isLanPullRequest) {
            replyToLanPullRequest()
            return IncomingResult(null, false)
        }
        if (channel == SyncChannelKind.LAN) {
            lanActivityCounter.incrementAndGet()
            lastLanActivityMs.set(System.currentTimeMillis())
        } else if (channel == SyncChannelKind.RELAY) {
            val boundedSentMs = minOf(envelope.sentAt.toEpochMilli(), System.currentTimeMillis())
            lastRelayCursorMs.updateAndGet { prev -> maxOf(prev, boundedSentMs) }
        }

        val msgKey = envelope.messageID.lowercase(Locale.US)
        if (completedMessageIDs.containsKey(msgKey)) return IncomingResult(null, false)

        val opened = try {
            crypto.open(envelope)
        } catch (_: Exception) {
            _keyMismatchWarning.value = true
            _events.tryEmit(SyncDiagnosticEvent.DecryptionFailed(envelope.senderDeviceID, channel))
            return IncomingResult(null, false)
        }

        // Clock-skew guard: clamp future remote createdAt to <= now + 5000ms.
        // Never clamp updatedAt so LWW ordering across out-of-order updates stays monotonic.
        val now = Instant.now()
        val maxAllowedInstant = now.plusMillis(MAX_CLOCK_SKEW_MS)
        val clampedCreatedAt = if (opened.createdAt.isAfter(maxAllowedInstant)) maxAllowedInstant else opened.createdAt

        opened.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { remoteHlc ->
            synchronized(hlcLock) { hlcClock.receive(remoteHlc, now) }
        }

        // Process tombstones BEFORE originDeviceID self-check because another device may delete
        // an item originally created by this device.
        if (opened.isDeleted) {
            val tombstone = opened.copy(
                createdAt = clampedCreatedAt,
                localMediaFileName = null,
                payloadData = null,
                thumbnailData = null,
                isPinned = false
            )
            val previousMedia = store.item(tombstone.id, includeDeleted = false)?.localMediaFileName
            val outcome = store.upsert(tombstone)
            return when (outcome) {
                is UpsertOutcome.Inserted, is UpsertOutcome.Updated -> {
                    val saved = if (outcome is UpsertOutcome.Inserted) outcome.item else (outcome as UpsertOutcome.Updated).item
                    inFlightBlobDownloads.remove(saved.id.lowercase(Locale.US))?.cancel()
                    inFlightBlobDownloads.remove(saved.id)?.cancel()
                    previousMedia?.let { mediaStore.delete(it) }
                    completedMessageIDs[msgKey] = true
                    if (channel == SyncChannelKind.LAN) lanDeliveryCounter.incrementAndGet()
                    if (reloadAfter) reloadItems()
                    if (emitEvent && activePullBatchDepth.get() == 0) {
                        _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(saved, channel, source))
                    }
                    IncomingResult(saved, true)
                }
                is UpsertOutcome.IgnoredDuplicate -> {
                    if (outcome.existing.isDeleted) {
                        completedMessageIDs[msgKey] = true
                    }
                    IncomingResult(null, false)
                }
            }
        }

        if (opened.originDeviceID == deviceID) {
            if (!opened.canUseContent() || store.item(opened.id, includeDeleted = false) == null) {
                return IncomingResult(null, false)
            }
        } else if (!opened.canUseContent()) {
            return IncomingResult(null, false)
        }

        var sanitized = opened.copy(
            localMediaFileName = null,
            createdAt = clampedCreatedAt
        )
        var freshlySavedFile: String? = null
        var rawMediaPayload: ByteArray? = null
        if (sanitized.hasBinaryMedia && sanitized.payloadData != null) {
            val raw = sanitized.payloadData!!
            if (!sanitized.matchesMediaHash(raw)) return IncomingResult(null, false)
            rawMediaPayload = raw
            val ext = MediaFileStore.fileExtension(sanitized.kind, sanitized.mediaMimeType, sanitized.mediaFileName)
            val savedName = mediaStore.save(raw, UUID.randomUUID().toString(), ext)
            sanitized = sanitized.copy(localMediaFileName = savedName, mediaByteSize = raw.size, payloadData = null)
            freshlySavedFile = savedName
        }

        fun markCompleteIfReady(item: ClipItem) {
            if (!item.hasBinaryMedia || item.localMediaFileName != null) completedMessageIDs[msgKey] = true
        }

        when (val outcome = store.upsert(sanitized)) {
            is UpsertOutcome.IgnoredDuplicate -> {
                val existing = outcome.existing
                if (!existing.isDeleted) {
                    suppressLocalEcho(existing)
                    rawMediaPayload?.let { suppressLocalEchoMedia(it, existing.contentHash) }
                }
                if (freshlySavedFile != null) {
                    if (!existing.isDeleted && existing.localMediaFileName == null && existing.kind == sanitized.kind &&
                        existing.contentHash.equals(sanitized.contentHash, ignoreCase = true)
                    ) {
                        val attached = store.attachLocalMedia(existing, freshlySavedFile, sanitized.mediaByteSize ?: 0)
                        if (attached != null) {
                            completedMessageIDs[msgKey] = true
                            if (reloadAfter) reloadItems()
                            _events.tryEmit(SyncDiagnosticEvent.MediaReady(attached.id, freshlySavedFile))
                            return IncomingResult(attached, false)
                        }
                    }
                    mediaStore.delete(freshlySavedFile)
                }
                markCompleteIfReady(existing)
                return IncomingResult(null, false)
            }
            is UpsertOutcome.Inserted, is UpsertOutcome.Updated -> {
                val saved = if (outcome is UpsertOutcome.Inserted) outcome.item else (outcome as UpsertOutcome.Updated).item
                suppressLocalEcho(saved)
                rawMediaPayload?.let { suppressLocalEchoMedia(it, saved.contentHash) }
                markCompleteIfReady(saved)
                if (channel == SyncChannelKind.LAN) lanDeliveryCounter.incrementAndGet()
                if (outcome is UpsertOutcome.Inserted) _keyMismatchWarning.value = false
                if (reloadAfter) reloadItems()
                if (saved.localMediaFileName != null) {
                    inFlightBlobDownloads.remove(saved.id.lowercase(Locale.US))?.cancel()
                    inFlightBlobDownloads.remove(saved.id)?.cancel()
                }
                if (outcome is UpsertOutcome.Inserted) {
                    val effectiveSource = if (envelope.isBackfill == true) ReceiveSource.BACKFILL else source
                    if (activePullBatchDepth.get() > 0) {
                        recordPullBatchCandidate(saved, channel)
                    } else if (emitEvent) {
                        _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(saved, channel, effectiveSource))
                    }
                }
                if (downloadRemoteMedia && saved.hasBinaryMedia && saved.localMediaFileName == null && saved.remoteBlobID != null) {
                    scheduleBlobDownload(saved, saved.remoteBlobID)
                }
                return IncomingResult(saved, outcome is UpsertOutcome.Inserted)
            }
        }
    }

    private fun scheduleBlobDownload(item: ClipItem, blobID: String) {
        if (inFlightBlobDownloads.containsKey(item.id)) return
        val job = scope.launch {
            try {
                downloadAndAttachBlob(item, blobID)
            } finally {
                inFlightBlobDownloads.remove(item.id)
            }
        }
        inFlightBlobDownloads[item.id] = job
    }

    suspend fun ensureLocalMediaFile(item: ClipItem): File? {
        if (!item.canUseContent() || !item.hasBinaryMedia) return null
        item.localMediaFileName?.let { local ->
            mediaStore.fileFor(local)?.let { return it }
        }
        store.item(item.id, includeDeleted = false)?.localMediaFileName?.let { local ->
            mediaStore.fileFor(local)?.let { return it }
        }
        val blobID = item.remoteBlobID ?: return null
        return downloadAndAttachBlob(item, blobID)
    }

    private suspend fun downloadAndAttachBlob(item: ClipItem, blobID: String): File? {
        val client = blobClient ?: return null
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return null
        store.item(item.id, includeDeleted = false)?.localMediaFileName?.let { existingLocal ->
            mediaStore.fileFor(existingLocal)?.let { return it }
        }
        return try {
            val encrypted = client.downloadEncryptedBlob(creds.roomID, blobID, creds.roomAuthToken)
            val aad = E2EECrypto.blobAAD(creds.roomID, blobID)
            val plaintext = crypto.openBlob(encrypted, aad)
            if (!item.matchesMediaHash(plaintext)) {
                _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(item.id, "媒体哈希校验失败，已拒绝写入"))
                return null
            }
            val ext = MediaFileStore.fileExtension(item.kind, item.mediaMimeType, item.mediaFileName)
            val savedName = mediaStore.save(plaintext, UUID.randomUUID().toString(), ext)
            val attached = store.attachLocalMedia(item, savedName, plaintext.size)
            if (attached == null) {
                mediaStore.delete(savedName)
                store.item(item.id, includeDeleted = false)?.localMediaFileName?.let { existingLocal ->
                    return mediaStore.fileFor(existingLocal)
                }
                return null
            }
            suppressLocalEchoMedia(plaintext, item.contentHash)
            reloadItems()
            _events.tryEmit(SyncDiagnosticEvent.MediaReady(item.id, savedName))
            mediaStore.fileFor(savedName)
        } catch (e: Exception) {
            _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(item.id, e.message ?: "媒体下载失败"))
            null
        }
    }

    suspend fun togglePin(id: String): ClipItem? {
        return togglePinAndSync(id)
    }

    suspend fun togglePinAndSync(id: String): ClipItem? {
        val now = Instant.now()
        val existing = store.item(id, includeDeleted = false) ?: return null
        if (!existing.canUseContent(now)) return null
        val freshHlc = synchronized(hlcLock) {
            existing.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { hlcClock.receive(it, now) }
            hlcClock.tick(now)
        }
        val nextUpdatedAt = maxOf(now, existing.updatedAt.plusMillis(1))
        val updated = existing.copy(
            isPinned = !existing.isPinned,
            updatedAt = nextUpdatedAt,
            hlcTimestamp = freshHlc
        )
        val outcome = store.upsert(updated)
        val persisted = when (outcome) {
            is UpsertOutcome.Inserted -> outcome.item
            is UpsertOutcome.Updated -> outcome.item
            is UpsertOutcome.IgnoredDuplicate -> outcome.existing
        }
        reloadItems()

        val activeLan = lanTransport
        val lanEnabled = _settings.value.isLanEnabled
        val relayEnabled = _settings.value.isRelayEnabled
        if (lanEnabled || relayEnabled) {
            val wireItem = persisted.copy(localMediaFileName = null, payloadData = null)
            val envelope = crypto.seal(wireItem, deviceID).copy(isBackfill = true)
            coroutineScope {
                val lanDeferred = async {
                    if (lanEnabled && activeLan != null && activeLan.isAvailable) {
                        runCatching { activeLan.send(envelope) }
                    }
                }
                val relayDeferred = async {
                    if (relayEnabled) {
                        val authToken = runCatching { crypto.deriveRoomAuthToken() }.getOrNull()
                        runCatching { sendOverRelayOrPublish(envelope, authToken) }
                    }
                }
                lanDeferred.await()
                relayDeferred.await()
            }
        }
        return persisted
    }

    private suspend fun latestActiveItem(): ClipItem? {
        return store.list(limit = null, query = null, pinnedOnly = false)
            .maxByOrNull { it.createdAt }
    }

    suspend fun deleteItem(id: String) {
        inFlightBlobDownloads.remove(id.lowercase(Locale.US))?.cancel()
        inFlightBlobDownloads.remove(id)?.cancel()
        val removed = store.delete(id)
        removed?.localMediaFileName?.let { mediaStore.delete(it) }
        reloadItems()
    }

    suspend fun deleteAndSync(id: String) {
        val now = Instant.now()
        val existing = store.item(id, includeDeleted = true)
        val freshHlc = synchronized(hlcLock) {
            existing?.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { hlcClock.receive(it, now) }
            hlcClock.tick(now)
        }
        val nextUpdatedAt = maxOf(now, (existing?.updatedAt ?: now).plusMillis(1))
        val tombstone = (existing ?: ClipItem(
            id = id,
            kind = ClipContentKind.TEXT,
            text = null,
            originDeviceID = deviceID,
            originDeviceName = deviceName,
            createdAt = now,
            updatedAt = now
        )).copy(
            text = null,
            payloadData = null,
            thumbnailData = null,
            localMediaFileName = null,
            remoteBlobID = null,
            isPinned = false,
            tags = emptyList(),
            expiresAt = null,
            deletedAt = now,
            updatedAt = nextUpdatedAt,
            hlcTimestamp = freshHlc
        )
        inFlightBlobDownloads.remove(id.lowercase(Locale.US))?.cancel()
        inFlightBlobDownloads.remove(id)?.cancel()
        existing?.localMediaFileName?.let { mediaStore.delete(it) }
        store.upsert(tombstone)
        reloadItems()

        val activeLan = lanTransport
        val lanEnabled = _settings.value.isLanEnabled
        val relayEnabled = _settings.value.isRelayEnabled
        if (!lanEnabled && !relayEnabled) return

        val envelope = crypto.seal(tombstone, deviceID)
        coroutineScope {
            val lanDeferred = async {
                if (lanEnabled && activeLan != null && activeLan.isAvailable) {
                    runCatching { activeLan.send(envelope) }
                }
            }
            val relayDeferred = async {
                if (relayEnabled) {
                    val authToken = runCatching { crypto.deriveRoomAuthToken() }.getOrNull()
                    runCatching { sendOverRelayOrPublish(envelope, authToken) }
                }
            }
            lanDeferred.await()
            relayDeferred.await()
        }
    }

    fun localMediaFile(item: ClipItem): File? {
        val name = item.localMediaFileName ?: return null
        return mediaStore.fileFor(name)
    }

    private suspend fun pruneOrphanMediaFiles() {
        val all = store.list(limit = null, query = null, pinnedOnly = false)
        val keep = all.mapNotNull { it.localMediaFileName }.toSet()
        mediaStore.pruneOrphans(keep)
    }

    companion object {
        const val INLINE_RELAY_THRESHOLD_BYTES = 384 * 1024
        const val ECHO_SUPPRESSION_TTL_MS = 30_000L
        const val ECHO_SUPPRESSION_MAX_ENTRIES = 64
        const val MAX_CLOCK_SKEW_MS = 5_000L
        const val DEFAULT_RELAY_PULL_LIMIT = 8
        const val MAX_LAN_PULL_REPLY_ITEMS = 5

        private fun normalizeClipboardText(text: String): String =
            text.replace("\r\n", "\n").replace("\r", "\n")

        private fun normalizedTextKey(text: String): String =
            "text:${sha256Hex(normalizeClipboardText(text).toByteArray(Charsets.UTF_8))}"

        private fun mediaBytesKey(bytes: ByteArray): String = "media:${sha256Hex(bytes)}"

        private fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
