import ClipNestCore
import SwiftUI

struct IOSSyncSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: IOSSyncPreferences
    @State private var passphrase = ""
    @State private var inlineFeedback: String?
    @State private var showDebugSection = false

    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics
    let roomFingerprint: String
    let onCopyFingerprint: () -> Void
    let onCopyDiagnostics: () -> Void
    let onCopyKey: () -> Void
    let onImportKey: (String) -> Void
    let onApplyPassphrase: (String) -> Void
    let onOpenAppSettings: () -> Void
    let onSave: (IOSSyncPreferences) -> Void

    init(
        initialPreferences: IOSSyncPreferences,
        runtimeStatus: SyncRuntimeStatus,
        iCloudDiagnostics: ICloudDiagnostics,
        roomFingerprint: String,
        onCopyFingerprint: @escaping () -> Void,
        onCopyDiagnostics: @escaping () -> Void,
        onCopyKey: @escaping () -> Void,
        onImportKey: @escaping (String) -> Void,
        onApplyPassphrase: @escaping (String) -> Void,
        onOpenAppSettings: @escaping () -> Void,
        onSave: @escaping (IOSSyncPreferences) -> Void
    ) {
        _draft = State(initialValue: initialPreferences)
        self.runtimeStatus = runtimeStatus
        self.iCloudDiagnostics = iCloudDiagnostics
        self.roomFingerprint = roomFingerprint
        self.onCopyFingerprint = onCopyFingerprint
        self.onCopyDiagnostics = onCopyDiagnostics
        self.onCopyKey = onCopyKey
        self.onImportKey = onImportKey
        self.onApplyPassphrase = onApplyPassphrase
        self.onOpenAppSettings = onOpenAppSettings
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("连接状态") {
                    HStack(spacing: 12) {
                        StatusBadge(label: "局域网", active: runtimeStatus.lanConnected)
                        StatusBadge(label: "云中继", active: runtimeStatus.relayConnected)
                        StatusBadge(label: "iCloud", active: runtimeStatus.cloudKitAvailable)
                        Spacer()
                    }
                    .padding(.vertical, 2)

                    Button {
                        onCopyFingerprint()
                        showInlineFeedback("已复制房间指纹 \(roomFingerprint)")
                    } label: {
                        LabeledContent("房间指纹") {
                            HStack(spacing: 6) {
                                Text(roomFingerprint)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.secondary)
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }

                Section {
                    Toggle("打开剪存自动读取剪贴板", isOn: $draft.autoCaptureOnForeground)
                    Toggle("收到远程内容自动写入剪贴板", isOn: $draft.autoWriteRemoteToPasteboard)

                    Button {
                        onOpenAppSettings()
                    } label: {
                        Label("系统设置：从其他 App 粘贴 → 允许", systemImage: "hand.raised")
                    }
                } header: {
                    Text("自动同步行为")
                } footer: {
                    Text("在 iOS 系统设置中将「从其他 App 粘贴」设为「允许」，回到剪存时即可免弹窗自动同步。")
                }

                Section("同步方式") {
                    Toggle("局域网", isOn: $draft.lanEnabled)
                    Toggle("云中继", isOn: $draft.relayEnabled)
                    Toggle("iCloud", isOn: $draft.cloudKitEnabled)
                }

                Section {
                    TextField(
                        "wss://clipnest-relay.fawen.workers.dev",
                        text: $draft.relayURL
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                } header: {
                    Text("云中继地址")
                } footer: {
                    if draft.relayEnabled && draft.normalizedRelayURL == nil {
                        Text("请输入有效的 wss:// 或 https:// 地址。明文 ws:// 和 http:// 仅限本机回环地址。")
                            .foregroundStyle(.orange)
                    } else {
                        Text("所有文字、图片与视频均在本机完成 AES-256-GCM 端到端加密后再转发。")
                    }
                }

                Section {
                    HStack(spacing: 12) {
                        SecureField("输入与其他设备相同的口令", text: $passphrase)
                            .submitLabel(.done)
                            .onSubmit {
                                applyPassphraseIfValid()
                            }

                        Button("应用") {
                            applyPassphraseIfValid()
                        }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                        .disabled(passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }

                    Button {
                        onCopyKey()
                        showInlineFeedback("已复制同步密钥到剪贴板")
                    } label: {
                        Label("复制同步密钥", systemImage: "key")
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }

                    HStack(spacing: 12) {
                        Label("从剪贴板导入密钥", systemImage: "square.and.arrow.down")
                            .foregroundStyle(.primary)

                        Spacer()

                        PasteButton(payloadType: String.self) { strings in
                            if let first = strings.first {
                                onImportKey(first)
                                showInlineFeedback("已尝试导入剪贴板中的密钥")
                            }
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }
                } header: {
                    Text("多设备端到端加密配对")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let inlineFeedback {
                            Label(inlineFeedback, systemImage: "checkmark.circle.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.green)
                        }
                        Text("若 Mac 与 iPhone / iPad 的「房间指纹」不一致，在两端输入相同口令，或一端复制密钥、另一端点击粘贴导入即可立即互通。")
                    }
                }

                Section {
                    DisclosureGroup("Debug 调试信息", isExpanded: $showDebugSection) {
                        LabeledContent("连接状态") {
                            Text("局域网 \(runtimeStatus.lanConnected ? "✓" : "✗") · 云中继 \(runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("iCloud 账户") {
                            Text(iCloudDiagnostics.accountStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("iCloud 缓存") {
                            Text("\(iCloudDiagnostics.kvsKeyCount) 条")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("最近上传") {
                            Text(iCloudDiagnostics.lastUploadResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("最近拉取") {
                            Text(iCloudDiagnostics.lastPullResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        Button {
                            onCopyDiagnostics()
                            showInlineFeedback("已复制调试信息")
                        } label: {
                            Label("复制调试信息", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private func applyPassphraseIfValid() {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onApplyPassphrase(trimmed)
        passphrase = ""
        showInlineFeedback("已应用同步口令")
    }

    private func showInlineFeedback(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            inlineFeedback = message
        }
    }
}

private struct StatusBadge: View {
    let label: String
    let active: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(active ? .primary : .secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(active ? "已连接" : "未连接")")
    }
}
