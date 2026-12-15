import PhotosUI
import SwiftUI

/// Fixed bottom Liquid Glass action dock rendered inside `.safeAreaBar(edge: .bottom)` on iOS 26+.
/// Groups adjacent glass surfaces inside `GlassEffectContainer` so the transient status toast morphs
/// seamlessly with the primary action bar.
struct LiquidGlassDock: View {
    @Binding var pickedPhotos: [PhotosPickerItem]
    let toast: ToastBanner?
    let isPulling: Bool
    let isUploadingMedia: Bool
    let onPull: () -> Void
    let onPasteStrings: ([String]) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dockNamespace

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                GlassEffectContainer(spacing: 14) {
                    dockStack
                }
            } else {
                dockStack
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.34, dampingFraction: 0.92),
            value: toast?.id
        )
    }

    private var dockStack: some View {
        VStack(spacing: 10) {
            if let toast {
                toastPill(toast)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.92, anchor: .bottom).combined(with: .opacity)
                    )
            }

            actionRow
        }
    }

    @ViewBuilder
    private func toastPill(_ toast: ToastBanner) -> some View {
        let label = HStack(spacing: 7) {
            Image(systemName: toast.systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(toastAccent(for: toast.tone))
                .accessibilityHidden(true)

            Text(toast.message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)

        if #available(iOS 26, *) {
            label
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("toast", in: dockNamespace)
        } else {
            label
                .background(.ultraThinMaterial, in: Capsule())
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            pullButton
            mediaPickerButton
            Spacer(minLength: 4)
            pasteButton
        }
    }

    @ViewBuilder
    private var pullButton: some View {
        let button = Button {
            onPull()
        } label: {
            HStack(spacing: 6) {
                if isPulling {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                }
                Text("拉取")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .disabled(isPulling)
        .buttonBorderShape(.capsule)
        .accessibilityLabel("拉取电脑最新剪贴板")
        .accessibilityHint("立即从局域网或加密中继拉取其他设备的最新内容")

        if #available(iOS 26, *) {
            button
                .buttonStyle(.glass)
                .glassEffectID("pull", in: dockNamespace)
        } else {
            button
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private var mediaPickerButton: some View {
        let picker = PhotosPicker(
            selection: $pickedPhotos,
            maxSelectionCount: 5,
            matching: .any(of: [.images, .videos])
        ) {
            HStack(spacing: 6) {
                if isUploadingMedia {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.subheadline.weight(.semibold))
                }
                Text(isUploadingMedia ? "发送中" : "发媒体")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Capsule())
        }
        .disabled(isUploadingMedia)
        .accessibilityLabel("发送图片或视频")
        .accessibilityHint("从相册选择图片或视频并加密同步到其他设备")

        if #available(iOS 26, *) {
            picker
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("media", in: dockNamespace)
        } else {
            picker
                .background(.thinMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    private var pasteButton: some View {
        let control = PasteButton(payloadType: String.self) { strings in
            onPasteStrings(strings)
        }
        .buttonBorderShape(.capsule)
        .tint(.accentColor)
        .accessibilityLabel("粘贴并同步剪贴板")

        if #available(iOS 26, *) {
            control
                .glassEffectID("paste", in: dockNamespace)
        } else {
            control
        }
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
