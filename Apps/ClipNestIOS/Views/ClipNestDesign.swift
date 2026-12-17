import ClipNestCore
import SwiftUI
import UIKit

// MARK: - Design Tokens & Motion System

enum ClipMotion {
    // Existing tokens (preserved for full backward compatibility)
    static let snappy = Animation.snappy(duration: 0.28, extraBounce: 0.06)
    static let smooth = Animation.smooth(duration: 0.34)
    static let bouncy = Animation.bouncy(duration: 0.38, extraBounce: 0.12)
    static let quick = Animation.snappy(duration: 0.18)

    // 120Hz ProMotion physical spring & curve tokens
    /// Fast, velocity-preserving interactive spring for taps, presses, and direct manipulation.
    static let tactile = Animation.interactiveSpring(response: 0.24, dampingFraction: 0.78, blendDuration: 0.08)
    /// Buttery physical spring for expansions, disclosures, search bar, layout changes, and toast morphing.
    static let fluid = Animation.spring(response: 0.38, dampingFraction: 0.86, blendDuration: 0.12)
    /// Silky physical spring for grid card reordering and copy-to-top promotion.
    static let reorder = Animation.spring(response: 0.48, dampingFraction: 0.84, blendDuration: 0.12)
    /// Crisp micro-spring for badges, pins, checkmarks, icon flips, and selection indicators.
    static let micro = Animation.spring(response: 0.24, dampingFraction: 0.72, blendDuration: 0.06)
    /// Smooth ease-out curve for crossfades, thumbnail reveals, and color/opacity shifts.
    static let gentle = Animation.easeOut(duration: 0.22)

    static func adaptive(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : animation
    }
}

enum ClipTransition {
    /// Soft scale + opacity for view swaps, empty states, and container crossfades.
    static func softScale(
        reduceMotion: Bool,
        scale: CGFloat = 0.96,
        anchor: UnitPoint = .center
    ) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: scale, anchor: anchor).combined(with: .opacity),
            removal: .scale(scale: min(scale, 0.95), anchor: anchor).combined(with: .opacity)
        )
    }

    /// Grid card insertion and removal transition (GPU-composited transform + opacity).
    static func card(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.92, anchor: .center).combined(with: .opacity),
            removal: .scale(scale: 0.88, anchor: .center).combined(with: .opacity)
        )
    }

    /// Top-edge slide + subtle scale + opacity for search bars, filter strips, and inline warnings.
    static func slideDown(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .top)
                .combined(with: .scale(scale: 0.98, anchor: .top))
                .combined(with: .opacity),
            removal: .move(edge: .top)
                .combined(with: .opacity)
        )
    }

    /// Crisp pop transition for badges, pin icons, clear buttons, and micro controls.
    static func pop(reduceMotion: Bool, scale: CGFloat = 0.72) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .scale(scale: scale).combined(with: .opacity)
    }

    /// Smooth vertical disclosure for settings sub-rows, expanded panels, and preview strips.
    static func disclosure(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .top)
                .combined(with: .scale(scale: 0.98, anchor: .top))
                .combined(with: .opacity),
            removal: .scale(scale: 0.98, anchor: .top)
                .combined(with: .opacity)
        )
    }

    /// Floating banner / toast transition anchored to a screen edge.
    static func banner(reduceMotion: Bool, edge: Edge = .bottom) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        switch edge {
        case .bottom:
            return .asymmetric(
                insertion: .offset(y: 12)
                    .combined(with: .scale(scale: 0.9, anchor: .bottom))
                    .combined(with: .opacity),
                removal: .offset(y: 6)
                    .combined(with: .scale(scale: 0.94, anchor: .bottom))
                    .combined(with: .opacity)
            )
        case .top:
            return .asymmetric(
                insertion: .offset(y: -12)
                    .combined(with: .scale(scale: 0.94, anchor: .top))
                    .combined(with: .opacity),
                removal: .offset(y: -6)
                    .combined(with: .scale(scale: 0.96, anchor: .top))
                    .combined(with: .opacity)
            )
        default:
            return .move(edge: edge)
                .combined(with: .scale(scale: 0.94))
                .combined(with: .opacity)
        }
    }
}

enum ClipMetrics {
    static let minTouchTarget: CGFloat = 44
    static let dockHeight: CGFloat = 44
    static let widgetRadius: CGFloat = 26
    static let widgetHeight: CGFloat = 154
    static let widgetHeroHeight: CGFloat = 158
    static let heroRadius: CGFloat = 26
    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 12
    static let mediaRadius: CGFloat = 14
    static let swatchRadius: CGFloat = 14
    static let detailReadableMaxWidth: CGFloat = 680
}

// MARK: - Time Grouping

struct ClipTimeSection: Identifiable, Equatable {
    enum Bucket: String, Hashable {
        case today = "今天"
        case yesterday = "昨天"
        case earlier = "更早"
    }

    let bucket: Bucket
    let items: [ClipItem]
    var id: Bucket { bucket }

    static func group(_ items: [ClipItem], calendar: Calendar = .current) -> [ClipTimeSection] {
        var today: [ClipItem] = []
        var yesterday: [ClipItem] = []
        var earlier: [ClipItem] = []

        for item in items {
            if calendar.isDateInToday(item.createdAt) {
                today.append(item)
            } else if calendar.isDateInYesterday(item.createdAt) {
                yesterday.append(item)
            } else {
                earlier.append(item)
            }
        }

        var sections: [ClipTimeSection] = []
        if !today.isEmpty { sections.append(ClipTimeSection(bucket: .today, items: today)) }
        if !yesterday.isEmpty { sections.append(ClipTimeSection(bucket: .yesterday, items: yesterday)) }
        if !earlier.isEmpty { sections.append(ClipTimeSection(bucket: .earlier, items: earlier)) }
        return sections
    }
}

// MARK: - Shared Formatting & Color Parsing

enum ClipFormatting {
    static func extractedHost(from raw: String?) -> String? {
        guard let raw,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    /// Human-readable relative time:
    /// - < 1 min: "刚刚"
    /// - < 1 hour: "X分钟前"
    /// - < 24 hours: "X小时Y分钟前" (or "X小时前")
    /// - >= 1 day: "X天前"
    static func relativeTimeText(for date: Date, relativeTo now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return "刚刚"
        }
        let totalMinutes = seconds / 60
        if totalMinutes < 60 {
            return "\(totalMinutes)分钟前"
        }
        let totalHours = totalMinutes / 60
        if totalHours < 24 {
            let remainingMinutes = totalMinutes % 60
            if remainingMinutes > 0 {
                return "\(totalHours)小时\(remainingMinutes)分钟前"
            }
            return "\(totalHours)小时前"
        }
        let days = totalHours / 24
        return "\(days)天前"
    }

    static func cleanedURLString(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleaned = ContentClassifier.cleanTrackingParameters(from: trimmed)
        return cleaned == trimmed ? nil : cleaned
    }

    static func deviceSymbol(for deviceName: String) -> String {
        let lower = deviceName.lowercased()
        if lower.contains("ipad") {
            return "ipad"
        }
        if lower.contains("iphone") {
            return "iphone"
        }
        if lower.contains("macbook") {
            return "laptopcomputer"
        }
        if lower.contains("mac") || lower.contains("imac") {
            return "desktopcomputer"
        }
        return "laptopcomputer.and.iphone"
    }

    static func kindDisplayName(for kind: ClipContentKind) -> String {
        switch kind {
        case .text: return "文本"
        case .url: return "链接"
        case .image: return "图片"
        case .video: return "视频"
        case .color: return "颜色"
        case .file: return "文件"
        }
    }

    static func kindSymbol(for kind: ClipContentKind) -> String {
        switch kind {
        case .text: return "text.alignleft"
        case .url: return "link"
        case .image: return "photo"
        case .video: return "video"
        case .color: return "paintpalette"
        case .file: return "doc"
        }
    }

    static func kindTint(for kind: ClipContentKind) -> Color {
        switch kind {
        case .text: return .indigo
        case .url: return .blue
        case .image: return .teal
        case .video: return .purple
        case .color: return .pink
        case .file: return .orange
        }
    }

    /// Lightweight heuristic for CLI commands or code-like snippets so they render in a crisp monospaced block.
    static func looksLikeCode(_ text: String?) -> Bool {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 260 else {
            return false
        }
        let prefixes = ["git ", "swift ", "xcodebuild", "xcrun ", "npm ", "pnpm ", "brew ", "curl ", "docker ", "ssh ", "cd ", "ls ", "python", "func ", "struct ", "let ", "var ", "import ", "SELECT ", "{", "["]
        if prefixes.contains(where: { raw.hasPrefix($0) }) {
            return true
        }
        if raw.contains(" --") || raw.contains(" && ") || raw.contains(" -> ") || (raw.contains("://") == false && raw.contains("()")) {
            return true
        }
        return false
    }
}

/// Precomputed display metadata for a `ClipItem` so 120fps grid scrolling never
/// re-parses `URLComponents`, hex colors, long text snippets, or code heuristics inside `body`.
struct ClipTileDisplayMeta: Equatable, Sendable {
    let previewText: String
    let hasNonWhitespaceText: Bool
    let host: String?
    let hasCleanableURL: Bool
    let parsedColor: ClipParsedColor?
    let isCodeTile: Bool
}

@MainActor
enum ClipTileMetaCache {
    private struct Key: Hashable {
        let id: UUID
        let hash: String
        let size: Int
    }

    private static var cache: [Key: ClipTileDisplayMeta] = [:]

    static func meta(for item: ClipItem) -> ClipTileDisplayMeta {
        let key = Key(id: item.id, hash: item.contentHash, size: item.mediaByteSize ?? 0)
        if let hit = cache[key] { return hit }
        let previewText = item.previewSnippet(maxLength: 240)
        let hasNonWhitespaceText = item.text?.contains(where: { !$0.isWhitespace }) ?? false
        let host = item.kind == .url ? ClipFormatting.extractedHost(from: item.text) : nil
        let hasCleanableURL = item.kind == .url && ClipFormatting.cleanedURLString(from: item.text) != nil
        let parsedColor: ClipParsedColor? = (item.kind == .color) ? item.text.flatMap(ClipParsedColor.init(hexString:)) : nil
        let isCodeTile = item.kind == .text && ClipFormatting.looksLikeCode(item.text)
        let computed = ClipTileDisplayMeta(
            previewText: previewText,
            hasNonWhitespaceText: hasNonWhitespaceText,
            host: host,
            hasCleanableURL: hasCleanableURL,
            parsedColor: parsedColor,
            isCodeTile: isCodeTile
        )
        if cache.count > 512 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = computed
        return computed
    }
}

/// Single shared minute clock so 20+ visible cards share ONE 60-second timer
/// instead of spawning 20 independent `TimelineView` schedulers.
@MainActor
@Observable
final class SharedRelativeMinuteClock {
    static let shared = SharedRelativeMinuteClock()
    private(set) var now: Date = Date()
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    private init() {
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.now = Date()
            }
        }
    }
}

/// Narrow leaf view for relative timestamps driven by `SharedRelativeMinuteClock` so periodic
/// minute ticks NEVER invalidate the parent grid, cards, or thumbnails.
struct RelativeTimeLabel: View {
    let date: Date
    private let clock = SharedRelativeMinuteClock.shared

    var body: some View {
        Text(ClipFormatting.relativeTimeText(for: date, relativeTo: clock.now))
    }
}

struct ClipParsedColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var hexString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        if alpha < 0.999 {
            let a = Int((alpha * 255).rounded())
            return String(format: "#%02X%02X%02X%02X", r, g, b, a)
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    var rgbString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        if alpha < 0.999 {
            return String(format: "rgba(%d, %d, %d, %.2f)", r, g, b, alpha)
        }
        return "rgb(\(r), \(g), \(b))"
    }

    var hslString: String {
        let maxC = max(red, green, blue)
        let minC = min(red, green, blue)
        let delta = maxC - minC
        let lightness = (maxC + minC) / 2.0

        var hue = 0.0
        var saturation = 0.0
        if delta > 0.0001 {
            saturation = delta / (1.0 - abs(2.0 * lightness - 1.0))
            if maxC == red {
                hue = 60.0 * (((green - blue) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == green {
                hue = 60.0 * (((blue - red) / delta) + 2.0)
            } else {
                hue = 60.0 * (((red - green) / delta) + 4.0)
            }
            if hue < 0 { hue += 360.0 }
        }
        return "hsl(\(Int(hue.rounded()))°, \(Int((saturation * 100).rounded()))%, \(Int((lightness * 100).rounded()))%)"
    }

    /// Relative luminance (WCAG) so foreground text on top of a swatch stays readable.
    var prefersDarkForeground: Bool {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
        return luminance > 0.42
    }

    init?(hexString: String) {
        let cleaned = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            self.red = Double((value >> 16) & 0xFF) / 255.0
            self.green = Double((value >> 8) & 0xFF) / 255.0
            self.blue = Double(value & 0xFF) / 255.0
            self.alpha = 1.0
        } else {
            self.red = Double((value >> 24) & 0xFF) / 255.0
            self.green = Double((value >> 16) & 0xFF) / 255.0
            self.blue = Double((value >> 8) & 0xFF) / 255.0
            self.alpha = Double(value & 0xFF) / 255.0
        }
    }
}

// MARK: - Tactile Card Surface

struct ClipCardSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = ClipMetrics.cardRadius
    var accentTint: Color? = nil
    var isHighlighted: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        let resolvedTint = accentTint ?? .clear
        let tintTopOpacity = accentTint == nil ? 0.0 : (colorScheme == .dark ? 0.14 : 0.07)
        let surfaceAnim = ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)

        content
            .background {
                ZStack {
                    shape
                        .fill(Color(.secondarySystemGroupedBackground))

                    shape
                        .fill(
                            LinearGradient(
                                colors: [
                                    resolvedTint.opacity(tintTopOpacity),
                                    resolvedTint.opacity(0.0),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .opacity(accentTint == nil ? 0 : 1)
                }
                .animation(surfaceAnim, value: accentTint)
            }
            .overlay {
                shape
                    .strokeBorder(
                        isHighlighted
                            ? Color.accentColor.opacity(0.58)
                            : Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06),
                        lineWidth: isHighlighted ? 1.5 : 0.75
                    )
                    .allowsHitTesting(false)
                    .animation(surfaceAnim, value: isHighlighted)
            }
            .shadow(
                color: isHighlighted
                    ? Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12)
                    : (colorScheme == .dark ? .clear : .black.opacity(0.045)),
                radius: isHighlighted ? 12 : 10,
                x: 0,
                y: isHighlighted ? 4 : 3
            )
            .animation(surfaceAnim, value: isHighlighted)
    }
}

extension View {
    func clipCardSurface(
        cornerRadius: CGFloat = ClipMetrics.cardRadius,
        accentTint: Color? = nil,
        isHighlighted: Bool = false
    ) -> some View {
        modifier(
            ClipCardSurfaceModifier(
                cornerRadius: cornerRadius,
                accentTint: accentTint,
                isHighlighted: isHighlighted
            )
        )
    }
}

// MARK: - Reusable Micro-Interaction Views

/// Subtle breathing status dot indicating live sync connectivity.
/// Remains calm and completely static when Reduce Motion is enabled or when offline.
struct LiveStatusDot: View {
    let isOnline: Bool
    var size: CGFloat = 7
    var offlineColor: Color = .orange

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dotColor: Color {
        isOnline ? .green : offlineColor
    }

    var body: some View {
        ZStack {
            // Only pulse when reconnecting/offline; keep stable online state zero-overhead (no continuous PhaseAnimator).
            if !isOnline && !reduceMotion {
                PhaseAnimator([false, true]) { expanded in
                    Circle()
                        .fill(dotColor.opacity(expanded ? 0 : 0.42))
                        .frame(width: size, height: size)
                        .scaleEffect(expanded ? 2.15 : 1.0)
                } animation: { expanded in
                    expanded ? .easeOut(duration: 1.55) : .easeInOut(duration: 0.9)
                }
            }

            Circle()
                .fill(dotColor)
                .frame(width: size, height: size)
        }
        .frame(width: size + 4, height: size + 4)
        .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: isOnline)
        .accessibilityHidden(true)
    }
}

/// Lightweight tactile spring press feedback for custom glass and card controls.
struct ScalePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    var pressedOpacity: Double = 0.88
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(
                ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Scroll-safe tactile spring press feedback tailored for full Bento widget cards.
/// Delivers physical 0.965 compression and subtle luminance shift without competing
/// against `ScrollView` drag gestures.
struct CardPressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.965
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed
        configuration.label
            .scaleEffect(isPressed && !reduceMotion ? pressedScale : 1.0)
            .brightness(isPressed ? (colorScheme == .dark ? 0.035 : -0.025) : 0)
            .animation(
                ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion),
                value: isPressed
            )
    }
}

/// Animatable bottom-anchored rectangle mask:
/// rises from bottom to top on enter (0 -> 1) and drains from top to bottom on exit (1 -> 0).
struct BottomFillMaskShape: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = min(max(progress, 0), 1)
        guard clamped > 0 else { return Path() }
        let filledHeight = rect.height * clamped
        return Path(CGRect(x: 0, y: rect.height - filledHeight, width: rect.width, height: filledHeight))
    }
}

/// Full-card copy confirmation overlay:
/// fills the entire widget tile from bottom to top on copy, pops a spring checkmark with
/// a luminous halo pulse, crossfades title/subtitle updates cleanly, and drains smoothly
/// from top to bottom with full velocity-preserving interruptibility.
/// Zero layout shift; degrades gracefully to a smooth opacity fade when Reduce Motion is enabled.
struct FullCardCopyVeil: View {
    let isCopied: Bool
    let title: String
    let subtitle: String?
    var cornerRadius: CGFloat = ClipMetrics.widgetRadius

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMounted = false
    @State private var visualCopied = false
    @State private var lastTitle = "已复制"
    @State private var lastSubtitle: String?
    @State private var haloExpanded = false
    @State private var copyGeneration = 0
    @State private var unmountTask: Task<Void, Never>?

    private var veilAnimation: Animation {
        if reduceMotion {
            return .easeInOut(duration: 0.18)
        }
        return visualCopied
            ? .spring(response: 0.30, dampingFraction: 0.90, blendDuration: 0.06)
            : .spring(response: 0.28, dampingFraction: 0.94, blendDuration: 0.06)
    }

    var body: some View {
        // Lazily mount the gradient + offscreen mask subtree ONLY while actively copied or draining out,
        // eliminating offscreen mask passes and halving layer count across all idle grid cards.
        Group {
            if isMounted || isCopied {
                mountedVeilContent
            }
        }
        .allowsHitTesting(false)
        .onChange(of: isCopied, initial: true) { _, nowCopied in
            unmountTask?.cancel()
            unmountTask = nil
            if nowCopied {
                lastTitle = title
                lastSubtitle = subtitle
                isMounted = true
                copyGeneration &+= 1
                withAnimation(veilAnimation) {
                    visualCopied = true
                }
            } else {
                haloExpanded = false
                withAnimation(veilAnimation) {
                    visualCopied = false
                }
                if isMounted {
                    unmountTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        guard !Task.isCancelled, !isCopied else { return }
                        isMounted = false
                    }
                }
            }
        }
        .onChange(of: title) { _, newTitle in
            if isCopied {
                lastTitle = newTitle
                copyGeneration &+= 1
            }
        }
        .onChange(of: subtitle) { _, newSubtitle in
            if isCopied {
                lastSubtitle = newSubtitle
            }
        }
        .task(id: copyGeneration) {
            guard isCopied, !reduceMotion, copyGeneration > 0 else { return }
            haloExpanded = false
            await Task.yield()
            guard !Task.isCancelled, isCopied else { return }
            withAnimation(.easeOut(duration: 0.54)) {
                haloExpanded = true
            }
        }
    }

    private var mountedVeilContent: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.07, green: 0.50, blue: 0.24),
                    Color(red: 0.12, green: 0.72, blue: 0.35),
                    Color(red: 0.16, green: 0.80, blue: 0.41),
                ],
                startPoint: .bottom,
                endPoint: .top
            )
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [.white.opacity(0.22), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 28)
            }

            VStack(spacing: 6) {
                ZStack {
                    if !reduceMotion {
                        Circle()
                            .strokeBorder(.white.opacity(haloExpanded ? 0 : 0.55), lineWidth: 2)
                            .frame(width: 38, height: 38)
                            .scaleEffect(haloExpanded ? 1.85 : 0.85)
                            .opacity(visualCopied ? 1 : 0)
                    }

                    Image(systemName: "checkmark")
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.24), in: Circle())
                        .scaleEffect(visualCopied || reduceMotion ? 1.0 : 0.62)
                        .offset(y: visualCopied || reduceMotion ? 0 : 8)
                        .animation(
                            ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion),
                            value: visualCopied
                        )
                }
                .frame(width: 40, height: 40)

                VStack(spacing: 3) {
                    Text(lastTitle)
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .contentTransition(.opacity)

                    if let lastSubtitle, !lastSubtitle.isEmpty {
                        Text(lastSubtitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .contentTransition(.opacity)
                    }
                }
                .offset(y: visualCopied || reduceMotion ? 0 : 6)
                .animation(
                    ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                    value: lastTitle
                )
                .animation(
                    ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                    value: lastSubtitle
                )
                .animation(
                    ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
                    value: visualCopied
                )
            }
            .padding(.horizontal, 8)
            .opacity(visualCopied ? 1 : 0)
            .animation(
                ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                value: visualCopied
            )
        }
        .mask {
            BottomFillMaskShape(progress: reduceMotion ? 1 : (visualCopied ? 1 : 0))
                .animation(veilAnimation, value: visualCopied)
        }
        .opacity(reduceMotion ? (visualCopied ? 1 : 0) : 1)
        .animation(
            reduceMotion ? .easeInOut(duration: 0.18) : nil,
            value: visualCopied
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}
