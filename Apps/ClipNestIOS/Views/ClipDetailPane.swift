import AVKit
import ClipNestCore
import SwiftUI
import UIKit

/// Rich detail stage for iPad / wide-window split view.
struct ClipDetailPane: View {
    let item: ClipItem?, previewImage: UIImage?, isRecentlyCopied: Bool
    let resolveMediaURL: (ClipItem) async -> URL?
    let onCopy: (ClipItem) -> Void, onCopyCleanURL: (ClipItem) -> Void
    let onCopyCustomText: (String, String) -> Void, onPreviewMedia: (ClipItem) -> Void
    let onTogglePin: (ClipItem) -> Void, onDelete: (ClipItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inlinePlayer: AVPlayer?
    @State private var loadingVideo = false
    @State private var copiedColorFormat: String?
    @State private var copiedCleanURL = false
    @State private var cleanURLCopyGeneration = 0

    private var micro: Animation { ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion) }
    private var gentle: Animation { ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion) }

    var body: some View {
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        headerStrip(for: item); primaryStage(for: item); actionStrip(for: item); metadataCard(for: item)
                    }
                    .frame(maxWidth: ClipMetrics.detailReadableMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity).padding(.horizontal, 28).padding(.vertical, 24)
                }
                .id(item.id).transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.985))
                .background(Color(.systemGroupedBackground))
                .navigationTitle(ClipFormatting.kindDisplayName(for: item.kind)).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { onTogglePin(item) } label: {
                            Label(item.isPinned ? "取消收藏" : "置顶收藏", systemImage: item.isPinned ? "pin.fill" : "pin")
                                .clipSymbolReplace(reduceMotion).symbolEffect(.bounce, value: item.isPinned)
                        }.tint(item.isPinned ? .orange : nil).clipAnim(ClipMotion.micro, reduceMotion, value: item.isPinned).keyboardShortcut("p", modifiers: .command)
                        if let text = item.text, !text.isEmpty { ShareLink(item: text) { Label("分享", systemImage: "square.and.arrow.up") } }
                        Button(role: .destructive) { onDelete(item) } label: { Label("删除", systemImage: "trash") }
                    }
                }
                .task(id: item.id) {
                    inlinePlayer?.pause()
                    withAnimation(gentle) { inlinePlayer = nil; copiedColorFormat = nil; copiedCleanURL = false }
                    guard item.kind == .video else { return }
                    withAnimation(micro) { loadingVideo = true }
                    defer { withAnimation(micro) { loadingVideo = false } }
                    if let url = await resolveMediaURL(item), !Task.isCancelled {
                        withAnimation(ClipMotion.adaptive(ClipMotion.smooth, reduceMotion: reduceMotion)) { inlinePlayer = AVPlayer(url: url) }
                    }
                }
                .task(id: copiedColorFormat) {
                    guard copiedColorFormat != nil else { return }
                    try? await Task.sleep(for: .seconds(1.6))
                    if !Task.isCancelled { withAnimation(gentle) { copiedColorFormat = nil } }
                }
                .task(id: cleanURLCopyGeneration) {
                    guard cleanURLCopyGeneration > 0 else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { withAnimation(gentle) { copiedCleanURL = false } }
                }
                .onDisappear { inlinePlayer?.pause() }
            } else {
                ContentUnavailableView("选择一条剪贴板记录", systemImage: "doc.on.clipboard",
                                       description: Text("在左侧点选任意记录，即可查看完整内容、净化链接、色值或媒体预览。"))
                    .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.985))
                    .background(Color(.systemGroupedBackground))
            }
        }
        .clipAnim(ClipMotion.fluid, reduceMotion, value: item?.id)
    }

    private func headerStrip(for item: ClipItem) -> some View {
        HStack(spacing: 10) {
            Label(ClipFormatting.kindDisplayName(for: item.kind), systemImage: ClipFormatting.kindSymbol(for: item.kind))
                .font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
                .padding(.horizontal, 12).padding(.vertical, 6).background(Color.accentColor.opacity(0.12), in: Capsule())
            if item.isPinned {
                Label("已置顶", systemImage: "pin.fill").font(.subheadline.weight(.medium)).foregroundStyle(.orange)
                    .padding(.horizontal, 10).padding(.vertical, 6).background(Color.orange.opacity(0.12), in: Capsule())
                    .symbolEffect(.bounce, value: item.isPinned).symbolEffectsRemoved(reduceMotion)
                    .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.8))
            }
            Spacer(minLength: 8)
            Text(item.createdAt, style: .relative).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText())
        }.clipAnim(ClipMotion.micro, reduceMotion, value: item.isPinned)
    }

    @ViewBuilder
    private func primaryStage(for item: ClipItem) -> some View {
        switch item.kind {
        case .image: imageStage(for: item)
        case .video: videoStage(for: item)
        case .color: colorStage(for: item)
        case .url: urlStage(for: item)
        default: textStage(for: item)
        }
    }

    private func textStage(for item: ClipItem) -> some View {
        let fullText = item.text ?? item.displayPreview, lines = max(1, fullText.components(separatedBy: .newlines).count)
        return VStack(alignment: .leading, spacing: 14) {
            Text(fullText).font(.body).foregroundStyle(.primary).lineSpacing(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            HStack(spacing: 16) {
                Label("\(fullText.count) 字符", systemImage: "character.cursor.ibeam").contentTransition(.numericText())
                Label("\(lines) 行", systemImage: "text.alignleft").contentTransition(.numericText())
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(20).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }

    private func urlStage(for item: ClipItem) -> some View {
        let rawText = item.text ?? item.displayPreview
        return VStack(alignment: .leading, spacing: 16) {
            if let host = ClipFormatting.extractedHost(from: rawText) {
                HStack(spacing: 8) {
                    Image(systemName: "globe").font(.headline).foregroundStyle(Color.accentColor)
                    Text(host).font(.headline).foregroundStyle(.primary); Spacer()
                    if let url = URL(string: rawText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        Link(destination: url) {
                            Label("打开", systemImage: "arrow.up.right").font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor).padding(.horizontal, 12).padding(.vertical, 6).background(Color.accentColor.opacity(0.14), in: Capsule())
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.92))
                    }
                }
            }
            Text(rawText).font(.callout.monospaced()).foregroundStyle(Color.accentColor).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)

            if let cleaned = ClipFormatting.cleanedURLString(from: rawText) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("已检测到追踪参数 · 净化后链接", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button { triggerCleanURLCopy(for: item) } label: {
                            copyStatusCapsule(isCopied: copiedCleanURL, idleTitle: "复制", copiedTitle: "已复制",
                                              fg: copiedCleanURL ? .green : .accentColor, bg: copiedCleanURL ? .green.opacity(0.14) : .accentColor.opacity(0.12), hPad: 8, vPad: 4)
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.90)).clipAnim(ClipMotion.micro, reduceMotion, value: copiedCleanURL)
                    }
                    Text(cleaned).font(.footnote.monospaced()).foregroundStyle(.primary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12).background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(copiedCleanURL ? Color.green.opacity(0.35) : .clear, lineWidth: 1).allowsHitTesting(false) }
                .clipAnim(ClipMotion.gentle, reduceMotion, value: copiedCleanURL).transition(ClipTransition.disclosure(reduceMotion: reduceMotion))
            }
        }.padding(20).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }

    private func colorStage(for item: ClipItem) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let parsed = item.text.flatMap(ClipParsedColor.init(hexString:)) {
                let fg: Color = parsed.prefersDarkForeground ? .black : .white, isSwatchCopied = copiedColorFormat == "HEX"
                Button { onCopyCustomText(parsed.hexString, "已复制 HEX 色值"); withAnimation(micro) { copiedColorFormat = "HEX" } } label: {
                    ZStack(alignment: .bottomLeading) {
                        RoundedRectangle(cornerRadius: ClipMetrics.cardRadius).fill(parsed.swiftUIColor).frame(height: 156)
                            .overlay { RoundedRectangle(cornerRadius: ClipMetrics.cardRadius).strokeBorder(.primary.opacity(0.12), lineWidth: 1) }
                            .overlay(alignment: .topTrailing) {
                                copyStatusCapsule(isCopied: isSwatchCopied, idleTitle: "点按复制", copiedTitle: "已复制 HEX",
                                                  fg: fg.opacity(0.92), bg: parsed.prefersDarkForeground ? .black.opacity(0.10) : .white.opacity(0.18), hPad: 10, vPad: 5)
                                    .padding(14).clipAnim(ClipMotion.micro, reduceMotion, value: isSwatchCopied)
                            }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(parsed.hexString).font(.title2.monospaced().bold()).foregroundStyle(fg)
                            Text(parsed.rgbString).font(.caption.monospaced()).foregroundStyle(fg.opacity(0.8))
                        }.padding(18)
                    }
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.985)).hoverEffect(.highlight)

                VStack(spacing: 8) {
                    colorValueRow("HEX", value: parsed.hexString); colorValueRow("RGB", value: parsed.rgbString); colorValueRow("HSL", value: parsed.hslString)
                }
            } else { Text(item.displayPreview).font(.title3.monospaced().bold()) }
        }.padding(20).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }

    private func colorValueRow(_ label: String, value: String) -> some View {
        let isCopied = copiedColorFormat == label
        return Button { onCopyCustomText(value, "已复制 \(label) 色值"); withAnimation(micro) { copiedColorFormat = label } } label: {
            HStack(spacing: 10) {
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(isCopied ? Color.green : .secondary).frame(width: 40, alignment: .leading)
                Text(value).font(.callout.monospaced()).foregroundStyle(.primary); Spacer()
                HStack(spacing: 5) {
                    if isCopied { Text("已复制").font(.caption.weight(.semibold)).foregroundStyle(.green).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.85)) }
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc").font(.footnote.weight(.semibold))
                        .foregroundStyle(isCopied ? Color.green : Color.accentColor).clipSymbolReplace(reduceMotion)
                }
            }
            .padding(.horizontal, 14).frame(minHeight: ClipMetrics.minTouchTarget)
            .background { ZStack { RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemGroupedBackground)); RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(isCopied ? 0.12 : 0)) } }
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isCopied ? Color.green.opacity(0.38) : .clear, lineWidth: 1).allowsHitTesting(false) }
            .clipAnim(ClipMotion.micro, reduceMotion, value: isCopied)
        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.975)).hoverEffect(.highlight)
    }

    private func copyStatusCapsule(isCopied: Bool, idleTitle: String, copiedTitle: String, fg: Color, bg: Color, hPad: CGFloat, vPad: CGFloat) -> some View {
        HStack(spacing: 4) {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc").clipSymbolReplace(reduceMotion)
            Text(isCopied ? copiedTitle : idleTitle).contentTransition(.interpolate)
        }.font(.caption.weight(.semibold)).foregroundStyle(fg).padding(.horizontal, hPad).padding(.vertical, vPad).background(bg, in: Capsule())
    }

    private func imageStage(for item: ClipItem) -> some View {
        let hasImage = previewImage != nil, isPending = item.localMediaFileName == nil && item.remoteBlobID != nil
        return Button { onPreviewMedia(item) } label: {
            ZStack {
                if let previewImage {
                    Image(uiImage: previewImage).resizable().scaledToFit().frame(maxWidth: .infinity).frame(maxHeight: 380)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                } else {
                    RoundedRectangle(cornerRadius: ClipMetrics.cardRadius).fill(Color(.tertiarySystemFill)).frame(height: 240)
                    ZStack {
                        if isPending { ProgressView("正在加载图片…").transition(ClipTransition.pop(reduceMotion: reduceMotion)) }
                        else { Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary).transition(ClipTransition.pop(reduceMotion: reduceMotion)) }
                    }.clipAnim(ClipMotion.micro, reduceMotion, value: isPending)
                }
            }
            .clipAnim(ClipMotion.gentle, reduceMotion, value: hasImage).clipShape(RoundedRectangle(cornerRadius: ClipMetrics.cardRadius))
            .overlay(alignment: .bottomTrailing) {
                Label("全屏缩放", systemImage: "arrow.up.left.and.arrow.down.right").font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6).background(.black.opacity(0.6), in: Capsule())
                    .padding(12).opacity(hasImage ? 1 : 0.72).clipAnim(ClipMotion.gentle, reduceMotion, value: hasImage)
            }
        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.98)).hoverEffect(.highlight).padding(14).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }

    private func videoStage(for item: ClipItem) -> some View {
        let hasPlayer = inlinePlayer != nil
        return ZStack {
            Color(.tertiarySystemFill).frame(maxWidth: .infinity).frame(height: 320)
                .overlay {
                    if let previewImage {
                        Image(uiImage: previewImage).resizable().scaledToFill().transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                    }
                }.clipped().clipAnim(ClipMotion.gentle, reduceMotion, value: previewImage != nil)
                .overlay {
                    ZStack {
                        if loadingVideo {
                            ProgressView().tint(.white).padding(14).background(.black.opacity(0.5), in: Circle()).transition(ClipTransition.pop(reduceMotion: reduceMotion))
                        } else if !hasPlayer {
                            Button { onPreviewMedia(item) } label: {
                                Image(systemName: "play.fill").font(.title2.bold()).foregroundStyle(.white).padding(18).background(.black.opacity(0.6), in: Circle())
                            }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.92)).transition(ClipTransition.pop(reduceMotion: reduceMotion))
                        }
                    }.clipAnim(ClipMotion.micro, reduceMotion, value: loadingVideo)
                }
            if let inlinePlayer { VideoPlayer(player: inlinePlayer).transition(.opacity) }
        }
        .frame(maxWidth: .infinity).frame(height: 320).clipShape(RoundedRectangle(cornerRadius: ClipMetrics.cardRadius))
        .clipAnim(ClipMotion.smooth, reduceMotion, value: hasPlayer).padding(14).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }

    private func actionStrip(for item: ClipItem) -> some View {
        let primaryTitle: String = switch item.kind { case .video: "全屏播放视频"; case .image: "复制图片"; case .url: "复制链接"; case .color: "复制色值"; default: "复制文本" }
        return HStack(spacing: 10) {
            Button { if item.kind == .video { onPreviewMedia(item) } else { onCopy(item) } } label: {
                Label { Text(isRecentlyCopied ? "已复制到剪贴板" : primaryTitle).contentTransition(.interpolate) } icon: {
                    Image(systemName: isRecentlyCopied ? "checkmark" : (item.kind == .video ? "play.fill" : "doc.on.doc")).clipSymbolReplace(reduceMotion)
                }
                .font(.body.weight(.semibold)).foregroundStyle(.white).frame(maxWidth: .infinity).frame(minHeight: ClipMetrics.minTouchTarget)
                .background(isRecentlyCopied ? Color.green : Color.accentColor, in: RoundedRectangle(cornerRadius: ClipMetrics.controlRadius))
            }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.965)).keyboardShortcut("c", modifiers: .command)
                .clipAnim(ClipMotion.micro, reduceMotion, value: isRecentlyCopied)

            if item.kind == .url {
                Button { triggerCleanURLCopy(for: item) } label: {
                    Label { Text(copiedCleanURL ? "已净化复制" : "去追踪复制").contentTransition(.interpolate) } icon: {
                        Image(systemName: copiedCleanURL ? "checkmark" : "sparkles").clipSymbolReplace(reduceMotion)
                    }
                    .font(.body.weight(.medium)).foregroundStyle(copiedCleanURL ? Color.green : Color.accentColor)
                    .frame(minHeight: ClipMetrics.minTouchTarget).padding(.horizontal, 14)
                    .background(copiedCleanURL ? Color.green.opacity(0.14) : Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: ClipMetrics.controlRadius))
                    .overlay { RoundedRectangle(cornerRadius: ClipMetrics.controlRadius).strokeBorder(copiedCleanURL ? Color.green.opacity(0.35) : .clear, lineWidth: 1) }
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.95)).clipAnim(ClipMotion.micro, reduceMotion, value: copiedCleanURL)
            } else if item.kind == .image || item.kind == .video {
                Button { onPreviewMedia(item) } label: {
                    Label("全屏预览", systemImage: "arrow.up.left.and.arrow.down.right").font(.body.weight(.medium)).foregroundStyle(Color.accentColor)
                        .frame(minHeight: ClipMetrics.minTouchTarget).padding(.horizontal, 14).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: ClipMetrics.controlRadius))
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.95))
            }
        }
    }

    private func triggerCleanURLCopy(for item: ClipItem) {
        onCopyCleanURL(item); cleanURLCopyGeneration += 1; withAnimation(micro) { copiedCleanURL = true }
    }

    private func metadataCard(for item: ClipItem) -> some View {
        VStack(spacing: 12) {
            LabeledContent("来源设备") { Label(item.originDeviceName, systemImage: ClipFormatting.deviceSymbol(for: item.originDeviceName)).foregroundStyle(.secondary) }
            Divider(); LabeledContent("同步时间") { Text(item.createdAt, format: .dateTime.month().day().hour().minute().second()).foregroundStyle(.secondary).monospacedDigit() }
            if let s = item.formattedMediaSize { Divider(); LabeledContent("媒体大小") { Text(s).foregroundStyle(.secondary).monospacedDigit() } }
            if let f = item.mediaFileName { Divider(); LabeledContent("文件名") { Text(f).foregroundStyle(.secondary).lineLimit(1) } }
            Divider(); LabeledContent("安全保护") { Label("AES-256-GCM 端到端加密", systemImage: "lock.shield").font(.footnote).foregroundStyle(.secondary) }
        }.font(.subheadline).padding(18).clipCardSurface(cornerRadius: ClipMetrics.cardRadius)
    }
}
