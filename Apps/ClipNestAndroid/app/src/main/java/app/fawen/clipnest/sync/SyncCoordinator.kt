package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.SyncChannelKind
import app.fawen.clipnest.model.SyncEnvelope
import app.fawen.clipnest.model.SyncSettings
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
import java.util.Collections
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

sealed class SyncDiagnosticEvent {
    data class DecryptionFailed(val senderDeviceID: String, val channel: SyncChannelKind) : SyncDiagnosticEvent()
    data class MediaReady(val itemID: String, val localFileName: String) : SyncDiagnosticEvent()
    data class MediaTransferFailed(val itemID: String, val reason: String) : SyncDiagnosticEvent()
    data class RemoteItemReceived(val item: ClipItem, val channel: SyncChannelKind) : SyncDiagnosticEvent()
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

    suspend fun reloadItems(query: String? = null, pinnedOnly: Boolean = false) {
        store.pruneExpired()
        _items.value = store.list(limit = _settings.value.maxHistoryCount, query = query, pinnedOnly = pinnedOnly)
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
        val ext = MediaFileStore.fileExtension(kind, mimeType, fileName)
        val savedLocalName = mediaStore.save(data, itemID, ext)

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
            tags = tags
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
        val outcome = store.upsert(item)
        reloadItems()
        if (outcome is UpsertOutcome.IgnoredDuplicate) {
            return SyncDeliveryReport(outcome.existing, sentViaLan = false, sentViaRelay = false, skippedReason = "内容未变化")
        }

        val activeLan = lanTransport
        val lanEnabled = _settings.value.isLanEnabled
        val relayEnabled = _settings.value.isRelayEnabled
        if (!lanEnabled && !relayEnabled) {
            return SyncDeliveryReport(item, sentViaLan = false, sentViaRelay = false)
        }

        val wireItem = item.copy(localMediaFileName = null)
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
        return SyncDeliveryReport(item, sentViaLan = sentViaLan, sentViaRelay = sentViaRelay)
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

    suspend fun pullFromEnabledChannels(): Int = coroutineScope {
        val lanDeferred = async { pullFromLanPeers() }
        val relayDeferred = async { pullRecentFromRelay() }
        lanDeferred.await() + relayDeferred.await()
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

        val recent = store.list(limit = 12, query = null, pinnedOnly = false)
            .filter { it.canUseContent() }
            .sortedByDescending { it.createdAt }
            .take(8)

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

    suspend fun pullRecentFromRelay(): Int {
        if (!_settings.value.isRelayEnabled) return 0
        val client = blobClient ?: return 0
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return 0
        val envelopes = runCatching {
            client.fetchRecentEnvelopes(creds.roomID, deviceID, creds.roomAuthToken)
        }.getOrDefault(emptyList())
        var insertedCount = 0
        for (envelope in envelopes) {
            if (handleIncoming(envelope, SyncChannelKind.RELAY, reloadAfter = false) != null) insertedCount++
        }
        if (insertedCount > 0) reloadItems()
        return insertedCount
    }

    suspend fun handleIncoming(
        envelope: SyncEnvelope,
        channel: SyncChannelKind,
        downloadRemoteMedia: Boolean = true,
        reloadAfter: Boolean = true
    ): ClipItem? {
        if (envelope.senderDeviceID == deviceID) return null
        val expectedRoomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return null
        if (!envelope.roomID.equals(expectedRoomID, ignoreCase = true)) return null

        if (channel == SyncChannelKind.LAN && envelope.isLanPullRequest) {
            replyToLanPullRequest()
            return null
        }
        if (channel == SyncChannelKind.LAN) {
            lanActivityCounter.incrementAndGet()
            lastLanActivityMs.set(System.currentTimeMillis())
        }

        val msgKey = envelope.messageID.lowercase(Locale.US)
        if (completedMessageIDs.containsKey(msgKey)) return null

        val opened = try {
            crypto.open(envelope)
        } catch (_: Exception) {
            _keyMismatchWarning.value = true
            _events.tryEmit(SyncDiagnosticEvent.DecryptionFailed(envelope.senderDeviceID, channel))
            return null
        }
        if (opened.originDeviceID == deviceID || !opened.canUseContent()) return null

        var sanitized = opened.copy(localMediaFileName = null)
        var freshlySavedFile: String? = null
        if (sanitized.hasBinaryMedia && sanitized.payloadData != null) {
            val raw = sanitized.payloadData!!
            if (!sanitized.matchesMediaHash(raw)) return null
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
                if (freshlySavedFile != null) {
                    if (existing.localMediaFileName == null && existing.kind == sanitized.kind &&
                        existing.contentHash.equals(sanitized.contentHash, ignoreCase = true)
                    ) {
                        val attached = store.attachLocalMedia(existing, freshlySavedFile, sanitized.mediaByteSize ?: 0)
                        if (attached != null) {
                            completedMessageIDs[msgKey] = true
                            if (reloadAfter) reloadItems()
                            _events.tryEmit(SyncDiagnosticEvent.MediaReady(attached.id, freshlySavedFile))
                            return attached
                        }
                    }
                    mediaStore.delete(freshlySavedFile)
                }
                markCompleteIfReady(existing)
                return null
            }
            is UpsertOutcome.Inserted, is UpsertOutcome.Updated -> {
                val saved = if (outcome is UpsertOutcome.Inserted) outcome.item else (outcome as UpsertOutcome.Updated).item
                markCompleteIfReady(saved)
                if (channel == SyncChannelKind.LAN) lanDeliveryCounter.incrementAndGet()
                if (outcome is UpsertOutcome.Inserted) _keyMismatchWarning.value = false
                if (reloadAfter) reloadItems()
                if (outcome is UpsertOutcome.Inserted) {
                    _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(saved, channel))
                    if (downloadRemoteMedia && saved.hasBinaryMedia && saved.localMediaFileName == null && saved.remoteBlobID != null) {
                        scheduleBlobDownload(saved, saved.remoteBlobID)
                    }
                }
                return saved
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
        val blobID = item.remoteBlobID ?: return null
        return downloadAndAttachBlob(item, blobID)
    }

    private suspend fun downloadAndAttachBlob(item: ClipItem, blobID: String): File? {
        val client = blobClient ?: return null
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return null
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
                return null
            }
            reloadItems()
            _events.tryEmit(SyncDiagnosticEvent.MediaReady(item.id, savedName))
            mediaStore.fileFor(savedName)
        } catch (e: Exception) {
            _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(item.id, e.message ?: "媒体下载失败"))
            null
        }
    }

    suspend fun togglePin(id: String) {
        store.togglePin(id)
        reloadItems()
    }

    suspend fun deleteItem(id: String) {
        inFlightBlobDownloads.remove(id)?.cancel()
        val removed = store.delete(id)
        removed?.localMediaFileName?.let { mediaStore.delete(it) }
        reloadItems()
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
    }
}
