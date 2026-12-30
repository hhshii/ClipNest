import ClipNestCore
import SwiftUI

private extension View {
    func fullRowSeparator() -> some View {
        alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}

struct IOSSyncSettingsSheet: View {
    private struct InlineFeedback: Equatable, Identifiable {
        enum Tone: Equatable { case success, warning }
        let id = UUID(), tone: Tone, message: String
    }
    private struct CleanupFeedback: Equatable, Identifiable {
        enum Tone: Equatable { case running, success, warning, info }
        let id = UUID(), tone: Tone, message: String
    }
    private enum CopiedTarget: Equatable { case fingerprint, syncKey, importedKey, passphrase, diagnostics }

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
    @State private var showingHandoff: Bool
    @State private var isApplyingPassphrase = false

    let savedPreferences: IOSSyncPreferences
    let runtimeStatus: SyncRuntimeStatus, iCloudDiagnostics: ICloudDiagnostics, roomFingerprint: String, pairingURI: String
    let onCopyFingerprint: () -> Void, onCopyDiagnostics: () -> Void, onCopyKey: () -> Void
    let onImportKey: (String) -> Bool, onScanPairingURI: (String) -> Bool
    let onApplyPassphrase: (String) async -> String?
    let onOpenAppSettings: () -> Void
    let onRunICloudCleanupNow: (ICloudCleanupPolicy) async -> ICloudCleanupReport?
    let onSave: (IOSSyncPreferences) -> Void

    init(
        showHandoffImmediately: Bool = false,
        initialPreferences: IOSSyncPreferences, runtimeStatus: SyncRuntimeStatus, iCloudDiagnostics: ICloudDiagnostics,
        roomFingerprint: String, pairingURI: String = "",
        onCopyFingerprint: @escaping () -> Void, onCopyDiagnostics: @escaping () -> Void, onCopyKey: @escaping () -> Void,
        onImportKey: @escaping (String) -> Bool, onScanPairingURI: @escaping (String) -> Bool,
        onApplyPassphrase: @escaping (String) async -> String?, onOpenAppSettings: @escaping () -> Void,
        onRunICloudCleanupNow: @escaping (ICloudCleanupPolicy) async -> ICloudCleanupReport? = { _ in nil },
        onSave: @escaping (IOSSyncPreferences) -> Void
    ) {
        _showingHandoff = State(initialValue: showHandoffImmediately)
        _draft = State(initialValue: initialPreferences)
        savedPreferences = initialPreferences
        self.runtimeStatus = runtimeStatus; self.iCloudDiagnostics = iCloudDiagnostics
        self.roomFingerprint = roomFingerprint; self.pairingURI = pairingURI
        self.onCopyFingerprint = onCopyFingerprint; self.onCopyDiagnostics = onCopyDiagnostics; self.onCopyKey = onCopyKey
        self.onImportKey = onImportKey; self.onScanPairingURI = onScanPairingURI; self.onApplyPassphrase = onApplyPassphrase
        self.onOpenAppSettings = onOpenAppSettings; self.onRunICloudCleanupNow = onRunICloudCleanupNow; self.onSave = onSave
    }

    private var fluid: Animation { ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion) }
    private var snappy: Animation { ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion) }
    private var smooth: Animation { ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion) }
    private var isDefaultRelayURL: Bool { draft.relayURL.trimmingCharacters(in: .whitespacesAndNewlines) == AppGroupConfig.defaultRelayURLString }
    private var canApplyPassphrase: Bool { !isApplyingPassphrase && !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func mergedOptions(_ presets: [Int], current: Int) -> [Int] { presets.contains(current) ? presets : (presets + [current]).sorted() }

    private func animatedBinding<Value>(_ binding: Binding<Value>, motion: Animation = ClipMotion.fluid, haptic: Bool = false) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: { newValue in
            withAnimation(ClipMotion.adaptive(motion, reduceMotion: reduceMotion)) { binding.wrappedValue = newValue }
            if haptic { selectionTrigger += 1 }
        })
    }

    private func channelEnabledBinding(for channel: SyncChannelKind) -> Binding<Bool> {
        Binding(
            get: { channel == .lan ? draft.lanEnabled : (channel == .relay ? draft.relayEnabled : draft.cloudKitEnabled) },
            set: { enabled in
                withAnimation(fluid) {
                    switch channel {
                    case .lan: draft.lanEnabled = enabled; if !enabled { expandedChannels.remove(.lan) }
                    case .relay:
                        draft.relayEnabled = enabled
                        if !enabled { expandedChannels.remove(.relay) } else if draft.normalizedRelayURL == nil { expandedChannels.insert(.relay) }
                    case .cloudKit: draft.cloudKitEnabled = enabled; if !enabled { expandedChannels.remove(.cloudKit) }
                    }
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form { connectionStatusSection; autoSyncSection; channelsSection; pairingSection; debugSection }
                .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
                .navigationDestination(isPresented: $showingHandoff) {
                    HandoffSetupView(roomFingerprint: roomFingerprint, preferences: savedPreferences, status: runtimeStatus,
                                     pairingURI: pairingURI, onScan: onScanPairingURI, onOpenSettings: onOpenAppSettings) {
                        var updated = savedPreferences
                        updated.lanEnabled = true
                        draft.lanEnabled = true
                        onSave(updated)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("保存") { feedbackTrigger += 1; onSave(draft); dismiss() }.fontWeight(.semibold) }
                }
                .sensoryFeedback(.success, trigger: feedbackTrigger).sensoryFeedback(.warning, trigger: warningTrigger).sensoryFeedback(.selection, trigger: selectionTrigger)
                .onAppear { if draft.relayEnabled && draft.normalizedRelayURL == nil { expandedChannels.insert(.relay) } }
                .onChange(of: savedPreferences.iCloudCleanupPolicy) { old, new in if draft.iCloudCleanupPolicy == old { withAnimation(smooth) { draft.iCloudCleanupPolicy = new } } }
                .onChange(of: savedPreferences.relayEnabled) { old, new in if draft.relayEnabled == old { withAnimation(smooth) { draft.relayEnabled = new } } }
                .onChange(of: savedPreferences.relayURL) { old, new in if draft.relayURL == old { withAnimation(smooth) { draft.relayURL = new } } }
                .task(id: inlineFeedback?.id) {
                    guard let cur = inlineFeedback else { return }
                    try? await Task.sleep(for: .seconds(3.0))
                    if !Task.isCancelled, inlineFeedback?.id == cur.id { withAnimation(fluid) { inlineFeedback = nil } }
                }
                .task(id: copiedTarget) {
                    guard copiedTarget != nil else { return }
                    try? await Task.sleep(for: .seconds(1.6))
                    if !Task.isCancelled { withAnimation(smooth) { copiedTarget = nil } }
                }
                .task(id: cleanupFeedback?.id) {
                    guard let cur = cleanupFeedback, cur.tone != .running else { return }
                    try? await Task.sleep(for: .seconds(5.0))
                    if !Task.isCancelled, cleanupFeedback?.id == cur.id { withAnimation(fluid) { cleanupFeedback = nil } }
                }
        }
        .presentationSizing(.form)
    }

    private var connectionStatusSection: some View {
        Section("连接状态") {
            HStack(spacing: 12) {
                SyncChannelIconBar(
                    lanEnabled: draft.lanEnabled, lanPreferPeerToPeer: draft.lanPreferPeerToPeer,
                    relayEnabled: draft.relayEnabled, relayURL: draft.relayURL, cloudKitEnabled: draft.cloudKitEnabled,
                    runtimeStatus: runtimeStatus, iCloudDiagnostics: iCloudDiagnostics, style: .expandedRow
                )
                Spacer(minLength: 4); Text("轻点图标查看详情").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4).fullRowSeparator()

            Button { onCopyFingerprint(); triggerCopied(.fingerprint, message: "已复制房间指纹 \(roomFingerprint)") } label: {
                let isCopied = copiedTarget == .fingerprint
                LabeledContent("房间指纹") {
                    HStack(spacing: 6) {
                        Text(roomFingerprint).font(.callout.monospaced()).foregroundStyle(isCopied ? Color.green : .secondary)
                            .contentTransition(.opacity).clipAnim(ClipMotion.gentle, reduceMotion, value: roomFingerprint)
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc").font(.caption.weight(.semibold))
                            .foregroundStyle(isCopied ? Color.green : Color.accentColor).clipSymbolReplace(reduceMotion)
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86)).foregroundStyle(.primary)
            .clipAnim(ClipMotion.micro, reduceMotion, value: copiedTarget == .fingerprint)
        }
    }

    private var autoSyncSection: some View {
        Section {
            Button { showingHandoff = true } label: {
                HStack {
                    Label("快捷接力", systemImage: "arrow.left.arrow.right.circle.fill")
                    Spacer()
                    Text("免打开剪存").font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("剪存在前台时自动读取剪贴板", isOn: $draft.autoCapture)
            Toggle("收到远程内容自动写入剪贴板", isOn: $draft.autoWriteRemoteToPasteboard)
            Button { selectionTrigger += 1; onOpenAppSettings() } label: {
                Label("管理粘贴权限", systemImage: "hand.raised").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86))
        } header: { Text("自动同步行为") } footer: {
            Text("自动读取在剪存位于前台时生效。需要在其他 App 中收发时，使用「快捷接力」。")
        }
    }

    private var channelsSection: some View {
        Section {
            expandableChannelHeader(channel: .lan, title: "局域网", icon: draft.lanPreferPeerToPeer ? "dot.radiowaves.left.and.right" : "wifi",
                                    subtitle: draft.lanPreferPeerToPeer ? "仅近距离 AWDL P2P" : "Wi-Fi + P2P 自动")
            if draft.lanEnabled && expandedChannels.contains(.lan) {
                Toggle(isOn: animatedBinding($draft.lanPreferPeerToPeer, motion: ClipMotion.snappy)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("P2P 优先（不尝试 Wi-Fi）")
                        Text("开启后仅使用近距离 AWDL 点对点直连，跳过 Wi-Fi / 局域网").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.leading, 8).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
            }
            expandableChannelHeader(channel: .relay, title: "云中继", icon: draft.relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle",
                                    subtitle: SyncChannelPresentation.relayHost(from: draft.relayURL) ?? "地址无效，请轻点修改")
            if draft.relayEnabled && expandedChannels.contains(.relay) { relayExpansionView }
            expandableChannelHeader(channel: .cloudKit, title: "iCloud", icon: draft.cloudKitEnabled ? "icloud.fill" : "icloud",
                                    subtitle: "自动清理：\(draft.iCloudCleanupPolicy.summaryText)")
            if draft.cloudKitEnabled && expandedChannels.contains(.cloudKit) { iCloudExpansionRows }
        } header: { Text("同步方式") } footer: {
            Text("开启后轻点对应同步方式可展开详细配置。所有文字、图片与视频均在本机完成 AES-256-GCM 端到端加密后再同步。")
        }
    }

    private var relayExpansionView: some View {
        let isRelayInvalid = draft.normalizedRelayURL == nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(AppGroupConfig.relayURLPlaceholder, text: $draft.relayURL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).textContentType(.URL).font(.callout)
                if AppGroupConfig.hasDefaultRelayURL && !isDefaultRelayURL {
                    Button { withAnimation(snappy) { draft.relayURL = AppGroupConfig.defaultRelayURLString }; selectionTrigger += 1 } label: {
                        Text("默认").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(Color.accentColor.opacity(0.12), in: Capsule())
                    }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.93)).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.8))
                }
            }.clipAnim(ClipMotion.micro, reduceMotion, value: isDefaultRelayURL)

            Group {
                if isRelayInvalid {
                    Label("请输入有效的 wss:// 或 https:// 地址。明文 ws:// 和 http:// 仅限本机回环地址。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text("跨网络实时转发密文，所有内容均在本机 AES-256-GCM 加密后再发出；此地址会自动通过 iCloud 同步至你的其他 Apple 设备。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.98, anchor: .leading))
                .clipAnim(ClipMotion.gentle, reduceMotion, value: isRelayInvalid)
        }.padding(.leading, 8).padding(.vertical, 2).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
    }

    @ViewBuilder
    private var iCloudExpansionRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("自动清理").font(.subheadline).foregroundStyle(.secondary)
            Picker("清理方式", selection: animatedBinding($draft.iCloudCleanupPolicy.mode, motion: ClipMotion.fluid, haptic: true)) {
                ForEach(ICloudCleanupMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }.pickerStyle(.segmented)
            Text("仅移除云端旧同步记录以节省个人 iCloud 空间，不会删除本机历史；此配置会自动通过 iCloud 同步至你的其他 Apple 设备。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.leading, 8).padding(.vertical, 2).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))

        if draft.iCloudCleanupPolicy.mode == .byCount {
            Picker("保留最新", selection: animatedBinding($draft.iCloudCleanupPolicy.maxCount, motion: ClipMotion.snappy)) {
                ForEach(mergedOptions(ICloudCleanupPolicy.presetCounts, current: draft.iCloudCleanupPolicy.maxCount), id: \.self) { Text("\($0) 条").tag($0) }
            }.padding(.leading, 8).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
        } else if draft.iCloudCleanupPolicy.mode == .byDays {
            Picker("保留最近", selection: animatedBinding($draft.iCloudCleanupPolicy.maxDays, motion: ClipMotion.snappy)) {
                ForEach(mergedOptions(ICloudCleanupPolicy.presetDays, current: draft.iCloudCleanupPolicy.maxDays), id: \.self) { Text("\($0) 天").tag($0) }
            }.padding(.leading, 8).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
        }

        if draft.iCloudCleanupPolicy.isEnabled {
            let tint: Color = isCleaningICloud ? .secondary : (cleanupFeedback?.tone == .success ? .green : (cleanupFeedback?.tone == .warning ? .orange : .accentColor))
            let sym = isCleaningICloud ? "trash.slash" : (cleanupFeedback?.tone == .success ? "checkmark.circle.fill" : (cleanupFeedback?.tone == .warning ? "exclamationmark.triangle.fill" : "trash.slash"))
            VStack(alignment: .leading, spacing: 6) {
                Button(action: triggerImmediateICloudCleanup) {
                    HStack(spacing: 8) {
                        Label { Text(isCleaningICloud ? "正在清理 iCloud 旧记录…" : "立即清理 iCloud 旧记录").contentTransition(.interpolate) } icon: {
                            Image(systemName: sym).foregroundStyle(tint).clipSymbolReplace(reduceMotion)
                        }
                        Spacer()
                        if isCleaningICloud { ProgressView().controlSize(.small).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.72)) }
                    }.contentShape(Rectangle())
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86)).disabled(isCleaningICloud)

                if let cf = cleanupFeedback {
                    let color: Color = cf.tone == .success ? .green : (cf.tone == .warning ? .orange : .secondary)
                    let icon: String = switch cf.tone { case .running: "clock.arrow.circlepath"; case .success: "checkmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .info: "info.circle.fill" }
                    HStack(spacing: 5) { Image(systemName: icon).font(.caption2.weight(.semibold)); Text(cf.message).font(.caption) }
                        .foregroundStyle(color).id(cf.id).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                }
            }
            .padding(.leading, 8).clipAnim(ClipMotion.snappy, reduceMotion, value: isCleaningICloud)
            .clipAnim(ClipMotion.fluid, reduceMotion, value: cleanupFeedback?.id).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
        }
    }

    private var pairingSection: some View {
        Section {
            HStack(spacing: 12) {
                SecureField("输入与其他设备相同的口令", text: $passphrase).submitLabel(.done).onSubmit(applyPassphraseIfValid)
                let isApplied = copiedTarget == .passphrase
                Button(action: applyPassphraseIfValid) {
                    HStack(spacing: 4) {
                        if isApplied { Image(systemName: "checkmark").font(.caption.weight(.bold)).clipSymbolReplace(reduceMotion).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.65)) }
                        Text(isApplyingPassphrase ? "派生中…" : (isApplied ? "已应用" : "应用")).font(.subheadline.weight(.semibold)).contentTransition(.interpolate)
                    }
                    .foregroundStyle(isApplied || canApplyPassphrase ? Color.white : Color.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(isApplied ? Color.green : (canApplyPassphrase ? Color.accentColor : Color(.tertiarySystemFill)), in: Capsule())
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.93)).disabled(!canApplyPassphrase && !isApplied)
                .clipAnim(ClipMotion.micro, reduceMotion, value: canApplyPassphrase).clipAnim(ClipMotion.snappy, reduceMotion, value: isApplied)
            }.fullRowSeparator()

            Button { showingQRPairing = true } label: {
                Label { Text("二维码配对（展示 / 扫码）").foregroundStyle(.primary) } icon: { Image(systemName: "qrcode.viewfinder").foregroundStyle(Color.accentColor) }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86)).fullRowSeparator()
            .sheet(isPresented: $showingQRPairing) {
                QRPairingSheet(pairingURI: pairingURI, roomFingerprint: roomFingerprint) { uri in
                    guard onScanPairingURI(uri) else { return false }
                    triggerCopied(.importedKey, message: "扫码配对成功"); return true
                }
            }

            copyActionRow(target: .syncKey, title: "复制同步密钥", copiedTitle: "已复制同步密钥", symbol: "key") {
                onCopyKey(); triggerCopied(.syncKey, message: "已复制同步密钥到剪贴板")
            }.fullRowSeparator()

            HStack(spacing: 12) {
                let isImported = copiedTarget == .importedKey
                Label { Text(isImported ? "已导入密钥" : "从剪贴板导入密钥").foregroundStyle(isImported ? Color.green : .primary).contentTransition(.interpolate) } icon: {
                    Image(systemName: isImported ? "checkmark" : "square.and.arrow.down").foregroundStyle(isImported ? Color.green : Color.accentColor).clipSymbolReplace(reduceMotion)
                }.clipAnim(ClipMotion.micro, reduceMotion, value: isImported)
                Spacer()
                PasteButton(payloadType: String.self) { strings in
                    guard let first = strings.first else { return }
                    if onImportKey(first) { triggerCopied(.importedKey, message: "已导入剪贴板中的密钥") }
                    else { warningTrigger += 1; showInlineFeedback("剪贴板内容不是有效的同步密钥", tone: .warning) }
                }.labelStyle(.titleAndIcon).buttonBorderShape(.capsule).controlSize(.small)
            }.fullRowSeparator()
        } header: { Text("多设备端到端加密配对") } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let fb = inlineFeedback {
                    let tint: Color = fb.tone == .warning ? .orange : .green
                    Label(fb.message, systemImage: fb.tone == .warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.footnote.weight(.medium)).foregroundStyle(tint).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.24), lineWidth: 0.75) }
                        .id(fb.id).transition(ClipTransition.banner(reduceMotion: reduceMotion, edge: .top))
                }
                Text("若 Mac 与 iPhone / iPad 的「房间指纹」不一致，在两端输入相同口令，或一端复制密钥、另一端点击粘贴导入即可立即互通。")
            }.clipAnim(ClipMotion.fluid, reduceMotion, value: inlineFeedback?.id)
        }
    }

    private var debugSection: some View {
        Section {
            DisclosureGroup("Debug 调试信息", isExpanded: animatedBinding($showDebugSection, motion: ClipMotion.fluid, haptic: true)) {
                debugRow("连接状态", "局域网 \(runtimeStatus.lanConnected ? "✓ (\(runtimeStatus.lanDetails.shortLabel))" : "✗") · 云中继 \(runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                if runtimeStatus.lanConnected {
                    let ifaces = runtimeStatus.lanDetails.interfaceNames.isEmpty ? "" : " · \(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))"
                    debugRow("局域网链路", "\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(ifaces)）", numeric: true)
                        .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                }
                debugRow("iCloud 账户", iCloudDiagnostics.accountStatus)
                debugRow("iCloud 缓存", "\(iCloudDiagnostics.kvsKeyCount) 条", numeric: true, font: .callout)
                debugRow("自动清理", draft.iCloudCleanupPolicy.summaryText)
                debugRow("最近清理", iCloudDiagnostics.lastCleanupResult)
                debugRow("最近上传", iCloudDiagnostics.lastUploadResult)
                debugRow("最近拉取", iCloudDiagnostics.lastPullResult)
                copyActionRow(target: .diagnostics, title: "复制调试信息", copiedTitle: "已复制调试信息", symbol: "doc.on.doc") {
                    onCopyDiagnostics(); triggerCopied(.diagnostics, message: "已复制调试信息")
                }
            }
            .clipAnim(ClipMotion.fluid, reduceMotion, value: runtimeStatus)
            .clipAnim(ClipMotion.gentle, reduceMotion, value: iCloudDiagnostics)
            .clipAnim(ClipMotion.gentle, reduceMotion, value: draft.iCloudCleanupPolicy)
        }
    }

    private func expandableChannelHeader(channel: SyncChannelKind, title: String, icon: String, subtitle: String) -> some View {
        let isOn = channelEnabledBinding(for: channel), enabled = isOn.wrappedValue
        let isExpanded = expandedChannels.contains(channel), isInvalidRelay = channel == .relay && draft.normalizedRelayURL == nil
        return HStack(spacing: 10) {
            Button {
                guard enabled else { return }
                withAnimation(fluid) { if isExpanded { expandedChannels.remove(channel) } else { expandedChannels.insert(channel) } }
                selectionTrigger += 1
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.subheadline.weight(.medium)).foregroundStyle(enabled ? Color.accentColor : .secondary).clipSymbolReplace(reduceMotion).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).foregroundStyle(.primary)
                        if enabled {
                            Text(subtitle).font(.caption).foregroundStyle(isInvalidRelay ? Color.orange : .secondary)
                                .contentTransition(.interpolate).lineLimit(1).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                    Spacer(minLength: 4)
                    if enabled {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0)).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.65))
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: enabled ? 0.985 : 1.0, pressedOpacity: enabled ? 0.86 : 1.0))
            .clipAnim(ClipMotion.micro, reduceMotion, value: isExpanded).clipAnim(ClipMotion.fluid, reduceMotion, value: enabled)
            .clipAnim(ClipMotion.gentle, reduceMotion, value: subtitle).clipAnim(ClipMotion.gentle, reduceMotion, value: isInvalidRelay)
            .accessibilityHint(enabled ? "轻点展开或收起配置" : "")
            Toggle(title, isOn: isOn).labelsHidden()
        }
    }

    private func copyActionRow(target: CopiedTarget, title: String, copiedTitle: String, symbol: String, action: @escaping () -> Void) -> some View {
        let isCopied = copiedTarget == target
        return Button(action: action) {
            Label { Text(isCopied ? copiedTitle : title).foregroundStyle(isCopied ? Color.green : .primary).contentTransition(.interpolate) } icon: {
                Image(systemName: isCopied ? "checkmark" : symbol).foregroundStyle(isCopied ? Color.green : Color.accentColor).clipSymbolReplace(reduceMotion)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985, pressedOpacity: 0.86)).clipAnim(ClipMotion.micro, reduceMotion, value: isCopied)
    }

    private func debugRow(_ title: String, _ value: String, numeric: Bool = false, font: Font = .caption) -> some View {
        LabeledContent(title) {
            Text(value).font(numeric ? font.monospacedDigit() : font).foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing).contentTransition(numeric ? .numericText() : .interpolate)
        }
    }

    private func applyPassphraseIfValid() {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            warningTrigger += 1; showInlineFeedback("同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符", tone: .warning); return
        }
        guard !isApplyingPassphrase else { return }
        isApplyingPassphrase = true
        Task {
            let failure = await onApplyPassphrase(trimmed); isApplyingPassphrase = false
            if let failure { warningTrigger += 1; showInlineFeedback(failure, tone: .warning); return }
            withAnimation(snappy) { passphrase = "" }; triggerCopied(.passphrase, message: "已应用同步口令")
        }
    }

    private func triggerCopied(_ target: CopiedTarget, message: String) {
        feedbackTrigger += 1; withAnimation(snappy) { copiedTarget = target }; showInlineFeedback(message)
    }
    private func showInlineFeedback(_ message: String, tone: InlineFeedback.Tone = .success) {
        withAnimation(fluid) { inlineFeedback = InlineFeedback(tone: tone, message: message) }
    }

    private func triggerImmediateICloudCleanup() {
        guard !isCleaningICloud, draft.iCloudCleanupPolicy.isEnabled else { return }
        let policy = draft.iCloudCleanupPolicy; selectionTrigger += 1
        withAnimation(snappy) { isCleaningICloud = true; cleanupFeedback = CleanupFeedback(tone: .running, message: "正在清理 iCloud 旧记录…") }
        Task {
            let report = await onRunICloudCleanupNow(policy)
            let result: CleanupFeedback = if let error = report?.errorDescription { CleanupFeedback(tone: .warning, message: "清理失败：\(error)") }
                else if let report, report.totalDeletedCount > 0 { CleanupFeedback(tone: .success, message: "已清理 \(report.totalDeletedCount) 条 iCloud 记录") }
                else { CleanupFeedback(tone: .info, message: "当前没有需要清理的 iCloud 记录") }
            withAnimation(fluid) { isCleaningICloud = false; cleanupFeedback = result }; feedbackTrigger += 1
        }
    }
}

// MARK: - Channel Status Bar & Detail Popover

private enum SyncChannelPresentation {
    static func isConnected(_ channel: SyncChannelKind, status: SyncRuntimeStatus) -> Bool {
        switch channel { case .lan: status.lanConnected; case .relay: status.relayConnected; case .cloudKit: status.cloudKitAvailable }
    }
    static func symbol(for channel: SyncChannelKind, enabled: Bool, lanP2P: Bool, status: SyncRuntimeStatus) -> String {
        switch channel {
        case .lan: enabled && (lanP2P || (status.lanConnected && status.lanDetails.isPurePeerToPeer)) ? "dot.radiowaves.left.and.right" : "wifi"
        case .relay: enabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
        case .cloudKit: enabled ? "icloud.fill" : "icloud"
        }
    }
    static func relayHost(from raw: String) -> String? {
        guard let url = RelayEndpoint.baseURL(from: raw.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host else { return nil }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

private struct SyncWaitingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            if !reduceMotion {
                PhaseAnimator([false, true]) { p in Circle().fill(Color.orange.opacity(p ? 0 : 0.45)).frame(width: 5.5, height: 5.5).scaleEffect(p ? 2.1 : 1.0) }
                    animation: { $0 ? .easeOut(duration: 1.45) : .easeInOut(duration: 0.75) }
            }
            Circle().fill(Color.orange).frame(width: 5.5, height: 5.5).overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1))
        }.accessibilityHidden(true)
    }
}

struct SyncChannelIconBar: View {
    enum Style { case compactHeader, expandedRow }
    private struct VisualKey: Equatable { let enabled: Bool, connected: Bool, symbol: String }

    let lanEnabled: Bool; var lanPreferPeerToPeer: Bool = false
    let relayEnabled: Bool, relayURL: String, cloudKitEnabled: Bool
    let runtimeStatus: SyncRuntimeStatus, iCloudDiagnostics: ICloudDiagnostics
    var style: Style = .compactHeader

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inspectedChannel: SyncChannelKind?
    @State private var tapHapticTick = 0

    var body: some View {
        HStack(spacing: 0) { ForEach([SyncChannelKind.lan, .relay, .cloudKit], id: \.self, content: channelButton) }
            .padding(.horizontal, style == .compactHeader ? -4 : -7).sensoryFeedback(.selection, trigger: tapHapticTick)
    }

    private func channelButton(for channel: SyncChannelKind) -> some View {
        let enabled = channel == .lan ? lanEnabled : (channel == .relay ? relayEnabled : cloudKitEnabled)
        let connected = SyncChannelPresentation.isConnected(channel, status: runtimeStatus)
        let isWaiting = enabled && !connected, isInspected = inspectedChannel == channel
        let symbol = SyncChannelPresentation.symbol(for: channel, enabled: enabled, lanP2P: lanPreferPeerToPeer, status: runtimeStatus)
        let iconSize: CGFloat = style == .compactHeader ? 15 : 17, frameSize: CGFloat = style == .compactHeader ? 28 : 32
        let gutter: CGFloat = style == .compactHeader ? 4 : 7, touchInset = (ClipMetrics.minTouchTarget - frameSize) / 2
        let micro = ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)

        return Button { withAnimation(micro) { inspectedChannel = isInspected ? nil : channel }; tapHapticTick += 1 } label: {
            ZStack(alignment: .bottomTrailing) {
                Circle().fill((enabled ? Color.green : Color.secondary).opacity(isInspected ? 0.14 : 0))
                    .frame(width: frameSize, height: frameSize).scaleEffect(isInspected || reduceMotion ? 1.0 : 0.72)
                Image(systemName: symbol).font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(enabled ? (connected ? .green : Color.green.opacity(0.75)) : Color.secondary.opacity(0.42))
                    .clipSymbolReplace(reduceMotion).frame(width: frameSize, height: frameSize)
                if isWaiting { SyncWaitingDot().offset(x: -2, y: -2).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.35)) }
            }.padding(.vertical, touchInset).padding(.horizontal, gutter).contentShape(Rectangle())
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88)).padding(.vertical, -touchInset)
        .clipAnim(ClipMotion.snappy, reduceMotion, value: VisualKey(enabled: enabled, connected: connected, symbol: symbol))
        .clipAnim(ClipMotion.micro, reduceMotion, value: isWaiting).clipAnim(ClipMotion.micro, reduceMotion, value: isInspected)
        .accessibilityLabel(accessibilityTitle(for: channel, enabled: enabled, connected: connected)).accessibilityHint("轻点查看通道详情")
        .popover(isPresented: Binding(get: { isInspected }, set: { if !$0 && isInspected { withAnimation(micro) { inspectedChannel = nil } } }), arrowEdge: .top) {
            SyncChannelDetailPopover(channel: channel, isEnabled: enabled, lanPreferPeerToPeer: lanPreferPeerToPeer,
                                     relayURL: relayURL, runtimeStatus: runtimeStatus, iCloudDiagnostics: iCloudDiagnostics)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func accessibilityTitle(for channel: SyncChannelKind, enabled: Bool, connected: Bool) -> String {
        switch channel {
        case .lan:
            guard enabled else { return "局域网，已关闭" }
            return connected ? "局域网，已连接，\(runtimeStatus.lanDetails.detailLabel)" : (lanPreferPeerToPeer ? "局域网，P2P 优先已开启，等待设备" : "局域网，已开启，等待设备")
        case .relay: return enabled ? (connected ? "云中继，已连接" : "云中继，已开启，连接中") : "云中继，已关闭"
        case .cloudKit: return enabled ? (connected ? "iCloud，已就绪" : "iCloud，已开启，检测中") : "iCloud，已关闭"
        }
    }
}

private struct SyncChannelDetailPopover: View {
    let channel: SyncChannelKind, isEnabled: Bool, lanPreferPeerToPeer: Bool, relayURL: String
    let runtimeStatus: SyncRuntimeStatus, iCloudDiagnostics: ICloudDiagnostics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { switch channel { case .lan: "局域网直连"; case .relay: "加密云中继"; case .cloudKit: "iCloud 同步" } }
    private var isConnected: Bool { SyncChannelPresentation.isConnected(channel, status: runtimeStatus) }
    private var statusBadge: (text: String, color: Color) {
        guard isEnabled else { return ("已关闭", .secondary) }
        switch channel {
        case .lan: return runtimeStatus.lanConnected ? (runtimeStatus.lanDetails.shortLabel, .green) : (lanPreferPeerToPeer ? "等待 P2P" : "等待设备", .orange)
        case .relay: return RelayEndpoint.baseURL(from: relayURL) == nil ? ("地址无效", .orange) : (runtimeStatus.relayConnected ? ("已连接", .green) : ("连接中", .orange))
        case .cloudKit: return runtimeStatus.cloudKitAvailable ? ("已就绪", .green) : ("检测中", .orange)
        }
    }

    var body: some View {
        let iconTint: Color = isEnabled ? (isConnected ? .green : Color.green.opacity(0.8)) : .secondary
        let symbol = SyncChannelPresentation.symbol(for: channel, enabled: isEnabled, lanP2P: lanPreferPeerToPeer, status: runtimeStatus)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(iconTint)
                    .clipSymbolReplace(reduceMotion).frame(width: 34, height: 34).background(iconTint.opacity(isEnabled ? 0.13 : 0.09), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold))
                    HStack(spacing: 4) {
                        LiveStatusDot(isOnline: isEnabled && isConnected, size: 6, offlineColor: isEnabled ? statusBadge.color : .secondary.opacity(0.55))
                        Text(statusBadge.text).font(.caption.weight(.medium)).foregroundStyle(statusBadge.color).contentTransition(.interpolate)
                    }
                }
                Spacer(minLength: 4)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                detailRow("开关状态", isEnabled ? "已开启" : "已关闭")
                switch channel {
                case .lan:
                    detailRow("连接策略", lanPreferPeerToPeer ? "P2P 优先（不尝试 Wi-Fi）" : "Wi-Fi / P2P 自动")
                    detailRow("连接链路", isEnabled ? (runtimeStatus.lanConnected ? runtimeStatus.lanDetails.detailLabel : (lanPreferPeerToPeer ? "等待近距离 AWDL 设备" : "等待同房间设备（Wi-Fi / P2P）")) : "未启用")
                    if isEnabled && runtimeStatus.lanConnected {
                        detailRow("已连设备", "\(runtimeStatus.lanDetails.readyPeerCount) 台", numeric: true).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        if !runtimeStatus.lanDetails.interfaceNames.isEmpty {
                            detailRow("底层接口", runtimeStatus.lanDetails.interfaceNames.joined(separator: ", ")).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                    detailRow("传输加密", "TLS 1.2 PSK · AES-256-GCM")
                    Text(lanPreferPeerToPeer ? "已开启 P2P 优先，仅通过近距离 AWDL 点对点直连，不会尝试公司/路由器 Wi-Fi。" : "同 Wi-Fi 局域网或近距离 AWDL 点对点直连，不经过公网服务器。")
                        .font(.caption2).foregroundStyle(.secondary).contentTransition(.interpolate).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                case .relay:
                    let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    detailRow("连接状态", statusBadge.text)
                    detailRow("中继地址", SyncChannelPresentation.relayHost(from: trimmed) ?? (trimmed.isEmpty ? "未配置" : trimmed))
                    detailRow("传输加密", "WSS / HTTPS · AES-256-GCM")
                    Text("跨网络实时转发密文，关闭后剪贴板不会经由公网中继发出。").font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                case .cloudKit:
                    detailRow("账户状态", iCloudDiagnostics.accountStatus)
                    detailRow("KVS 缓存", "\(iCloudDiagnostics.kvsKeyCount) 条", numeric: true)
                    detailRow("自动清理", iCloudDiagnostics.cleanupPolicy.summaryText)
                    detailRow("最近清理", iCloudDiagnostics.lastCleanupResult)
                    detailRow("最近上传", iCloudDiagnostics.lastUploadResult)
                    detailRow("最近拉取", iCloudDiagnostics.lastPullResult)
                }
            }
        }
        .padding(14).frame(width: 272, alignment: .leading)
        .clipAnim(ClipMotion.fluid, reduceMotion, value: isEnabled).clipAnim(ClipMotion.fluid, reduceMotion, value: isConnected)
        .clipAnim(ClipMotion.fluid, reduceMotion, value: lanPreferPeerToPeer).clipAnim(ClipMotion.fluid, reduceMotion, value: runtimeStatus)
        .clipAnim(ClipMotion.gentle, reduceMotion, value: iCloudDiagnostics).clipAnim(ClipMotion.gentle, reduceMotion, value: relayURL)
    }

    private func detailRow(_ label: String, _ value: String, numeric: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary); Spacer(minLength: 8)
            Text(value).font(numeric ? .caption.weight(.medium).monospacedDigit() : .caption.weight(.medium))
                .foregroundStyle(.primary).multilineTextAlignment(.trailing).contentTransition(numeric ? .numericText() : .interpolate)
        }
    }
}
