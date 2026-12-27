package app.fawen.clipnest.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.*
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.*
import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.model.SyncSettings
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.sync.RelayEndpoint

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsSheet(viewModel: ClipNestViewModel, onDismiss: () -> Unit, onOpenQrPairing: (QrPairingTab) -> Unit) {
    val settings by viewModel.settings.collectAsState()
    val relayState by viewModel.relayState.collectAsState()
    val lanStatus by viewModel.lanStatus.collectAsState()
    val roomFingerprint by viewModel.roomFingerprint.collectAsState()
    val ui by viewModel.uiState.collectAsState()

    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    var relayUrlInput by remember(settings.relayBaseUrl) { mutableStateOf(settings.relayBaseUrl) }
    val isRelayUrlValid = remember(relayUrlInput) { RelayEndpoint.isValid(relayUrlInput) }
    var passphraseInput by remember { mutableStateOf("") }
    var manualKeyInput by remember { mutableStateOf("") }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheetState, containerColor = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp).padding(bottom = 32.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Text("同步与加密设置", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)

            SettingsSectionCard("同步通道（即时生效）") {
                SettingToggleRow("局域网直连 (LAN)", lanStatus.statusNote, settings.isLanEnabled, viewModel::toggleLan)
                when {
                    lanStatus.peers.isNotEmpty() -> Text("同房间设备：${lanStatus.peers.joinToString { it.serviceName }}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.secondary, modifier = Modifier.padding(top = 4.dp))
                    lanStatus.otherRoomPeerCount > 0 -> Text("检测到 ${lanStatus.otherRoomPeerCount} 台其他房间的 ClipNest 设备；请在下方导入相同同步密钥或口令。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.tertiary, modifier = Modifier.padding(top = 4.dp))
                }
                HorizontalDivider(Modifier.padding(vertical = 8.dp))
                val relaySub = when (relayState) {
                    RelayConnectionState.CONNECTED -> "WebSocket 已连接 · 跨网络实时端到端加密"
                    RelayConnectionState.CONNECTING -> "正在连接加密中继…"
                    RelayConnectionState.RECONNECTING -> "网络波动，正在自动重连…"
                    RelayConnectionState.OFF -> "已关闭（注：iCloud 仅限 Apple 生态设备）"
                }
                SettingToggleRow("加密中继 (Relay)", relaySub, settings.isRelayEnabled, viewModel::toggleRelay)
            }

            SettingsSectionCard("中继服务器地址") {
                OutlinedTextField(
                    value = relayUrlInput, onValueChange = { relayUrlInput = it }, modifier = Modifier.fillMaxWidth(), singleLine = true,
                    label = { Text("Relay URL") }, placeholder = { Text(SyncSettings.RELAY_URL_PLACEHOLDER) },
                    isError = relayUrlInput.isNotBlank() && !isRelayUrlValid,
                    supportingText = { Text(if (isRelayUrlValid) "支持 wss:// 或 https://（本地环回允许 ws://）" else "请输入有效的 wss:// 或 https:// 地址") }
                )
                ActionRow(Modifier.padding(top = 6.dp)) {
                    Button({ viewModel.applyRelayUrl(relayUrlInput) }, enabled = isRelayUrlValid && relayUrlInput.trim() != settings.relayBaseUrl, modifier = Modifier.weight(1f)) { Text("应用地址") }
                    OutlinedButton({ relayUrlInput = viewModel.resetRelayUrl() }) { IconLabel(Icons.Outlined.Refresh, "恢复默认") }
                }
            }

            SettingsSectionCard("多设备端到端加密配对") {
                PillSurface(MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.55f), radius = 12.dp, modifier = Modifier.fillMaxWidth().clickable(onClick = viewModel::copyRoomFingerprint)) {
                    Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            Icon(Icons.Outlined.Lock, null, tint = MaterialTheme.colorScheme.primary)
                            Column {
                                Text("当前房间指纹（轻点复制）", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Text("#$roomFingerprint", style = MaterialTheme.typography.titleMedium, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold)
                            }
                        }
                        Icon(Icons.Outlined.ContentCopy, "复制房间指纹", Modifier.size(18.dp), tint = MaterialTheme.colorScheme.primary)
                    }
                }
                ActionRow(Modifier.padding(top = 12.dp)) {
                    Button({ onOpenQrPairing(QrPairingTab.SCAN) }, Modifier.weight(1f)) { IconLabel(Icons.Outlined.QrCodeScanner, "扫码配对", 18.dp) }
                    FilledTonalButton({ onOpenQrPairing(QrPairingTab.SHOW) }, Modifier.weight(1f)) { IconLabel(Icons.Outlined.QrCode2, "展示二维码", 18.dp) }
                }
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    value = passphraseInput, onValueChange = { passphraseInput = it }, modifier = Modifier.fillMaxWidth(), singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    label = { Text("自定义同步口令（至少 ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} 位）") },
                    supportingText = { Text("PBKDF2-HMAC-SHA256 600,000 次迭代，所有设备输入相同口令即可零配置配对") }
                )
                Button(
                    onClick = { viewModel.applyPassphrase(passphraseInput) { if (it) passphraseInput = "" } },
                    enabled = passphraseInput.trim().length >= E2EECrypto.MINIMUM_PASSPHRASE_LENGTH && !ui.isApplyingPassphrase,
                    modifier = Modifier.fillMaxWidth().padding(top = 6.dp)
                ) {
                    if (ui.isApplyingPassphrase) {
                        CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = MaterialTheme.colorScheme.onPrimary)
                        Spacer(Modifier.width(8.dp))
                        Text("正在派生 256 位密钥…")
                    } else Text("应用同步口令")
                }
                HorizontalDivider(Modifier.padding(vertical = 12.dp))
                ActionRow {
                    FilledTonalButton(viewModel::copySyncKey, Modifier.weight(1f)) { IconLabel(Icons.Outlined.Key, "复制同步密钥") }
                    OutlinedButton(viewModel::importSyncKeyFromClipboard, Modifier.weight(1f)) { Text("从剪贴板导入") }
                }
                ActionRow(Modifier.padding(top = 8.dp), Alignment.CenterVertically) {
                    OutlinedTextField(manualKeyInput, { manualKeyInput = it }, Modifier.weight(1f), singleLine = true, label = { Text("粘贴 clipnest-key: 或 clipnest-pair://") })
                    OutlinedButton({ if (viewModel.importSyncKey(manualKeyInput)) manualKeyInput = "" }, enabled = manualKeyInput.isNotBlank()) { Text("导入") }
                }
            }

            SettingsSectionCard("Android 快捷工作流") {
                listOf(
                    Triple("前台自动捕获剪贴板", "回到剪存时自动读取并同步新剪贴板内容（自动过滤密钥）", settings.autoCaptureOnForeground to viewModel::toggleAutoCaptureOnForeground),
                    Triple("自动清理链接追踪参数", "同步网页链接时自动移除 utm_* / spm / fbclid 等追踪参数", settings.autoCleanTrackingUrls to viewModel::toggleAutoCleanTrackingUrls),
                    Triple("常驻通知栏同步服务", "保持后台实时同步并在通知栏提供一键捕获按钮；也可在下拉控制中心添加「剪存同步」磁贴", ui.isForegroundServiceEnabled to viewModel::setForegroundServiceEnabled)
                ).forEachIndexed { i, (title, sub, pair) ->
                    if (i > 0) HorizontalDivider(Modifier.padding(vertical = 8.dp))
                    SettingToggleRow(title, sub, pair.first, pair.second)
                }
            }

            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.padding(horizontal = 4.dp)) {
                Icon(Icons.Outlined.Wifi, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Text("所有数据采用 AES-256-GCM 端到端加密，与 macOS / iOS / Windows / 鸿蒙端 100% 互通。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
internal fun IconLabel(icon: ImageVector, text: String, iconSize: Dp = 16.dp, fontWeight: FontWeight? = null) {
    Icon(icon, contentDescription = null, modifier = Modifier.size(iconSize))
    Spacer(Modifier.width(6.dp))
    Text(text, fontWeight = fontWeight)
}

@Composable
private fun ActionRow(modifier: Modifier = Modifier, verticalAlignment: Alignment.Vertical = Alignment.Top, content: @Composable RowScope.() -> Unit) =
    Row(modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = verticalAlignment, content = content)

@Composable
private fun SettingsSectionCard(title: String, content: @Composable ColumnScope.() -> Unit) =
    PillSurface(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f), radius = 16.dp, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp)) {
            Text(title, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.height(10.dp))
            content()
        }
    }

@Composable
private fun SettingToggleRow(title: String, subtitle: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) =
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
        Column(Modifier.weight(1f).padding(end = 12.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
            Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
