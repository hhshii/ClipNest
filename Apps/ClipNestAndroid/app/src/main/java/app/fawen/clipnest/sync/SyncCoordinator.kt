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
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.File
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

sealed class SyncDiagnosticEvent {
    data class DecryptionFailed(val senderDeviceID: String, val channel: SyncChannelKind) : SyncDiagnosticEvent()
    data class MediaReady(val itemID: String, val localFileName: String) : SyncDiagnosticEvent()
    data class MediaTransferFailed(val itemID: String, val reason: String) : SyncDiagnosticEvent()
    data class RemoteItemReceived(val item: ClipItem, val channel: SyncChannelKind) : SyncDiagnosticEvent()
}

data class SyncDeliveryReport(
    val item: ClipItem,
    val sentViaRelay: Boolean,
    val skippedReason: String? = null
)

/**
 * Coordinates local storage, E2EE encryption/decryption, Relay WebSocket + HTTP blob/publish/recent,
 * and NSD LAN discovery with instant channel toggling.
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

    private var relayTransport: RelayTransport? = null
    private var relayCollectorJob: Job? = null
    private var relayStateJob: Job? = null
    private var blobClient: RelayBlobClient? = null
    private val inFlightBlobDownloads = ConcurrentHashMap<String, Job>()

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
        stopRelay()
        lanDiscovery?.stop()
        inFlightBlobDownloads.values.forEach { it.cancel() }
        inFlightBlobDownloads.clear()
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
        _roomFingerprint.value = crypto.roomFingerprint()
        applyChannels(_settings.value)
        scope.launch { pullRecentFromRelay() }
    }

    private fun applyChannels(current: SyncSettings) {
        val creds = runCatching { crypto.transportCredentials() }.getOrNull()

        // LAN Discovery toggle
        if (current.isLanEnabled && creds != null) {
            lanDiscovery?.start(deviceID, creds.lan.roomTag)
        } else {
            lanDiscovery?.stop()
            if (lanDiscovery == null) {
                _lanStatus.value = LanDiscoveryStatus(isEnabled = false, statusNote = "局域网发现已关闭")
            }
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

        var sentViaRelay = false
        if (_settings.value.isRelayEnabled) {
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
                    val reason = when {
                        e is RelayBlobException.HttpStatus && e.code == 413 -> "媒体超过公网中继单文件上限"
                        e is RelayBlobException.HttpStatus && e.code == 429 -> "同步过于频繁，请稍后再试"
                        else -> e.message ?: "媒体上传失败"
                    }
                    _events.tryEmit(SyncDiagnosticEvent.MediaTransferFailed(itemID, reason))
                    return SyncDeliveryReport(storedItem, sentViaRelay = false, skippedReason = reason)
                }
            } else {
                null
            }

            if (wireItem != null) {
                val envelope = crypto.seal(wireItem, deviceID)
                sentViaRelay = sendOverRelayOrPublish(envelope, creds.roomAuthToken)
            }
        }

        pruneOrphanMediaFiles()
        return SyncDeliveryReport(storedItem, sentViaRelay = sentViaRelay)
    }

    suspend fun captureLocalItem(item: ClipItem): SyncDeliveryReport {
        if (!item.canUseContent()) {
            return SyncDeliveryReport(item, sentViaRelay = false, skippedReason = "受保护内容不同步")
        }
        val outcome = store.upsert(item)
        reloadItems()
        if (outcome is UpsertOutcome.IgnoredDuplicate) {
            return SyncDeliveryReport(outcome.existing, sentViaRelay = false, skippedReason = "内容未变化")
        }

        var sentViaRelay = false
        if (_settings.value.isRelayEnabled) {
            val wireItem = item.copy(localMediaFileName = null)
            val envelope = crypto.seal(wireItem, deviceID)
            val authToken = runCatching { crypto.deriveRoomAuthToken() }.getOrNull()
            sentViaRelay = sendOverRelayOrPublish(envelope, authToken)
        }
        return SyncDeliveryReport(item, sentViaRelay = sentViaRelay)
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

    suspend fun pullRecentFromRelay(): Int {
        if (!_settings.value.isRelayEnabled) return 0
        val client = blobClient ?: return 0
        val creds = runCatching { crypto.sessionCredentials() }.getOrNull() ?: return 0
        val envelopes = runCatching {
            client.fetchRecentEnvelopes(creds.roomID, deviceID, creds.roomAuthToken)
        }.getOrDefault(emptyList())
        var insertedCount = 0
        for (envelope in envelopes) {
            val saved = handleIncoming(envelope, SyncChannelKind.RELAY)
            if (saved != null) insertedCount++
        }
        return insertedCount
    }

    suspend fun handleIncoming(
        envelope: SyncEnvelope,
        channel: SyncChannelKind,
        downloadRemoteMedia: Boolean = true
    ): ClipItem? {
        if (envelope.senderDeviceID == deviceID) return null
        val expectedRoomID = runCatching { crypto.deriveRoomID() }.getOrNull() ?: return null
        if (!envelope.roomID.equals(expectedRoomID, ignoreCase = true)) return null

        val opened = try {
            crypto.open(envelope)
        } catch (_: Exception) {
            _keyMismatchWarning.value = true
            _events.tryEmit(SyncDiagnosticEvent.DecryptionFailed(envelope.senderDeviceID, channel))
            return null
        }

        if (opened.originDeviceID == deviceID || !opened.canUseContent()) return null

        // Strip remote filesystem path to prevent path injection
        var sanitized = opened.copy(localMediaFileName = null)
        var freshlySavedFile: String? = null

        if (sanitized.hasBinaryMedia && sanitized.payloadData != null) {
            val raw = sanitized.payloadData!!
            if (!sanitized.matchesMediaHash(raw)) return null
            val ext = MediaFileStore.fileExtension(sanitized.kind, sanitized.mediaMimeType, sanitized.mediaFileName)
            val savedName = mediaStore.save(raw, UUID.randomUUID().toString(), ext)
            sanitized = sanitized.copy(
                localMediaFileName = savedName,
                mediaByteSize = raw.size,
                payloadData = null
            )
            freshlySavedFile = savedName
        }

        val outcome = store.upsert(sanitized)
        when (outcome) {
            is UpsertOutcome.IgnoredDuplicate -> {
                val existing = outcome.existing
                if (freshlySavedFile != null) {
                    if (existing.localMediaFileName == null &&
                        existing.kind == sanitized.kind &&
                        existing.contentHash.equals(sanitized.contentHash, ignoreCase = true)
                    ) {
                        val attached = store.attachLocalMedia(
                            matching = existing,
                            localMediaFileName = freshlySavedFile,
                            mediaByteSize = sanitized.mediaByteSize ?: 0
                        )
                        if (attached != null) {
                            reloadItems()
                            _events.tryEmit(SyncDiagnosticEvent.MediaReady(attached.id, freshlySavedFile))
                            return attached
                        }
                    }
                    mediaStore.delete(freshlySavedFile)
                }
                return null
            }
            is UpsertOutcome.Inserted -> {
                _keyMismatchWarning.value = false
                reloadItems()
                _events.tryEmit(SyncDiagnosticEvent.RemoteItemReceived(outcome.item, channel))
                if (downloadRemoteMedia &&
                    outcome.item.hasBinaryMedia &&
                    outcome.item.localMediaFileName == null &&
                    outcome.item.remoteBlobID != null
                ) {
                    scheduleBlobDownload(outcome.item, outcome.item.remoteBlobID)
                }
                return outcome.item
            }
            is UpsertOutcome.Updated -> {
                reloadItems()
                return outcome.item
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
