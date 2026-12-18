package app.fawen.clipnest.ui

import android.graphics.BitmapFactory
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.CloudSync
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.ContentPasteGo
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Videocam
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.sync.LanDiscoveryStatus
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.ui.theme.StatusAmber
import app.fawen.clipnest.ui.theme.StatusGray
import app.fawen.clipnest.ui.theme.StatusGreen
import coil.compose.AsyncImage
import java.io.File
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ClipNestScreen(
    viewModel: ClipNestViewModel,
    initialOpenSettings: Boolean = false
) {
    val settings by viewModel.settings.collectAsState()
    val relayState by viewModel.relayState.collectAsState()
    val lanStatus by viewModel.lanStatus.collectAsState()
    val roomFingerprint by viewModel.roomFingerprint.collectAsState()
    val keyMismatchWarning by viewModel.keyMismatchWarning.collectAsState()
    val items by viewModel.filteredItems.collectAsState()
    val devices by viewModel.devices.collectAsState()
    val selectedDeviceID by viewModel.selectedDeviceID.collectAsState()
    val searchQuery by viewModel.searchQuery.collectAsState()
    val selectedFilter by viewModel.selectedFilter.collectAsState()
    val toastMessage by viewModel.toastMessage.collectAsState()
    val isPulling by viewModel.isPulling.collectAsState()
    val isUploadingMedia by viewModel.isUploadingMedia.collectAsState()
    val isApplyingPassphrase by viewModel.isApplyingPassphrase.collectAsState()
    val isForegroundServiceEnabled by viewModel.isForegroundServiceEnabled.collectAsState()
    val previewTarget by viewModel.previewItem.collectAsState()

    var showSettings by remember { mutableStateOf(initialOpenSettings) }

    val mediaPicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.PickMultipleVisualMedia(maxItems = 6)
    ) { uris ->
        if (uris.isNotEmpty()) {
            viewModel.captureMediaUris(uris)
        }
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background
                ),
                title = {
                    Column {
                        Text(
                            text = "剪存",
                            style = MaterialTheme.typography.titleLarge,
                            fontWeight = FontWeight.Bold
                        )
                        Text(
                            text = "端到端加密跨设备剪贴板",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                },
                actions = {
                    ChannelPill(
                        label = "LAN",
                        dotColor = when {
                            !settings.isLanEnabled -> StatusGray
                            lanStatus.isConnected -> StatusGreen
                            else -> StatusAmber
                        },
                        enabled = settings.isLanEnabled,
                        onClick = { viewModel.toggleLan(!settings.isLanEnabled) }
                    )
                    Spacer(Modifier.width(6.dp))
                    ChannelPill(
                        label = "Relay",
                        dotColor = when {
                            !settings.isRelayEnabled -> StatusGray
                            relayState == RelayConnectionState.CONNECTED -> StatusGreen
                            else -> StatusAmber
                        },
                        enabled = settings.isRelayEnabled,
                        onClick = { viewModel.toggleRelay(!settings.isRelayEnabled) }
                    )
                    IconButton(onClick = { showSettings = true }) {
                        Icon(Icons.Outlined.Settings, contentDescription = "同步设置")
                    }
                }
            )
        },
        bottomBar = {
            BottomActionDock(
                toastMessage = toastMessage,
                isPulling = isPulling,
                isUploadingMedia = isUploadingMedia,
                onCaptureClipboard = { viewModel.captureClipboardManually() },
                onPickMedia = {
                    mediaPicker.launch(
                        PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
                    )
                },
                onPullRecent = { viewModel.pullRecent() }
            )
        }
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
            contentPadding = PaddingValues(bottom = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            item(key = "room-status") {
                RoomStatusStrip(
                    roomFingerprint = roomFingerprint,
                    relayState = relayState,
                    lanStatus = lanStatus,
                    onCopyFingerprint = { viewModel.copyRoomFingerprint() },
                    onOpenSettings = { showSettings = true }
                )
            }

            if (keyMismatchWarning) {
                item(key = "key-mismatch") {
                    Surface(
                        shape = RoundedCornerShape(12.dp),
                        color = StatusAmber.copy(alpha = 0.14f),
                        border = BorderStroke(1.dp, StatusAmber.copy(alpha = 0.45f)),
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp)
                            .clickable { showSettings = true }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(
                                Icons.Outlined.WarningAmber,
                                contentDescription = null,
                                tint = StatusAmber,
                                modifier = Modifier.size(18.dp)
                            )
                            Spacer(Modifier.width(8.dp))
                            Text(
                                text = "检测到其他设备密钥不一致，轻点统一同步口令或密钥",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurface
                            )
                        }
                    }
                }
            }

            item(key = "search-bar") {
                OutlinedTextField(
                    value = searchQuery,
                    onValueChange = { viewModel.updateSearchQuery(it) },
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp),
                    placeholder = { Text("搜索内容、域名或来源设备") },
                    leadingIcon = { Icon(Icons.Outlined.Search, contentDescription = null) },
                    singleLine = true,
                    shape = RoundedCornerShape(14.dp),
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedContainerColor = MaterialTheme.colorScheme.surface,
                        unfocusedContainerColor = MaterialTheme.colorScheme.surface
                    )
                )
            }

            item(key = "filter-chips") {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = 16.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    ClipCategoryFilter.entries.forEach { filter ->
                        FilterChip(
                            selected = selectedFilter == filter,
                            onClick = { viewModel.selectFilter(filter) },
                            label = { Text(filter.label) }
                        )
                    }
                }
            }

            if (devices.size > 1) {
                item(key = "device-filter-chips") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState())
                            .padding(horizontal = 16.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        FilterChip(
                            selected = selectedDeviceID == null,
                            onClick = { viewModel.selectDevice(null) },
                            label = { Text("全部设备") }
                        )
                        devices.forEach { device ->
                            val label = if (device.deviceID == viewModel.localDeviceID) {
                                "本机 (${device.itemCount})"
                            } else {
                                "${device.deviceName} (${device.itemCount})"
                            }
                            FilterChip(
                                selected = selectedDeviceID == device.deviceID,
                                onClick = {
                                    viewModel.selectDevice(
                                        if (selectedDeviceID == device.deviceID) null else device.deviceID
                                    )
                                },
                                label = { Text(label) }
                            )
                        }
                    }
                }
            }

            if (items.isEmpty()) {
                item(key = "empty-state") {
                    EmptyHistoryState(
                        hasQuery = searchQuery.isNotBlank() ||
                            selectedFilter != ClipCategoryFilter.ALL ||
                            selectedDeviceID != null,
                        onCaptureClipboard = { viewModel.captureClipboardManually() },
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            } else {
                items(items, key = { it.id }) { item ->
                    Box(modifier = Modifier.padding(horizontal = 16.dp)) {
                        ClipItemCard(
                            item = item,
                            localFile = viewModel.localMediaFile(item),
                            onClick = {
                                if (item.hasBinaryMedia) {
                                    viewModel.openMediaPreview(item)
                                } else {
                                    viewModel.copyItem(item)
                                }
                            },
                            onCopy = { viewModel.copyItem(item) },
                            onCleanUrlCopy = { viewModel.copyItem(item, cleanTrackingUrl = true) },
                            onTogglePin = { viewModel.togglePin(item) },
                            onDelete = { viewModel.deleteItem(item) }
                        )
                    }
                }
            }
        }
    }

    if (showSettings) {
        SettingsSheet(
            settings = settings,
            relayState = relayState,
            lanStatus = lanStatus,
            roomFingerprint = roomFingerprint,
            isApplyingPassphrase = isApplyingPassphrase,
            isForegroundServiceEnabled = isForegroundServiceEnabled,
            onDismiss = { showSettings = false },
            onToggleLan = viewModel::toggleLan,
            onToggleRelay = viewModel::toggleRelay,
            onToggleAutoCapture = viewModel::toggleAutoCaptureOnForeground,
            onToggleAutoCleanUrl = viewModel::toggleAutoCleanTrackingUrls,
            onToggleForegroundService = viewModel::setForegroundServiceEnabled,
            onApplyRelayUrl = viewModel::applyRelayUrl,
            onResetRelayUrl = viewModel::resetRelayUrl,
            onCopyFingerprint = viewModel::copyRoomFingerprint,
            onApplyPassphrase = viewModel::applyPassphrase,
            onCopySyncKey = viewModel::copySyncKey,
            onImportKeyFromClipboard = viewModel::importSyncKeyFromClipboard,
            onImportKeyText = viewModel::importSyncKey
        )
    }

    previewTarget?.let { (item, file) ->
        MediaPreviewDialog(
            item = item,
            file = file,
            onCopy = {
                viewModel.copyItem(item)
                viewModel.dismissPreview()
            },
            onDismiss = { viewModel.dismissPreview() }
        )
    }
}

@Composable
private fun ChannelPill(
    label: String,
    dotColor: Color,
    enabled: Boolean,
    onClick: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(999.dp),
        color = if (enabled) {
            MaterialTheme.colorScheme.surfaceVariant
        } else {
            MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f)
        },
        border = BorderStroke(
            width = 1.dp,
            color = if (enabled) dotColor.copy(alpha = 0.45f) else MaterialTheme.colorScheme.outlineVariant
        ),
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(7.dp)
                    .clip(CircleShape)
                    .background(dotColor)
            )
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                fontWeight = FontWeight.SemiBold,
                color = if (enabled) {
                    MaterialTheme.colorScheme.onSurface
                } else {
                    MaterialTheme.colorScheme.onSurfaceVariant
                }
            )
        }
    }
}

@Composable
private fun RoomStatusStrip(
    roomFingerprint: String,
    relayState: RelayConnectionState,
    lanStatus: LanDiscoveryStatus,
    onCopyFingerprint: () -> Unit,
    onOpenSettings: () -> Unit
) {
    val liveSummary = when {
        relayState == RelayConnectionState.CONNECTED && lanStatus.isConnected ->
            "局域网直连 ${lanStatus.connectedPeerCount} 台 · 中继在线"
        lanStatus.isConnected ->
            "局域网加密直连已就绪（${lanStatus.connectedPeerCount} 台）"
        relayState == RelayConnectionState.CONNECTED && lanStatus.hasPeers ->
            "中继在线 · 发现 ${lanStatus.peers.size} 台局域网设备"
        relayState == RelayConnectionState.CONNECTED -> "加密中继实时在线"
        relayState == RelayConnectionState.CONNECTING -> "正在连接中继服务器…"
        relayState == RelayConnectionState.RECONNECTING -> "中继重连中…"
        lanStatus.isEnabled -> "局域网直连待命中（中继已关闭）"
        else -> "离线本地模式"
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Surface(
            shape = RoundedCornerShape(10.dp),
            color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.55f),
            modifier = Modifier.clickable(onClick = onCopyFingerprint)
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp)
            ) {
                Icon(
                    Icons.Outlined.Lock,
                    contentDescription = null,
                    modifier = Modifier.size(13.dp),
                    tint = MaterialTheme.colorScheme.primary
                )
                Text(
                    text = "#$roomFingerprint",
                    style = MaterialTheme.typography.labelMedium,
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onPrimaryContainer
                )
            }
        }

        Text(
            text = liveSummary,
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier
                .padding(start = 10.dp)
                .clickable(onClick = onOpenSettings)
        )
    }
}

@Composable
private fun ClipItemCard(
    item: ClipItem,
    localFile: File?,
    onClick: () -> Unit,
    onCopy: () -> Unit,
    onCleanUrlCopy: () -> Unit,
    onTogglePin: () -> Unit,
    onDelete: () -> Unit
) {
    Card(
        shape = RoundedCornerShape(16.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface),
        border = BorderStroke(
            width = 1.dp,
            color = if (item.isPinned) {
                MaterialTheme.colorScheme.primary.copy(alpha = 0.35f)
            } else {
                MaterialTheme.colorScheme.outlineVariant
            }
        ),
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
    ) {
        Column(modifier = Modifier.padding(14.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                // Visual preview for color or media
                when (item.kind) {
                    ClipContentKind.COLOR -> {
                        val parsed = parseHexColor(item.text.orEmpty())
                        Box(
                            modifier = Modifier
                                .size(44.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(parsed ?: MaterialTheme.colorScheme.primaryContainer)
                        )
                    }
                    ClipContentKind.IMAGE, ClipContentKind.VIDEO -> {
                        MediaThumbBox(item = item, localFile = localFile)
                    }
                    else -> Unit
                }

                Column(modifier = Modifier.weight(1f)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        KindBadge(item.kind)
                        if (item.isPinned) {
                            Surface(
                                shape = RoundedCornerShape(6.dp),
                                color = StatusAmber.copy(alpha = 0.16f)
                            ) {
                                Text(
                                    text = "已置顶",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = StatusAmber,
                                    modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp)
                                )
                            }
                        }
                        item.formattedMediaSize?.let { size ->
                            Text(
                                text = size,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }

                    Spacer(Modifier.height(6.dp))

                    Text(
                        text = item.displayPreview,
                        style = MaterialTheme.typography.bodyMedium,
                        maxLines = 4,
                        overflow = TextOverflow.Ellipsis,
                        color = MaterialTheme.colorScheme.onSurface
                    )
                }
            }

            Spacer(Modifier.height(10.dp))

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(
                    text = "${item.originDeviceName} · ${formatRelativeTime(item.updatedAt)}",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )

                Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                    if (item.kind == ClipContentKind.URL) {
                        IconButton(onClick = onCleanUrlCopy, modifier = Modifier.size(32.dp)) {
                            Icon(
                                Icons.Outlined.AutoAwesome,
                                contentDescription = "去追踪复制",
                                modifier = Modifier.size(17.dp),
                                tint = MaterialTheme.colorScheme.primary
                            )
                        }
                    }
                    IconButton(onClick = onCopy, modifier = Modifier.size(32.dp)) {
                        Icon(
                            Icons.Outlined.ContentCopy,
                            contentDescription = "复制",
                            modifier = Modifier.size(17.dp)
                        )
                    }
                    IconButton(onClick = onTogglePin, modifier = Modifier.size(32.dp)) {
                        Icon(
                            Icons.Outlined.PushPin,
                            contentDescription = if (item.isPinned) "取消置顶" else "置顶",
                            modifier = Modifier.size(17.dp),
                            tint = if (item.isPinned) StatusAmber else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    IconButton(onClick = onDelete, modifier = Modifier.size(32.dp)) {
                        Icon(
                            Icons.Outlined.DeleteOutline,
                            contentDescription = "删除",
                            modifier = Modifier.size(17.dp),
                            tint = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun MediaThumbBox(item: ClipItem, localFile: File?) {
    val thumbBitmap = remember(item.id, item.thumbnailData) {
        item.thumbnailData?.let { bytes ->
            runCatching { BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap() }.getOrNull()
        }
    }
    Box(
        modifier = Modifier
            .size(56.dp)
            .clip(RoundedCornerShape(10.dp))
            .background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center
    ) {
        when {
            thumbBitmap != null -> {
                Image(
                    bitmap = thumbBitmap,
                    contentDescription = item.mediaFileName,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            }
            localFile != null && item.kind == ClipContentKind.IMAGE -> {
                AsyncImage(
                    model = localFile,
                    contentDescription = item.mediaFileName,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            }
            else -> {
                Icon(
                    imageVector = if (item.kind == ClipContentKind.VIDEO) Icons.Outlined.Videocam else Icons.Outlined.Image,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary
                )
            }
        }
    }
}

@Composable
private fun KindBadge(kind: ClipContentKind) {
    val (label, bg, fg) = when (kind) {
        ClipContentKind.URL -> Triple("链接", Color(0xFFDBEAFE), Color(0xFF1D4ED8))
        ClipContentKind.IMAGE -> Triple("图片", Color(0xFFDCFCE7), Color(0xFF15803D))
        ClipContentKind.VIDEO -> Triple("视频", Color(0xFFFCE7F3), Color(0xFFBE185D))
        ClipContentKind.COLOR -> Triple("颜色", Color(0xFFFEF3C7), Color(0xFFB45309))
        ClipContentKind.FILE -> Triple("文件", Color(0xFFE2E8F0), Color(0xFF334155))
        ClipContentKind.TEXT -> Triple("文本", MaterialTheme.colorScheme.surfaceVariant, MaterialTheme.colorScheme.onSurfaceVariant)
    }
    Surface(
        shape = RoundedCornerShape(6.dp),
        color = bg
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(3.dp)
        ) {
            if (kind == ClipContentKind.URL) {
                Icon(Icons.Outlined.Link, contentDescription = null, modifier = Modifier.size(11.dp), tint = fg)
            }
            Text(
                text = label,
                style = MaterialTheme.typography.labelSmall,
                color = fg,
                fontWeight = FontWeight.Medium
            )
        }
    }
}

@Composable
private fun BottomActionDock(
    toastMessage: String?,
    isPulling: Boolean,
    isUploadingMedia: Boolean,
    onCaptureClipboard: () -> Unit,
    onPickMedia: () -> Unit,
    onPullRecent: () -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .navigationBarsPadding()
            .padding(horizontal = 16.dp, vertical = 10.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        AnimatedVisibility(visible = toastMessage != null) {
            Surface(
                shape = RoundedCornerShape(999.dp),
                color = MaterialTheme.colorScheme.inverseSurface,
                modifier = Modifier.padding(bottom = 8.dp)
            ) {
                Text(
                    text = toastMessage.orEmpty(),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.inverseOnSurface,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp)
                )
            }
        }

        Surface(
            shape = RoundedCornerShape(22.dp),
            color = MaterialTheme.colorScheme.surface,
            tonalElevation = 4.dp,
            shadowElevation = 6.dp,
            border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = onCaptureClipboard,
                    shape = RoundedCornerShape(14.dp),
                    modifier = Modifier
                        .weight(1f)
                        .height(46.dp)
                ) {
                    Icon(
                        Icons.Outlined.ContentPasteGo,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp)
                    )
                    Spacer(Modifier.width(6.dp))
                    Text("读取并同步剪贴板", fontWeight = FontWeight.SemiBold)
                }

                FilledTonalIconButton(
                    onClick = onPickMedia,
                    enabled = !isUploadingMedia,
                    modifier = Modifier.size(46.dp)
                ) {
                    if (isUploadingMedia) {
                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    } else {
                        Icon(Icons.Outlined.PhotoLibrary, contentDescription = "选择图片或视频")
                    }
                }

                FilledTonalIconButton(
                    onClick = onPullRecent,
                    enabled = !isPulling,
                    modifier = Modifier.size(46.dp)
                ) {
                    if (isPulling) {
                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    } else {
                        Icon(Icons.Outlined.CloudSync, contentDescription = "拉取最新同步")
                    }
                }
            }
        }
    }
}

@Composable
private fun EmptyHistoryState(
    hasQuery: Boolean,
    onCaptureClipboard: () -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier.padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Surface(
            shape = CircleShape,
            color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.6f),
            modifier = Modifier.size(64.dp)
        ) {
            Box(contentAlignment = Alignment.Center) {
                Icon(
                    Icons.Outlined.ContentPasteGo,
                    contentDescription = null,
                    modifier = Modifier.size(30.dp),
                    tint = MaterialTheme.colorScheme.primary
                )
            }
        }
        Spacer(Modifier.height(14.dp))
        Text(
            text = if (hasQuery) "没有匹配的剪贴板记录" else "剪贴板历史为空",
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.SemiBold
        )
        Spacer(Modifier.height(6.dp))
        Text(
            text = if (hasQuery) {
                "尝试更换搜索关键词或切换分类筛选"
            } else {
                "复制任意文本、链接或图片后，点击下方按钮即可 AES-256-GCM 端到端加密同步到其他设备"
            },
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        if (!hasQuery) {
            Spacer(Modifier.height(16.dp))
            TextButton(onClick = onCaptureClipboard) {
                Text("立即读取当前剪贴板")
            }
        }
    }
}

@Composable
private fun MediaPreviewDialog(
    item: ClipItem,
    file: File?,
    onCopy: () -> Unit,
    onDismiss: () -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(item.mediaFileName ?: item.displayPreview, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        text = {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                if (file != null && item.kind == ClipContentKind.IMAGE) {
                    AsyncImage(
                        model = file,
                        contentDescription = item.mediaFileName,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(260.dp)
                            .clip(RoundedCornerShape(12.dp))
                    )
                } else {
                    Text(
                        text = buildString {
                            append("类型：").append(item.mediaMimeType ?: item.kind.rawValue)
                            item.formattedMediaSize?.let { append("\n大小：").append(it) }
                            if (file != null) append("\n已下载到本地安全目录")
                            else append("\n正在从加密中继下载…")
                        },
                        style = MaterialTheme.typography.bodyMedium
                    )
                }
            }
        },
        confirmButton = {
            Button(onClick = onCopy) {
                Text("复制到剪贴板")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("关闭")
            }
        }
    )
}

private fun parseHexColor(raw: String): Color? {
    val clean = raw.trim().removePrefix("#")
    val argb = when (clean.length) {
        3 -> {
            val r = "${clean[0]}${clean[0]}"
            val g = "${clean[1]}${clean[1]}"
            val b = "${clean[2]}${clean[2]}"
            "FF$r$g$b".toLongOrNull(16)
        }
        6 -> "FF$clean".toLongOrNull(16)
        8 -> clean.toLongOrNull(16)
        else -> null
    } ?: return null
    return Color(argb)
}

private fun formatRelativeTime(instant: Instant): String {
    val diff = Duration.between(instant, Instant.now())
    return when {
        diff.seconds < 45 -> "刚刚"
        diff.toMinutes() < 60 -> "${diff.toMinutes()} 分钟前"
        diff.toHours() < 24 -> "${diff.toHours()} 小时前"
        else -> DateTimeFormatter.ofPattern("MM-dd HH:mm")
            .withZone(ZoneId.systemDefault())
            .format(instant)
    }
}
