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
