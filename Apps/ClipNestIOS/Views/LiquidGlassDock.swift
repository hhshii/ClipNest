import SwiftUI

/// Single cohesive floating Liquid Glass dock pill with two perfectly balanced controls:
/// 「拉取」and「推送」(which opens a clean menu to push either system clipboard or Photos/Videos).
/// Toast notifications float out of document flow above the pill with silky capsule morphing and zero layout shift.
struct LiquidGlassDock: View {
    let toast: ToastBanner?
    let isPulling: Bool
    let isPushing: Bool
    let onPull: () -> Void
    let onPushClipboard: () -> Void
    let onPickMedia: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var dockNamespace

    private let barHeight: CGFloat = 48

    private var toastMotion: Animation {
        ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)
    }

    var body: some View {
        AdaptiveGlassContainer(spacing: 12) {
            dockStack
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .animation(toastMotion, value: toast?.id)
    }

    private var dockStack: some View {
        unifiedActionPill
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) {
                if let toast {
                    toastPill(toast)
                        .offset(y: -(barHeight + 10))
                        .allowsHitTesting(false)
                        .transition(ClipTransition.banner(reduceMotion: reduceMotion, edge: .bottom))
                }
            }
    }

    @ViewBuilder
    private func toastPill(_ toast: ToastBanner) -> some View {
        let accent = toastAccent(for: toast.tone)
        let label = HStack(spacing: 7) {
            Image(systemName: toast.systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(accent)
                .contentTransition(.symbolEffect(.replace.downUp))
                .symbolEffectsRemoved(reduceMotion)
                .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: toast.tone)
                .accessibilityHidden(true)

            Text(toast.message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .animation(toastMotion, value: toast.id)

        if #available(iOS 26, *) {
            label
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("toast", in: dockNamespace)
        } else {
            label
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5)
                }
                .shadow(
                    color: colorScheme == .dark ? .black.opacity(0.28) : .black.opacity(0.08),
                    radius: 12,
                    x: 0,
                    y: 4
                )
        }
    }

    /// One unified glass capsule housing 拉取 + 推送 with identical size, weight, and tactile spring feedback.
    @ViewBuilder
    private var unifiedActionPill: some View {
        let shouldReduceMotion = reduceMotion
        let symbolMotion = ClipMotion.adaptive(ClipMotion.micro, reduceMotion: shouldReduceMotion)

        let pill = HStack(spacing: 0) {
            Button(action: onPull) {
                dockActionLabel(
                    title: "拉取",
                    idleSymbol: "arrow.down",
                    isActive: isPulling,
                    shouldReduceMotion: shouldReduceMotion
                )
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94, pressedOpacity: 0.86))
            .hoverEffect(.highlight)
            .disabled(isPulling)
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel("拉取最新剪贴板")
            .accessibilityHint("立即从已开启的同步通道拉取其他设备的最新内容")

            Divider()
                .frame(height: 20)
                .opacity(isPulling || isPushing ? 0.4 : 0.65)
                .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: shouldReduceMotion), value: isPulling || isPushing)

            Menu {
                Button {
                    onPushClipboard()
                } label: {
                    Label("推送剪贴板", systemImage: "doc.on.clipboard")
                }

                Button {
                    onPickMedia()
                } label: {
                    Label("选择图片或视频", systemImage: "photo.on.rectangle")
                }
            } label: {
                dockActionLabel(
                    title: "推送",
                    idleSymbol: "arrow.up",
                    isActive: isPushing,
                    shouldReduceMotion: shouldReduceMotion
                )
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94, pressedOpacity: 0.86))
            .tint(.primary)
            .hoverEffect(.highlight)
            .disabled(isPushing)
            .accessibilityLabel("推送内容到其他设备")
            .accessibilityHint("可选择推送当前系统剪贴板或相册中的图片与视频")
        }
        .animation(symbolMotion, value: isPulling)
        .animation(symbolMotion, value: isPushing)

        if #available(iOS 26, *) {
            pill
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("unified-dock", in: dockNamespace)
        } else {
            pill
                .background(.thinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                }
                .shadow(
                    color: colorScheme == .dark ? .black.opacity(0.24) : .black.opacity(0.08),
                    radius: 14,
                    x: 0,
                    y: 4
                )
        }
    }

    private func dockActionLabel(
        title: String,
        idleSymbol: String,
        isActive: Bool,
        shouldReduceMotion: Bool
    ) -> some View {
        HStack(spacing: 7) {
            ZStack {
                if isActive {
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .foregroundStyle(Color.accentColor)
                        .symbolEffect(.rotate.byLayer, options: .repeating, isActive: !shouldReduceMotion)
                        .transition(ClipTransition.pop(reduceMotion: shouldReduceMotion))
                } else {
                    Image(systemName: idleSymbol)
                        .foregroundStyle(.primary)
                        .transition(ClipTransition.pop(reduceMotion: shouldReduceMotion))
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(width: 18, height: 18)
            .opacity(isActive ? 0.88 : 1.0)
            .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: shouldReduceMotion), value: isActive)

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isActive ? .secondary : .primary)
                .opacity(isActive ? 0.78 : 1.0)
                .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: shouldReduceMotion), value: isActive)
        }
        .frame(minWidth: 112, minHeight: barHeight)
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
    }

    private func toastAccent(for tone: ToastBanner.Tone) -> Color {
        switch tone {
        case .info:
            return .accentColor
        case .success:
            return .green
        case .warning:
            return .orange
        }
    }
}
