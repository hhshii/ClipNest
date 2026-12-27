package app.fawen.clipnest.sync

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.*
import app.fawen.clipnest.storage.*
import app.fawen.clipnest.system.ReadMediaPayload
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.io.File
import java.time.Instant
import java.util.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.*

enum class ReceiveSource { REALTIME, BACKFILL }

sealed class SyncDiagnosticEvent {
    data class DecryptionFailed(val senderDeviceID: String, val channel: SyncChannelKind) : SyncDiagnosticEvent()
    data class MediaReady(val itemID: String, val localFileName: String) : SyncDiagnosticEvent()
    data class MediaTransferFailed(val itemID: String, val reason: String) : SyncDiagnosticEvent()
    data class RemoteItemReceived(val item: ClipItem, val channel: SyncChannelKind, val source: ReceiveSource = ReceiveSource.REALTIME) : SyncDiagnosticEvent()
}

data class SyncDeliveryReport(val item: ClipItem, val sentViaLan: Boolean = false, val sentViaRelay: Boolean, val skippedReason: String? = null) {
    val delivered: Boolean get() = sentViaLan || sentViaRelay
}

/** Coordinates local storage, E2EE, CNL2 LAN direct transport, Relay WebSocket/HTTP, and NSD discovery. */
class SyncCoordinator(
    val deviceID: String,
    val deviceName: String,
    private val store: ClipStore,
    private val mediaStore: MediaFileStore,
    val crypto: E2EECrypto,
    private val lanDiscovery: LanDiscoveryManager? = null,
    private val onSettingsPersisted: (SyncSettings) -> Unit = {},
    private val echoCache: EchoSuppressionCache = EchoSuppressionCache(ECHO_SUPPRESSION_TTL_MS, ECHO_SUPPRESSION_MAX_ENTRIES)
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var lanTransport: LanV2Transport? = null
    private var lanJob: Job? = null
    private var relayTransport: RelayTransport? = null
    private var relayJob: Job? = null
    private var blobClient: RelayBlobClient? = null
    private val inFlightBlobDownloads = ConcurrentHashMap<String, Job>()
    private val lanDeliveryCounter = AtomicInteger(0)
    private val lanActivityCounter = AtomicInteger(0)
    private val lastLanActivityMs = AtomicLong(0L)
    private val lastLanPullReplyMs = AtomicLong(0L)
    private val lastRelayCursorMs = AtomicLong(0L)
    private val activePullBatchDepth = AtomicInteger(0)
    private val pullBatchLock = Any()
    private var pullBatchNewest: Pair<ClipItem, SyncChannelKind>? = null
    private val hlcLock = Any()
    private val hlcClock = HybridLogicalClock(deviceID)
    private val completedMessageIDs = Collections.synchronizedMap(
        object : LinkedHashMap<String, Boolean>(256, 0.75f, false) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Boolean>?) = size > 512
        }
    )

    private val _settings = MutableStateFlow(SyncSettings()); val settings: StateFlow<SyncSettings> = _settings
    private val _items = MutableStateFlow<List<ClipItem>>(emptyList()); val items: StateFlow<List<ClipItem>> = _items
    private val _devices = MutableStateFlow<List<ClipDeviceSummary>>(emptyList()); val devices: StateFlow<List<ClipDeviceSummary>> = _devices
    private val _relayState = MutableStateFlow(RelayConnectionState.OFF); val relayState: StateFlow<RelayConnectionState> = _relayState
    private val _lanStatus = MutableStateFlow(LanDiscoveryStatus()); val lanStatus: StateFlow<LanDiscoveryStatus> = _lanStatus
    private val _roomFingerprint = MutableStateFlow(crypto.roomFingerprint()); val roomFingerprint: StateFlow<String> = _roomFingerprint
    private val _keyMismatchWarning = MutableStateFlow(false); val keyMismatchWarning: StateFlow<Boolean> = _keyMismatchWarning
    private val _events = MutableSharedFlow<SyncDiagnosticEvent>(extraBufferCapacity = 32); val events: SharedFlow<SyncDiagnosticEvent> = _events

    val lanListeningPort: Int get() = lanTransport?.listeningPort ?: 0
    init { lanDiscovery?.let { d -> scope.launch { d.status.collect { _lanStatus.value = it } } } }

    suspend fun start(initialSettings: SyncSettings) {
        _settings.value = initialSettings; _roomFingerprint.value = crypto.roomFingerprint()
        reloadItems(); applyChannels(initialSettings)
    }

    fun stop() {
        stopLan(); stopRelay()
        inFlightBlobDownloads.values.forEach { it.cancel() }; inFlightBlobDownloads.clear(); completedMessageIDs.clear()
    }

    suspend fun connectLanPeer(host: String, port: Int) = lanTransport?.connect(host, port) ?: throw LanV2Exception("LAN transport is not enabled")
    fun updateSettings(transform: (SyncSettings) -> SyncSettings) {
        val updated = transform(_settings.value)
        _settings.value = updated; onSettingsPersisted(updated); applyChannels(updated)
    }
    fun toggleLan(enabled: Boolean) = updateSettings { it.copy(isLanEnabled = enabled) }
    fun toggleRelay(enabled: Boolean) = updateSettings { it.copy(isRelayEnabled = enabled) }
    fun resetRelayUrl() = SyncSettings.DEFAULT_RELAY_URL.also { u -> updateSettings { it.copy(relayBaseUrl = u) } }
    fun refreshLanPeers() { if (_settings.value.isLanEnabled && lanTransport?.isAvailable == false) lanDiscovery?.redialKnownPeers() }
    fun exportSyncKey() = crypto.exportSyncKeyString()
    fun exportPairingUri() = crypto.exportPairingUri(_settings.value.relayBaseUrl.takeIf(RelayEndpoint::isValid), deviceName)
    fun localMediaFile(item: ClipItem) = item.localMediaFileName?.let(mediaStore::fileFor)
    fun updateRelayUrl(url: String) = url.trim().takeIf(RelayEndpoint::isValid)?.also { u -> updateSettings { it.copy(relayBaseUrl = u) } } != null
    fun applyPassphrase(passphrase: String) { crypto.applyPassphrase(passphrase); onKeyChanged() }
    fun suppressLocalEcho(item: ClipItem, nowMs: Long = System.currentTimeMillis()) = echoCache.recordItem(item, nowMs)
    fun suppressLocalEchoMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) = echoCache.recordMedia(bytes, contentHash, nowMs)
    fun isEchoSuppressedText(text: String, nowMs: Long = System.currentTimeMillis()) = echoCache.hasText(text, nowMs)
    fun isEchoSuppressedMedia(bytes: ByteArray, contentHash: String? = null, nowMs: Long = System.currentTimeMillis()) = echoCache.hasMedia(bytes, contentHash, nowMs)

    fun importSyncKey(keyText: String): Boolean {
        val trimmed = keyText.trim()
        if (!trimmed.startsWith(ClipItem.PAIRING_URI_PREFIX, true)) { crypto.importMasterKeyBase64(trimmed); onKeyChanged(); return false }
        val relayUrl = crypto.importPairingUri(trimmed).relayUrl
        if (!relayUrl.isNullOrBlank() && RelayEndpoint.isValid(relayUrl)) {
            val updated = _settings.value.copy(relayBaseUrl = relayUrl, isRelayEnabled = true)
            _settings.value = updated; onSettingsPersisted(updated)
        }
        onKeyChanged()
        return !relayUrl.isNullOrBlank()
    }

    private fun onKeyChanged() {
        _keyMismatchWarning.value = false; completedMessageIDs.clear(); lastRelayCursorMs.set(0L)
        _roomFingerprint.value = crypto.roomFingerprint()
        applyChannels(_settings.value)
        scope.launch { pullFromEnabledChannels() }
    }

    private fun applyChannels(current: SyncSettings) {
        val creds = runCatching { crypto.transportCredentials() }.getOrNull()
        stopLan()
        if (current.isLanEnabled && creds != null) {
            val transport = LanV2Transport(creds.lan, onPeerReady = { sendLanPullRequestIfReady() })
            val port = runCatching { transport.start() }.getOrDefault(0)
            if (port > 0) {
                lanTransport = transport
                lanJob = scope.launch {
                    launch { transport.incoming.collect { handleIncoming(it, SyncChannelKind.LAN) } }
                    launch {
                        transport.connectedPeerCount.collect { n ->
                            if (lanDiscovery != null) lanDiscovery.updateConnectedPeerCount(n)
                            else _lanStatus.value = LanDiscoveryStatus(true, localRoomTag = creds.lan.roomTag, connectedPeerCount = n, statusNote = LanDiscoveryManager.statusNoteFor(n))
                        }
                    }
                }
                lanDiscovery?.start(deviceID, creds.lan.roomTag, port, transport::connectAsync)
            } else {
                transport.stop()
                _lanStatus.value = LanDiscoveryStatus(isEnabled = true, statusNote = "局域网监听启动失败")
            }
        } else if (lanDiscovery == null) _lanStatus.value = LanDiscoveryStatus(isEnabled = false, statusNote = "局域网直连已关闭")

        stopRelay()
        if (current.isRelayEnabled && creds != null && RelayEndpoint.isValid(current.relayBaseUrl)) {
            blobClient = RelayBlobClient.create(current.relayBaseUrl, creds.roomAuthToken)
            val transport = RelayTransport(current.relayBaseUrl, creds.roomID, deviceID, creds.roomAuthToken)
            relayTransport = transport
            relayJob = scope.launch {
                launch { transport.connectionState.collect { _relayState.value = it } }
                launch { transport.incoming.collect { handleIncoming(it, SyncChannelKind.RELAY) } }
            }
            runCatching { transport.start() }
        }
    }

    private fun stopLan() { lanDiscovery?.stop(); lanJob?.cancel(); lanJob = null; lanTransport?.stop(); lanTransport = null }
    private fun stopRelay() { relayJob?.cancel(); relayJob = null; relayTransport?.stop(); relayTransport = null; blobClient = null; _relayState.value = RelayConnectionState.OFF }
    private suspend fun reloadItems() { store.pruneExpired(); _items.value = store.list(); _devices.value = store.listDevices() }

    suspend fun captureLocalText(rawText: String): SyncDeliveryReport {
        if (ClipItem.isExcludedSecretText(rawText)) {
            return skippedReport(ClipItem(kind = ClipContentKind.TEXT, originDeviceID = deviceID, originDeviceName = deviceName), "已忽略 ClipNest 同步密钥文本")
        }
        val cls = ContentClassifier.classify(rawText)
        val text = if (cls.kind == ClipContentKind.URL && _settings.value.autoCleanTrackingUrls) ContentClassifier.cleanTrackingParameters(rawText) else rawText
        val item = ClipItem(kind = cls.kind, text = text, originDeviceID = deviceID, originDeviceName = deviceName, tags = cls.tags)
        if (!item.canUseContent()) return skippedReport(item, "受保护内容不同步")
        if (echoCache.hasItem(item) || (rawText != text && echoCache.hasText(rawText))) return skippedReport(item, "内容刚同步，无需重复发送")

        latestDuplicate(item)?.let { return skippedReport(it, "内容未变化") }
        val (persisted, changed) = persistLocalCapture(item)
        if (!changed) return skippedReport(persisted, "内容未变化")
        val (lan, relay) = dispatchEnvelope(crypto.seal(persisted.copy(localMediaFileName = null), deviceID))
        return SyncDeliveryReport(persisted, sentViaLan = lan, sentViaRelay = relay)
    }

    suspend fun captureLocalMedia(media: ReadMediaPayload, tags: List<String> = emptyList()) =
        captureLocalMedia(media.kind, media.bytes, media.thumbnailBytes, media.fileName, media.mimeType, tags)

    suspend fun captureLocalMedia(
        kind: ClipContentKind, data: ByteArray, thumbnailData: ByteArray? = null,
        fileName: String? = null, mimeType: String, tags: List<String> = emptyList()
    ): SyncDeliveryReport {
        val itemID = UUID.randomUUID().toString().uppercase(Locale.US)
        val hash = ClipItem.computeHash(kind, null, data)
        val base = ClipItem(id = itemID, kind = kind, thumbnailData = thumbnailData, mediaFileName = fileName, mediaMimeType = mimeType, mediaByteSize = data.size, contentHash = hash, originDeviceID = deviceID, originDeviceName = deviceName, tags = tags)
        if (echoCache.hasMedia(data, hash)) return skippedReport(base, "媒体刚同步，无需重复发送")

        latestDuplicate(base)?.let { return skippedReport(it, "已存在相同媒体") }
        val savedName = mediaStore.save(data, itemID, MediaFileStore.fileExtension(kind, mimeType, fileName))
        val (stored, changed) = persistLocalCapture(base.copy(mediaFileName = fileName ?: savedName, localMediaFileName = savedName))
        if (!changed) return skippedReport(stored, "已存在相同媒体")

        val inline by lazy { crypto.seal(stored.copy(payloadData = data, localMediaFileName = null), deviceID) }
        var relayFailure: String? = null
        val (sentLan, sentRelay) = dispatchChannels(
            lanAction = { lan ->
                data.size <= MAX_LAN_INLINE_BYTES && runCatching { lan.send(inline) }.getOrDefault(false)
            },
            relayAction = {
                val creds = crypto.sessionCredentials()
                val envelope = if (data.size <= INLINE_RELAY_THRESHOLD_BYTES) inline else {
                    val client = blobClient ?: return@dispatchChannels false
                    val blobID = stored.id.lowercase(Locale.US)
                    try {
                        val encrypted = crypto.sealBlob(data, E2EECrypto.blobAAD(creds.roomID, blobID))
                        client.uploadEncryptedBlob(encrypted, creds.roomID, blobID, creds.roomAuthToken)
                    } catch (e: Exception) {
                        if (e is CancellationException) throw e
                        relayFailure = when ((e as? RelayBlobException.HttpStatus)?.code) {
                            413 -> "媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传"
                            429 -> "同步过于频繁，请稍后再试"
                            else -> e.message ?: "媒体上传失败"
                        }
                        return@dispatchChannels false
                    }
                    if (client !== blobClient || !stored.canUseContent()) return@dispatchChannels false
                    crypto.seal(stored.copy(payloadData = null, remoteBlobID = blobID, localMediaFileName = null), deviceID)
                }
                envelope.roomID == creds.roomID && sendOverRelayOrPublish(envelope, creds.roomAuthToken)
            }
        )
        mediaStore.pruneOrphans(store.list().mapNotNull { it.localMediaFileName }.toSet())
        if (!sentRelay && !sentLan) relayFailure?.let { reason ->
            _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(itemID, reason))
            return skippedReport(stored, reason)
        }
        return SyncDeliveryReport(stored, sentViaLan = sentLan, sentViaRelay = sentRelay)
    }

    private suspend fun latestDuplicate(item: ClipItem) = store.latestActiveItem()?.takeIf {
        !it.id.equals(item.id, true) && it.contentHash.equals(item.contentHash, true)
    }

    private suspend fun persistLocalCapture(item: ClipItem): Pair<ClipItem, Boolean> {
        val stamped = item.copy(hlcTimestamp = stampHlc(item.hlcTimestamp, maxOf(Instant.now(), item.updatedAt)))
        val outcome = try {
            store.upsert(stamped)
        } catch (e: Exception) {
            item.localMediaFileName?.let { mediaStore.delete(it) }
            throw e
        }
        val saved = outcome.savedItem
        item.localMediaFileName?.takeIf { it != saved.localMediaFileName }?.let { mediaStore.delete(it) }
        if (outcome is UpsertOutcome.IgnoredDuplicate) return saved to false
        reloadItems()
        return saved to saved.id.equals(stamped.id, true)
    }

    private fun skippedReport(item: ClipItem, reason: String) = SyncDeliveryReport(item, sentViaRelay = false, skippedReason = reason)

    private suspend fun dispatchEnvelope(envelope: SyncEnvelope) = dispatchChannels(
        lanAction = { lan -> runCatching { lan.send(envelope) }.getOrDefault(false) },
        relayAction = { runCatching { sendOverRelayOrPublish(envelope, crypto.deriveRoomAuthToken()) }.getOrDefault(false) }
    )

    private suspend fun dispatchChannels(lanAction: suspend (LanV2Transport) -> Boolean, relayAction: suspend () -> Boolean): Pair<Boolean, Boolean> {
        val lan = lanTransport.takeIf { _settings.value.isLanEnabled && it?.isAvailable == true }
        val relayOn = _settings.value.isRelayEnabled
        if (lan == null) return false to (relayOn && relayAction())
        if (!relayOn) return lanAction(lan) to false
        return coroutineScope {
            val sending = async { lanAction(lan) }
            val relayed = relayAction()
            sending.await() to relayed
        }
    }

    private suspend fun sendOverRelayOrPublish(envelope: SyncEnvelope, authToken: String?): Boolean {
        val ws = relayTransport
        if (ws != null && ws.isConnected && ws.send(envelope)) return true
        return blobClient?.let { runCatching { it.publishEnvelope(envelope, authToken); true }.getOrDefault(false) } ?: false
    }

    suspend fun pullFromEnabledChannels(): Int {
        activePullBatchDepth.incrementAndGet()
        return try {
            coroutineScope {
                val lanDef = async { pullFromLanPeers() }
                val relayDef = async { pullRecentFromRelay(emitEvent = false) }
                lanDef.await() + relayDef.await()
            }
        } finally {
            if (activePullBatchDepth.decrementAndGet() == 0) {
                synchronized(pullBatchLock) { pullBatchNewest.also { pullBatchNewest = null } }?.let { (item, ch) ->
                    reloadItems()
                    _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(item, ch, ReceiveSource.BACKFILL))
                }
            }
        }
    }

    private suspend fun pullFromLanPeers(responseTimeoutMs: Long = 400L): Int {
        val activeLan = lanTransport?.takeIf { _settings.value.isLanEnabled } ?: return 0
        if (!activeLan.isAvailable) {
            lanDiscovery?.redialKnownPeers()
            val dialDeadline = System.currentTimeMillis() + 600L
            while (!activeLan.isAvailable && System.currentTimeMillis() < dialDeadline) delay(25L)
            if (!activeLan.isAvailable) return 0
        }
        val beforeDelivered = lanDeliveryCounter.get(); val beforeActivity = lanActivityCounter.get()
        sendLanPullRequestIfReady()
        val deadline = System.currentTimeMillis() + responseTimeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (lanActivityCounter.get() > beforeActivity && System.currentTimeMillis() - lastLanActivityMs.get() >= 60L) break
            delay(15L)
        }
        return (lanDeliveryCounter.get() - beforeDelivered).coerceAtLeast(0)
    }

    private suspend fun sendLanPullRequestIfReady() {
        val activeLan = lanTransport?.takeIf { it.isAvailable } ?: return
        val roomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return
        runCatching { activeLan.send(SyncEnvelope.lanPullRequest(roomID, deviceID)) }
    }

    private suspend fun replyToLanPullRequest() {
        val activeLan = lanTransport?.takeIf { it.isAvailable } ?: return
        val nowMs = System.currentTimeMillis()
        if (nowMs - lastLanPullReplyMs.get() < 200L) return
        lastLanPullReplyMs.set(nowMs)
        for (item in store.list().filter { !it.isPinned && it.canUseContent() }.take(MAX_LAN_PULL_REPLY_ITEMS).reversed()) {
            var wire = item.copy(localMediaFileName = null)
            if (wire.hasBinaryMedia && wire.payloadData == null && item.localMediaFileName != null) {
                mediaStore.fileFor(item.localMediaFileName)?.takeIf { it.length() <= MAX_LAN_INLINE_BYTES }
                    ?.let { runCatching { it.readBytes() }.getOrNull() }?.let { wire = wire.copy(payloadData = it) }
            }
            runCatching { activeLan.send(crypto.seal(wire, deviceID)) }
        }
    }

    suspend fun pullRecentFromRelay(sinceMs: Long? = null, limit: Int = DEFAULT_RELAY_PULL_LIMIT, emitEvent: Boolean = true): Int {
        val client = blobClient.takeIf { _settings.value.isRelayEnabled } ?: return 0
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return 0
        val envelopes = runCatching {
            client.fetchRecentEnvelopes(creds.roomID, deviceID, creds.roomAuthToken, sinceMs ?: lastRelayCursorMs.get().takeIf { it > 0L }, limit)
        }.getOrDefault(emptyList())
        val results = envelopes.mapNotNull { env ->
            val (saved, inserted) = processIncomingEnvelope(env, SyncChannelKind.RELAY, true, false, false, ReceiveSource.BACKFILL)
            saved?.let { it to inserted }
        }
        if (results.isNotEmpty()) reloadItems()
        results.filter { it.second }.maxByOrNull { it.first.createdAt }?.first?.let { emitOrBatchReceive(it, SyncChannelKind.RELAY, ReceiveSource.BACKFILL, emitEvent) }
        return results.size
    }

    suspend fun handleIncoming(
        envelope: SyncEnvelope, channel: SyncChannelKind, downloadRemoteMedia: Boolean = true,
        reloadAfter: Boolean = true, source: ReceiveSource = ReceiveSource.REALTIME
    ): ClipItem? = processIncomingEnvelope(envelope, channel, downloadRemoteMedia, reloadAfter, true, source).first

    private fun emitOrBatchReceive(item: ClipItem, channel: SyncChannelKind, source: ReceiveSource, emitEvent: Boolean) {
        if (activePullBatchDepth.get() > 0) {
            synchronized(pullBatchLock) {
                val cur = pullBatchNewest
                if (cur == null || !item.createdAt.isBefore(cur.first.createdAt)) pullBatchNewest = item to channel
            }
        } else if (emitEvent) _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(item, channel, source))
    }

    private suspend fun processIncomingEnvelope(
        envelope: SyncEnvelope, channel: SyncChannelKind, downloadRemoteMedia: Boolean,
        reloadAfter: Boolean, emitEvent: Boolean, source: ReceiveSource
    ): Pair<ClipItem?, Boolean> {
        val expectedRoomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return null to false
        if (envelope.senderDeviceID == deviceID || !envelope.roomID.equals(expectedRoomID, true)) return null to false
        if (channel == SyncChannelKind.LAN) {
            if (envelope.isLanPullRequest) { replyToLanPullRequest(); return null to false }
            lanActivityCounter.incrementAndGet(); lastLanActivityMs.set(System.currentTimeMillis())
        } else {
            val bounded = minOf(envelope.sentAt.toEpochMilli(), System.currentTimeMillis())
            lastRelayCursorMs.updateAndGet { maxOf(it, bounded) }
        }

        val msgKey = envelope.messageID.lowercase(Locale.US)
        if (completedMessageIDs.containsKey(msgKey)) return null to false
        val opened = runCatching { crypto.open(envelope) }.getOrElse {
            _keyMismatchWarning.value = true; _events.tryEmit(SyncDiagnosticEvent.DecryptionFailed(envelope.senderDeviceID, channel))
            return null to false
        }

        val now = Instant.now()
        val maxAllowed = now.plusMillis(MAX_CLOCK_SKEW_MS)
        val clampedCreatedAt = if (opened.createdAt.isAfter(maxAllowed)) maxAllowed else opened.createdAt
        opened.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { synchronized(hlcLock) { hlcClock.receive(it, now) } }

        // Handle tombstones before origin self-check so remote deletes of our own items always apply.
        val isTombstone = opened.isDeleted
        if (!isTombstone && (!opened.canUseContent() || (opened.originDeviceID == deviceID && store.item(opened.id) == null))) return null to false
        val prevMedia = if (isTombstone) store.item(opened.id)?.localMediaFileName else null
        var sanitized = if (isTombstone) opened.copy(createdAt = clampedCreatedAt, localMediaFileName = null, payloadData = null, thumbnailData = null, isPinned = false)
        else opened.copy(localMediaFileName = null, createdAt = clampedCreatedAt)

        var freshlySavedFile: String? = null
        val rawMedia = sanitized.payloadData?.takeIf { !isTombstone && sanitized.hasBinaryMedia }
        if (rawMedia != null) {
            if (!sanitized.matchesMediaHash(rawMedia)) return null to false
            val name = mediaStore.save(rawMedia, UUID.randomUUID().toString(), MediaFileStore.fileExtension(sanitized.kind, sanitized.mediaMimeType, sanitized.mediaFileName))
            sanitized = sanitized.copy(localMediaFileName = name, mediaByteSize = rawMedia.size, payloadData = null)
            freshlySavedFile = name
        }

        val outcome = store.upsert(sanitized)
        val target = outcome.savedItem
        if (!target.isDeleted) { echoCache.recordItem(target); rawMedia?.let { echoCache.recordMedia(it, target.contentHash) } }

        if (outcome is UpsertOutcome.IgnoredDuplicate) {
            if (freshlySavedFile != null) {
                val attached = if (!target.isDeleted && target.localMediaFileName == null && target.kind == sanitized.kind && target.contentHash.equals(sanitized.contentHash, true)) {
                    store.attachLocalMedia(target, freshlySavedFile, sanitized.mediaByteSize ?: 0)
                } else null
                if (attached != null) {
                    completedMessageIDs[msgKey] = true; if (reloadAfter) reloadItems()
                    _events.tryEmit(SyncDiagnosticEvent.MediaReady(attached.id, freshlySavedFile))
                    return attached to false
                }
                mediaStore.delete(freshlySavedFile)
            }
            if (target.isDeleted || !target.hasBinaryMedia || target.localMediaFileName != null) completedMessageIDs[msgKey] = true
            return null to false
        }

        val inserted = isTombstone || outcome is UpsertOutcome.Inserted
        if (isTombstone || !target.hasBinaryMedia || target.localMediaFileName != null) completedMessageIDs[msgKey] = true
        if (channel == SyncChannelKind.LAN) lanDeliveryCounter.incrementAndGet()
        if (isTombstone) {
            cancelBlobDownload(target.id); prevMedia?.let(mediaStore::delete)
            if (reloadAfter) reloadItems()
            if (emitEvent && activePullBatchDepth.get() == 0) _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(target, channel, source))
            return target to true
        }
        if (inserted) _keyMismatchWarning.value = false
        if (target.localMediaFileName != null) cancelBlobDownload(target.id)
        if (reloadAfter) reloadItems()
        if (inserted) emitOrBatchReceive(target, channel, if (envelope.isBackfill == true) ReceiveSource.BACKFILL else source, emitEvent)
        if (downloadRemoteMedia && target.hasBinaryMedia && target.localMediaFileName == null && target.remoteBlobID != null) {
            scheduleBlobDownload(target, target.remoteBlobID)
        }
        return target to inserted
    }

    private fun scheduleBlobDownload(item: ClipItem, blobID: String) {
        val key = item.id.lowercase(Locale.US)
        if (!inFlightBlobDownloads.containsKey(key)) {
            inFlightBlobDownloads[key] = scope.launch { try { downloadAndAttachBlob(item, blobID) } finally { inFlightBlobDownloads.remove(key) } }
        }
    }

    private fun cancelBlobDownload(id: String) { inFlightBlobDownloads.remove(id.lowercase(Locale.US))?.cancel() }
    private suspend fun findStoredLocalMedia(item: ClipItem) = localMediaFile(item) ?: store.item(item.id)?.localMediaFileName?.let(mediaStore::fileFor)

    suspend fun ensureLocalMediaFile(item: ClipItem): File? =
        if (!item.canUseContent() || !item.hasBinaryMedia) null
        else findStoredLocalMedia(item) ?: item.remoteBlobID?.let { downloadAndAttachBlob(item, it) }

    private suspend fun downloadAndAttachBlob(item: ClipItem, blobID: String): File? {
        val client = blobClient ?: return null
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return null
        findStoredLocalMedia(item)?.let { return it }
        return try {
            val plaintext = crypto.openBlob(client.downloadEncryptedBlob(creds.roomID, blobID, creds.roomAuthToken), E2EECrypto.blobAAD(creds.roomID, blobID))
            if (!item.matchesMediaHash(plaintext)) { _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(item.id, "媒体哈希校验失败，已拒绝写入")); return null }
            val savedName = mediaStore.save(plaintext, UUID.randomUUID().toString(), MediaFileStore.fileExtension(item.kind, item.mediaMimeType, item.mediaFileName))
            if (store.attachLocalMedia(item, savedName, plaintext.size) == null) {
                mediaStore.delete(savedName); return store.item(item.id)?.localMediaFileName?.let(mediaStore::fileFor)
            }
            echoCache.recordMedia(plaintext, item.contentHash); reloadItems()
            _events.tryEmit(SyncDiagnosticEvent.MediaReady(item.id, savedName))
            mediaStore.fileFor(savedName)
        } catch (e: Exception) { _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(item.id, e.message ?: "媒体下载失败")); null }
    }

    suspend fun togglePin(id: String): ClipItem? {
        val now = Instant.now()
        val existing = store.item(id)?.takeIf { it.canUseContent(now) } ?: return null
        return commitMetadataAndBroadcast(existing.copy(isPinned = !existing.isPinned, updatedAt = maxOf(now, existing.updatedAt.plusMillis(1)), hlcTimestamp = stampHlc(existing.hlcTimestamp, now)), isBackfill = true)
    }

    suspend fun deleteAndSync(id: String) {
        val now = Instant.now()
        val existing = store.item(id, includeDeleted = true)
        val base = existing ?: ClipItem(id = id, kind = ClipContentKind.TEXT, originDeviceID = deviceID, originDeviceName = deviceName, createdAt = now, updatedAt = now)
        val tombstone = base.asTombstone(now, maxOf(now, base.updatedAt.plusMillis(1)), stampHlc(existing?.hlcTimestamp, now))
        if (commitMetadataAndBroadcast(tombstone, isBackfill = null, skipOnDuplicate = true) != null) {
            cancelBlobDownload(id); existing?.localMediaFileName?.let(mediaStore::delete)
        }
    }

    private suspend fun commitMetadataAndBroadcast(item: ClipItem, isBackfill: Boolean?, skipOnDuplicate: Boolean = false): ClipItem? {
        val outcome = store.upsert(item)
        if (skipOnDuplicate && outcome is UpsertOutcome.IgnoredDuplicate) return null
        val persisted = outcome.savedItem
        reloadItems()
        dispatchEnvelope(crypto.seal(persisted.copy(localMediaFileName = null, payloadData = null), deviceID).copy(isBackfill = isBackfill))
        return persisted
    }

    private fun stampHlc(existingHlc: String?, at: Instant) = synchronized(hlcLock) {
        existingHlc?.takeIf { it.isNotEmpty() }?.let { hlcClock.receive(it, at) }
        hlcClock.tick(at)
    }

    private val UpsertOutcome.savedItem: ClipItem
        get() = when (this) { is UpsertOutcome.Inserted -> item; is UpsertOutcome.Updated -> item; is UpsertOutcome.IgnoredDuplicate -> existing }

    companion object {
        const val INLINE_RELAY_THRESHOLD_BYTES = 384 * 1024
        const val ECHO_SUPPRESSION_TTL_MS = EchoSuppressionCache.DEFAULT_TTL_MS
        const val ECHO_SUPPRESSION_MAX_ENTRIES = EchoSuppressionCache.DEFAULT_MAX_ENTRIES
        const val MAX_CLOCK_SKEW_MS = 5_000L
        const val DEFAULT_RELAY_PULL_LIMIT = 8
        const val MAX_LAN_PULL_REPLY_ITEMS = 5
        private const val MAX_LAN_INLINE_BYTES = LanFrameCodec.MAX_FRAME_SIZE - 65_536
    }
}
