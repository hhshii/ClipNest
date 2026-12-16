import PhotosUI
import SwiftUI

/// Cohesive, centered bottom floating Liquid Glass dock.
/// All actions share one uniform height, consistent pill geometry, and tight grouping
/// so the bar feels like a single native iOS 26 control surface instead of disconnected buttons.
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
                GlassEffectContainer(spacing: 10) {
                    dockStack
                }
            } else {
                dockStack
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.32, dampingFraction: 0.9),
            value: toast?.id
        )
    }

    private var dockStack: some View {
        VStack(spacing: 8) {
            if let toast {
                toastPill(toast)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.94, anchor: .bottom).combined(with: .opacity)
                    )
            }

            actionIsland
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func toastPill(_ toast: ToastBanner) -> some View {
        let label = HStack(spacing: 6) {
            Image(systemName: toast.systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(toastAccent(for: toast.tone))
                .accessibilityHidden(true)

            Text(toast.message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)

        if #available(iOS 26, *) {
            label
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("toast", in: dockNamespace)
        } else {
            label
                .background(.ultraThinMaterial, in: Capsule())
        }
    }

    private var actionIsland: some View {
        HStack(spacing: 10) {
            secondaryToolsPill
            pasteControl
        }
    }

    /// Unified glass capsule housing 拉取 + 媒体 with identical height and typography.
    @ViewBuilder
    private var secondaryToolsPill: some View {
        let pill = HStack(spacing: 0) {
            Button(action: onPull) {
                HStack(spacing: 5) {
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
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPulling)
            .accessibilityLabel("拉取最新剪贴板")
            .accessibilityHint("立即从已开启的同步通道拉取其他设备的最新内容")

            Divider()
                .frame(height: 18)

            PhotosPicker(
                selection: $pickedPhotos,
                maxSelectionCount: 5,
                matching: .any(of: [.images, .videos])
            ) {
                HStack(spacing: 5) {
                    if isUploadingMedia {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "photo")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(isUploadingMedia ? "发送中" : "媒体")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .disabled(isUploadingMedia)
            .accessibilityLabel("发送图片或视频")
            .accessibilityHint("从相册选择图片或视频并加密同步到其他设备")
        }

        if #available(iOS 26, *) {
            pill
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("tools", in: dockNamespace)
        } else {
            pill
                .background(.thinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
        }
    }

    @ViewBuilder
    private var pasteControl: some View {
        let control = PasteButton(payloadType: String.self) { strings in
            onPasteStrings(strings)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .tint(.accentColor)
        .frame(height: 38)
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
