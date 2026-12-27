package app.fawen.clipnest.ui

import android.graphics.BitmapFactory
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts.*
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import app.fawen.clipnest.model.*
import app.fawen.clipnest.sync.*
import app.fawen.clipnest.ui.theme.*
import coil.compose.AsyncImage
import java.io.File
import java.time.*
import java.time.format.DateTimeFormatter

private val DATE_FORMATTER: DateTimeFormatter = DateTimeFormatter.ofPattern("MM-dd HH:mm")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ClipNestScreen(viewModel: ClipNestViewModel, initialOpenSettings: Boolean = false) {
    val settings by viewModel.settings.collectAsState()
    val relayState by viewModel.relayState.collectAsState()
    val lanStatus by viewModel.lanStatus.collectAsState()
    val roomFingerprint by viewModel.roomFingerprint.collectAsState()
    val keyMismatchWarning by viewModel.keyMismatchWarning.collectAsState()
    val items by viewModel.filteredItems.collectAsState()
    val devices by viewModel.devices.collectAsState()
    val ui by viewModel.uiState.collectAsState()
    var showSettings by remember { mutableStateOf(initialOpenSettings) }
    var qrDialogTab by remember { mutableStateOf<QrPairingTab?>(null) }
    val mediaPicker = rememberLauncherForActivityResult(PickMultipleVisualMedia(6)) { if (it.isNotEmpty()) viewModel.captureMediaUris(it) }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.background),
                title = {
                    Column {
                        Text("剪存", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                        Text("端到端加密跨设备剪贴板", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                },
                actions = {
                    ChannelPill("LAN", settings.isLanEnabled, lanStatus.isConnected) { viewModel.toggleLan(!settings.isLanEnabled) }
                    Spacer(Modifier.width(6.dp))
                    ChannelPill("Relay", settings.isRelayEnabled, relayState == RelayConnectionState.CONNECTED) { viewModel.toggleRelay(!settings.isRelayEnabled) }
                    IconButton(onClick = { showSettings = true }) { Icon(Icons.Outlined.Settings, "同步设置") }
                }
            )
        },
        bottomBar = {
            BottomActionDock(ui, viewModel::captureClipboardManually, viewModel::pullRecent) {
                mediaPicker.launch(PickVisualMediaRequest(PickVisualMedia.ImageAndVideo))
            }
        }
    ) { innerPadding ->
        LazyColumn(Modifier.fillMaxSize().padding(innerPadding), contentPadding = PaddingValues(bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item(key = "room-status") { RoomStatusStrip(roomFingerprint, relayState, lanStatus, viewModel::copyRoomFingerprint) { showSettings = true } }

            if (keyMismatchWarning || (lanStatus.isEnabled && !lanStatus.isConnected && lanStatus.otherRoomPeerCount > 0)) {
                item(key = "key-mismatch") {
                    val text = if (keyMismatchWarning) "检测到其他设备密钥不一致，轻点扫码或统一同步密钥"
                    else "局域网发现 ${lanStatus.otherRoomPeerCount} 台不同房间的 ClipNest 设备，轻点扫码配对"
                    PillSurface(StatusAmber.copy(alpha = 0.14f), Modifier.fillMaxWidth().padding(horizontal = 16.dp).clickable { qrDialogTab = QrPairingTab.SCAN }, StatusAmber.copy(alpha = 0.45f), 12.dp) {
                        Row(Modifier.padding(horizontal = 12.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Icon(Icons.Outlined.WarningAmber, null, tint = StatusAmber, modifier = Modifier.size(18.dp))
                            Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurface, modifier = Modifier.weight(1f))
                            Icon(Icons.Outlined.QrCodeScanner, "扫码配对", tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(20.dp))
                        }
                    }
                }
            }

            item(key = "search-bar") {
                OutlinedTextField(
                    value = ui.searchQuery, onValueChange = viewModel::updateSearchQuery, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                    placeholder = { Text("搜索内容、域名或来源设备") }, leadingIcon = { Icon(Icons.Outlined.Search, null) }, singleLine = true, shape = RoundedCornerShape(14.dp),
                    colors = OutlinedTextFieldDefaults.colors(focusedContainerColor = MaterialTheme.colorScheme.surface, unfocusedContainerColor = MaterialTheme.colorScheme.surface)
                )
            }

            item(key = "filter-chips") { FilterChipRow(ClipCategoryFilter.entries, { it == ui.selectedFilter }, { it.label }, viewModel::selectFilter) }

            if (devices.size > 1) {
                item(key = "device-filter-chips") {
                    val labels = mapOf<String?, String>(null to "全部设备") + devices.associate { d ->
                        d.deviceID to if (d.deviceID == viewModel.localDeviceID) "本机 (${d.itemCount})" else "${d.deviceName} (${d.itemCount})"
                    }
                    FilterChipRow(listOf<String?>(null) + devices.map { it.deviceID }, { it == ui.selectedDeviceID }, { labels[it].orEmpty() }) { id ->
                        viewModel.selectDevice(if (id != null && ui.selectedDeviceID == id) null else id)
                    }
                }
            }

            if (items.isEmpty()) {
                item(key = "empty-state") {
                    EmptyHistoryState(ui.searchQuery.isNotBlank() || ui.selectedFilter != ClipCategoryFilter.ALL || ui.selectedDeviceID != null, viewModel::captureClipboardManually)
                }
            } else {
                items(items, key = { it.id }) { item ->
                    val localFile = remember(item.localMediaFileName) { viewModel.localMediaFile(item) }
                    Box(Modifier.padding(horizontal = 16.dp)) {
                        ClipItemCard(
                            item, localFile,
                            onClick = { if (item.hasBinaryMedia) viewModel.openMediaPreview(item) else viewModel.copyItem(item) },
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

    if (showSettings) SettingsSheet(viewModel, { showSettings = false }) { qrDialogTab = it }
    qrDialogTab?.let { tab ->
        QrPairingDialog(tab, remember(roomFingerprint, settings.relayBaseUrl) { viewModel.exportPairingUri() }, roomFingerprint, viewModel::importSyncKey, viewModel::copyPairingUri) { qrDialogTab = null }
    }
    ui.previewItem?.let { (item, file) ->
        MediaPreviewDialog(item, file, { viewModel.copyItem(item); viewModel.dismissPreview() }, viewModel::dismissPreview)
    }
}

@Composable
internal fun PillSurface(color: Color, modifier: Modifier = Modifier, borderColor: Color? = null, radius: Dp = 999.dp, content: @Composable () -> Unit) =
    Surface(shape = RoundedCornerShape(radius), color = color, border = borderColor?.let { BorderStroke(1.dp, it) }, modifier = modifier, content = content)

@Composable
private fun <T> FilterChipRow(options: List<T>, isSelected: (T) -> Boolean, label: (T) -> String, onSelect: (T) -> Unit) =
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        options.forEach { opt -> FilterChip(selected = isSelected(opt), onClick = { onSelect(opt) }, label = { Text(label(opt)) }) }
    }

@Composable
private fun ChannelPill(label: String, enabled: Boolean, connected: Boolean, onClick: () -> Unit) {
    val dotColor = when { !enabled -> StatusGray; connected -> StatusGreen; else -> StatusAmber }
    PillSurface(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = if (enabled) 1f else 0.45f), Modifier.clickable(onClick = onClick), if (enabled) dotColor.copy(alpha = 0.45f) else MaterialTheme.colorScheme.outlineVariant) {
        Row(Modifier.padding(horizontal = 10.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            Box(Modifier.size(7.dp).clip(CircleShape).background(dotColor))
            Text(label, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, softWrap = false, color = if (enabled) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun RoomStatusStrip(roomFingerprint: String, relayState: RelayConnectionState, lanStatus: LanDiscoveryStatus, onCopyFingerprint: () -> Unit, onOpenSettings: () -> Unit) {
    val summary = when {
        relayState == RelayConnectionState.CONNECTED && lanStatus.isConnected -> "局域网直连 ${lanStatus.connectedPeerCount} 台 · 中继在线"
        lanStatus.isConnected -> "局域网加密直连已就绪（${lanStatus.connectedPeerCount} 台）"
        relayState == RelayConnectionState.CONNECTED && lanStatus.hasPeers -> "中继在线 · 发现 ${lanStatus.peers.size} 台局域网设备"
        relayState == RelayConnectionState.CONNECTED && lanStatus.otherRoomPeerCount > 0 -> "中继在线 · 局域网有未配对设备"
        relayState == RelayConnectionState.CONNECTED -> "加密中继实时在线"
        relayState == RelayConnectionState.CONNECTING -> "正在连接中继服务器…"
        relayState == RelayConnectionState.RECONNECTING -> "中继重连中…"
        lanStatus.isEnabled && lanStatus.otherRoomPeerCount > 0 -> "局域网有 ${lanStatus.otherRoomPeerCount} 台未配对设备"
        lanStatus.isEnabled -> "局域网直连待命中（中继已关闭）"
        else -> "离线本地模式"
    }
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
        PillSurface(MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.55f), radius = 10.dp, modifier = Modifier.clickable(onClick = onCopyFingerprint)) {
            Row(Modifier.padding(horizontal = 10.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                Icon(Icons.Outlined.Lock, null, Modifier.size(13.dp), tint = MaterialTheme.colorScheme.primary)
                Text("#$roomFingerprint", style = MaterialTheme.typography.labelMedium, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold, color = MaterialTheme.colorScheme.onPrimaryContainer)
            }
        }
        Text(summary, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = 10.dp).clickable(onClick = onOpenSettings))
    }
}

@Composable
private fun ClipItemCard(item: ClipItem, localFile: File?, onClick: () -> Unit, onCopy: () -> Unit, onCleanUrlCopy: () -> Unit, onTogglePin: () -> Unit, onDelete: () -> Unit) {
    Card(
        shape = RoundedCornerShape(16.dp), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface),
        border = BorderStroke(1.dp, if (item.isPinned) MaterialTheme.colorScheme.primary.copy(alpha = 0.35f) else MaterialTheme.colorScheme.outlineVariant),
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick)
    ) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                when (item.kind) {
                    ClipContentKind.COLOR -> {
                        val color = remember(item.text) { parseHexColor(item.text.orEmpty()) }
                        Box(Modifier.size(44.dp).clip(RoundedCornerShape(10.dp)).background(color ?: MaterialTheme.colorScheme.primaryContainer))
                    }
                    ClipContentKind.IMAGE, ClipContentKind.VIDEO -> MediaThumbBox(item, localFile)
                    else -> Unit
                }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        KindBadge(item.kind)
                        if (item.isPinned) PillSurface(StatusAmber.copy(alpha = 0.16f), radius = 6.dp) {
                            Text("已置顶", style = MaterialTheme.typography.labelSmall, color = StatusAmber, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                        }
                        item.formattedMediaSize?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                    }
                    Text(item.displayPreview, style = MaterialTheme.typography.bodyMedium, maxLines = 4, overflow = TextOverflow.Ellipsis, color = MaterialTheme.colorScheme.onSurface)
                }
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                Text("${item.originDeviceName} · ${formatRelativeTime(item.updatedAt)}", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                    val muted = MaterialTheme.colorScheme.onSurfaceVariant
                    val actions = buildList {
                        if (item.kind == ClipContentKind.URL) add(Triple(Icons.Outlined.AutoAwesome, "去追踪复制", MaterialTheme.colorScheme.primary to onCleanUrlCopy))
                        add(Triple(Icons.Outlined.ContentCopy, "复制", LocalContentColor.current to onCopy))
                        add(Triple(Icons.Outlined.PushPin, if (item.isPinned) "取消置顶" else "置顶", (if (item.isPinned) StatusAmber else muted) to onTogglePin))
                        add(Triple(Icons.Outlined.DeleteOutline, "删除", muted to onDelete))
                    }
                    actions.forEach { (icon, desc, pair) ->
                        IconButton(onClick = pair.second, modifier = Modifier.size(32.dp)) { Icon(icon, desc, Modifier.size(17.dp), tint = pair.first) }
                    }
                }
            }
        }
    }
}

@Composable
private fun MediaThumbBox(item: ClipItem, localFile: File?) {
    val thumb = remember(item.id, item.thumbnailData) {
        item.thumbnailData?.let { runCatching { BitmapFactory.decodeByteArray(it, 0, it.size)?.asImageBitmap() }.getOrNull() }
    }
    Box(Modifier.size(56.dp).clip(RoundedCornerShape(10.dp)).background(MaterialTheme.colorScheme.surfaceVariant), contentAlignment = Alignment.Center) {
        when {
            thumb != null -> Image(thumb, item.mediaFileName, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            localFile != null && item.kind == ClipContentKind.IMAGE -> AsyncImage(localFile, item.mediaFileName, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            else -> Icon(if (item.kind == ClipContentKind.VIDEO) Icons.Outlined.Videocam else Icons.Outlined.Image, null, tint = MaterialTheme.colorScheme.primary)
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
    PillSurface(bg, radius = 6.dp) {
        Row(Modifier.padding(horizontal = 6.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
            if (kind == ClipContentKind.URL) Icon(Icons.Outlined.Link, null, Modifier.size(11.dp), tint = fg)
            Text(label, style = MaterialTheme.typography.labelSmall, color = fg, fontWeight = FontWeight.Medium)
        }
    }
}

@Composable
private fun BottomActionDock(ui: ClipNestUiState, onCapture: () -> Unit, onPull: () -> Unit, onPickMedia: () -> Unit) {
    Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        AnimatedVisibility(visible = ui.toastMessage != null) {
            PillSurface(MaterialTheme.colorScheme.inverseSurface, modifier = Modifier.padding(bottom = 8.dp)) {
                Text(ui.toastMessage.orEmpty(), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.inverseOnSurface, modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp))
            }
        }
        Surface(shape = RoundedCornerShape(22.dp), color = MaterialTheme.colorScheme.surface, tonalElevation = 4.dp, shadowElevation = 6.dp, border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = onCapture, shape = RoundedCornerShape(14.dp), modifier = Modifier.weight(1f).height(46.dp)) {
                    IconLabel(Icons.Outlined.ContentPasteGo, "读取并同步剪贴板", 18.dp, FontWeight.SemiBold)
                }
                listOf(Triple(Icons.Outlined.PhotoLibrary, "选择图片或视频", ui.isUploadingMedia to onPickMedia), Triple(Icons.Outlined.CloudSync, "拉取最新同步", ui.isPulling to onPull)).forEach { (icon, desc, pair) ->
                    FilledTonalIconButton(onClick = pair.second, enabled = !pair.first, modifier = Modifier.size(46.dp)) {
                        if (pair.first) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp) else Icon(icon, desc)
                    }
                }
            }
        }
    }
}

@Composable
private fun EmptyHistoryState(hasQuery: Boolean, onCaptureClipboard: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Surface(shape = CircleShape, color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.6f), modifier = Modifier.size(64.dp)) {
            Box(contentAlignment = Alignment.Center) { Icon(Icons.Outlined.ContentPasteGo, null, Modifier.size(30.dp), tint = MaterialTheme.colorScheme.primary) }
        }
        Spacer(Modifier.height(6.dp))
        Text(if (hasQuery) "没有匹配的剪贴板记录" else "剪贴板历史为空", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
        Text(if (hasQuery) "尝试更换搜索关键词或切换分类筛选" else "复制任意文本、链接或图片后，点击下方按钮即可 AES-256-GCM 端到端加密同步到其他设备", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (!hasQuery) TextButton(onClick = onCaptureClipboard) { Text("立即读取当前剪贴板") }
    }
}

@Composable
private fun MediaPreviewDialog(item: ClipItem, file: File?, onCopy: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(item.mediaFileName ?: item.displayPreview, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        text = {
            if (file != null && item.kind == ClipContentKind.IMAGE) {
                AsyncImage(file, item.mediaFileName, contentScale = ContentScale.Fit, modifier = Modifier.fillMaxWidth().height(260.dp).clip(RoundedCornerShape(12.dp)))
            } else {
                Text(buildString {
                    append("类型：").append(item.mediaMimeType ?: item.kind.rawValue)
                    item.formattedMediaSize?.let { append("\n大小：").append(it) }
                    append(if (file != null) "\n已下载到本地安全目录" else "\n正在从加密中继下载…")
                }, style = MaterialTheme.typography.bodyMedium)
            }
        },
        confirmButton = { Button(onClick = onCopy) { Text("复制到剪贴板") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("关闭") } }
    )
}

private fun parseHexColor(raw: String): Color? = raw.trim().removePrefix("#").let { c ->
    when (c.length) {
        3 -> "FF${c[0]}${c[0]}${c[1]}${c[1]}${c[2]}${c[2]}".toLongOrNull(16)
        6 -> "FF$c".toLongOrNull(16)
        8 -> c.toLongOrNull(16)
        else -> null
    }?.let(::Color)
}

private fun formatRelativeTime(instant: Instant): String {
    val diff = Duration.between(instant, Instant.now())
    return when {
        diff.seconds < 45 -> "刚刚"
        diff.toMinutes() < 60 -> "${diff.toMinutes()} 分钟前"
        diff.toHours() < 24 -> "${diff.toHours()} 小时前"
        else -> DATE_FORMATTER.withZone(ZoneId.systemDefault()).format(instant)
    }
}
