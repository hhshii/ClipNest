package app.fawen.clipnest.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Key
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Wifi
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.model.SyncSettings
import app.fawen.clipnest.sync.LanDiscoveryStatus
import app.fawen.clipnest.sync.RelayConnectionState
import app.fawen.clipnest.sync.RelayEndpoint

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsSheet(
    settings: SyncSettings,
    relayState: RelayConnectionState,
    lanStatus: LanDiscoveryStatus,
    roomFingerprint: String,
    isApplyingPassphrase: Boolean,
    isForegroundServiceEnabled: Boolean,
    onDismiss: () -> Unit,
    onToggleLan: (Boolean) -> Unit,
    onToggleRelay: (Boolean) -> Unit,
    onToggleAutoCapture: (Boolean) -> Unit,
    onToggleAutoCleanUrl: (Boolean) -> Unit,
    onToggleForegroundService: (Boolean) -> Unit,
    onApplyRelayUrl: (String) -> Boolean,
    onResetRelayUrl: () -> String,
    onCopyFingerprint: () -> Unit,
    onApplyPassphrase: (String, (Boolean) -> Unit) -> Unit,
    onCopySyncKey: () -> Unit,
    onImportKeyFromClipboard: () -> Unit,
    onImportKeyText: (String) -> Boolean
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    var relayUrlInput by remember(settings.relayBaseUrl) { mutableStateOf(settings.relayBaseUrl) }
    val isRelayUrlValid = remember(relayUrlInput) { RelayEndpoint.isValid(relayUrlInput) }
    var passphraseInput by remember { mutableStateOf("") }
    var manualKeyInput by remember { mutableStateOf("") }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = MaterialTheme.colorScheme.surface
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
                .padding(bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Text(
                text = "同步与加密设置",
                style = MaterialTheme.typography.titleLarge,
                fontWeight = FontWeight.SemiBold
            )

            // Section 1: Independent Sync Channels
            SettingsSectionCard(title = "同步通道（即时生效）") {
                SettingToggleRow(
                    title = "局域网发现 (LAN)",
                    subtitle = lanStatus.statusNote,
                    checked = settings.isLanEnabled,
                    onCheckedChange = onToggleLan
                )
                if (lanStatus.peers.isNotEmpty()) {
                    Text(
                        text = "同房间设备：${lanStatus.peers.joinToString { it.serviceName }}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.secondary,
                        modifier = Modifier.padding(top = 4.dp)
                    )
                }

                HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))

                val relaySubtitle = when (relayState) {
                    RelayConnectionState.CONNECTED -> "WebSocket 已连接 · 跨网络实时端到端加密"
                    RelayConnectionState.CONNECTING -> "正在连接加密中继…"
                    RelayConnectionState.RECONNECTING -> "网络波动，正在自动重连…"
                    RelayConnectionState.OFF -> "已关闭（注：iCloud 仅限 Apple 生态设备）"
                }
                SettingToggleRow(
                    title = "加密中继 (Relay)",
                    subtitle = relaySubtitle,
                    checked = settings.isRelayEnabled,
                    onCheckedChange = onToggleRelay
                )
            }

            // Section 2: Relay Server URL
            SettingsSectionCard(title = "中继服务器地址") {
                OutlinedTextField(
                    value = relayUrlInput,
                    onValueChange = { relayUrlInput = it },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    label = { Text("Relay URL") },
                    placeholder = { Text(SyncSettings.RELAY_URL_PLACEHOLDER) },
                    isError = relayUrlInput.isNotBlank() && !isRelayUrlValid,
                    supportingText = {
                        Text(
                            if (isRelayUrlValid) {
                                "支持 wss:// 或 https://（本地环回允许 ws://）"
                            } else {
                                "请输入有效的 wss:// 或 https:// 地址"
                            }
                        )
                    }
                )
                Spacer(Modifier.height(6.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Button(
                        onClick = { onApplyRelayUrl(relayUrlInput) },
                        enabled = isRelayUrlValid && relayUrlInput.trim() != settings.relayBaseUrl,
                        modifier = Modifier.weight(1f)
                    ) {
                        Text("应用地址")
                    }
                    OutlinedButton(
                        onClick = {
                            val defaultUrl = onResetRelayUrl()
                            relayUrlInput = defaultUrl
                        }
                    ) {
                        Icon(Icons.Outlined.Refresh, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("恢复默认")
                    }
                }
            }

            // Section 3: Multi-device E2EE Pairing
            SettingsSectionCard(title = "多设备端到端加密配对") {
                Surface(
                    shape = RoundedCornerShape(12.dp),
                    color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.55f),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable(onClick = onCopyFingerprint)
                ) {
                    Row(
                        modifier = Modifier.padding(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(
                                Icons.Outlined.Lock,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.primary
                            )
                            Spacer(Modifier.width(10.dp))
                            Column {
                                Text(
                                    text = "当前房间指纹（轻点复制）",
                                    style = MaterialTheme.typography.labelMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                                Text(
                                    text = "#$roomFingerprint",
                                    style = MaterialTheme.typography.titleMedium,
                                    fontFamily = FontFamily.Monospace,
                                    fontWeight = FontWeight.Bold
                                )
                            }
                        }
                        Icon(
                            Icons.Outlined.ContentCopy,
                            contentDescription = "复制房间指纹",
                            modifier = Modifier.size(18.dp),
                            tint = MaterialTheme.colorScheme.primary
                        )
                    }
                }

                Spacer(Modifier.height(12.dp))

                OutlinedTextField(
                    value = passphraseInput,
                    onValueChange = { passphraseInput = it },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    label = { Text("自定义同步口令（至少 ${E2EECrypto.MINIMUM_PASSPHRASE_LENGTH} 位）") },
                    supportingText = {
                        Text("PBKDF2-HMAC-SHA256 600,000 次迭代，所有设备输入相同口令即可零配置配对")
                    }
                )
                Spacer(Modifier.height(6.dp))
                Button(
                    onClick = {
                        onApplyPassphrase(passphraseInput) { ok ->
                            if (ok) passphraseInput = ""
                        }
                    },
                    enabled = passphraseInput.trim().length >= E2EECrypto.MINIMUM_PASSPHRASE_LENGTH && !isApplyingPassphrase,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    if (isApplyingPassphrase) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                            color = MaterialTheme.colorScheme.onPrimary
                        )
                        Spacer(Modifier.width(8.dp))
                        Text("正在派生 256 位密钥…")
                    } else {
                        Text("应用同步口令")
                    }
                }

                HorizontalDivider(modifier = Modifier.padding(vertical = 12.dp))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    FilledTonalButton(
                        onClick = onCopySyncKey,
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Outlined.Key, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("复制同步密钥")
                    }
                    OutlinedButton(
                        onClick = onImportKeyFromClipboard,
                        modifier = Modifier.weight(1f)
                    ) {
                        Text("从剪贴板导入")
                    }
                }

                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    OutlinedTextField(
                        value = manualKeyInput,
                        onValueChange = { manualKeyInput = it },
                        modifier = Modifier.weight(1f),
                        singleLine = true,
                        label = { Text("粘贴 clipnest-key:...") }
                    )
                    OutlinedButton(
                        onClick = {
                            if (onImportKeyText(manualKeyInput)) {
                                manualKeyInput = ""
                            }
                        },
                        enabled = manualKeyInput.isNotBlank()
                    ) {
                        Text("导入")
                    }
                }
            }

            // Section 4: Android System Workflows
            SettingsSectionCard(title = "Android 快捷工作流") {
                SettingToggleRow(
                    title = "前台自动捕获剪贴板",
                    subtitle = "回到剪存时自动读取并同步新剪贴板内容（自动过滤密钥）",
                    checked = settings.autoCaptureOnForeground,
                    onCheckedChange = onToggleAutoCapture
                )
                HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                SettingToggleRow(
                    title = "自动清理链接追踪参数",
                    subtitle = "同步网页链接时自动移除 utm_* / spm / fbclid 等追踪参数",
                    checked = settings.autoCleanTrackingUrls,
                    onCheckedChange = onToggleAutoCleanUrl
                )
                HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                SettingToggleRow(
                    title = "常驻通知栏同步服务",
                    subtitle = "保持后台实时同步并在通知栏提供一键捕获按钮；也可在下拉控制中心添加「剪存同步」磁贴",
                    checked = isForegroundServiceEnabled,
                    onCheckedChange = onToggleForegroundService
                )
            }

            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.padding(horizontal = 4.dp)
            ) {
                Icon(
                    Icons.Outlined.Wifi,
                    contentDescription = null,
                    modifier = Modifier.size(16.dp),
                    tint = MaterialTheme.colorScheme.onSurfaceVariant
                )
                Spacer(Modifier.width(6.dp))
                Text(
                    text = "所有数据采用 AES-256-GCM 端到端加密，与 macOS / iOS / Windows / 鸿蒙端 100% 互通。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun SettingsSectionCard(
    title: String,
    content: @Composable () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(14.dp)) {
            Text(
                text = title,
                style = MaterialTheme.typography.labelLarge,
                color = MaterialTheme.colorScheme.primary,
                fontWeight = FontWeight.SemiBold
            )
            Spacer(Modifier.height(10.dp))
            content()
        }
    }
}

@Composable
private fun SettingToggleRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Column(modifier = Modifier.weight(1f).padding(end = 12.dp)) {
            Text(
                text = title,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.Medium
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
