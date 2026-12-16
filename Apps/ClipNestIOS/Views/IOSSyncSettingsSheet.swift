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
    @State private var isCleaningICloud = false
    @State private var cleanupFeedbackMessage: String?
    @State private var expandedChannels: Set<SyncChannelKind> = []

    private struct InlineFeedback: Equatable, Identifiable {
        let id = UUID()
        let message: String
    }

    private enum CopiedTarget: Equatable {
        case fingerprint
        case syncKey
        case diagnostics
    }

    let syncedCleanupPolicy: ICloudCleanupPolicy
    let syncedRelayURL: String
    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics
    let roomFingerprint: String
    let onCopyFingerprint: () -> Void
    let onCopyDiagnostics: () -> Void
    let onCopyKey: () -> Void
    let onImportKey: (String) -> Void
    let onApplyPassphrase: (String) -> Void
    let onOpenAppSettings: () -> Void
    let onRunICloudCleanupNow: (ICloudCleanupPolicy) async -> ICloudCleanupReport?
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
        onRunICloudCleanupNow: @escaping (ICloudCleanupPolicy) async -> ICloudCleanupReport? = { _ in nil },
        onSave: @escaping (IOSSyncPreferences) -> Void
    ) {
        _draft = State(initialValue: initialPreferences)
        self.syncedCleanupPolicy = initialPreferences.iCloudCleanupPolicy
        self.syncedRelayURL = initialPreferences.relayURL
        self.runtimeStatus = runtimeStatus
        self.iCloudDiagnostics = iCloudDiagnostics
        self.roomFingerprint = roomFingerprint
        self.onCopyFingerprint = onCopyFingerprint
        self.onCopyDiagnostics = onCopyDiagnostics
        self.onCopyKey = onCopyKey
        self.onImportKey = onImportKey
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

    private func toggleChannelExpansion(_ channel: SyncChannelKind) {
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            if expandedChannels.contains(channel) {
                expandedChannels.remove(channel)
            } else {
                expandedChannels.insert(channel)
            }
        }
    }

    @ViewBuilder
    private func expandableChannelHeader(
        channel: SyncChannelKind,
        title: String,
        icon: String,
        subtitle: String?,
        isOn: Binding<Bool>
    ) -> some View {
        let isExpanded = expandedChannels.contains(channel)
        HStack(spacing: 10) {
            Button {
                guard isOn.wrappedValue else { return }
                toggleChannelExpansion(channel)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isOn.wrappedValue ? Color.accentColor : .secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                        if isOn.wrappedValue, let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(
                                    (channel == .relay && draft.normalizedRelayURL == nil) ? Color.orange : Color.secondary
                                )
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if isOn.wrappedValue {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOn.wrappedValue ? "轻点展开或收起配置" : "")

            Toggle("", isOn: isOn)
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
                        LabeledContent("房间指纹") {
                            HStack(spacing: 6) {
                                Text(roomFingerprint)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.secondary)
                                Image(systemName: copiedTarget == .fingerprint ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(copiedTarget == .fingerprint ? Color.green : Color.accentColor)
                                    .contentTransition(.symbolEffect(.replace.downUp))
                                    .symbolEffectsRemoved(reduceMotion)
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

                Section {
                    expandableChannelHeader(
                        channel: .lan,
                        title: "局域网",
                        icon: draft.lanPreferPeerToPeer ? "dot.radiowaves.left.and.right" : "wifi",
                        subtitle: lanSummarySubtitle,
                        isOn: $draft.lanEnabled
                    )

                    if draft.lanEnabled && expandedChannels.contains(.lan) {
                        Toggle(isOn: $draft.lanPreferPeerToPeer) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("P2P 优先（不尝试 Wi-Fi）")
                                Text("开启后仅使用近距离 AWDL 点对点直连，跳过 Wi-Fi / 局域网")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 8)
                    }

                    expandableChannelHeader(
                        channel: .relay,
                        title: "云中继",
                        icon: draft.relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle",
                        subtitle: relaySummarySubtitle,
                        isOn: $draft.relayEnabled
                    )

                    if draft.relayEnabled && expandedChannels.contains(.relay) {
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
                                    Button("默认") {
                                        draft.relayURL = AppGroupConfig.defaultRelayURLString
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption.weight(.medium))
                                }
                            }

                            if draft.normalizedRelayURL == nil {
                                Text("请输入有效的 wss:// 或 https:// 地址。明文 ws:// 和 http:// 仅限本机回环地址。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else {
                                Text("跨网络实时转发密文，所有内容均在本机 AES-256-GCM 加密后再发出；此地址会自动通过 iCloud 同步至你的其他 Apple 设备。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 8)
                        .padding(.vertical, 2)
                    }

                    expandableChannelHeader(
                        channel: .cloudKit,
                        title: "iCloud",
                        icon: draft.cloudKitEnabled ? "icloud.fill" : "icloud",
                        subtitle: "自动清理：\(draft.iCloudCleanupPolicy.summaryText)",
                        isOn: $draft.cloudKitEnabled
                    )

                    if draft.cloudKitEnabled && expandedChannels.contains(.cloudKit) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("自动清理")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker("清理方式", selection: $draft.iCloudCleanupPolicy.mode) {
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

                        if draft.iCloudCleanupPolicy.mode == .byCount {
                            Picker("保留最新", selection: $draft.iCloudCleanupPolicy.maxCount) {
                                ForEach(iCloudCountOptions, id: \.self) { count in
                                    Text("\(count) 条").tag(count)
                                }
                            }
                            .padding(.leading, 8)
                        } else if draft.iCloudCleanupPolicy.mode == .byDays {
                            Picker("保留最近", selection: $draft.iCloudCleanupPolicy.maxDays) {
                                ForEach(iCloudDaysOptions, id: \.self) { days in
                                    Text("\(days) 天").tag(days)
                                }
                            }
                            .padding(.leading, 8)
                        }

                        if draft.iCloudCleanupPolicy.isEnabled {
                            VStack(alignment: .leading, spacing: 4) {
                                Button {
                                    triggerImmediateICloudCleanup()
                                } label: {
                                    HStack {
                                        Label("立即清理 iCloud 旧记录", systemImage: "trash.slash")
                                        Spacer()
                                        if isCleaningICloud {
                                            ProgressView()
                                        }
                                    }
                                }
                                .disabled(isCleaningICloud)

                                if let cleanupFeedbackMessage {
                                    Text(cleanupFeedbackMessage)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.leading, 8)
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
                        triggerCopied(.syncKey, message: "已复制同步密钥到剪贴板")
                    } label: {
                        Label {
                            Text(copiedTarget == .syncKey ? "已复制同步密钥" : "复制同步密钥")
                        } icon: {
                            Image(systemName: copiedTarget == .syncKey ? "checkmark" : "key")
                                .foregroundStyle(copiedTarget == .syncKey ? Color.green : Color.accentColor)
                                .contentTransition(.symbolEffect(.replace.downUp))
                                .symbolEffectsRemoved(reduceMotion)
                        }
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
                            Label(inlineFeedback.message, systemImage: "checkmark.circle.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.green)
                                .transition(
                                    reduceMotion
                                        ? .opacity
                                        : .move(edge: .top).combined(with: .opacity)
                                )
                        }
                        Text("若 Mac 与 iPhone / iPad 的「房间指纹」不一致，在两端输入相同口令，或一端复制密钥、另一端点击粘贴导入即可立即互通。")
                    }
                    .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: inlineFeedback?.id)
                }

                Section {
                    DisclosureGroup("Debug 调试信息", isExpanded: $showDebugSection) {
                        LabeledContent("连接状态") {
                            Text("局域网 \(runtimeStatus.lanConnected ? "✓ (\(runtimeStatus.lanDetails.shortLabel))" : "✗") · 云中继 \(runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        if runtimeStatus.lanConnected {
                            LabeledContent("局域网链路") {
                                let ifaces = runtimeStatus.lanDetails.interfaceNames.isEmpty
                                    ? ""
                                    : " · \(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))"
                                Text("\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(ifaces)）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.trailing)
                            }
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
                                .contentTransition(.numericText())
                                .animation(
                                    ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion),
                                    value: iCloudDiagnostics.kvsKeyCount
                                )
                        }
                        LabeledContent("自动清理") {
                            Text(draft.iCloudCleanupPolicy.summaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("最近清理") {
                            Text(iCloudDiagnostics.lastCleanupResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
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
                            triggerCopied(.diagnostics, message: "已复制调试信息")
                        } label: {
                            Label {
                                Text(copiedTarget == .diagnostics ? "已复制调试信息" : "复制调试信息")
                            } icon: {
                                Image(systemName: copiedTarget == .diagnostics ? "checkmark" : "doc.on.doc")
                                    .foregroundStyle(copiedTarget == .diagnostics ? Color.green : Color.accentColor)
                                    .contentTransition(.symbolEffect(.replace.downUp))
                                    .symbolEffectsRemoved(reduceMotion)
                            }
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
            .sensoryFeedback(.success, trigger: feedbackTrigger)
            .onAppear {
                if draft.relayEnabled && draft.normalizedRelayURL == nil {
                    expandedChannels.insert(.relay)
                }
            }
            .onChange(of: draft.lanEnabled) { _, enabled in
                if !enabled {
                    withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                        _ = expandedChannels.remove(.lan)
                    }
                }
            }
            .onChange(of: draft.relayEnabled) { _, enabled in
                withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                    if !enabled {
                        _ = expandedChannels.remove(.relay)
                    } else if draft.normalizedRelayURL == nil {
                        _ = expandedChannels.insert(.relay)
                    }
                }
            }
            .onChange(of: draft.cloudKitEnabled) { _, enabled in
                if !enabled {
                    withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                        _ = expandedChannels.remove(.cloudKit)
                    }
                }
            }
            .onChange(of: syncedCleanupPolicy) { oldSynced, newSynced in
                if draft.iCloudCleanupPolicy == oldSynced {
                    draft.iCloudCleanupPolicy = newSynced
                }
            }
            .onChange(of: syncedRelayURL) { oldSynced, newSynced in
                if draft.relayURL == oldSynced {
                    draft.relayURL = newSynced
                }
            }
            .task(id: inlineFeedback?.id) {
                guard let current = inlineFeedback else { return }
                try? await Task.sleep(for: .seconds(3.0))
                guard !Task.isCancelled else { return }
                if inlineFeedback?.id == current.id {
                    withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                        inlineFeedback = nil
                    }
                }
            }
            .task(id: copiedTarget) {
                guard copiedTarget != nil else { return }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) {
                    copiedTarget = nil
                }
            }
        }
        .presentationSizing(.form)
    }

    private func applyPassphraseIfValid() {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onApplyPassphrase(trimmed)
        passphrase = ""
        feedbackTrigger += 1
        showInlineFeedback("已应用同步口令")
    }

    private func triggerCopied(_ target: CopiedTarget, message: String) {
        feedbackTrigger += 1
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            copiedTarget = target
        }
        showInlineFeedback(message)
    }

    private func showInlineFeedback(_ message: String) {
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            inlineFeedback = InlineFeedback(message: message)
        }
    }

    private func triggerImmediateICloudCleanup() {
        guard !isCleaningICloud, draft.iCloudCleanupPolicy.isEnabled else { return }
        let policy = draft.iCloudCleanupPolicy
        isCleaningICloud = true
        cleanupFeedbackMessage = "正在清理 iCloud 旧记录…"
        Task {
            let report = await onRunICloudCleanupNow(policy)
            isCleaningICloud = false
            feedbackTrigger += 1
            if let error = report?.errorDescription {
                cleanupFeedbackMessage = "清理失败：\(error)"
            } else if let report, report.totalDeletedCount > 0 {
                cleanupFeedbackMessage = "已清理 \(report.totalDeletedCount) 条 iCloud 记录"
            } else {
                cleanupFeedbackMessage = "当前没有需要清理的 iCloud 记录"
            }
        }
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

    private let channels: [SyncChannelKind] = [.lan, .relay, .cloudKit]

    var body: some View {
        HStack(spacing: style == .compactHeader ? 10 : 16) {
            ForEach(channels, id: \.self) { channel in
                channelButton(for: channel)
            }
        }
    }

    private func channelButton(for channel: SyncChannelKind) -> some View {
        let enabled = isEnabled(channel)
        let connected = isConnected(channel)
        let isWaiting = enabled && !connected
        let isPopoverOpen = Binding<Bool>(
            get: { inspectedChannel == channel },
            set: { newValue in
                if !newValue && inspectedChannel == channel {
                    inspectedChannel = nil
                }
            }
        )

        let iconSize: CGFloat = style == .compactHeader ? 15 : 17
        let frameSize: CGFloat = style == .compactHeader ? 26 : 28

        return Button {
            inspectedChannel = (inspectedChannel == channel) ? nil : channel
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: symbolName(for: channel))
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(iconColor(enabled: enabled, connected: connected))
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffectsRemoved(reduceMotion)
                    .frame(width: frameSize, height: frameSize)

                if isWaiting {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5.5, height: 5.5)
                        .overlay(
                            Circle()
                                .strokeBorder(Color(.systemBackground), lineWidth: 1)
                        )
                        .offset(x: -1, y: -1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isEnabled ? (isConnected ? .green : Color.green.opacity(0.8)) : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(statusBadge.text)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusBadge.color)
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
                        detailRow("已连设备", value: "\(runtimeStatus.lanDetails.readyPeerCount) 台")
                        if !runtimeStatus.lanDetails.interfaceNames.isEmpty {
                            detailRow("底层接口", value: runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))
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
                    detailRow("KVS 缓存", value: "\(iCloudDiagnostics.kvsKeyCount) 条")
                    detailRow("自动清理", value: iCloudDiagnostics.cleanupPolicy.summaryText)
                    detailRow("最近清理", value: iCloudDiagnostics.lastCleanupResult)
                    detailRow("最近上传", value: iCloudDiagnostics.lastUploadResult)
                    detailRow("最近拉取", value: iCloudDiagnostics.lastPullResult)
                }
            }
        }
        .padding(14)
        .frame(width: 272, alignment: .leading)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }
}
