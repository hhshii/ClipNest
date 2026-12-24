import ClipNestCore
import SwiftUI

struct IOSSyncSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: IOSSyncPreferences
    @State private var passphrase = ""
    @State private var inlineFeedback: InlineFeedback?
    @State private var showDebugSection = false
    @State private var copiedTarget: CopiedTarget?
    @State private var feedbackTrigger = 0
    @State private var warningTrigger = 0
    @State private var selectionTrigger = 0
    @State private var isCleaningICloud = false
    @State private var cleanupFeedback: CleanupFeedback?
    @State private var expandedChannels: Set<SyncChannelKind> = []
    @State private var showingQRPairing = false
    @State private var isApplyingPassphrase = false

    private struct InlineFeedback: Equatable, Identifiable {
        enum Tone: Equatable {
            case success
            case warning
        }

        let id = UUID()
        let tone: Tone
        let message: String
    }

    private struct CleanupFeedback: Equatable, Identifiable {
        enum Tone: Equatable {
            case running
            case success
            case warning
            case info
        }

        let id = UUID()
        let tone: Tone
        let message: String
    }

    private enum CopiedTarget: Equatable {
        case fingerprint
        case syncKey
        case importedKey
        case passphrase
        case diagnostics
    }

    let syncedCleanupPolicy: ICloudCleanupPolicy
    let syncedRelayURL: String
    let syncedRelayEnabled: Bool
    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics
    let roomFingerprint: String
    let pairingURI: String
    let onCopyFingerprint: () -> Void
    let onCopyDiagnostics: () -> Void
    let onCopyKey: () -> Void
    /// Both return `false` when the payload is not a valid key or pairing code.
    let onImportKey: (String) -> Bool
    let onScanPairingURI: (String) -> Bool
    /// Returns `nil` on success, otherwise the message to show.
    let onApplyPassphrase: (String) async -> String?
    let onOpenAppSettings: () -> Void
    let onRunICloudCleanupNow: (ICloudCleanupPolicy) async -> ICloudCleanupReport?
    let onSave: (IOSSyncPreferences) -> Void

    init(
        initialPreferences: IOSSyncPreferences,
        runtimeStatus: SyncRuntimeStatus,
        iCloudDiagnostics: ICloudDiagnostics,
        roomFingerprint: String,
        pairingURI: String = "",
        onCopyFingerprint: @escaping () -> Void,
        onCopyDiagnostics: @escaping () -> Void,
        onCopyKey: @escaping () -> Void,
        onImportKey: @escaping (String) -> Bool,
        onScanPairingURI: @escaping (String) -> Bool,
        onApplyPassphrase: @escaping (String) async -> String?,
        onOpenAppSettings: @escaping () -> Void,
        onRunICloudCleanupNow: @escaping (ICloudCleanupPolicy) async -> ICloudCleanupReport? = { _ in nil },
        onSave: @escaping (IOSSyncPreferences) -> Void
    ) {
        _draft = State(initialValue: initialPreferences)
        self.syncedCleanupPolicy = initialPreferences.iCloudCleanupPolicy
        self.syncedRelayURL = initialPreferences.relayURL
        self.syncedRelayEnabled = initialPreferences.relayEnabled
        self.runtimeStatus = runtimeStatus
        self.iCloudDiagnostics = iCloudDiagnostics
        self.roomFingerprint = roomFingerprint
        self.pairingURI = pairingURI
        self.onCopyFingerprint = onCopyFingerprint
        self.onCopyDiagnostics = onCopyDiagnostics
        self.onCopyKey = onCopyKey
        self.onImportKey = onImportKey
        self.onScanPairingURI = onScanPairingURI
        self.onApplyPassphrase = onApplyPassphrase
        self.onOpenAppSettings = onOpenAppSettings
        self.onRunICloudCleanupNow = onRunICloudCleanupNow
        self.onSave = onSave
    }

    private var iCloudCountOptions: [Int] {
        let current = draft.iCloudCleanupPolicy.maxCount
        if ICloudCleanupPolicy.presetCounts.contains(current) {
            return ICloudCleanupPolicy.presetCounts
        }
        return (ICloudCleanupPolicy.presetCounts + [current]).sorted()
    }

    private var iCloudDaysOptions: [Int] {
        let current = draft.iCloudCleanupPolicy.maxDays
        if ICloudCleanupPolicy.presetDays.contains(current) {
            return ICloudCleanupPolicy.presetDays
        }
        return (ICloudCleanupPolicy.presetDays + [current]).sorted()
    }

    private var lanSummarySubtitle: String {
        draft.lanPreferPeerToPeer ? "仅近距离 AWDL P2P" : "Wi-Fi + P2P 自动"
    }

    private var relaySummarySubtitle: String {
        let trimmed = draft.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = RelayEndpoint.baseURL(from: trimmed), let host = url.host {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return "地址无效，请轻点修改"
    }

    private var isDefaultRelayURL: Bool {
        draft.relayURL.trimmingCharacters(in: .whitespacesAndNewlines) == AppGroupConfig.defaultRelayURLString
    }

    private var canApplyPassphrase: Bool {
        !isApplyingPassphrase && !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func animatedBinding<Value>(
        _ binding: Binding<Value>,
        motion: Animation = ClipMotion.fluid,
        haptic: Bool = false
    ) -> Binding<Value> {
        Binding(
            get: { binding.wrappedValue },
            set: { newValue in
                withAnimation(ClipMotion.adaptive(motion, reduceMotion: reduceMotion)) {
                    binding.wrappedValue = newValue
                }
                if haptic {
                    selectionTrigger += 1
                }
            }
        )
    }

    private func channelEnabledBinding(for channel: SyncChannelKind) -> Binding<Bool> {
        Binding(
            get: {
                switch channel {
                case .lan: return draft.lanEnabled
                case .relay: return draft.relayEnabled
                case .cloudKit: return draft.cloudKitEnabled
                }
            },
            set: { enabled in
                withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                    switch channel {
                    case .lan:
                        draft.lanEnabled = enabled
                        if !enabled { expandedChannels.remove(.lan) }
                    case .relay:
                        draft.relayEnabled = enabled
                        if !enabled {
                            expandedChannels.remove(.relay)
                        } else if draft.normalizedRelayURL == nil {
                            expandedChannels.insert(.relay)
                        }
                    case .cloudKit:
                        draft.cloudKitEnabled = enabled
                        if !enabled { expandedChannels.remove(.cloudKit) }
                    }
                }
            }
        )
    }

    private func toggleChannelExpansion(_ channel: SyncChannelKind) {
        withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
            if expandedChannels.contains(channel) {
                expandedChannels.remove(channel)
            } else {
                expandedChannels.insert(channel)
            }
        }
        selectionTrigger += 1
    }

    @ViewBuilder
    private func expandableChannelHeader(
        channel: SyncChannelKind,
        title: String,
        icon: String,
        subtitle: String?,
        isOn: Binding<Bool>
    ) -> some View {
        let enabled = isOn.wrappedValue
        let isExpanded = expandedChannels.contains(channel)
        let isInvalidRelay = channel == .relay && draft.normalizedRelayURL == nil

        HStack(spacing: 10) {
            Button {
                guard enabled else { return }
                toggleChannelExpansion(channel)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(enabled ? Color.accentColor : .secondary)
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .symbolEffectsRemoved(reduceMotion)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                        if enabled, let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(isInvalidRelay ? Color.orange : Color.secondary)
                                .contentTransition(.interpolate)
                                .lineLimit(1)
                                .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }

                    Spacer(minLength: 4)

                    if enabled {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.65))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(
                ScalePressButtonStyle(
                    pressedScale: enabled ? 0.985 : 1.0,
                    pressedOpacity: enabled ? 0.86 : 1.0
                )
            )
            .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: isExpanded)
            .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: enabled)
            .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: subtitle)
            .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: isInvalidRelay)
            .accessibilityHint(enabled ? "轻点展开或收起配置" : "")

            Toggle(title, isOn: isOn)
                .labelsHidden()
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("连接状态") {
                    HStack(spacing: 12) {
                        SyncChannelIconBar(
                            lanEnabled: draft.lanEnabled,
                            lanPreferPeerToPeer: draft.lanPreferPeerToPeer,
                            relayEnabled: draft.relayEnabled,
                            relayURL: draft.relayURL,
                            cloudKitEnabled: draft.cloudKitEnabled,
                            runtimeStatus: runtimeStatus,
                            iCloudDiagnostics: iCloudDiagnostics,
                            style: .expandedRow
                        )
                        Spacer(minLength: 4)
                        Text("轻点图标查看详情")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }

                    Button {
                        onCopyFingerprint()
                        triggerCopied(.fingerprint, message: "已复制房间指纹 \(roomFingerprint)")
                    } label: {
                        let isCopied = copiedTarget == .fingerprint
                        LabeledContent("房间指纹") {
                            HStack(spacing: 6) {
                                Text(roomFingerprint)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(isCopied ? Color.green : .secondary)
                                    .contentTransition(.opacity)
                                    .animation(
                                        ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                                        value: roomFingerprint
                                    )
                                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isCopied ? Color.green : Color.accentColor)
                                    .contentTransition(.symbolEffect(.replace.downUp))
                                    .symbolEffectsRemoved(reduceMotion)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                    .foregroundStyle(.primary)
                    .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: copiedTarget == .fingerprint)
                }

                Section {
                    Toggle("打开剪存自动读取剪贴板", isOn: $draft.autoCaptureOnForeground)
                    Toggle("收到远程内容自动写入剪贴板", isOn: $draft.autoWriteRemoteToPasteboard)

                    Button {
                        selectionTrigger += 1
                        onOpenAppSettings()
                    } label: {
                        Label("系统设置：从其他 App 粘贴 → 允许", systemImage: "hand.raised")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                } header: {
                    Text("自动同步行为")
                } footer: {
                    Text("在 iOS 系统设置中将「从其他 App 粘贴」设为「允许」，回到剪存时即可免弹窗自动同步。")
                }

                Section {
                    expandableChannelHeader(
                        channel: .lan,
                        title: "局域网",
                        icon: draft.lanPreferPeerToPeer ? "dot.radiowaves.left.and.right" : "wifi",
                        subtitle: lanSummarySubtitle,
                        isOn: channelEnabledBinding(for: .lan)
                    )

                    if draft.lanEnabled && expandedChannels.contains(.lan) {
                        Toggle(isOn: animatedBinding($draft.lanPreferPeerToPeer, motion: ClipMotion.snappy)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("P2P 优先（不尝试 Wi-Fi）")
                                Text("开启后仅使用近距离 AWDL 点对点直连，跳过 Wi-Fi / 局域网")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 8)
                        .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                    }

                    expandableChannelHeader(
                        channel: .relay,
                        title: "云中继",
                        icon: draft.relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle",
                        subtitle: relaySummarySubtitle,
                        isOn: channelEnabledBinding(for: .relay)
                    )

                    if draft.relayEnabled && expandedChannels.contains(.relay) {
                        let isRelayInvalid = draft.normalizedRelayURL == nil
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                TextField(
                                    AppGroupConfig.relayURLPlaceholder,
                                    text: $draft.relayURL
                                )
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .textContentType(.URL)
                                .font(.callout)

                                if AppGroupConfig.hasDefaultRelayURL && !isDefaultRelayURL {
                                    Button {
                                        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                                            draft.relayURL = AppGroupConfig.defaultRelayURLString
                                        }
                                        selectionTrigger += 1
                                    } label: {
                                        Text("默认")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    }
                                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.93))
                                    .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.8))
                                }
                            }
                            .animation(
                                ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                                value: isDefaultRelayURL
                            )

                            Group {
                                if isRelayInvalid {
                                    Label(
                                        "请输入有效的 wss:// 或 https:// 地址。明文 ws:// 和 http:// 仅限本机回环地址。",
                                        systemImage: "exclamationmark.triangle.fill"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .leading))
                                } else {
                                    Text("跨网络实时转发密文，所有内容均在本机 AES-256-GCM 加密后再发出；此地址会自动通过 iCloud 同步至你的其他 Apple 设备。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .leading))
                                }
                            }
                            .animation(
                                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                                value: isRelayInvalid
                            )
                        }
                        .padding(.leading, 8)
                        .padding(.vertical, 2)
                        .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                    }

                    expandableChannelHeader(
                        channel: .cloudKit,
                        title: "iCloud",
                        icon: draft.cloudKitEnabled ? "icloud.fill" : "icloud",
                        subtitle: "自动清理：\(draft.iCloudCleanupPolicy.summaryText)",
                        isOn: channelEnabledBinding(for: .cloudKit)
                    )

                    if draft.cloudKitEnabled && expandedChannels.contains(.cloudKit) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("自动清理")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker(
                                "清理方式",
                                selection: animatedBinding($draft.iCloudCleanupPolicy.mode, motion: ClipMotion.fluid, haptic: true)
                            ) {
                                ForEach(ICloudCleanupMode.allCases, id: \.self) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            Text("仅移除云端旧同步记录以节省个人 iCloud 空间，不会删除本机历史；此配置会自动通过 iCloud 同步至你的其他 Apple 设备。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 8)
                        .padding(.vertical, 2)
                        .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))

                        if draft.iCloudCleanupPolicy.mode == .byCount {
                            Picker(
                                "保留最新",
                                selection: animatedBinding($draft.iCloudCleanupPolicy.maxCount, motion: ClipMotion.snappy)
                            ) {
                                ForEach(iCloudCountOptions, id: \.self) { count in
                                    Text("\(count) 条").tag(count)
                                }
                            }
                            .padding(.leading, 8)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        } else if draft.iCloudCleanupPolicy.mode == .byDays {
                            Picker(
                                "保留最近",
                                selection: animatedBinding($draft.iCloudCleanupPolicy.maxDays, motion: ClipMotion.snappy)
                            ) {
                                ForEach(iCloudDaysOptions, id: \.self) { days in
                                    Text("\(days) 天").tag(days)
                                }
                            }
                            .padding(.leading, 8)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }

                        if draft.iCloudCleanupPolicy.isEnabled {
                            VStack(alignment: .leading, spacing: 6) {
                                Button {
                                    triggerImmediateICloudCleanup()
                                } label: {
                                    HStack(spacing: 8) {
                                        Label {
                                            Text(isCleaningICloud ? "正在清理 iCloud 旧记录…" : "立即清理 iCloud 旧记录")
                                                .contentTransition(.interpolate)
                                        } icon: {
                                            Image(systemName: cleanupButtonSymbol)
                                                .foregroundStyle(cleanupButtonTint)
                                                .contentTransition(.symbolEffect(.replace.downUp))
                                                .symbolEffectsRemoved(reduceMotion)
                                        }
                                        Spacer()
                                        if isCleaningICloud {
                                            ProgressView()
                                                .controlSize(.small)
                                                .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.72))
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                                .disabled(isCleaningICloud)

                                if let cleanupFeedback {
                                    HStack(spacing: 5) {
                                        Image(systemName: cleanupFeedbackSymbol(for: cleanupFeedback.tone))
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(cleanupFeedbackColor(for: cleanupFeedback.tone))
                                        Text(cleanupFeedback.message)
                                            .font(.caption)
                                            .foregroundStyle(cleanupFeedbackColor(for: cleanupFeedback.tone))
                                    }
                                    .id(cleanupFeedback.id)
                                    .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                                }
                            }
                            .padding(.leading, 8)
                            .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: isCleaningICloud)
                            .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: cleanupFeedback?.id)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                } header: {
                    Text("同步方式")
                } footer: {
                    Text("开启后轻点对应同步方式可展开详细配置。所有文字、图片与视频均在本机完成 AES-256-GCM 端到端加密后再同步。")
                }

                Section {
                    HStack(spacing: 12) {
                        SecureField("输入与其他设备相同的口令", text: $passphrase)
                            .submitLabel(.done)
                            .onSubmit {
                                applyPassphraseIfValid()
                            }

                        let isApplied = copiedTarget == .passphrase
                        Button {
                            applyPassphraseIfValid()
                        } label: {
                            HStack(spacing: 4) {
                                if isApplied {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .contentTransition(.symbolEffect(.replace.downUp))
                                        .symbolEffectsRemoved(reduceMotion)
                                        .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.65))
                                }
                                Text(isApplyingPassphrase ? "派生中…" : (isApplied ? "已应用" : "应用"))
                                    .font(.subheadline.weight(.semibold))
                                    .contentTransition(.interpolate)
                            }
                            .foregroundStyle(
                                isApplied || canApplyPassphrase ? Color.white : Color.secondary
                            )
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isApplied
                                    ? Color.green
                                    : (canApplyPassphrase ? Color.accentColor : Color(.tertiarySystemFill)),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.93))
                        .disabled(!canApplyPassphrase && !isApplied)
                        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: canApplyPassphrase)
                        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: isApplied)
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }

                    Button {
                        showingQRPairing = true
                    } label: {
                        Label {
                            Text("二维码配对（展示 / 扫码）")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "qrcode.viewfinder")
                                .foregroundStyle(Color.accentColor)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }
                    .sheet(isPresented: $showingQRPairing) {
                        QRPairingSheet(
                            pairingURI: pairingURI,
                            roomFingerprint: roomFingerprint,
                            onScanned: { uri in
                                guard onScanPairingURI(uri) else { return false }
                                triggerCopied(.importedKey, message: "扫码配对成功")
                                return true
                            }
                        )
                    }

                    Button {
                        onCopyKey()
                        triggerCopied(.syncKey, message: "已复制同步密钥到剪贴板")
                    } label: {
                        let isCopied = copiedTarget == .syncKey
                        Label {
                            Text(isCopied ? "已复制同步密钥" : "复制同步密钥")
                                .foregroundStyle(isCopied ? Color.green : .primary)
                                .contentTransition(.interpolate)
                        } icon: {
                            Image(systemName: isCopied ? "checkmark" : "key")
                                .foregroundStyle(isCopied ? Color.green : Color.accentColor)
                                .contentTransition(.symbolEffect(.replace.downUp))
                                .symbolEffectsRemoved(reduceMotion)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                    .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: copiedTarget == .syncKey)
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                        dimensions[.leading]
                    }

                    HStack(spacing: 12) {
                        let isImported = copiedTarget == .importedKey
                        Label {
                            Text(isImported ? "已导入密钥" : "从剪贴板导入密钥")
                                .foregroundStyle(isImported ? Color.green : .primary)
                                .contentTransition(.interpolate)
                        } icon: {
                            Image(systemName: isImported ? "checkmark" : "square.and.arrow.down")
                                .foregroundStyle(isImported ? Color.green : Color.accentColor)
                                .contentTransition(.symbolEffect(.replace.downUp))
                                .symbolEffectsRemoved(reduceMotion)
                        }
                        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: isImported)

                        Spacer()

                        PasteButton(payloadType: String.self) { strings in
                            if let first = strings.first {
                                if onImportKey(first) {
                                    triggerCopied(.importedKey, message: "已导入剪贴板中的密钥")
                                } else {
                                    warningTrigger += 1
                                    showInlineFeedback("剪贴板内容不是有效的同步密钥", tone: .warning)
                                }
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
                    VStack(alignment: .leading, spacing: 8) {
                        if let inlineFeedback {
                            let isWarning = inlineFeedback.tone == .warning
                            let bannerColor: Color = isWarning ? .orange : .green
                            Label(
                                inlineFeedback.message,
                                systemImage: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                            )
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(bannerColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(bannerColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(bannerColor.opacity(0.24), lineWidth: 0.75)
                            }
                            .id(inlineFeedback.id)
                            .transition(ClipTransition.banner(reduceMotion: reduceMotion, edge: .top))
                        }
                        Text("若 Mac 与 iPhone / iPad 的「房间指纹」不一致，在两端输入相同口令，或一端复制密钥、另一端点击粘贴导入即可立即互通。")
                    }
                    .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: inlineFeedback?.id)
                }

                Section {
                    DisclosureGroup(
                        "Debug 调试信息",
                        isExpanded: animatedBinding($showDebugSection, motion: ClipMotion.fluid, haptic: true)
                    ) {
                        LabeledContent("连接状态") {
                            Text("局域网 \(runtimeStatus.lanConnected ? "✓ (\(runtimeStatus.lanDetails.shortLabel))" : "✗") · 云中继 \(runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        if runtimeStatus.lanConnected {
                            LabeledContent("局域网链路") {
                                let ifaces = runtimeStatus.lanDetails.interfaceNames.isEmpty
                                    ? ""
                                    : " · \(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))"
                                Text("\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(ifaces)）")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.trailing)
                                    .contentTransition(.numericText())
                            }
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                        LabeledContent("iCloud 账户") {
                            Text(iCloudDiagnostics.accountStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        LabeledContent("iCloud 缓存") {
                            Text("\(iCloudDiagnostics.kvsKeyCount) 条")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                        }
                        LabeledContent("自动清理") {
                            Text(draft.iCloudCleanupPolicy.summaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        LabeledContent("最近清理") {
                            Text(iCloudDiagnostics.lastCleanupResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        LabeledContent("最近上传") {
                            Text(iCloudDiagnostics.lastUploadResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        LabeledContent("最近拉取") {
                            Text(iCloudDiagnostics.lastPullResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .contentTransition(.interpolate)
                        }
                        Button {
                            onCopyDiagnostics()
                            triggerCopied(.diagnostics, message: "已复制调试信息")
                        } label: {
                            let isCopied = copiedTarget == .diagnostics
                            Label {
                                Text(isCopied ? "已复制调试信息" : "复制调试信息")
                                    .foregroundStyle(isCopied ? Color.green : .primary)
                                    .contentTransition(.interpolate)
                            } icon: {
                                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                                    .foregroundStyle(isCopied ? Color.green : Color.accentColor)
                                    .contentTransition(.symbolEffect(.replace.downUp))
                                    .symbolEffectsRemoved(reduceMotion)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
                        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: copiedTarget == .diagnostics)
                    }
                    .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: runtimeStatus)
                    .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: iCloudDiagnostics)
                    .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: draft.iCloudCleanupPolicy)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        feedbackTrigger += 1
                        onSave(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sensoryFeedback(.success, trigger: feedbackTrigger)
            .sensoryFeedback(.warning, trigger: warningTrigger)
            .sensoryFeedback(.selection, trigger: selectionTrigger)
            .onAppear {
                if draft.relayEnabled && draft.normalizedRelayURL == nil {
                    expandedChannels.insert(.relay)
                }
            }
            .onChange(of: syncedCleanupPolicy) { oldSynced, newSynced in
                if draft.iCloudCleanupPolicy == oldSynced {
                    withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                        draft.iCloudCleanupPolicy = newSynced
                    }
                }
            }
            .onChange(of: syncedRelayEnabled) { oldSynced, newSynced in
                // Scanning a pairing code can turn the relay on; saving a stale draft would undo it.
                if draft.relayEnabled == oldSynced {
                    withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                        draft.relayEnabled = newSynced
                    }
                }
            }
            .onChange(of: syncedRelayURL) { oldSynced, newSynced in
                if draft.relayURL == oldSynced {
                    withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                        draft.relayURL = newSynced
                    }
                }
            }
            .task(id: inlineFeedback?.id) {
                guard let current = inlineFeedback else { return }
                try? await Task.sleep(for: .seconds(3.0))
                guard !Task.isCancelled else { return }
                if inlineFeedback?.id == current.id {
                    withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                        inlineFeedback = nil
                    }
                }
            }
            .task(id: copiedTarget) {
                guard copiedTarget != nil else { return }
                try? await Task.sleep(for: .seconds(1.6))
                guard !Task.isCancelled else { return }
                withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                    copiedTarget = nil
                }
            }
            .task(id: cleanupFeedback?.id) {
                guard let current = cleanupFeedback, current.tone != .running else { return }
                try? await Task.sleep(for: .seconds(5.0))
                guard !Task.isCancelled else { return }
                if cleanupFeedback?.id == current.id {
                    withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                        cleanupFeedback = nil
                    }
                }
            }
        }
        .presentationSizing(.form)
    }

    private var cleanupButtonSymbol: String {
        if isCleaningICloud { return "trash.slash" }
        switch cleanupFeedback?.tone {
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        default: return "trash.slash"
        }
    }

    private var cleanupButtonTint: Color {
        if isCleaningICloud { return .secondary }
        switch cleanupFeedback?.tone {
        case .success: return .green
        case .warning: return .orange
        default: return Color.accentColor
        }
    }

    private func cleanupFeedbackSymbol(for tone: CleanupFeedback.Tone) -> String {
        switch tone {
        case .running: return "clock.arrow.circlepath"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func cleanupFeedbackColor(for tone: CleanupFeedback.Tone) -> Color {
        switch tone {
        case .running, .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        }
    }

    private func applyPassphraseIfValid() {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            warningTrigger += 1
            showInlineFeedback(
                "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符",
                tone: .warning
            )
            return
        }
        guard !isApplyingPassphrase else { return }
        isApplyingPassphrase = true
        Task {
            let failure = await onApplyPassphrase(trimmed)
            isApplyingPassphrase = false
            if let failure {
                warningTrigger += 1
                showInlineFeedback(failure, tone: .warning)
                return
            }
            withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                passphrase = ""
            }
            triggerCopied(.passphrase, message: "已应用同步口令")
        }
    }

    private func triggerCopied(_ target: CopiedTarget, message: String) {
        feedbackTrigger += 1
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            copiedTarget = target
        }
        showInlineFeedback(message)
    }

    private func showInlineFeedback(_ message: String, tone: InlineFeedback.Tone = .success) {
        withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
            inlineFeedback = InlineFeedback(tone: tone, message: message)
        }
    }

    private func triggerImmediateICloudCleanup() {
        guard !isCleaningICloud, draft.iCloudCleanupPolicy.isEnabled else { return }
        let policy = draft.iCloudCleanupPolicy
        selectionTrigger += 1
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            isCleaningICloud = true
            cleanupFeedback = CleanupFeedback(tone: .running, message: "正在清理 iCloud 旧记录…")
        }
        Task {
            let report = await onRunICloudCleanupNow(policy)
            let resultFeedback: CleanupFeedback
            if let error = report?.errorDescription {
                resultFeedback = CleanupFeedback(tone: .warning, message: "清理失败：\(error)")
            } else if let report, report.totalDeletedCount > 0 {
                resultFeedback = CleanupFeedback(tone: .success, message: "已清理 \(report.totalDeletedCount) 条 iCloud 记录")
            } else {
                resultFeedback = CleanupFeedback(tone: .info, message: "当前没有需要清理的 iCloud 记录")
            }
            withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                isCleaningICloud = false
                cleanupFeedback = resultFeedback
            }
            feedbackTrigger += 1
        }
    }
}

/// Subtle amber waiting/connecting indicator dot for `SyncChannelIconBar`.
/// Stays completely static when Reduce Motion is enabled.
private struct SyncWaitingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !reduceMotion {
                PhaseAnimator([false, true]) { pulsing in
                    Circle()
                        .fill(Color.orange.opacity(pulsing ? 0 : 0.45))
                        .frame(width: 5.5, height: 5.5)
                        .scaleEffect(pulsing ? 2.1 : 1.0)
                } animation: { pulsing in
                    pulsing ? .easeOut(duration: 1.45) : .easeInOut(duration: 0.75)
                }
            }

            Circle()
                .fill(Color.orange)
                .frame(width: 5.5, height: 5.5)
                .overlay(
                    Circle()
                        .strokeBorder(Color(.systemBackground), lineWidth: 1)
                )
        }
        .accessibilityHidden(true)
    }
}

/// Interactive 3-channel status icon strip (LAN Wi-Fi/P2P, Relay, iCloud).
/// No background fill; dim gray = disabled, green = enabled (bright green when connected;
/// soft green with a subtle amber dot when waiting). Tapping any icon shows read-only status details.
struct SyncChannelIconBar: View {
    enum Style {
        case compactHeader
        case expandedRow
    }

    let lanEnabled: Bool
    var lanPreferPeerToPeer: Bool = false
    let relayEnabled: Bool
    let relayURL: String
    let cloudKitEnabled: Bool
    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics
    var style: Style = .compactHeader

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inspectedChannel: SyncChannelKind?
    @State private var tapHapticTick = 0

    private let channels: [SyncChannelKind] = [.lan, .relay, .cloudKit]

    private struct ChannelVisualKey: Equatable {
        let enabled: Bool
        let connected: Bool
        let symbol: String
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(channels, id: \.self) { channel in
                channelButton(for: channel)
            }
        }
        .padding(.horizontal, style == .compactHeader ? -4 : -7)
        .sensoryFeedback(.selection, trigger: tapHapticTick)
    }

    private func channelButton(for channel: SyncChannelKind) -> some View {
        let enabled = isEnabled(channel)
        let connected = isConnected(channel)
        let isWaiting = enabled && !connected
        let isInspected = inspectedChannel == channel
        let symbol = symbolName(for: channel)
        let visualKey = ChannelVisualKey(enabled: enabled, connected: connected, symbol: symbol)
        let isPopoverOpen = Binding<Bool>(
            get: { inspectedChannel == channel },
            set: { newValue in
                if !newValue && inspectedChannel == channel {
                    withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) {
                        inspectedChannel = nil
                    }
                }
            }
        )

        let iconSize: CGFloat = style == .compactHeader ? 15 : 17
        let frameSize: CGFloat = style == .compactHeader ? 28 : 32
        let gutter: CGFloat = style == .compactHeader ? 4 : 7
        let touchInset = (ClipMetrics.minTouchTarget - frameSize) / 2

        return Button {
            withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) {
                inspectedChannel = (inspectedChannel == channel) ? nil : channel
            }
            tapHapticTick += 1
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill((enabled ? Color.green : Color.secondary).opacity(isInspected ? 0.14 : 0))
                    .frame(width: frameSize, height: frameSize)
                    .scaleEffect(isInspected || reduceMotion ? 1.0 : 0.72)

                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(iconColor(enabled: enabled, connected: connected))
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .symbolEffectsRemoved(reduceMotion)
                    .frame(width: frameSize, height: frameSize)

                if isWaiting {
                    SyncWaitingDot()
                        .offset(x: -2, y: -2)
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.35))
                }
            }
            // Expands the touch target to 44pt tall without changing the visual rhythm of the bar.
            .padding(.vertical, touchInset)
            .padding(.horizontal, gutter)
            .contentShape(Rectangle())
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88))
        .padding(.vertical, -touchInset)
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: visualKey)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: isWaiting)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: isInspected)
        .accessibilityLabel(accessibilityTitle(for: channel))
        .accessibilityHint("轻点查看通道详情")
        .popover(isPresented: isPopoverOpen, arrowEdge: .top) {
            SyncChannelDetailPopover(
                channel: channel,
                isEnabled: enabled,
                lanPreferPeerToPeer: lanPreferPeerToPeer,
                relayURL: relayURL,
                runtimeStatus: runtimeStatus,
                iCloudDiagnostics: iCloudDiagnostics
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    private func isEnabled(_ channel: SyncChannelKind) -> Bool {
        switch channel {
        case .lan: return lanEnabled
        case .relay: return relayEnabled
        case .cloudKit: return cloudKitEnabled
        }
    }

    private func isConnected(_ channel: SyncChannelKind) -> Bool {
        switch channel {
        case .lan: return runtimeStatus.lanConnected
        case .relay: return runtimeStatus.relayConnected
        case .cloudKit: return runtimeStatus.cloudKitAvailable
        }
    }

    private func symbolName(for channel: SyncChannelKind) -> String {
        switch channel {
        case .lan:
            if lanEnabled && (lanPreferPeerToPeer || (runtimeStatus.lanConnected && runtimeStatus.lanDetails.isPurePeerToPeer)) {
                return "dot.radiowaves.left.and.right"
            }
            return "wifi"
        case .relay:
            return relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
        case .cloudKit:
            return cloudKitEnabled ? "icloud.fill" : "icloud"
        }
    }

    private func iconColor(enabled: Bool, connected: Bool) -> Color {
        guard enabled else { return Color.secondary.opacity(0.42) }
        return connected ? .green : Color.green.opacity(0.75)
    }

    private func accessibilityTitle(for channel: SyncChannelKind) -> String {
        switch channel {
        case .lan:
            guard lanEnabled else { return "局域网，已关闭" }
            if runtimeStatus.lanConnected {
                return "局域网，已连接，\(runtimeStatus.lanDetails.detailLabel)"
            }
            return lanPreferPeerToPeer ? "局域网，P2P 优先已开启，等待设备" : "局域网，已开启，等待设备"
        case .relay:
            guard relayEnabled else { return "云中继，已关闭" }
            return runtimeStatus.relayConnected ? "云中继，已连接" : "云中继，已开启，连接中"
        case .cloudKit:
            guard cloudKitEnabled else { return "iCloud，已关闭" }
            return runtimeStatus.cloudKitAvailable ? "iCloud，已就绪" : "iCloud，已开启，检测中"
        }
    }
}

private struct SyncChannelDetailPopover: View {
    let channel: SyncChannelKind
    let isEnabled: Bool
    let lanPreferPeerToPeer: Bool
    let relayURL: String
    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String {
        switch channel {
        case .lan: return "局域网直连"
        case .relay: return "加密云中继"
        case .cloudKit: return "iCloud 同步"
        }
    }

    private var symbolName: String {
        switch channel {
        case .lan:
            return (isEnabled && (lanPreferPeerToPeer || (runtimeStatus.lanConnected && runtimeStatus.lanDetails.isPurePeerToPeer)))
                ? "dot.radiowaves.left.and.right"
                : "wifi"
        case .relay:
            return isEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
        case .cloudKit:
            return isEnabled ? "icloud.fill" : "icloud"
        }
    }

    private var isConnected: Bool {
        switch channel {
        case .lan: return runtimeStatus.lanConnected
        case .relay: return runtimeStatus.relayConnected
        case .cloudKit: return runtimeStatus.cloudKitAvailable
        }
    }

    private var statusBadge: (text: String, color: Color) {
        guard isEnabled else { return ("已关闭", .secondary) }
        switch channel {
        case .lan:
            return runtimeStatus.lanConnected
                ? (runtimeStatus.lanDetails.shortLabel, .green)
                : (lanPreferPeerToPeer ? "等待 P2P" : "等待设备", .orange)
        case .relay:
            if RelayEndpoint.baseURL(from: relayURL) == nil {
                return ("地址无效", .orange)
            }
            return runtimeStatus.relayConnected ? ("已连接", .green) : ("连接中", .orange)
        case .cloudKit:
            return runtimeStatus.cloudKitAvailable ? ("已就绪", .green) : ("检测中", .orange)
        }
    }

    private var relayHostDisplay: String {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = RelayEndpoint.baseURL(from: trimmed), let host = url.host {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return trimmed.isEmpty ? "未配置" : trimmed
    }

    var body: some View {
        let iconTint: Color = isEnabled ? (isConnected ? .green : Color.green.opacity(0.8)) : .secondary

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(iconTint)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .symbolEffectsRemoved(reduceMotion)
                    .frame(width: 34, height: 34)
                    .background(iconTint.opacity(isEnabled ? 0.13 : 0.09), in: Circle())

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 4) {
                        LiveStatusDot(
                            isOnline: isEnabled && isConnected,
                            size: 6,
                            offlineColor: isEnabled ? statusBadge.color : .secondary.opacity(0.55)
                        )
                        Text(statusBadge.text)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(statusBadge.color)
                            .contentTransition(.interpolate)
                    }
                }

                Spacer(minLength: 4)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                switch channel {
                case .lan:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("连接策略", value: lanPreferPeerToPeer ? "P2P 优先（不尝试 Wi-Fi）" : "Wi-Fi / P2P 自动")
                    detailRow(
                        "连接链路",
                        value: isEnabled
                            ? (runtimeStatus.lanConnected
                                ? runtimeStatus.lanDetails.detailLabel
                                : (lanPreferPeerToPeer ? "等待近距离 AWDL 设备" : "等待同房间设备（Wi-Fi / P2P）"))
                            : "未启用"
                    )
                    if isEnabled && runtimeStatus.lanConnected {
                        detailRow("已连设备", value: "\(runtimeStatus.lanDetails.readyPeerCount) 台", numeric: true)
                            .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        if !runtimeStatus.lanDetails.interfaceNames.isEmpty {
                            detailRow("底层接口", value: runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))
                                .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                    detailRow("传输加密", value: "TLS 1.2 PSK · AES-256-GCM")
                    Text(
                        lanPreferPeerToPeer
                            ? "已开启 P2P 优先，仅通过近距离 AWDL 点对点直连，不会尝试公司/路由器 Wi-Fi。"
                            : "同 Wi-Fi 局域网或近距离 AWDL 点对点直连，不经过公网服务器。"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .contentTransition(.interpolate)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)

                case .relay:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("连接状态", value: statusBadge.text)
                    detailRow("中继地址", value: relayHostDisplay)
                    detailRow("传输加密", value: "WSS / HTTPS · AES-256-GCM")
                    Text("跨网络实时转发密文，关闭后剪贴板不会经由公网中继发出。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)

                case .cloudKit:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("账户状态", value: iCloudDiagnostics.accountStatus)
                    detailRow("KVS 缓存", value: "\(iCloudDiagnostics.kvsKeyCount) 条", numeric: true)
                    detailRow("自动清理", value: iCloudDiagnostics.cleanupPolicy.summaryText)
                    detailRow("最近清理", value: iCloudDiagnostics.lastCleanupResult)
                    detailRow("最近上传", value: iCloudDiagnostics.lastUploadResult)
                    detailRow("最近拉取", value: iCloudDiagnostics.lastPullResult)
                }
            }
        }
        .padding(14)
        .frame(width: 272, alignment: .leading)
        .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: isEnabled)
        .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: isConnected)
        .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: lanPreferPeerToPeer)
        .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: runtimeStatus)
        .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: iCloudDiagnostics)
        .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: relayURL)
    }

    private func detailRow(_ label: String, value: String, numeric: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Group {
                if numeric {
                    Text(value)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .contentTransition(.numericText())
                } else {
                    Text(value)
                        .font(.caption.weight(.medium))
                        .contentTransition(.interpolate)
                }
            }
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
        }
    }
}
