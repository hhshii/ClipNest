package app.fawen.clipnest.ui

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.crypto.E2EEException
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.SyncSettings
import app.fawen.clipnest.storage.ClipDeviceSummary
import app.fawen.clipnest.sync.LanDiscoveryStatus
import app.fawen.clipnest.sync.ReceiveSource
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.sync.SyncDiagnosticEvent
import app.fawen.clipnest.system.ClipNestSyncService
import app.fawen.clipnest.system.ClipboardReadResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

enum class ClipCategoryFilter(val label: String) {
    ALL("全部"),
    PINNED("收藏"),
    TEXT("文本"),
    URL("链接"),
    MEDIA("媒体"),
    COLOR("颜色")
}

class ClipNestViewModel(application: Application) : AndroidViewModel(application) {
    private val app = application as ClipNestApplication
    private val coordinator = app.syncCoordinator
    private val clipboard = app.clipboardHelper

    val localDeviceID: String = coordinator.deviceID
    val settings: StateFlow<SyncSettings> = coordinator.settings
    val relayState: StateFlow<RelayConnectionState> = coordinator.relayState
    val lanStatus: StateFlow<LanDiscoveryStatus> = coordinator.lanStatus
    val roomFingerprint: StateFlow<String> = coordinator.roomFingerprint
    val keyMismatchWarning: StateFlow<Boolean> = coordinator.keyMismatchWarning
    val devices: StateFlow<List<ClipDeviceSummary>> = coordinator.devices

    private val _searchQuery = MutableStateFlow("")
    val searchQuery: StateFlow<String> = _searchQuery.asStateFlow()

    private val _selectedFilter = MutableStateFlow(ClipCategoryFilter.ALL)
    val selectedFilter: StateFlow<ClipCategoryFilter> = _selectedFilter.asStateFlow()

    private val _selectedDeviceID = MutableStateFlow<String?>(null)
    val selectedDeviceID: StateFlow<String?> = _selectedDeviceID.asStateFlow()

    private val _toastMessage = MutableStateFlow<String?>(null)
    val toastMessage: StateFlow<String?> = _toastMessage.asStateFlow()

    private val _isPulling = MutableStateFlow(false)
    val isPulling: StateFlow<Boolean> = _isPulling.asStateFlow()

    private val _isUploadingMedia = MutableStateFlow(false)
    val isUploadingMedia: StateFlow<Boolean> = _isUploadingMedia.asStateFlow()

    private val _isApplyingPassphrase = MutableStateFlow(false)
    val isApplyingPassphrase: StateFlow<Boolean> = _isApplyingPassphrase.asStateFlow()

    private val _isForegroundServiceEnabled = MutableStateFlow(false)
    val isForegroundServiceEnabled: StateFlow<Boolean> = _isForegroundServiceEnabled.asStateFlow()

    private val _previewItem = MutableStateFlow<Pair<ClipItem, File?>?>(null)
    val previewItem: StateFlow<Pair<ClipItem, File?>?> = _previewItem.asStateFlow()

    val filteredItems: StateFlow<List<ClipItem>> = combine(
        coordinator.items,
        _searchQuery,
        _selectedFilter,
        _selectedDeviceID
    ) { items, query, filter, selectedDevice ->
        val trimmed = query.trim().lowercase()
        items.filter { item ->
            if (selectedDevice != null && item.originDeviceID != selectedDevice) {
                return@filter false
            }
            val matchesFilter = when (filter) {
                ClipCategoryFilter.ALL -> true
                ClipCategoryFilter.PINNED -> item.isPinned
                ClipCategoryFilter.TEXT -> item.kind == ClipContentKind.TEXT
                ClipCategoryFilter.URL -> item.kind == ClipContentKind.URL
                ClipCategoryFilter.MEDIA -> item.hasBinaryMedia
                ClipCategoryFilter.COLOR -> item.kind == ClipContentKind.COLOR
            }
            if (!matchesFilter) return@filter false
            if (trimmed.isEmpty()) return@filter true
            item.text?.lowercase()?.contains(trimmed) == true ||
                item.mediaFileName?.lowercase()?.contains(trimmed) == true ||
                item.originDeviceName.lowercase().contains(trimmed) ||
                item.tags.any { it.lowercase().contains(trimmed) }
        }
    }.stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyList())

    init {
        viewModelScope.launch {
            coordinator.devices.collect { list ->
                val selected = _selectedDeviceID.value
                if (selected != null && list.none { it.deviceID == selected }) {
                    _selectedDeviceID.value = null
                }
            }
        }
        viewModelScope.launch {
            coordinator.events.collect { event ->
                when (event) {
                    is SyncDiagnosticEvent.RemoteItemReceived -> {
                        if (!event.item.isDeleted && (event.source == ReceiveSource.REALTIME || !_isPulling.value)) {
                            showToast("已同步来自 ${event.item.originDeviceName} 的剪贴板")
                        }
                    }
                    is SyncDiagnosticEvent.DecryptionFailed -> {
                        showToast("收到无法解密的消息，请检查房间口令/密钥")
                    }
                    is SyncDiagnosticEvent.MediaTransferFailed -> {
                        showToast(event.reason)
                    }
                    is SyncDiagnosticEvent.MediaReady -> Unit
                }
            }
        }
    }

    fun updateSearchQuery(query: String) {
        _searchQuery.value = query
    }

    fun selectFilter(filter: ClipCategoryFilter) {
        _selectedFilter.value = filter
    }

    fun selectDevice(deviceID: String?) {
        _selectedDeviceID.value = deviceID
    }

    fun toggleLan(enabled: Boolean) {
        coordinator.toggleLan(enabled)
        showToast(if (enabled) "局域网直连已开启" else "局域网直连已关闭")
    }

    fun toggleRelay(enabled: Boolean) {
        coordinator.toggleRelay(enabled)
        showToast(if (enabled) "加密中继已开启" else "加密中继已关闭")
    }

    fun toggleAutoCaptureOnForeground(enabled: Boolean) {
        coordinator.updateSettings { it.copy(autoCaptureOnForeground = enabled) }
    }

    fun toggleAutoCleanTrackingUrls(enabled: Boolean) {
        coordinator.updateSettings { it.copy(autoCleanTrackingUrls = enabled) }
    }

    fun setForegroundServiceEnabled(enabled: Boolean) {
        _isForegroundServiceEnabled.value = enabled
        if (enabled) {
            ClipNestSyncService.start(app)
            showToast("后台常驻同步通知已开启")
        } else {
            ClipNestSyncService.stop(app)
            showToast("后台常驻同步通知已关闭")
        }
    }

    fun applyRelayUrl(url: String): Boolean {
        val ok = coordinator.updateRelayUrl(url)
        if (ok) {
            showToast("中继地址已更新并重连")
        } else {
            showToast("地址无效：需为 wss:// 或 https://（本地环回支持 ws://）")
        }
        return ok
    }

    fun resetRelayUrl(): String {
        val def = coordinator.resetRelayUrl()
        showToast("已恢复默认中继服务器")
        return def
    }

    fun copyRoomFingerprint() {
        val fp = roomFingerprint.value
        clipboard.copyText(fp, label = "ClipNest Room Fingerprint")
        showToast("已复制房间指纹 #$fp")
    }

    fun copySyncKey() {
        val key = coordinator.exportSyncKey()
        clipboard.copyText(key, label = "ClipNest Sync Key", isSensitive = true)
        showToast("已复制端到端同步密钥（安全剪贴板，不会向外同步）")
    }

    fun importSyncKeyFromClipboard() {
        when (val read = clipboard.readPrimary()) {
            is ClipboardReadResult.Text -> importSyncKey(read.text)
            else -> showToast("剪贴板中没有同步密钥文本")
        }
    }

    fun importSyncKey(rawKey: String): Boolean {
        return try {
            coordinator.importSyncKey(rawKey)
            showToast("同步密钥已导入 · 房间 #${roomFingerprint.value}")
            true
        } catch (_: Exception) {
            showToast("密钥格式无效，请确认复制了完整 clipnest-key: 文本")
            false
        }
    }

    fun applyPassphrase(passphrase: String, onComplete: (Boolean) -> Unit = {}) {
        viewModelScope.launch {
            _isApplyingPassphrase.value = true
            val error = withContext(Dispatchers.Default) {
                try {
                    coordinator.applyPassphrase(passphrase)
                    null
                } catch (e: E2EEException.PassphraseTooShort) {
                    "同步口令至少需要 ${e.minimumLength} 个字符"
                } catch (e: Exception) {
                    e.message ?: "设置同步口令失败"
                }
            }
            _isApplyingPassphrase.value = false
            if (error == null) {
                showToast("口令已生效 · 房间 #${roomFingerprint.value}")
                onComplete(true)
            } else {
                showToast(error)
                onComplete(false)
            }
        }
    }

    fun captureClipboardOnFocusIfEnabled() {
        if (!settings.value.autoCaptureOnForeground) return
        val text = clipboard.readTextForAutoCapture() ?: return
        viewModelScope.launch {
            val report = coordinator.captureLocalText(text)
            if (report.skippedReason == null) {
                showToast(if (report.delivered) "已自动捕获并加密同步" else "已自动捕获剪贴板")
            }
        }
    }

    fun captureClipboardManually() {
        when (val read = clipboard.readPrimary()) {
            is ClipboardReadResult.Text -> {
                if (clipboard.isRecentSelfWriteText(read.text) || coordinator.isEchoSuppressedText(read.text)) {
                    showToast("剪贴板内容刚同步，无需重复发送")
                    return
                }
                viewModelScope.launch {
                    val report = coordinator.captureLocalText(read.text)
                    val msg = when {
                        report.skippedReason != null -> report.skippedReason
                        report.sentViaLan && report.sentViaRelay -> "已通过局域网 + 云中继加密同步"
                        report.sentViaLan -> "已通过局域网直传"
                        report.sentViaRelay -> "已读取并加密同步"
                        else -> "已读取并保存到本地"
                    }
                    showToast(msg)
                }
            }
            is ClipboardReadResult.MediaUri -> {
                captureMediaUris(listOf(read.uri), respectEchoGuard = true)
            }
            ClipboardReadResult.Empty -> {
                showToast("系统剪贴板为空")
            }
        }
    }

    fun pullRecent() {
        if (_isPulling.value) return
        viewModelScope.launch {
            _isPulling.value = true
            val count = coordinator.pullFromEnabledChannels()
            _isPulling.value = false
            showToast(if (count > 0) "已拉取 $count 条最新同步内容" else "已是最新")
        }
    }

    fun captureMediaUris(uris: List<Uri>, respectEchoGuard: Boolean = false) {
        if (uris.isEmpty()) return
        viewModelScope.launch {
            _isUploadingMedia.value = true
            var synced = 0
            var saved = 0
            var errorMsg: String? = null
            withContext(Dispatchers.IO) {
                for (uri in uris) {
                    val media = clipboard.readMediaFromUri(uri)
                    if (media == null) {
                        errorMsg = "部分媒体无法读取或超过 16 MB 上限"
                        continue
                    }
                    if (respectEchoGuard &&
                        (clipboard.isRecentSelfWriteMedia(media.bytes) || coordinator.isEchoSuppressedMedia(media.bytes))
                    ) {
                        errorMsg = "剪贴板媒体刚同步，无需重复发送"
                        continue
                    }
                    val report = coordinator.captureLocalMedia(
                        kind = media.kind,
                        data = media.bytes,
                        thumbnailData = media.thumbnailBytes,
                        fileName = media.fileName,
                        mimeType = media.mimeType,
                        tags = listOf(media.kind.rawValue)
                    )
                    if (report.delivered) {
                        synced++
                    } else if (report.skippedReason == null) {
                        saved++
                    } else {
                        errorMsg = report.skippedReason
                    }
                }
            }
            _isUploadingMedia.value = false
            val msg = when {
                synced > 0 -> "已加密同步 $synced 项媒体"
                saved > 0 -> "已保存 $saved 项媒体到本地"
                else -> errorMsg ?: "媒体未变化"
            }
            showToast(msg)
        }
    }

    fun copyItem(item: ClipItem, cleanTrackingUrl: Boolean = false) {
        // Suppress local echo before writing to system clipboard; keep origin intact and never re-push.
        coordinator.suppressLocalEcho(item)
        if (item.hasBinaryMedia) {
            viewModelScope.launch {
                val file = coordinator.ensureLocalMediaFile(item)
                if (file != null) {
                    val bytes = withContext(Dispatchers.IO) {
                        runCatching { file.readBytes() }.getOrNull()
                    }
                    if (bytes != null) {
                        coordinator.suppressLocalEchoMedia(bytes, item.contentHash)
                    }
                    clipboard.copyMediaFile(file, contentHash = item.contentHash)
                    showToast("已复制媒体到系统剪贴板")
                } else {
                    showToast("媒体尚未下载完成")
                }
            }
            return
        }
        val text = item.text ?: return
        val output = if (cleanTrackingUrl) ContentClassifier.cleanTrackingParameters(text) else text
        if (output != text) {
            coordinator.suppressLocalEchoText(output)
        }
        clipboard.copyText(output, contentHash = item.contentHash)
        showToast(if (cleanTrackingUrl) "已去除追踪参数并复制" else "已复制到系统剪贴板")
    }

    fun openMediaPreview(item: ClipItem) {
        viewModelScope.launch {
            val file = coordinator.localMediaFile(item) ?: coordinator.ensureLocalMediaFile(item)
            _previewItem.value = item to file
        }
    }

    fun dismissPreview() {
        _previewItem.value = null
    }

    fun togglePin(item: ClipItem) {
        viewModelScope.launch {
            coordinator.togglePin(item.id)
        }
    }

    fun deleteItem(item: ClipItem) {
        viewModelScope.launch {
            coordinator.deleteAndSync(item.id)
            showToast("已删除")
        }
    }

    fun localMediaFile(item: ClipItem): File? = coordinator.localMediaFile(item)

    fun showToast(message: String) {
        _toastMessage.value = message
        viewModelScope.launch {
            delay(2_400)
            if (_toastMessage.value == message) {
                _toastMessage.value = null
            }
        }
    }
}
