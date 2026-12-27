import ClipNestCore
import SwiftUI
import UIKit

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
struct BentoWidgetTile: View {
    private static let codeCyan = Color(red: 0.49, green: 0.83, blue: 0.99)
    private static let codeSurface = Color(red: 0.063, green: 0.075, blue: 0.098)

    let item: ClipItem, previewImage: UIImage?
    var isCurrent: Bool = false, isLocalOrigin: Bool = false, isBeingPreviewed: Bool = false
    let activeCopyFeedback: ClipCopyFeedback?
    let onTap: () -> Void, onPreviewMedia: (CGRect?) -> Void, onCleanCopyURL: () -> Void
    var onBigBang: (() -> Void)? = nil

    @ScaledMetric(relativeTo: .footnote) private var scaledHeight = ClipMetrics.widgetHeight
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var meta: ClipTileDisplayMeta { ClipTileMetaCache.meta(for: item) }
    private var tileHeight: CGFloat { min(max(scaledHeight, ClipMetrics.widgetHeight), ClipMetrics.widgetMaxHeight) }
    private var isCopied: Bool { activeCopyFeedback != nil }
    private var showsBigBang: Bool {
        onBigBang != nil && !meta.hasCleanableURL && item.kind != .image && item.kind != .video && item.kind != .color && meta.hasNonWhitespaceText
    }
    private var hasTrailingAccessory: Bool { meta.hasCleanableURL || item.kind == .image || showsBigBang }
    private var originDisplayName: String { isLocalOrigin ? "本机" : (item.originDeviceName.isEmpty ? "其他设备" : item.originDeviceName) }

    private var palette: (tint: Color, header: Color, footer: Color, origin: Color, border: Color) {
        let dark = colorScheme == .dark
        if let c = meta.parsedColor {
            let hdr: Color = c.prefersDarkForeground ? .black.opacity(0.82) : .white.opacity(0.92)
            let ftr: Color = c.prefersDarkForeground ? .black.opacity(0.64) : .white.opacity(0.78)
            let org: Color = isLocalOrigin ? ftr : (c.prefersDarkForeground ? .black.opacity(0.84) : .white.opacity(0.94))
            return (c.swiftUIColor, hdr, ftr, org, .white.opacity(isCurrent ? 0.45 : 0.18))
        }
        if meta.isCodeTile {
            let ftr = Color.white.opacity(0.58)
            return (Self.codeCyan, Self.codeCyan, ftr, isLocalOrigin ? ftr : Self.codeCyan.opacity(0.92),
                    isCurrent ? Color.accentColor.opacity(dark ? 0.55 : 0.42) : .white.opacity(0.12))
        }
        let tint = ClipFormatting.kindTint(for: item.kind)
        let org: Color = isLocalOrigin ? .secondary : Color.accentColor.opacity(dark ? 0.92 : 0.88)
        let bdr: Color = isCurrent ? Color.accentColor.opacity(dark ? 0.55 : 0.42) : Color.primary.opacity(dark ? 0.09 : 0.06)
        return (tint, tint, .secondary, org, bdr)
    }

    var body: some View {
        let tileShape = RoundedRectangle(cornerRadius: ClipMetrics.widgetRadius)
        let p = palette

        Button(action: onTap) {
            ZStack {
                tileBackground(tint: p.tint)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: meta.isCodeTile ? "chevron.left.forwardslash.chevron.right" : ClipFormatting.kindSymbol(for: item.kind))
                                .font(.caption.weight(.semibold)).accessibilityHidden(true)
                            Text(meta.isCodeTile ? "终端" : ClipFormatting.kindDisplayName(for: item.kind))
                                .font(.caption.weight(.semibold)).lineLimit(1)
                        }
                        .foregroundStyle(p.header)
                        Spacer(minLength: 4)
                        if !hasTrailingAccessory {
                            RelativeTimeLabel(date: item.createdAt).font(.caption).foregroundStyle(p.footer).lineLimit(1).minimumScaleFactor(0.82)
                        }
                    }
                    .padding(.trailing, meta.hasCleanableURL ? 66 : ((item.kind == .image || showsBigBang) ? 30 : 0))

                    tileBody.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: item.kind == .color ? .bottomLeading : .topLeading)

                    HStack(spacing: 5) {
                        HStack(spacing: 3.5) {
                            Image(systemName: ClipFormatting.deviceSymbol(for: item.originDeviceName)).font(.caption2.weight(.semibold)).accessibilityHidden(true)
                            Text(originDisplayName).font(.caption.weight(isLocalOrigin ? .regular : .medium)).lineLimit(1)
                        }
                        .foregroundStyle(p.origin)

                        if hasTrailingAccessory {
                            Text("·").foregroundStyle(p.footer.opacity(0.6)).accessibilityHidden(true)
                            RelativeTimeLabel(date: item.createdAt).font(.caption).foregroundStyle(p.footer).lineLimit(1).minimumScaleFactor(0.82)
                        }
                        Spacer(minLength: 4)
                        if item.isPinned {
                            Image(systemName: "pin.fill").font(.caption).foregroundStyle(meta.parsedColor != nil ? p.header : .orange)
                                .symbolEffect(.bounce, value: item.isPinned).symbolEffectsRemoved(reduceMotion)
                                .transition(PinBadgeTransition(reduceMotion: reduceMotion)).accessibilityHidden(true)
                        }
                    }
                    .clipAnim(ClipMotion.micro, reduceMotion, value: item.isPinned)
                }
                .padding(15)
                .offset(y: isCopied && !reduceMotion ? -4 : 0)
                .opacity(isCopied ? 0.12 : 1)
                .clipAnim(ClipMotion.snappy, reduceMotion, value: isCopied)
            }
            .frame(maxWidth: .infinity).frame(height: tileHeight).clipped().clipShape(tileShape)
            .overlay {
                FullCardCopyVeil(isCopied: isCopied, title: activeCopyFeedback?.title ?? "已复制",
                                 subtitle: activeCopyFeedback?.subtitle, cornerRadius: ClipMetrics.widgetRadius)
            }
            .overlay {
                tileShape.strokeBorder(p.border, lineWidth: isCurrent ? 1.25 : 0.75)
                    .allowsHitTesting(false).clipAnim(ClipMotion.gentle, reduceMotion, value: isCurrent)
            }
            .contentShape(tileShape)
            .background {
                if colorScheme != .dark {
                    tileShape.fill(Color(.secondarySystemGroupedBackground))
                        .shadow(color: .black.opacity(isCurrent ? 0.065 : 0.05), radius: isCurrent ? 14 : 12, x: 0, y: 4)
                }
            }
            .clipAnim(ClipMotion.gentle, reduceMotion, value: isCurrent)
        }
        .buttonStyle(CardPressButtonStyle(pressedScale: 0.965))
        .contentShape(.hoverEffect, tileShape).hoverEffect(.highlight)
        .overlay(alignment: .topTrailing) {
            if hasTrailingAccessory {
                trailingAccessoryButton
                    .opacity(isCopied ? 0 : 1)
                    .scaleEffect(isCopied && !reduceMotion ? 0.78 : 1.0, anchor: .topTrailing)
                    .allowsHitTesting(!isCopied).accessibilityHidden(isCopied)
                    .clipAnim(ClipMotion.micro, reduceMotion, value: isCopied)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint(item.kind == .video ? "轻点播放视频" : "轻点复制到剪贴板")
    }

    @ViewBuilder
    private var trailingAccessoryButton: some View {
        if meta.hasCleanableURL {
            Button(action: onCleanCopyURL) {
                HStack(spacing: 3) { Image(systemName: "sparkles"); Text("去追踪") }
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.16), in: Capsule()).padding(12).contentShape(Rectangle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88)).accessibilityLabel("去追踪参数复制")
        } else if item.kind == .image {
            circleAccessory("arrow.up.left.and.arrow.down.right", fg: .secondary, bg: Color(.tertiarySystemFill), label: "预览大图") {
                onPreviewMedia(ThumbnailFrameRegistry.shared.frame(for: item.id))
            }
        } else if showsBigBang, let onBigBang {
            circleAccessory("scissors", fg: meta.isCodeTile ? Color.white.opacity(0.75) : .secondary,
                            bg: meta.isCodeTile ? Color.white.opacity(0.12) : Color(.tertiarySystemFill),
                            label: item.kind == .url ? "拆解链接" : "分词选取", action: onBigBang)
        }
    }

    private func circleAccessory(_ symbol: String, fg: Color, bg: Color, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(fg)
                .frame(width: 26, height: 26).background(bg, in: Circle()).padding(12).contentShape(Rectangle())
        }
        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.88)).accessibilityLabel(label)
    }

    @ViewBuilder
    private func tileBackground(tint: Color) -> some View {
        if let parsedColor = meta.parsedColor {
            parsedColor.swiftUIColor
        } else {
            ZStack {
                meta.isCodeTile ? Self.codeSurface : Color(.secondarySystemGroupedBackground)
                LinearGradient(colors: [tint.opacity(meta.isCodeTile || colorScheme == .dark ? 0.14 : 0.07), .clear],
                               startPoint: .topLeading, endPoint: .bottomTrailing).opacity(isCurrent ? 1 : 0)
            }
            .clipAnim(ClipMotion.gentle, reduceMotion, value: isCurrent)
        }
    }

    @ViewBuilder
    private var tileBody: some View {
        switch item.kind {
        case .color:
            if let c = meta.parsedColor {
                let fg: Color = c.prefersDarkForeground ? .black : .white
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.hexString).font(.title3.monospaced().bold()).foregroundStyle(fg).lineLimit(1)
                    Text(c.rgbString).font(.caption.monospaced()).foregroundStyle(fg.opacity(0.84)).lineLimit(1)
                }
            } else {
                Text(meta.previewText.uppercased()).font(.headline.monospaced().bold()).foregroundStyle(.primary)
            }
        case .image, .video:
            MediaWidgetThumbnail(
                image: previewImage, isVideo: item.kind == .video,
                isPendingDownload: item.localMediaFileName == nil && item.remoteBlobID != nil,
                sizeText: item.formattedMediaSize, height: 76 + (tileHeight - ClipMetrics.widgetHeight) * 0.5,
                isBeingPreviewed: isBeingPreviewed
            )
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { ThumbnailFrameRegistry.shared.record($0, for: item.id) }
        case .url:
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.host ?? meta.previewText).font(.subheadline.weight(.bold)).foregroundStyle(.primary).lineLimit(1)
                Text(meta.previewText).font(.caption).foregroundStyle(.secondary).lineSpacing(1.5).lineLimit(3).multilineTextAlignment(.leading)
            }
        default:
            Text(meta.previewText).font(meta.isCodeTile ? .caption.monospaced() : .footnote)
                .foregroundStyle(meta.isCodeTile ? Self.codeCyan : .primary).lineSpacing(2).lineLimit(4).multilineTextAlignment(.leading)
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

private struct MediaWidgetThumbnail: View {
    let image: UIImage?, isVideo: Bool, isPendingDownload: Bool, sizeText: String?, height: CGFloat
    var isBeingPreviewed: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hasImage = image != nil
        let revealAnim: Animation? = isBeingPreviewed ? nil : ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)

        Color(.tertiarySystemFill).frame(maxWidth: .infinity).frame(height: height)
            .overlay {
                ZStack {
                    Image(systemName: isVideo ? "video" : "photo").font(.title3).foregroundStyle(.secondary)
                        .opacity(hasImage ? 0 : 1).scaleEffect(hasImage && !reduceMotion ? 0.88 : 1.0)
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                    }
                }
                .clipAnim(ClipMotion.gentle, reduceMotion, value: hasImage)
            }
            .clipped().opacity(isBeingPreviewed ? 0 : 1).animation(nil, value: isBeingPreviewed)
            .overlay {
                ZStack {
                    if isPendingDownload {
                        ProgressView().tint(.white).padding(8).background(.black.opacity(0.5), in: Circle())
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                    } else if isVideo {
                        Image(systemName: "play.fill").font(.subheadline.bold()).foregroundStyle(.white)
                            .padding(10).background(.black.opacity(0.58), in: Circle())
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                    }
                }
                .clipAnim(ClipMotion.micro, reduceMotion, value: isPendingDownload)
                .opacity(isBeingPreviewed ? 0 : 1).scaleEffect(isBeingPreviewed && !reduceMotion ? 0.86 : 1.0)
                .animation(revealAnim, value: isBeingPreviewed)
            }
            .overlay(alignment: .bottom) {
                if sizeText != nil {
                    LinearGradient(colors: [.clear, .black.opacity(0.48)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 34).opacity(isBeingPreviewed ? 0 : 1)
                        .animation(revealAnim, value: isBeingPreviewed).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let sizeText {
                    MediaSizeBadge(sizeText: sizeText).padding(7).opacity(isBeingPreviewed ? 0 : 1)
                        .offset(y: isBeingPreviewed && !reduceMotion ? 3 : 0).animation(revealAnim, value: isBeingPreviewed)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    .opacity(isBeingPreviewed ? 0 : 1).animation(nil, value: isBeingPreviewed).allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct MediaSizeBadge: View {
    let sizeText: String
    var body: some View {
        Text(sizeText).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3).background(.black.opacity(0.54), in: Capsule())
    }
}
