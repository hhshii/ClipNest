import SwiftUI

/// Single floating Liquid Glass dock pill with 「拉取」 + 「推送」 menu and floating toast overlay.
struct LiquidGlassDock: View {
    let toast: ToastBanner?, isPulling: Bool, isPushing: Bool
    let onPull: () -> Void, onPushClipboard: () -> Void, onPickMedia: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var dockNamespace

    private let barHeight: CGFloat = 48

    var body: some View {
        AdaptiveGlassContainer(spacing: 12) {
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
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
        .clipAnim(ClipMotion.fluid, reduceMotion, value: toast?.id)
    }

    @ViewBuilder
    private func toastPill(_ toast: ToastBanner) -> some View {
        let accent: Color = switch toast.tone { case .info: .accentColor; case .success: .green; case .warning: .orange }
        let label = HStack(spacing: 7) {
            Image(systemName: toast.systemImage).font(.footnote.weight(.semibold)).foregroundStyle(accent)
                .clipSymbolReplace(reduceMotion).clipAnim(ClipMotion.gentle, reduceMotion, value: toast.tone).accessibilityHidden(true)
            Text(toast.message).font(.footnote.weight(.medium)).foregroundStyle(.primary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true).contentTransition(.opacity)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .clipAnim(ClipMotion.fluid, reduceMotion, value: toast.id)

        if #available(iOS 26, *) {
            label.glassEffect(.regular, in: .capsule).glassEffectID("toast", in: dockNamespace)
        } else {
            label.background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5) }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 12, x: 0, y: 4)
        }
    }

    @ViewBuilder
    private var unifiedActionPill: some View {
        let pill = HStack(spacing: 0) {
            Button(action: onPull) { dockActionLabel(title: "拉取", idleSymbol: "arrow.down", isActive: isPulling) }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94, pressedOpacity: 0.86))
                .hoverEffect(.highlight).disabled(isPulling).keyboardShortcut("r", modifiers: .command)
                .accessibilityLabel("拉取最新剪贴板").accessibilityHint("立即从已开启的同步通道拉取其他设备的最新内容")

            Divider().frame(height: 20).opacity(isPulling || isPushing ? 0.4 : 0.65)
                .clipAnim(ClipMotion.gentle, reduceMotion, value: isPulling || isPushing)

            Menu {
                Button(action: onPushClipboard) { Label("推送剪贴板", systemImage: "doc.on.clipboard") }
                Button(action: onPickMedia) { Label("选择图片或视频", systemImage: "photo.on.rectangle") }
            } label: {
                dockActionLabel(title: "推送", idleSymbol: "arrow.up", isActive: isPushing)
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94, pressedOpacity: 0.86))
            .tint(.primary).hoverEffect(.highlight).disabled(isPushing)
            .accessibilityLabel("推送内容到其他设备").accessibilityHint("可选择推送当前系统剪贴板或相册中的图片与视频")
        }
        .clipAnim(ClipMotion.micro, reduceMotion, value: isPulling)
        .clipAnim(ClipMotion.micro, reduceMotion, value: isPushing)

        if #available(iOS 26, *) {
            pill.glassEffect(.regular.interactive(), in: .capsule).glassEffectID("unified-dock", in: dockNamespace)
        } else {
            pill.background(.thinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.1), lineWidth: 0.5) }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.08), radius: 14, x: 0, y: 4)
        }
    }

    private func dockActionLabel(title: String, idleSymbol: String, isActive: Bool) -> some View {
        HStack(spacing: 7) {
            ZStack {
                if isActive {
                    Image(systemName: "arrow.trianglehead.2.clockwise").foregroundStyle(Color.accentColor)
                        .symbolEffect(.rotate.byLayer, options: .repeating, isActive: !reduceMotion)
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                } else {
                    Image(systemName: idleSymbol).foregroundStyle(.primary)
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                }
            }
            .font(.subheadline.weight(.semibold)).frame(width: 18, height: 18)
            .opacity(isActive ? 0.88 : 1.0).clipAnim(ClipMotion.micro, reduceMotion, value: isActive)

            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(isActive ? .secondary : .primary).opacity(isActive ? 0.78 : 1.0)
                .clipAnim(ClipMotion.gentle, reduceMotion, value: isActive)
        }
        .frame(minWidth: 112, minHeight: barHeight).padding(.horizontal, 10).contentShape(Rectangle())
    }
}
