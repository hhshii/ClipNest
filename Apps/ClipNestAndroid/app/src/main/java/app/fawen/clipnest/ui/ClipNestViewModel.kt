package app.fawen.clipnest.ui

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.fawen.clipnest.ClipNestApplication
import app.fawen.clipnest.crypto.E2EEException
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.*
import app.fawen.clipnest.storage.ClipDeviceSummary
import app.fawen.clipnest.sync.*
import app.fawen.clipnest.system.ClipNestSyncService
import app.fawen.clipnest.system.ClipboardReadResult
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.io.File

enum class ClipCategoryFilter(val label: String) {
    ALL("全部"), PINNED("收藏"), TEXT("文本"), URL("链接"), MEDIA("媒体"), COLOR("颜色");

    fun matches(item: ClipItem) = when (this) {
        ALL -> true
        PINNED -> item.isPinned
        TEXT -> item.kind == ClipContentKind.TEXT
        URL -> item.kind == ClipContentKind.URL
        MEDIA -> item.hasBinaryMedia
        COLOR -> item.kind == ClipContentKind.COLOR
    }
}

data class ClipNestUiState(
    val searchQuery: String = "",
    val selectedFilter: ClipCategoryFilter = ClipCategoryFilter.ALL,
    val selectedDeviceID: String? = null,
    val toastMessage: String? = null,
    val isPulling: Boolean = false,
    val isUploadingMedia: Boolean = false,
    val isApplyingPassphrase: Boolean = false,
    val isForegroundServiceEnabled: Boolean = false,
    val previewItem: Pair<ClipItem, File?>? = null
)

class ClipNestViewModel(application: Application) : AndroidViewModel(application) {
    private val app = application as ClipNestApplication
    private val coordinator = app.syncCoordinator
    private val clipboard = app.clipboardHelper
    private var toastJob: Job? = null

    val localDeviceID = coordinator.deviceID
    val settings = coordinator.settings
    val relayState = coordinator.relayState
    val lanStatus = coordinator.lanStatus
    val roomFingerprint = coordinator.roomFingerprint
    val keyMismatchWarning = coordinator.keyMismatchWarning
    val devices: StateFlow<List<ClipDeviceSummary>> = coordinator.devices

    private val _uiState = MutableStateFlow(ClipNestUiState())
    val uiState: StateFlow<ClipNestUiState> = _uiState

    val filteredItems: StateFlow<List<ClipItem>> = combine(
        coordinator.items,
        _uiState.map { Triple(it.searchQuery, it.selectedFilter, it.selectedDeviceID) }.distinctUntilChanged()
    ) { items, (query, filter, dev) ->
        val trimmed = query.trim()
        items.filter { (dev == null || it.originDeviceID == dev) && filter.matches(it) && it.matchesSearch(trimmed) }
    }.stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyList())

    init {
        viewModelScope.launch {
            coordinator.devices.collect { list ->
                val sel = _uiState.value.selectedDeviceID
                if (sel != null && list.none { it.deviceID == sel }) _uiState.update { it.copy(selectedDeviceID = null) }
            }
        }
        viewModelScope.launch {
            coordinator.events.collect { event ->
                when (event) {
                    is SyncDiagnosticEvent.RemoteItemReceived ->
                        if (!event.item.isDeleted && (event.source == ReceiveSource.REALTIME || !_uiState.value.isPulling)) {
                            showToast("已同步来自 ${event.item.originDeviceName} 的剪贴板")
                        }
                    is SyncDiagnosticEvent.DecryptionFailed -> showToast("收到无法解密的消息，请检查房间口令/密钥")
                    is SyncDiagnosticEvent.MediaTransferFailed -> showToast(event.reason)
                    is SyncDiagnosticEvent.MediaReady -> Unit
                }
            }
        }
    }

    fun updateSearchQuery(query: String) = _uiState.update { it.copy(searchQuery = query) }
    fun selectFilter(filter: ClipCategoryFilter) = _uiState.update { it.copy(selectedFilter = filter) }
    fun selectDevice(deviceID: String?) = _uiState.update { it.copy(selectedDeviceID = deviceID) }
    fun dismissPreview() = _uiState.update { it.copy(previewItem = null) }
    fun refreshLanDiscoveryIfNeeded() = coordinator.refreshLanPeers()
    fun exportPairingUri() = coordinator.exportPairingUri()
    fun localMediaFile(item: ClipItem) = coordinator.localMediaFile(item)
    fun toggleAutoCaptureOnForeground(enabled: Boolean) = coordinator.updateSettings { it.copy(autoCaptureOnForeground = enabled) }
    fun toggleAutoCleanTrackingUrls(enabled: Boolean) = coordinator.updateSettings { it.copy(autoCleanTrackingUrls = enabled) }
    fun toggleLan(enabled: Boolean) { coordinator.toggleLan(enabled); showToast(if (enabled) "局域网直连已开启" else "局域网直连已关闭") }
    fun toggleRelay(enabled: Boolean) { coordinator.toggleRelay(enabled); showToast(if (enabled) "加密中继已开启" else "加密中继已关闭") }
    fun resetRelayUrl() = coordinator.resetRelayUrl().also { showToast("已恢复默认中继服务器") }
    fun togglePin(item: ClipItem) { viewModelScope.launch { coordinator.togglePin(item.id) } }
    fun deleteItem(item: ClipItem) { viewModelScope.launch { coordinator.deleteAndSync(item.id); showToast("已删除") } }

    fun setForegroundServiceEnabled(enabled: Boolean) {
        _uiState.update { it.copy(isForegroundServiceEnabled = enabled) }
        if (enabled) ClipNestSyncService.start(app) else ClipNestSyncService.stop(app)
        showToast(if (enabled) "后台常驻同步通知已开启" else "后台常驻同步通知已关闭")
    }

    fun applyRelayUrl(url: String) = coordinator.updateRelayUrl(url).also { ok ->
        showToast(if (ok) "中继地址已更新并重连" else "地址无效：需为 wss:// 或 https://（本地环回支持 ws://）")
    }

    fun copyRoomFingerprint() = roomFingerprint.value.let { copyAndToast(it, "ClipNest Room Fingerprint", "已复制房间指纹 #$it") }
    fun copySyncKey() = copyAndToast(coordinator.exportSyncKey(), "ClipNest Sync Key", "已复制端到端同步密钥（安全剪贴板，不会向外同步）", true)
    fun copyPairingUri() = copyAndToast(coordinator.exportPairingUri(), "ClipNest Pairing URI", "已复制配对链接（安全剪贴板，不会向外同步）", true)

    private fun copyAndToast(text: String, label: String, toast: String, sensitive: Boolean = false) {
        clipboard.copyText(text, label = label, isSensitive = sensitive)
        showToast(toast)
    }

    fun importSyncKeyFromClipboard() {
        val text = (clipboard.readPrimary() as? ClipboardReadResult.Text)?.text
        if (text != null) importSyncKey(text) else showToast("剪贴板中没有同步密钥文本")
    }

    fun importSyncKey(rawKey: String) = runCatching {
        val suffix = if (coordinator.importSyncKey(rawKey)) "（含中继地址）" else ""
        showToast("配对密钥已导入$suffix · 房间 #${roomFingerprint.value}")
        true
    }.getOrElse { showToast("密钥格式无效，请粘贴 clipnest-key: 或 clipnest-pair:// 文本"); false }

    fun applyPassphrase(passphrase: String, onComplete: (Boolean) -> Unit = {}) =
        launchBusy({ copy(isApplyingPassphrase = it) }) {
            val error = withContext(Dispatchers.Default) {
                try { coordinator.applyPassphrase(passphrase); null }
                catch (e: E2EEException.PassphraseTooShort) { "同步口令至少需要 ${e.minimumLength} 个字符" }
                catch (e: Exception) { e.message ?: "设置同步口令失败" }
            }
            onComplete(error == null)
            error ?: "口令已生效 · 房间 #${roomFingerprint.value}"
        }

    fun captureClipboardOnFocusIfEnabled() {
        if (!settings.value.autoCaptureOnForeground) return
        val text = clipboard.readTextForAutoCapture() ?: return
        viewModelScope.launch {
            val r = coordinator.captureLocalText(text)
            if (r.skippedReason == null) showToast(if (r.delivered) "已自动捕获并加密同步" else "已自动捕获剪贴板")
        }
    }

    fun captureClipboardManually() {
        when (val read = clipboard.readPrimary()) {
            is ClipboardReadResult.Text -> {
                if (coordinator.isEchoSuppressedText(read.text)) { showToast("剪贴板内容刚同步，无需重复发送"); return }
                viewModelScope.launch {
                    val r = coordinator.captureLocalText(read.text)
                    showToast(r.skippedReason ?: when {
                        r.sentViaLan && r.sentViaRelay -> "已通过局域网 + 云中继加密同步"
                        r.sentViaLan -> "已通过局域网直传"
                        r.sentViaRelay -> "已读取并加密同步"
                        else -> "已读取并保存到本地"
                    })
                }
            }
            is ClipboardReadResult.MediaUri -> captureMediaUris(listOf(read.uri), respectEchoGuard = true)
            ClipboardReadResult.Empty -> showToast("系统剪贴板为空")
        }
    }

    fun pullRecent() {
        if (_uiState.value.isPulling) return
        launchBusy({ copy(isPulling = it) }) {
            val count = coordinator.pullFromEnabledChannels()
            if (count > 0) "已拉取 $count 条最新同步内容" else "已是最新"
        }
    }

    fun captureMediaUris(uris: List<Uri>, respectEchoGuard: Boolean = false) {
        if (uris.isEmpty()) return
        launchBusy({ copy(isUploadingMedia = it) }) {
            var synced = 0; var saved = 0; var errorMsg: String? = null
            withContext(Dispatchers.IO) {
                for (uri in uris) {
                    val media = clipboard.readMediaFromUri(uri)
                    if (media == null) { errorMsg = "部分媒体无法读取或超过 16 MB 上限"; continue }
                    if (respectEchoGuard && coordinator.isEchoSuppressedMedia(media.bytes)) {
                        errorMsg = "剪贴板媒体刚同步，无需重复发送"; continue
                    }
                    val r = coordinator.captureLocalMedia(media, listOf(media.kind.rawValue))
                    when { r.delivered -> synced++; r.skippedReason == null -> saved++; else -> errorMsg = r.skippedReason }
                }
            }
            when { synced > 0 -> "已加密同步 $synced 项媒体"; saved > 0 -> "已保存 $saved 项媒体到本地"; else -> errorMsg ?: "媒体未变化" }
        }
    }

    fun copyItem(item: ClipItem, cleanTrackingUrl: Boolean = false) {
        if (item.hasBinaryMedia) {
            viewModelScope.launch {
                val file = coordinator.ensureLocalMediaFile(item) ?: run { showToast("媒体尚未下载完成"); return@launch }
                try {
                    clipboard.copyMediaFile(file, contentHash = item.contentHash)
                } catch (_: java.io.IOException) {
                    showToast("无法读取媒体文件")
                    return@launch
                }
                showToast("已复制媒体到系统剪贴板")
            }
            return
        }
        val text = item.text ?: return
        val output = if (cleanTrackingUrl) ContentClassifier.cleanTrackingParameters(text) else text
        if (output != text) coordinator.suppressLocalEcho(item)
        clipboard.copyText(output, contentHash = item.contentHash)
        showToast(if (cleanTrackingUrl) "已去除追踪参数并复制" else "已复制到系统剪贴板")
    }

    fun openMediaPreview(item: ClipItem) {
        viewModelScope.launch {
            val file = coordinator.localMediaFile(item) ?: coordinator.ensureLocalMediaFile(item)
            _uiState.update { it.copy(previewItem = item to file) }
        }
    }

    private fun launchBusy(setBusy: ClipNestUiState.(Boolean) -> ClipNestUiState, block: suspend () -> String) {
        viewModelScope.launch {
            _uiState.update { it.setBusy(true) }
            val msg = block()
            _uiState.update { it.setBusy(false) }
            showToast(msg)
        }
    }

    fun showToast(message: String) {
        _uiState.update { it.copy(toastMessage = message) }
        toastJob?.cancel()
        toastJob = viewModelScope.launch {
            delay(2_400)
            _uiState.update { if (it.toastMessage == message) it.copy(toastMessage = null) else it }
        }
    }
}
