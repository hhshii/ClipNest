import ClipNestCore
import SwiftUI

/// Equal-width 5-category capsule filter bar tailored for the iOS Widget Bento layout.
/// All 5 categories sit cleanly across one full row with a gliding high-contrast active capsule
/// floating over a steady recessed capsule track for zero background flicker.
struct CategoryFilterBar: View {
    let selectedCategory: ClipFilterCategory
    let countProvider: (ClipFilterCategory) -> Int
    let onSelect: (ClipFilterCategory) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var selectionNamespace

    private var glideAnimation: Animation {
        ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ClipFilterCategory.allCases) { category in
                let isSelected = selectedCategory == category
                let count = countProvider(category)

                Button {
                    withAnimation(glideAnimation) {
                        onSelect(category)
                    }
                } label: {
                    Text(category.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? Color(.systemBackground) : .secondary)
                        .scaleEffect(isSelected && !reduceMotion ? 1.02 : 1.0)
                        .animation(
                            ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                            value: isSelected
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background {
                            ZStack {
                                // Steady resting pill track prevents flicker as the active capsule glides away.
                                Capsule()
                                    .fill(Color(.secondarySystemGroupedBackground))
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(
                                                Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06),
                                                lineWidth: 0.5
                                            )
                                    }

                                if isSelected {
                                    activeCapsule
                                        .transition(reduceMotion ? .opacity : .identity)
                                }
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94, pressedOpacity: 0.92))
                .hoverEffect(.highlight)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityLabel(count > 0 ? "\(category.rawValue)，\(count) 条" : category.rawValue)
            }
        }
        .padding(.horizontal, 16)
        .animation(glideAnimation, value: selectedCategory)
    }

    @ViewBuilder
    private var activeCapsule: some View {
        let base = Capsule()
            .fill(Color.primary)
            .shadow(
                color: colorScheme == .dark ? .white.opacity(0.10) : .black.opacity(0.14),
                radius: 6,
                x: 0,
                y: 2
            )

        if reduceMotion {
            base
        } else {
            base
                .matchedGeometryEffect(id: "activeCategoryPill", in: selectionNamespace)
        }
    }
}

/// Horizontal scrollable device origin filter strip displayed below `CategoryFilterBar`
/// whenever multiple devices exist in history (or a device filter is active).
struct DeviceFilterStrip: View {
    let selectedFilter: IOSDeviceFilter
    let localDeviceName: String
    let totalCount: Int
    let localCount: Int
    let remoteDevices: [ClipDeviceSummary]
    let onSelect: (IOSDeviceFilter) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glideAnimation: Animation {
        ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                deviceChip(
                    filter: .all,
                    title: "全部设备",
                    systemImage: "square.stack.3d.up",
                    count: totalCount,
                    isRemote: false
                )

                deviceChip(
                    filter: .local,
                    title: "本机",
                    systemImage: ClipFormatting.deviceSymbol(for: localDeviceName),
                    count: localCount,
                    isRemote: false
                )

                ForEach(remoteDevices) { device in
                    let label = device.deviceName.isEmpty ? "其他设备" : device.deviceName
                    deviceChip(
                        filter: .device(id: device.deviceID, name: label),
                        title: label,
                        systemImage: ClipFormatting.deviceSymbol(for: label),
                        count: device.itemCount,
                        isRemote: true
                    )
                }
            }
            .padding(.horizontal, 16)
        }
        // Chips carry a 44pt touch target; give the extra height back to the surrounding layout.
        .padding(.vertical, -5)
        .animation(glideAnimation, value: selectedFilter)
    }

    private func deviceChip(
        filter: IOSDeviceFilter,
        title: String,
        systemImage: String,
        count: Int,
        isRemote: Bool
    ) -> some View {
        let isSelected = selectedFilter == filter

        return Button {
            withAnimation(glideAnimation) {
                onSelect(isSelected && filter != .all ? .all : filter)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(
                        isSelected
                            ? Color.white
                            : (isRemote ? Color.accentColor : .secondary)
                    )
                    .accessibilityHidden(true)

                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.white : .primary)
                    .lineLimit(1)

                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.88) : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            isSelected
                                ? Color.white.opacity(0.20)
                                : Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06),
                            in: Capsule()
                        )
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background {
                Capsule()
                    .fill(
                        isSelected
                            ? Color.accentColor
                            : Color(.secondarySystemGroupedBackground)
                    )
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                isSelected
                                    ? Color.accentColor.opacity(0.2)
                                    : Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06),
                                lineWidth: 0.6
                            )
                    }
            }
            .contentShape(Capsule())
            .hoverEffect(.highlight)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("\(title)，\(count) 条")
    }
}
