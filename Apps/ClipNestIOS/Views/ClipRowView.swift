import ClipNestCore
import SwiftUI
import UIKit

/// Crisp spring pop + subtle rotation transition for the tile's pinned badge.
/// GPU-composited (`opacity` + `transform`) and degrades to opacity-only under Reduce Motion.
private struct PinBadgeTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .scaleEffect(reduceMotion ? 1 : (phase.isIdentity ? 1 : 0.42))
            .rotationEffect(reduceMotion ? .zero : .degrees(phase.isIdentity ? 0 : -24))
    }
}

/// Uniform iOS Widget-style Bento tile (`26pt` continuous corners, fixed widget rhythm).
/// - Receives narrowed `activeCopyFeedback` so copying one tile never invalidates siblings.
/// - Uses `ClipTileMetaCache` + leaf `RelativeTimeLabel` for zero-allocation 120fps scrolling.
/// - Reports exact global `CGRect` of its media thumbnail for X-style zoom & return-to-origin preview.
struct BentoWidgetTile: View {
    let item: ClipItem
    let previewImage: UIImage?
    var isCurrent: Bool = false
    var isLocalOrigin: Bool = false
    var isBeingPreviewed: Bool = false
    let activeCopyFeedback: ClipCopyFeedback?
    let onTap: () -> Void
    let onPreviewMedia: (CGRect?) -> Void
    let onCleanCopyURL: () -> Void
    var onBigBang: (() -> Void)? = nil

    @ScaledMetric(relativeTo: .footnote) private var scaledHeight = ClipMetrics.widgetHeight
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var meta: ClipTileDisplayMeta {
        ClipTileMetaCache.meta(for: item)
    }

    /// Grows with Dynamic Type so larger text is not clipped; never shrinks below the standard tile.
    private var tileHeight: CGFloat {
        min(max(scaledHeight, ClipMetrics.widgetHeight), ClipMetrics.widgetMaxHeight)
    }

    private var isCopied: Bool {
        activeCopyFeedback != nil
    }

    private var parsedColor: ClipParsedColor? {
        meta.parsedColor
    }

    private var isCodeTile: Bool {
        meta.isCodeTile
    }

    private var hasCleanableURL: Bool {
        meta.hasCleanableURL
    }

    private var showsBigBangButton: Bool {
        guard onBigBang != nil,
              !hasCleanableURL,
              item.kind != .image,
              item.kind != .video,
              item.kind != .color else {
            return false
        }
        return meta.hasNonWhitespaceText
    }

    private var hasTrailingAccessory: Bool {
        hasCleanableURL || item.kind == .image || showsBigBangButton
    }

    private var kindTint: Color {
        if isCodeTile {
            return Color(red: 0.49, green: 0.83, blue: 0.99)
        }
        if let parsedColor {
            return parsedColor.swiftUIColor
        }
        return ClipFormatting.kindTint(for: item.kind)
    }

    private var headerForeground: Color {
        if let parsedColor {
            return parsedColor.prefersDarkForeground ? .black.opacity(0.82) : .white.opacity(0.92)
        }
        if isCodeTile {
            return Color(red: 0.49, green: 0.83, blue: 0.99)
        }
        return kindTint
    }

    private var footerForeground: Color {
        if let parsedColor {
            return parsedColor.prefersDarkForeground ? .black.opacity(0.64) : .white.opacity(0.78)
        }
        if isCodeTile {
            return .white.opacity(0.58)
        }
        return .secondary
    }

    private var originBadgeForeground: Color {
        if isLocalOrigin {
            return footerForeground
        }
        if let parsedColor {
            return parsedColor.prefersDarkForeground ? .black.opacity(0.84) : .white.opacity(0.94)
        }
        if isCodeTile {
            return Color(red: 0.49, green: 0.83, blue: 0.99).opacity(0.92)
        }
        return Color.accentColor.opacity(colorScheme == .dark ? 0.92 : 0.88)
    }

    private var originDisplayName: String {
        if isLocalOrigin {
            return "本机"
        }
        return item.originDeviceName.isEmpty ? "其他设备" : item.originDeviceName
    }

    var body: some View {
        let tileShape = RoundedRectangle(cornerRadius: ClipMetrics.widgetRadius)

        Button(action: onTap) {
            ZStack {
                tileBackground

                VStack(alignment: .leading, spacing: 8) {
                    // Top micro-header: type label + relative time
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: isCodeTile ? "chevron.left.forwardslash.chevron.right" : ClipFormatting.kindSymbol(for: item.kind))
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                            Text(headerTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(headerForeground)

                        Spacer(minLength: 4)

                        if !hasTrailingAccessory {
                            RelativeTimeLabel(date: item.createdAt)
                                .font(.caption)
                                .foregroundStyle(footerForeground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                    }
                    .padding(.trailing, hasCleanableURL ? 66 : ((item.kind == .image || showsBigBangButton) ? 30 : 0))

                    // Middle visual / typographic content
                    tileBody
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: item.kind == .color ? .bottomLeading : .topLeading)

                    // Quiet bottom footer: device icon + origin label + time + animated pin
                    HStack(spacing: 5) {
                        HStack(spacing: 3.5) {
                            Image(systemName: ClipFormatting.deviceSymbol(for: item.originDeviceName))
                                .font(.caption2.weight(.semibold))
                                .accessibilityHidden(true)
                            Text(originDisplayName)
                                .font(.caption.weight(isLocalOrigin ? .regular : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(originBadgeForeground)

                        if hasTrailingAccessory {
                            Text("·")
                                .foregroundStyle(footerForeground.opacity(0.6))
                                .accessibilityHidden(true)
                            RelativeTimeLabel(date: item.createdAt)
                                .font(.caption)
                                .foregroundStyle(footerForeground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }

                        Spacer(minLength: 4)

                        if item.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption)
                                .foregroundStyle(parsedColor != nil ? headerForeground : .orange)
                                .symbolEffect(.bounce, value: item.isPinned)
                                .symbolEffectsRemoved(reduceMotion)
                                .transition(PinBadgeTransition(reduceMotion: reduceMotion))
                                .accessibilityHidden(true)
                        }
                    }
                    .animation(
                        ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                        value: item.isPinned
                    )
                }
                .padding(15)
                .offset(y: isCopied && !reduceMotion ? -4 : 0)
                .opacity(isCopied ? 0.12 : 1)
                .animation(
                    ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion),
                    value: isCopied
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: tileHeight)
            .clipped()
            .clipShape(tileShape)
            .overlay {
                FullCardCopyVeil(
                    isCopied: isCopied,
                    title: activeCopyFeedback?.title ?? "已复制",
                    subtitle: activeCopyFeedback?.subtitle,
                    cornerRadius: ClipMetrics.widgetRadius
                )
            }
            .overlay {
                tileShape
                    .strokeBorder(borderColor, lineWidth: isCurrent ? 1.25 : 0.75)
                    .allowsHitTesting(false)
                    .animation(
                        ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                        value: isCurrent
                    )
            }
            .contentShape(tileShape)
            .background {
                // Attach shadow directly to a pure vector shape so CoreAnimation uses a fast
                // hardware shadowPath instead of rasterizing the entire tile view hierarchy.
                if colorScheme != .dark {
                    tileShape
                        .fill(Color(.secondarySystemGroupedBackground))
                        .shadow(
                            color: .black.opacity(isCurrent ? 0.065 : 0.05),
                            radius: isCurrent ? 14 : 12,
                            x: 0,
                            y: 4
                        )
                }
            }
            .animation(
                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                value: isCurrent
            )
        }
        .buttonStyle(CardPressButtonStyle(pressedScale: 0.965))
        .contentShape(.hoverEffect, tileShape)
        .hoverEffect(.highlight)
        .overlay(alignment: .topTrailing) {
            if hasTrailingAccessory {
                trailingAccessoryButton
                    .opacity(isCopied ? 0 : 1)
                    .scaleEffect(isCopied && !reduceMotion ? 0.78 : 1.0, anchor: .topTrailing)
                    .allowsHitTesting(!isCopied)
                    .accessibilityHidden(isCopied)
                    .animation(
                        ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                        value: isCopied
                    )
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint(item.kind == .video ? "轻点播放视频" : "轻点复制到剪贴板")
    }

    @ViewBuilder
    private var trailingAccessoryButton: some View {
        if hasCleanableURL {
            Button(action: onCleanCopyURL) {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                    Text("去追踪")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.16), in: Capsule())
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88))
            .accessibilityLabel("去追踪参数复制")
        } else if item.kind == .image {
            Button {
                onPreviewMedia(ThumbnailFrameRegistry.shared.frame(for: item.id))
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color(.tertiarySystemFill), in: Circle())
                    .padding(12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88))
            .accessibilityLabel("预览大图")
        } else if showsBigBangButton, let onBigBang {
            Button(action: onBigBang) {
                Image(systemName: "scissors")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isCodeTile ? Color.white.opacity(0.75) : .secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        isCodeTile ? Color.white.opacity(0.12) : Color(.tertiarySystemFill),
                        in: Circle()
                    )
                    .padding(12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88))
            .accessibilityLabel(item.kind == .url ? "拆解链接" : "分词选取")
        }
    }

    private var headerTitle: String {
        isCodeTile ? "终端" : ClipFormatting.kindDisplayName(for: item.kind)
    }

    private var borderColor: Color {
        if parsedColor != nil {
            return .white.opacity(isCurrent ? 0.45 : 0.18)
        }
        if isCurrent {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.55 : 0.42)
        }
        if isCodeTile {
            return Color.white.opacity(0.12)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06)
    }

    @ViewBuilder
    private var tileBackground: some View {
        if let parsedColor {
            parsedColor.swiftUIColor
        } else if isCodeTile {
            ZStack {
                Color(red: 0.063, green: 0.075, blue: 0.098)
                LinearGradient(
                    colors: [
                        kindTint.opacity(0.14),
                        .clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .opacity(isCurrent ? 1 : 0)
            }
            .animation(
                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                value: isCurrent
            )
        } else {
            ZStack {
                Color(.secondarySystemGroupedBackground)
                LinearGradient(
                    colors: [
                        kindTint.opacity(colorScheme == .dark ? 0.14 : 0.07),
                        .clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .opacity(isCurrent ? 1 : 0)
            }
            .animation(
                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                value: isCurrent
            )
        }
    }

    @ViewBuilder
    private var tileBody: some View {
        switch item.kind {
        case .color:
            if let parsedColor {
                let fg: Color = parsedColor.prefersDarkForeground ? .black : .white
                VStack(alignment: .leading, spacing: 2) {
                    Text(parsedColor.hexString)
                        .font(.title3.monospaced().bold())
                        .foregroundStyle(fg)
                        .lineLimit(1)
                    Text(parsedColor.rgbString)
                        .font(.caption.monospaced())
                        .foregroundStyle(fg.opacity(0.84))
                        .lineLimit(1)
                }
            } else {
                Text(meta.previewText.uppercased())
                    .font(.headline.monospaced().bold())
                    .foregroundStyle(.primary)
            }

        case .image, .video:
            MediaWidgetThumbnail(
                image: previewImage,
                isVideo: item.kind == .video,
                isPendingDownload: item.localMediaFileName == nil && item.remoteBlobID != nil,
                sizeText: item.formattedMediaSize,
                height: 76 + (tileHeight - ClipMetrics.widgetHeight) * 0.5,
                isBeingPreviewed: isBeingPreviewed
            )
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                ThumbnailFrameRegistry.shared.record(newFrame, for: item.id)
            }

        case .url:
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.host ?? meta.previewText)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(meta.previewText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(1.5)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }

        default:
            if isCodeTile {
                Text(meta.previewText)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color(red: 0.49, green: 0.83, blue: 0.99))
                    .lineSpacing(2)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
            } else {
                Text(meta.previewText)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
            }
        }
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if isCurrent { parts.append("当前剪贴板") }
        if item.isPinned { parts.append("已收藏") }
        parts.append(meta.previewText)
        parts.append(isLocalOrigin ? "本机" : "来自 \(originDisplayName)")
        if isCopied { parts.append(activeCopyFeedback?.title ?? "已复制") }
        return parts.joined(separator: "，")
    }
}

// MARK: - Media Widget Thumbnail (Strict Bounds Containment)

/// Uses a fixed-frame backing view + `.overlay` for `.scaledToFill()` so arbitrarily tall
/// or wide screenshots NEVER expand the grid column or intercept taps on neighboring tiles.
private struct MediaWidgetThumbnail: View {
    let image: UIImage?
    let isVideo: Bool
    let isPendingDownload: Bool
    let sizeText: String?
    let height: CGFloat
    var isBeingPreviewed: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasImage: Bool {
        image != nil
    }

    var body: some View {
        Color(.tertiarySystemFill)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay {
                ZStack {
                    Image(systemName: isVideo ? "video" : "photo")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .opacity(hasImage ? 0 : 1)
                        .scaleEffect(hasImage && !reduceMotion ? 0.88 : 1.0)

                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.985))
                            )
                    }
                }
                .animation(
                    ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                    value: hasImage
                )
            }
            .clipped()
            .opacity(isBeingPreviewed ? 0 : 1)
            .animation(nil, value: isBeingPreviewed)
            .overlay {
                ZStack {
                    if isPendingDownload {
                        ProgressView()
                            .tint(.white)
                            .padding(8)
                            .background(.black.opacity(0.5), in: Circle())
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                    } else if isVideo {
                        Image(systemName: "play.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.58), in: Circle())
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                    }
                }
                .animation(
                    ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                    value: isPendingDownload
                )
                .opacity(isBeingPreviewed ? 0 : 1)
                .scaleEffect(isBeingPreviewed && !reduceMotion ? 0.86 : 1.0)
                .animation(
                    isBeingPreviewed ? nil : ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                    value: isBeingPreviewed
                )
            }
            .overlay(alignment: .bottom) {
                if sizeText != nil {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.48)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 34)
                    .opacity(isBeingPreviewed ? 0 : 1)
                    .animation(
                        isBeingPreviewed ? nil : ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                        value: isBeingPreviewed
                    )
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let sizeText {
                    MediaSizeBadge(sizeText: sizeText)
                        .padding(7)
                        .opacity(isBeingPreviewed ? 0 : 1)
                        .offset(y: isBeingPreviewed && !reduceMotion ? 3 : 0)
                        .animation(
                            isBeingPreviewed ? nil : ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                            value: isBeingPreviewed
                        )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    .opacity(isBeingPreviewed ? 0 : 1)
                    .animation(nil, value: isBeingPreviewed)
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Shared file-size capsule used by `MediaWidgetThumbnail`, `XPhotoHeroViewController`,
/// and `XVideoHeroViewController` so the badge font, Dynamic Type scaling, padding,
/// and capsule metrics match pixel-for-pixel.
struct MediaSizeBadge: View {
    let sizeText: String

    var body: some View {
        Text(sizeText)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.54), in: Capsule())
    }
}
