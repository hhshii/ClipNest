import ClipNestCore
import SwiftUI
import UIKit

/// Crisp, native scrolling clipboard row — intentionally uses opaque system list surfaces
/// (never Liquid Glass inside scrolling content) with content-aware visual cues and full Dynamic Type support.
struct ClipRowView: View {
    let item: ClipItem
    let thumbnail: UIImage?
    let onPreviewMedia: () -> Void

    @ScaledMetric(relativeTo: .body) private var mediaSize: CGFloat = 56
    @ScaledMetric(relativeTo: .body) private var colorSwatchSize: CGFloat = 38

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leadingVisual

            VStack(alignment: .leading, spacing: 5) {
                primaryContent

                HStack(spacing: 6) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }

                    Image(systemName: deviceSymbolName(for: item.originDeviceName))
                        .accessibilityHidden(true)

                    Text(item.originDeviceName)
                        .lineLimit(1)

                    Text("·")
                        .accessibilityHidden(true)

                    Text(item.createdAt, style: .relative)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if item.kind == .image || item.kind == .video {
                Button {
                    onPreviewMedia()
                } label: {
                    Image(systemName: item.kind == .video ? "play.fill" : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 34, height: 34)
                        .background(Color.accentColor.opacity(0.12), in: Circle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(item.kind == .video ? "播放视频" : "预览图片")
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint(item.kind == .video ? "轻点播放视频" : "轻点复制到剪贴板")
    }

    @ViewBuilder
    private var leadingVisual: some View {
        switch item.kind {
        case .image, .video:
            MediaThumbnailView(
                image: thumbnail,
                isVideo: item.kind == .video,
                isPendingDownload: item.localMediaFileName == nil && item.remoteBlobID != nil,
                size: mediaSize
            )
        case .color:
            if let hex = item.text, let color = Color(hexString: hex) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(color)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                    }
                    .frame(width: colorSwatchSize, height: colorSwatchSize)
                    .accessibilityHidden(true)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var primaryContent: some View {
        switch item.kind {
        case .url:
            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayPreview)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if let host = extractedHost(from: item.text) {
                    Label(host, systemImage: "link")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                }
            }
        case .color:
            Text(item.displayPreview.uppercased())
                .font(.body.monospaced().weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        case .image, .video:
            VStack(alignment: .leading, spacing: 3) {
                Text(item.mediaFileName ?? (item.kind == .video ? "视频片段" : "图片"))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let sizeText = item.formattedMediaSize {
                    Label(
                        sizeText,
                        systemImage: item.kind == .video ? "video" : "photo"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        default:
            Text(item.displayPreview)
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(3)
        }
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if item.isPinned { parts.append("已收藏") }
        parts.append(item.displayPreview)
        parts.append("来自 \(item.originDeviceName)")
        return parts.joined(separator: "，")
    }

    private func extractedHost(from raw: String?) -> String? {
        guard let raw,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    private func deviceSymbolName(for name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("mac") || lower.contains("book") || lower.contains("studio") || lower.contains("imac") {
            return "laptopcomputer"
        }
        if lower.contains("ipad") {
            return "ipad"
        }
        if lower.contains("iphone") {
            return "iphone"
        }
        return "desktopcomputer"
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
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            if isPendingDownload {
                ProgressView()
                    .tint(.white)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
            } else if isVideo {
                Image(systemName: "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(.black.opacity(0.55), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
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
