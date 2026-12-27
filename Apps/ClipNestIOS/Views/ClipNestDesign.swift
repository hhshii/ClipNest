import ClipNestCore
import SwiftUI
import UIKit

enum ClipMotion {
    static let snappy = Animation.snappy(duration: 0.28, extraBounce: 0.06), smooth = Animation.smooth(duration: 0.34)
    static let bouncy = Animation.bouncy(duration: 0.38, extraBounce: 0.12), quick = Animation.snappy(duration: 0.18)
    static let tactile = Animation.interactiveSpring(response: 0.24, dampingFraction: 0.78, blendDuration: 0.08)
    static let fluid = Animation.spring(response: 0.38, dampingFraction: 0.86, blendDuration: 0.12)
    static let reorder = Animation.spring(response: 0.48, dampingFraction: 0.84, blendDuration: 0.12)
    static let micro = Animation.spring(response: 0.24, dampingFraction: 0.72, blendDuration: 0.06)
    static let gentle = Animation.easeOut(duration: 0.22)
    static func adaptive(_ animation: Animation, reduceMotion: Bool) -> Animation { reduceMotion ? .easeInOut(duration: 0.18) : animation }
}

enum ClipTransition {
    static func softScale(reduceMotion: Bool, scale: CGFloat = 0.96, anchor: UnitPoint = .center) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .scale(scale: scale, anchor: anchor).combined(with: .opacity),
                                              removal: .scale(scale: min(scale, 0.95), anchor: anchor).combined(with: .opacity))
    }
    static func card(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .scale(scale: 0.92).combined(with: .opacity), removal: .scale(scale: 0.88).combined(with: .opacity))
    }
    static func slideDown(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .top).combined(with: .scale(scale: 0.98, anchor: .top)).combined(with: .opacity),
                                              removal: .move(edge: .top).combined(with: .opacity))
    }
    static func pop(reduceMotion: Bool, scale: CGFloat = 0.72) -> AnyTransition { reduceMotion ? .opacity : .scale(scale: scale).combined(with: .opacity) }
    static func disclosure(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .top).combined(with: .scale(scale: 0.98, anchor: .top)).combined(with: .opacity),
                                              removal: .scale(scale: 0.98, anchor: .top).combined(with: .opacity))
    }
    static func banner(reduceMotion: Bool, edge: Edge = .bottom) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        switch edge {
        case .bottom: return .asymmetric(insertion: .offset(y: 12).combined(with: .scale(scale: 0.9, anchor: .bottom)).combined(with: .opacity),
                                         removal: .offset(y: 6).combined(with: .scale(scale: 0.94, anchor: .bottom)).combined(with: .opacity))
        case .top: return .asymmetric(insertion: .offset(y: -12).combined(with: .scale(scale: 0.94, anchor: .top)).combined(with: .opacity),
                                      removal: .offset(y: -6).combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .opacity))
        default: return .move(edge: edge).combined(with: .scale(scale: 0.94)).combined(with: .opacity)
        }
    }
}

enum ClipMetrics {
    static let minTouchTarget: CGFloat = 44, dockHeight: CGFloat = 44
    static let widgetRadius: CGFloat = 26, widgetHeight: CGFloat = 154, widgetMaxHeight: CGFloat = 260, widgetHeroHeight: CGFloat = 158
    static let heroRadius: CGFloat = 26, cardRadius: CGFloat = 20, controlRadius: CGFloat = 12
    static let mediaRadius: CGFloat = 14, swatchRadius: CGFloat = 14, detailReadableMaxWidth: CGFloat = 680
}

extension View {
    func clipAnim<V: Equatable>(_ animation: Animation, _ reduceMotion: Bool, value: V) -> some View {
        self.animation(ClipMotion.adaptive(animation, reduceMotion: reduceMotion), value: value)
    }
    func clipSymbolReplace(_ reduceMotion: Bool) -> some View {
        contentTransition(.symbolEffect(.replace.downUp)).symbolEffectsRemoved(reduceMotion)
    }
    func clipCardSurface(cornerRadius: CGFloat = ClipMetrics.cardRadius, accentTint: Color? = nil, isHighlighted: Bool = false) -> some View {
        modifier(ClipCardSurfaceModifier(cornerRadius: cornerRadius, accentTint: accentTint, isHighlighted: isHighlighted))
    }
}

struct ClipTimeSection: Identifiable, Equatable {
    enum Bucket: String, Hashable { case today = "今天", yesterday = "昨天", earlier = "更早" }
    let bucket: Bucket, items: [ClipItem]
    var id: Bucket { bucket }

    static func group(_ items: [ClipItem], calendar: Calendar = .current) -> [ClipTimeSection] {
        var today: [ClipItem] = [], yesterday: [ClipItem] = [], earlier: [ClipItem] = []
        for item in items {
            if calendar.isDateInToday(item.createdAt) { today.append(item) }
            else if calendar.isDateInYesterday(item.createdAt) { yesterday.append(item) }
            else { earlier.append(item) }
        }
        return [(.today, today), (.yesterday, yesterday), (.earlier, earlier)].compactMap { $1.isEmpty ? nil : ClipTimeSection(bucket: $0, items: $1) }
    }
}

enum ClipFormatting {
    private static let codePrefixes = [
        "git ", "swift ", "xcodebuild", "xcrun ", "npm ", "pnpm ", "brew ", "curl ", "docker ",
        "ssh ", "cd ", "ls ", "python", "func ", "struct ", "let ", "var ", "import ", "SELECT ", "{", "[",
    ]
    static func extractedHost(from raw: String?) -> String? {
        guard let raw, let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host, !host.isEmpty else { return nil }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }
    static func relativeTimeText(for date: Date, relativeTo now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 60 { return "刚刚" }
        let m = s / 60
        if m < 60 { return "\(m)分钟前" }
        let h = m / 60
        if h < 24 { let rem = m % 60; return rem > 0 ? "\(h)小时\(rem)分钟前" : "\(h)小时前" }
        return "\(h / 24)天前"
    }
    static func cleanedURLString(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let cleaned = ContentClassifier.cleanTrackingParameters(from: trimmed)
        return cleaned == trimmed ? nil : cleaned
    }
    static func deviceSymbol(for deviceName: String) -> String { ClipDeviceSymbol.systemName(for: deviceName) }
    static func kindDisplayName(for kind: ClipContentKind) -> String {
        switch kind { case .text: "文本"; case .url: "链接"; case .image: "图片"; case .video: "视频"; case .color: "颜色"; case .file: "文件" }
    }
    static func kindSymbol(for kind: ClipContentKind) -> String {
        switch kind { case .text: "text.alignleft"; case .url: "link"; case .image: "photo"; case .video: "video"; case .color: "paintpalette"; case .file: "doc" }
    }
    static func kindTint(for kind: ClipContentKind) -> Color {
        switch kind { case .text: .indigo; case .url: .blue; case .image: .teal; case .video: .purple; case .color: .pink; case .file: .orange }
    }
    static func looksLikeCode(_ text: String?) -> Bool {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, raw.prefix(261).count <= 260 else { return false }
        return codePrefixes.contains(where: raw.hasPrefix) || raw.contains(" --") || raw.contains(" && ") || raw.contains(" -> ") || (!raw.contains("://") && raw.contains("()"))
    }
}

struct ClipTileDisplayMeta: Equatable, Sendable {
    let previewText: String, hasNonWhitespaceText: Bool, host: String?, hasCleanableURL: Bool, parsedColor: ClipParsedColor?, isCodeTile: Bool
}

@MainActor
enum ClipTileMetaCache {
    private struct Key: Hashable { let id: UUID, hash: String, size: Int, textLength: Int }
    private static var cache: [Key: ClipTileDisplayMeta] = [:]

    static func meta(for item: ClipItem) -> ClipTileDisplayMeta {
        let key = Key(id: item.id, hash: item.contentHash, size: item.mediaByteSize ?? 0, textLength: item.text?.utf8.count ?? 0)
        if let hit = cache[key] { return hit }
        let computed = ClipTileDisplayMeta(
            previewText: item.previewSnippet(maxLength: 240),
            hasNonWhitespaceText: item.text?.contains(where: { !$0.isWhitespace }) ?? false,
            host: item.kind == .url ? ClipFormatting.extractedHost(from: item.text) : nil,
            hasCleanableURL: item.kind == .url && ClipFormatting.cleanedURLString(from: item.text) != nil,
            parsedColor: item.kind == .color ? item.text.flatMap(ClipParsedColor.init(hexString:)) : nil,
            isCodeTile: item.kind == .text && ClipFormatting.looksLikeCode(item.text)
        )
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        cache[key] = computed; return computed
    }
}

@MainActor
@Observable
final class SharedRelativeMinuteClock {
    static let shared = SharedRelativeMinuteClock()
    private(set) var now = Date()
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    private init() {
        tickTask = Task { [weak self] in
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)); guard !Task.isCancelled, let self else { return }; self.now = Date() }
        }
    }
}

struct RelativeTimeLabel: View {
    let date: Date
    private let clock = SharedRelativeMinuteClock.shared
    var body: some View { Text(ClipFormatting.relativeTimeText(for: date, relativeTo: clock.now)) }
}

typealias ClipParsedColor = HexColor

extension HexColor {
    var swiftUIColor: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
    private var rgbBytes: (Int, Int, Int) { (Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded())) }
    var hexString: String {
        let (r, g, b) = rgbBytes
        return alpha < 0.999 ? String(format: "#%02X%02X%02X%02X", r, g, b, Int((alpha * 255).rounded())) : String(format: "#%02X%02X%02X", r, g, b)
    }
    var rgbString: String {
        let (r, g, b) = rgbBytes
        return alpha < 0.999 ? String(format: "rgba(%d, %d, %d, %.2f)", r, g, b, alpha) : "rgb(\(r), \(g), \(b))"
    }
    var hslString: String {
        let maxC = max(red, green, blue), minC = min(red, green, blue), delta = maxC - minC, l = (maxC + minC) / 2.0
        var h = 0.0, s = 0.0
        if delta > 0.0001 {
            s = delta / (1.0 - abs(2.0 * l - 1.0))
            if maxC == red { h = 60.0 * (((green - blue) / delta).truncatingRemainder(dividingBy: 6.0)) }
            else if maxC == green { h = 60.0 * (((blue - red) / delta) + 2.0) } else { h = 60.0 * (((red - green) / delta) + 4.0) }
            if h < 0 { h += 360.0 }
        }
        return "hsl(\(Int(h.rounded()))°, \(Int((s * 100).rounded()))%, \(Int((l * 100).rounded()))%)"
    }
    var prefersDarkForeground: Bool {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return (0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)) > 0.42
    }
}

struct ClipCardSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = ClipMetrics.cardRadius, accentTint: Color? = nil, isHighlighted: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius), tint = accentTint ?? .clear
        let topOp = accentTint == nil ? 0.0 : (colorScheme == .dark ? 0.14 : 0.07)
        content
            .background {
                ZStack {
                    shape.fill(Color(.secondarySystemGroupedBackground))
                    shape.fill(LinearGradient(colors: [tint.opacity(topOp), tint.opacity(0)], startPoint: .topLeading, endPoint: .bottomTrailing)).opacity(accentTint == nil ? 0 : 1)
                }.clipAnim(ClipMotion.gentle, reduceMotion, value: accentTint)
            }
            .overlay {
                shape.strokeBorder(isHighlighted ? Color.accentColor.opacity(0.58) : Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), lineWidth: isHighlighted ? 1.5 : 0.75)
                    .allowsHitTesting(false).clipAnim(ClipMotion.gentle, reduceMotion, value: isHighlighted)
            }
            .shadow(color: isHighlighted ? Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12) : (colorScheme == .dark ? .clear : .black.opacity(0.045)),
                    radius: isHighlighted ? 12 : 10, x: 0, y: isHighlighted ? 4 : 3)
            .clipAnim(ClipMotion.gentle, reduceMotion, value: isHighlighted)
    }
}

struct LiveStatusDot: View {
    let isOnline: Bool; var size: CGFloat = 7, offlineColor: Color = .orange
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let color = isOnline ? .green : offlineColor
        ZStack {
            if !isOnline && !reduceMotion {
                PhaseAnimator([false, true]) { Circle().fill(color.opacity($0 ? 0 : 0.42)).frame(width: size, height: size).scaleEffect($0 ? 2.15 : 1.0) }
                    animation: { $0 ? .easeOut(duration: 1.55) : .easeInOut(duration: 0.9) }
            }
            Circle().fill(color).frame(width: size, height: size)
        }.frame(width: size + 4, height: size + 4).clipAnim(ClipMotion.gentle, reduceMotion, value: isOnline).accessibilityHidden(true)
    }
}

struct ScalePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97, pressedOpacity: Double = 0.88
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0).clipAnim(ClipMotion.tactile, reduceMotion, value: configuration.isPressed)
    }
}

struct CardPressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.965
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .brightness(configuration.isPressed ? (colorScheme == .dark ? 0.035 : -0.025) : 0)
            .clipAnim(ClipMotion.tactile, reduceMotion, value: configuration.isPressed)
    }
}

struct BottomFillMaskShape: Shape {
    var progress: CGFloat
    var animatableData: CGFloat { get { progress } set { progress = newValue } }
    func path(in rect: CGRect) -> Path {
        let c = min(max(progress, 0), 1); guard c > 0 else { return Path() }
        let h = rect.height * c; return Path(CGRect(x: 0, y: rect.height - h, width: rect.width, height: h))
    }
}

struct FullCardCopyVeil: View {
    let isCopied: Bool, title: String, subtitle: String?
    var cornerRadius: CGFloat = ClipMetrics.widgetRadius

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMounted = false
    @State private var visualCopied = false
    @State private var lastTitle = "已复制"
    @State private var lastSubtitle: String?
    @State private var haloExpanded = false
    @State private var copyGeneration = 0
    @State private var unmountTask: Task<Void, Never>?

    private var veilAnim: Animation {
        reduceMotion ? .easeInOut(duration: 0.18)
            : .spring(response: visualCopied ? 0.30 : 0.28, dampingFraction: visualCopied ? 0.90 : 0.94, blendDuration: 0.06)
    }

    var body: some View {
        Group { if isMounted || isCopied { mountedVeilContent } }
            .allowsHitTesting(false)
            .onChange(of: isCopied, initial: true) { _, nowCopied in
                unmountTask?.cancel(); unmountTask = nil
                if nowCopied {
                    lastTitle = title; lastSubtitle = subtitle; isMounted = true; copyGeneration &+= 1
                    withAnimation(veilAnim) { visualCopied = true }
                } else {
                    haloExpanded = false; withAnimation(veilAnim) { visualCopied = false }
                    if isMounted {
                        unmountTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(380))
                            if !Task.isCancelled, !isCopied { isMounted = false }
                        }
                    }
                }
            }
            .onChange(of: title) { _, v in if isCopied { lastTitle = v; copyGeneration &+= 1 } }
            .onChange(of: subtitle) { _, v in if isCopied { lastSubtitle = v } }
            .onDisappear { unmountTask?.cancel(); unmountTask = nil }
            .task(id: copyGeneration) {
                guard isCopied, !reduceMotion, copyGeneration > 0 else { return }
                haloExpanded = false; await Task.yield()
                if !Task.isCancelled, isCopied { withAnimation(.easeOut(duration: 0.54)) { haloExpanded = true } }
            }
    }

    private var mountedVeilContent: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.07, green: 0.50, blue: 0.24), Color(red: 0.12, green: 0.72, blue: 0.35), Color(red: 0.16, green: 0.80, blue: 0.41)],
                           startPoint: .bottom, endPoint: .top)
                .overlay(alignment: .top) { LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .bottom).frame(height: 28) }
            VStack(spacing: 6) {
                ZStack {
                    if !reduceMotion {
                        Circle().strokeBorder(.white.opacity(haloExpanded ? 0 : 0.55), lineWidth: 2)
                            .frame(width: 38, height: 38).scaleEffect(haloExpanded ? 1.85 : 0.85).opacity(visualCopied ? 1 : 0)
                    }
                    Image(systemName: "checkmark").font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(.white.opacity(0.24), in: Circle())
                        .scaleEffect(visualCopied || reduceMotion ? 1.0 : 0.62).offset(y: visualCopied || reduceMotion ? 0 : 8)
                        .clipAnim(ClipMotion.micro, reduceMotion, value: visualCopied)
                }.frame(width: 40, height: 40)
                VStack(spacing: 3) {
                    Text(lastTitle).font(.subheadline.bold()).foregroundStyle(.white).lineLimit(1).contentTransition(.opacity)
                    if let lastSubtitle, !lastSubtitle.isEmpty {
                        Text(lastSubtitle).font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1).padding(.horizontal, 12).contentTransition(.opacity)
                    }
                }
                .offset(y: visualCopied || reduceMotion ? 0 : 6)
                .clipAnim(ClipMotion.gentle, reduceMotion, value: lastTitle)
                .clipAnim(ClipMotion.gentle, reduceMotion, value: lastSubtitle)
                .clipAnim(ClipMotion.fluid, reduceMotion, value: visualCopied)
            }.padding(.horizontal, 8).opacity(visualCopied ? 1 : 0).clipAnim(ClipMotion.gentle, reduceMotion, value: visualCopied)
        }
        .mask { BottomFillMaskShape(progress: reduceMotion ? 1 : (visualCopied ? 1 : 0)).animation(veilAnim, value: visualCopied) }
        .opacity(reduceMotion ? (visualCopied ? 1 : 0) : 1)
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : nil, value: visualCopied)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}
