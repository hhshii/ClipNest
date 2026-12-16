import ClipNestCore
import SwiftUI
import UIKit

// MARK: - Featured Latest Clip Hero Card

/// Unmistakable visual focal point at the top of the screen:
/// highlights the most recent synced clipboard item with generous preview space,
/// a quiet live sync status pill, and one-tap primary copy/preview action.
struct LatestClipHeroCard: View {
    let item: ClipItem
    let previewImage: UIImage?
    let isOnline: Bool
    let statusTitle: String
    let onPrimaryAction: () -> Void
    let onPreviewMedia: () -> Void
    let onCleanCopyURL: () -> Void
    let onTogglePin: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top metadata & live status pill
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("最新")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())

                    Text(item.createdAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Button(action: onOpenSettings) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isOnline ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(statusTitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("同步状态：\(statusTitle)")
                .accessibilityHint("轻点打开同步设置")
            }

            // Main content preview
            heroContent

            // Quiet source attribution
            Text("来自 \(item.originDeviceName)")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            // Primary action bar
            HStack(spacing: 8) {
                Button(action: onPrimaryAction) {
                    Label(primaryButtonTitle, systemImage: primaryButtonSymbol)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 11))

                if item.kind == .url {
                    Button(action: onCleanCopyURL) {
                        Label("去追踪", systemImage: "sparkles")
                            .font(.subheadline.weight(.medium))
                            .frame(height: 38)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: 11))
                } else if item.kind == .image {
                    Button(action: onPreviewMedia) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: 11))
                    .accessibilityLabel("预览大图")
                }

                Button(action: onTogglePin) {
                    Image(systemName: item.isPinned ? "pin.fill" : "pin")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(item.isPinned ? .orange : .secondary)
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 11))
                .accessibilityLabel(item.isPinned ? "取消收藏" : "置顶收藏")
            }
        }
        .padding(16)
    }

    private var primaryButtonTitle: String {
        switch item.kind {
        case .video: return "播放视频"
        case .image: return "复制图片"
        case .url: return "复制链接"
        case .color: return "复制色值"
        default: return "复制文本"
        }
    }

    private var primaryButtonSymbol: String {
        switch item.kind {
        case .video: return "play.fill"
        default: return "doc.on.doc"
        }
    }

    @ViewBuilder
    private var heroContent: some View {
        switch item.kind {
        case .image, .video:
            Button(action: onPreviewMedia) {
                ZStack {
                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color(.tertiarySystemFill))
                        Image(systemName: item.kind == .video ? "video" : "photo")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }

                    if item.localMediaFileName == nil && item.remoteBlobID != nil {
                        ProgressView()
                            .tint(.white)
                            .padding(10)
                            .background(.black.opacity(0.45), in: Circle())
                    } else if item.kind == .video {
                        Image(systemName: "play.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(14)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 176)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    if let sizeText = item.formattedMediaSize {
                        Text(sizeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(10)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
            }
            .buttonStyle(.borderless)

        case .color:
            HStack(spacing: 14) {
                if let hex = item.text, let color = Color(hexString: hex) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(color)
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                        }
                        .frame(width: 52, height: 52)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayPreview.uppercased())
                        .font(.title3.monospaced().weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("颜色值")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .url:
            VStack(alignment: .leading, spacing: 6) {
                if let host = ClipRowFormatting.extractedHost(from: item.text) {
                    Label(host, systemImage: "link")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(item.displayPreview)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        default:
            Text(item.displayPreview)
                .font(.body)
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .lineLimit(4)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Unified Left-Aligned History Row (Apple Notes Pattern)

/// Calm, scannable history row where every item aligns along a single left axis
/// and visual media/color previews sit neatly on the trailing edge.
struct ClipRowView: View {
    let item: ClipItem
    let thumbnail: UIImage?
    let onPreviewMedia: () -> Void

    @ScaledMetric(relativeTo: .body) private var mediaSize: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var colorSwatchSize: CGFloat = 30

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                primaryContent

                HStack(spacing: 5) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }

                    Text(item.originDeviceName)
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(.quaternary)
                        .accessibilityHidden(true)

                    Text(item.createdAt, style: .relative)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingVisual
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint(item.kind == .video ? "轻点播放视频" : "轻点复制到剪贴板")
    }

    @ViewBuilder
    private var primaryContent: some View {
        switch item.kind {
        case .url:
            VStack(alignment: .leading, spacing: 2) {
                Text(ClipRowFormatting.extractedHost(from: item.text) ?? item.displayPreview)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(item.displayPreview)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }

        case .color:
            Text(item.displayPreview.uppercased())
                .font(.body.monospaced().weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

        case .image, .video:
            VStack(alignment: .leading, spacing: 2) {
                Text(item.kind == .video ? "视频" : "图片")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let sizeText = item.formattedMediaSize {
                    Text(sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

        default:
            Text(item.displayPreview)
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private var trailingVisual: some View {
        switch item.kind {
        case .image, .video:
            Button(action: onPreviewMedia) {
                MediaThumbnailView(
                    image: thumbnail,
                    isVideo: item.kind == .video,
                    isPendingDownload: item.localMediaFileName == nil && item.remoteBlobID != nil,
                    size: mediaSize
                )
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(item.kind == .video ? "播放视频" : "预览大图")

        case .color:
            if let hex = item.text, let color = Color(hexString: hex) {
                Circle()
                    .fill(color)
                    .overlay {
                        Circle()
                            .strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                    }
                    .frame(width: colorSwatchSize, height: colorSwatchSize)
                    .accessibilityHidden(true)
            }

        default:
            EmptyView()
        }
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if item.isPinned { parts.append("已收藏") }
        parts.append(item.displayPreview)
        parts.append("来自 \(item.originDeviceName)")
        return parts.joined(separator: "，")
    }
}

// MARK: - Helpers

private enum ClipRowFormatting {
    static func extractedHost(from raw: String?) -> String? {
        guard let raw,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }
}

private struct MediaThumbnailView: View {
    let image: UIImage?
    let isVideo: Bool
    let isPendingDownload: Bool
    let size: CGFloat

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color(.tertiarySystemFill))
                Image(systemName: isVideo ? "video" : "photo")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if isPendingDownload {
                ProgressView()
                    .tint(.white)
                    .padding(5)
                    .background(.black.opacity(0.45), in: Circle())
            } else if isVideo {
                Image(systemName: "play.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.55), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}

private extension Color {
    init?(hexString: String) {
        let cleaned = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        } else {
            let r = Double((value >> 24) & 0xFF) / 255.0
            let g = Double((value >> 16) & 0xFF) / 255.0
            let b = Double((value >> 8) & 0xFF) / 255.0
            let a = Double(value & 0xFF) / 255.0
            self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
        }
    }
}
