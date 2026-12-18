import ClipNestCore
import SwiftUI

/// Native iPadOS / wide-window sidebar for category filtering, device filtering, and live sync status.
struct IPadSidebarView: View {
    @Binding var selectedCategory: ClipFilterCategory
    let countProvider: (ClipFilterCategory) -> Int
    @Binding var selectedDeviceFilter: IOSDeviceFilter
    let knownDevices: [ClipDeviceSummary]
    let localDeviceID: String
    let localDeviceName: String
    let totalItemCount: Int
    let localItemCount: Int
    let syncPreferences: IOSSyncPreferences
    let runtimeStatus: SyncRuntimeStatus
    let iCloudDiagnostics: ICloudDiagnostics
    let isAnyChannelConnected: Bool
    let liveStatusTitle: String
    let roomFingerprint: String
    let keyMismatchWarning: Bool
    let onCopyFingerprint: () -> Void
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedFingerprint = false

    private var remoteDevices: [ClipDeviceSummary] {
        knownDevices.filter { $0.deviceID != localDeviceID }
    }

    var body: some View {
        List(selection: Binding<ClipFilterCategory?>(
            get: { selectedCategory },
            set: { newValue in
                if let newValue {
                    withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                        selectedCategory = newValue
                    }
                }
            }
        )) {
            if keyMismatchWarning {
                Section {
                    Button(action: onOpenSettings) {
                        Label {
                            Text("设备密钥不一致，点此统一口令")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.orange)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                        }
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.97))
                    .frame(minHeight: ClipMetrics.minTouchTarget)
                }
                .transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
            }

            Section("分类") {
                ForEach(ClipFilterCategory.allCases) { category in
                    let count = countProvider(category)
                    let isSelected = selectedCategory == category
                    HStack(spacing: 10) {
                        Label(category.rawValue, systemImage: category.systemImage)
                        Spacer(minLength: 8)
                        Text("\(count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.92)) : AnyShapeStyle(.secondary))
                            .contentTransition(.numericText())
                            .animation(
                                ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
                                value: count
                            )
                            .animation(
                                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                                value: isSelected
                            )
                    }
                    .tag(category)
                    .accessibilityLabel("\(category.rawValue)，\(count) 条")
                }
            }

            Section("设备") {
                deviceFilterRow(
                    filter: .all,
                    title: "全部设备",
                    systemImage: "square.stack.3d.up",
                    count: totalItemCount,
                    isRemote: false
                )

                deviceFilterRow(
                    filter: .local,
                    title: "本机",
                    systemImage: ClipFormatting.deviceSymbol(for: localDeviceName),
                    count: localItemCount,
                    isRemote: false
                )

                ForEach(remoteDevices) { device in
                    let label = device.deviceName.isEmpty ? "其他设备" : device.deviceName
                    deviceFilterRow(
                        filter: .device(id: device.deviceID, name: label),
                        title: label,
                        systemImage: ClipFormatting.deviceSymbol(for: label),
                        count: device.itemCount,
                        isRemote: true
                    )
                }
            }

            Section("同步通道") {
                VStack(alignment: .leading, spacing: 6) {
                    SyncChannelIconBar(
                        lanEnabled: syncPreferences.lanEnabled,
                        lanPreferPeerToPeer: syncPreferences.lanPreferPeerToPeer,
                        relayEnabled: syncPreferences.relayEnabled,
                        relayURL: syncPreferences.relayURL,
                        cloudKitEnabled: syncPreferences.cloudKitEnabled,
                        runtimeStatus: runtimeStatus,
                        iCloudDiagnostics: iCloudDiagnostics,
                        style: .expandedRow
                    )

                    HStack(spacing: 6) {
                        LiveStatusDot(isOnline: isAnyChannelConnected, size: 6)
                        Text(liveStatusTitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .contentTransition(.opacity)
                        Text("· 轻点图标查看详情")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .animation(
                        ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                        value: liveStatusTitle
                    )
                    .animation(
                        ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                        value: isAnyChannelConnected
                    )
                }
                .padding(.vertical, 2)
                .animation(
                    ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                    value: runtimeStatus
                )

                Button {
                    onCopyFingerprint()
                    withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) {
                        copiedFingerprint = true
                    }
                } label: {
                    LabeledContent("房间指纹") {
                        HStack(spacing: 6) {
                            Text(roomFingerprint)
                                .font(.footnote.monospaced())
                                .foregroundStyle(copiedFingerprint ? Color.green : .secondary)
                                .contentTransition(.opacity)
                            Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(copiedFingerprint ? Color.green : Color.accentColor)
                                .contentTransition(.symbolEffect(.replace.downUp))
                                .symbolEffectsRemoved(reduceMotion)
                        }
                        .animation(
                            ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                            value: copiedFingerprint
                        )
                        .animation(
                            ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                            value: roomFingerprint
                        )
                    }
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.97))
                .foregroundStyle(.primary)
                .frame(minHeight: ClipMetrics.minTouchTarget)
                .accessibilityLabel("房间指纹 \(roomFingerprint)")
                .accessibilityHint("轻点复制房间指纹")
            }

            Section {
                Button(action: onOpenSettings) {
                    Label("设置", systemImage: "gearshape")
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.97))
                .keyboardShortcut(",", modifiers: .command)
                .frame(minHeight: ClipMetrics.minTouchTarget)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("剪存")
        .animation(
            ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
            value: keyMismatchWarning
        )
        .animation(
            ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
            value: selectedCategory
        )
        .animation(
            ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
            value: selectedDeviceFilter
        )
        .task(id: copiedFingerprint) {
            guard copiedFingerprint else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)) {
                copiedFingerprint = false
            }
        }
    }

    private func deviceFilterRow(
        filter: IOSDeviceFilter,
        title: String,
        systemImage: String,
        count: Int,
        isRemote: Bool
    ) -> some View {
        let isSelected = selectedDeviceFilter == filter

        return Button {
            withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
                selectedDeviceFilter = (isSelected && filter != .all) ? .all : filter
            }
        } label: {
            HStack(spacing: 10) {
                Label {
                    Text(title)
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: systemImage)
                        .foregroundStyle(isSelected || isRemote ? Color.accentColor : .secondary)
                }
                Spacer(minLength: 8)
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .contentTransition(.numericText())
                    .animation(
                        ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
                        value: count
                    )
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            isSelected
                ? RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                : nil
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("\(title)，\(count) 条")
    }
}
