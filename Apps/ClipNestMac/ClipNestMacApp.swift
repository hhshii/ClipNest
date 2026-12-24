import AppKit
import ClipNestCore
import ImageIO
import Network
import OSLog
import ServiceManagement
import SwiftUI

private let syncLogger = Logger(subsystem: "app.fawen.clipnest", category: "mac-sync")

// MARK: - Unified Mac Motion System

private enum MacClipMotion {
    static let tactile = Animation.interactiveSpring(response: 0.22, dampingFraction: 0.78, blendDuration: 0.08)
    static let snappy = Animation.snappy(duration: 0.24, extraBounce: 0.06)
    static let fluid = Animation.spring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.10)
    static let smooth = Animation.smooth(duration: 0.28)
    static let micro = Animation.spring(response: 0.20, dampingFraction: 0.74, blendDuration: 0.05)
    static let reorder = Animation.spring(response: 0.38, dampingFraction: 0.84, blendDuration: 0.12)
    static let hoverIn = Animation.easeOut(duration: 0.13)
    static let hoverOut = Animation.easeInOut(duration: 0.18)

    static func adaptive(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : animation
    }

    static func hover(_ isHovered: Bool, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.12) : (isHovered ? hoverIn : hoverOut)
    }

    @MainActor
    static var systemReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    @MainActor
    static func systemAdaptive(_ animation: Animation) -> Animation {
        adaptive(animation, reduceMotion: systemReduceMotion)
    }
}

private enum MacClipTransition {
    static func disclosure(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.98, anchor: .top))
                .combined(with: .offset(y: -4)),
            removal: .opacity
                .combined(with: .scale(scale: 0.98, anchor: .top))
        )
    }

    static func card(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.96, anchor: .top))
                .combined(with: .offset(y: -6)),
            removal: .opacity
                .combined(with: .scale(scale: 0.94, anchor: .center))
        )
    }

    static func banner(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.97, anchor: .top))
                .combined(with: .offset(y: -5)),
            removal: .opacity
                .combined(with: .scale(scale: 0.97, anchor: .bottom))
                .combined(with: .offset(y: 4))
        )
    }

    static func pop(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .opacity.combined(with: .scale(scale: 0.84))
    }

    static func pageSwitch(leading: Bool, reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        let offset: CGFloat = leading ? -14 : 14
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(x: offset))
                .combined(with: .scale(scale: 0.985)),
            removal: .opacity
                .combined(with: .offset(x: -offset * 0.6))
                .combined(with: .scale(scale: 0.985))
        )
    }
}

private extension View {
    @ViewBuilder
    func macMatchedGeometry<ID: Hashable>(
        id: ID,
        in namespace: Namespace.ID,
        enabled: Bool
    ) -> some View {
        if enabled {
            self.matchedGeometryEffect(id: id, in: namespace)
        } else {
            self
        }
    }

    func macSymbolReplace(reduceMotion: Bool) -> some View {
        self
            .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace.downUp))
            .symbolEffectsRemoved(reduceMotion)
    }
}

// MARK: - Tactile Pointer Hover & Press Button Styles

private struct MacScalePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    var hoverFillOpacity: Double = 0
    var hoverTint: Color = .primary
    var cornerRadius: CGFloat = 6
    var horizontalPadding: CGFloat = 0
    var verticalPadding: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        MacScalePressBody(
            configuration: configuration,
            pressedScale: pressedScale,
            hoverFillOpacity: hoverFillOpacity,
            hoverTint: hoverTint,
            cornerRadius: cornerRadius,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        )
    }

    private struct MacScalePressBody: View {
        let configuration: Configuration
        let pressedScale: CGFloat
        let hoverFillOpacity: Double
        let hoverTint: Color
        let cornerRadius: CGFloat
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat

        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background {
                    if hoverFillOpacity > 0 {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(hoverTint.opacity(backgroundOpacity))
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? pressedScale : 1.0)
                .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.84 : 1.0))
                .animation(MacClipMotion.hover(isHovered, reduceMotion: reduceMotion), value: isHovered)
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.tactile, reduceMotion: reduceMotion),
                    value: configuration.isPressed
                )
                .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: isEnabled)
                .onHover { hovering in
                    isHovered = hovering
                }
        }

        private var backgroundOpacity: Double {
            guard isEnabled else { return 0 }
            if configuration.isPressed {
                return min(hoverFillOpacity * 1.45, 0.24)
            }
            return isHovered ? hoverFillOpacity : 0
        }
    }
}

private struct MacActionButtonStyle: ButtonStyle {
    enum Emphasis {
        case secondary
        case prominent
    }

    var emphasis: Emphasis = .secondary
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        MacActionButtonBody(configuration: configuration, emphasis: emphasis, compact: compact)
    }

    private struct MacActionButtonBody: View {
        let configuration: Configuration
        let emphasis: Emphasis
        let compact: Bool

        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let cornerRadius: CGFloat = compact ? 5 : 6.5
            configuration.label
                .font(compact ? .caption2.weight(.medium) : .caption.weight(.medium))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, compact ? 3 : 4.5)
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.75)
                }
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .scaleEffect(configuration.isPressed && !reduceMotion && isEnabled ? 0.955 : 1.0)
                .opacity(isEnabled ? 1.0 : 0.45)
                .animation(MacClipMotion.hover(isHovered, reduceMotion: reduceMotion), value: isHovered)
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.tactile, reduceMotion: reduceMotion),
                    value: configuration.isPressed
                )
                .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: isEnabled)
                .onHover { hovering in
                    isHovered = hovering
                }
        }

        private var foregroundColor: Color {
            switch emphasis {
            case .prominent:
                return .white
            case .secondary:
                return .primary
            }
        }

        private var backgroundColor: Color {
            switch emphasis {
            case .prominent:
                if configuration.isPressed { return Color.accentColor.opacity(0.82) }
                return isHovered && isEnabled ? Color.accentColor.opacity(0.92) : Color.accentColor
            case .secondary:
                if configuration.isPressed { return Color.primary.opacity(0.14) }
                return Color.primary.opacity(isHovered && isEnabled ? 0.105 : 0.06)
            }
        }

        private var borderColor: Color {
            switch emphasis {
            case .prominent:
                return Color.white.opacity(isHovered && isEnabled ? 0.22 : 0.12)
            case .secondary:
                return Color.primary.opacity(isHovered && isEnabled ? 0.16 : 0.09)
            }
        }
    }
}

/// Subtle breathing status dot indicating active or connecting channels.
/// Stays completely static under Reduce Motion or when inactive.
private struct MacLiveStatusDot: View {
    let color: Color
    let isPulsing: Bool
    var size: CGFloat = 6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if isPulsing && !reduceMotion {
                PhaseAnimator([false, true]) { expanded in
                    Circle()
                        .fill(color.opacity(expanded ? 0 : 0.42))
                        .frame(width: size, height: size)
                        .scaleEffect(expanded ? 2.2 : 1.0)
                } animation: { expanded in
                    expanded ? .easeOut(duration: 1.55) : .easeInOut(duration: 0.9)
                }
            }

            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size + 4, height: size + 4)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: color)
        .accessibilityHidden(true)
    }
}

// MARK: - Isolated Per-Item Thumbnail Slot & Async Downsampling

@MainActor
@Observable
final class MacThumbnailSlot {
    var image: NSImage?

    init(image: NSImage? = nil) {
        self.image = image
    }
}

/// Isolated per-row copy highlight state so copying one row ONLY invalidates that single row
/// instead of forcing `MacClipboardListView` and every visible row to re-evaluate.
@MainActor
@Observable
final class MacRowCopiedSlot {
    var isCopied: Bool = false
}

private struct MacClipRowDisplayMeta: Equatable {
    let previewText: String
    let timeText: String
    let parsedColor: HexColor?
}

@MainActor
private enum MacRowDisplayMetaCache {
    private struct Key: Hashable {
        let id: UUID
        let hash: String
        let sec: Int
        let size: Int
        /// Changes when OCR text is attached to an image later, which keeps `contentHash` unchanged.
        let textLength: Int
        let isToday: Bool
        let isYesterday: Bool
    }

    private static var cache: [Key: MacClipRowDisplayMeta] = [:]
    private static var searchCache: [Key: String] = [:]
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    private static func key(for item: ClipItem) -> Key {
        Key(
            id: item.id,
            hash: item.contentHash,
            sec: Int(item.createdAt.timeIntervalSince1970),
            size: item.mediaByteSize ?? 0,
            textLength: item.text?.utf8.count ?? 0,
            isToday: Calendar.current.isDateInToday(item.createdAt),
            isYesterday: Calendar.current.isDateInYesterday(item.createdAt)
        )
    }

    private static func timeText(for item: ClipItem, key: Key) -> String {
        let time = timeFormatter.string(from: item.createdAt)
        if key.isToday { return time }
        if key.isYesterday { return "昨天 \(time)" }
        return dateFormatter.string(from: item.createdAt)
    }

    static func meta(for item: ClipItem) -> MacClipRowDisplayMeta {
        let k = key(for: item)
        if let hit = cache[k] { return hit }
        let computed = MacClipRowDisplayMeta(
            previewText: item.previewSnippet(maxLength: 200),
            timeText: timeText(for: item, key: k),
            parsedColor: item.kind == .color ? item.text.flatMap(HexColor.init(hexString:)) : nil
        )
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        cache[k] = computed
        return computed
    }

    /// Computed lazily ONLY while searching so normal scrolling/syncing does zero lowercasing.
    static func matchesSearch(_ item: ClipItem, query: String) -> Bool {
        let k = key(for: item)
        if let haystack = searchCache[k] { return haystack.contains(query) }
        let preview = meta(for: item).previewText
        let haystack = [item.text?.lowercased() ?? "", preview.lowercased(), item.originDeviceName.lowercased(), item.tags.joined(separator: " ").lowercased()].joined(separator: "\n")
        if searchCache.count > 512 { searchCache.removeAll(keepingCapacity: true) }
        searchCache[k] = haystack
        return haystack.contains(query)
    }
}

private enum MacThumbnailDecoder {
    /// Decodes a memory-efficient downsampled `CGImage` off the main thread.
    static func decodeThumbnailCGImage(from data: Data, maxPixelSize: Int = 132) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }

    static func decodeThumbnailCGImage(fromFileAt url: URL, maxPixelSize: Int = 132) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }
}

// MARK: - Supporting Models

enum MacDeviceFilter: Hashable {
    case all
    case local
    case device(id: String, name: String)
}

private func macDeviceSymbol(for deviceName: String, isLocal: Bool) -> String {
    let symbol = ClipDeviceSymbol.systemName(for: deviceName)
    return isLocal && symbol == ClipDeviceSymbol.unknown ? "laptopcomputer" : symbol
}

enum MacFilterCategory: String, CaseIterable, Identifiable {
    case all
    case pinned
    case text
    case link
    case media

    var id: Self { self }

    var title: String {
        switch self {
        case .all: return "全部"
        case .pinned: return "置顶"
        case .text: return "文本"
        case .link: return "链接"
        case .media: return "媒体"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .pinned: return "pin.fill"
        case .text: return "text.alignleft"
        case .link: return "link"
        case .media: return "photo"
        }
    }

    func matches(_ item: ClipItem) -> Bool {
        switch self {
        case .all:
            return true
        case .pinned:
            return item.isPinned
        case .text:
            return item.kind == .text || item.kind == .color
        case .link:
            return item.kind == .url
        case .media:
            return item.kind == .image || item.kind == .video || item.kind == .file
        }
    }
}

enum MacStatusTone: Equatable {
    case neutral
    case success
    case warning
    case progress

    var tint: Color {
        switch self {
        case .neutral: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .progress: return .accentColor
        }
    }

    var symbol: String {
        switch self {
        case .neutral: return "checkmark.shield"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .progress: return "arrow.clockwise"
        }
    }
}

enum MacCopiedTarget: Equatable {
    case roomFingerprint
    case syncKey
    case debugInfo
    case relayHost
}

struct MacInlineFeedback: Equatable, Identifiable {
    let id = UUID()
    let message: String
    let symbol: String
    let tone: MacStatusTone
}

private extension HexColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

private struct MacSyncPreferences: Equatable {
    private enum Keys {
        static let lanEnabled = "clipnest.sync.lan.enabled"
        static let lanPreferPeerToPeer = "clipnest.sync.lan.p2p_only"
        static let relayEnabled = "clipnest.sync.relay.enabled"
        static let relayURL = "clipnest.sync.relay.url"
        static let cloudKitEnabled = "clipnest.sync.cloudkit.enabled"
        static let autoSyncLocalCopies = "clipnest.sync.auto_sync_local_copies"
        static let autoWriteRemoteToPasteboard = "clipnest.sync.auto_write_remote_pasteboard"
    }

    var lanEnabled: Bool
    var lanPreferPeerToPeer: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var autoSyncLocalCopies: Bool
    var autoWriteRemoteToPasteboard: Bool
    var iCloudCleanupPolicy: ICloudCleanupPolicy

    static func load(from defaults: UserDefaults = .standard) -> MacSyncPreferences {
        let lan = defaults.object(forKey: Keys.lanEnabled) != nil ? defaults.bool(forKey: Keys.lanEnabled) : true
        let lanP2P = defaults.object(forKey: Keys.lanPreferPeerToPeer) != nil ? defaults.bool(forKey: Keys.lanPreferPeerToPeer) : false
        let relay = defaults.object(forKey: Keys.relayEnabled) != nil ? defaults.bool(forKey: Keys.relayEnabled) : AppGroupConfig.hasDefaultRelayURL
        let storedURL = defaults.string(forKey: Keys.relayURL)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (storedURL?.isEmpty == false ? storedURL! : AppGroupConfig.defaultRelayURLString)
        let cloudKit = defaults.object(forKey: Keys.cloudKitEnabled) != nil ? defaults.bool(forKey: Keys.cloudKitEnabled) : false
        let autoSyncLocal = defaults.object(forKey: Keys.autoSyncLocalCopies) != nil
            ? defaults.bool(forKey: Keys.autoSyncLocalCopies)
            : true
        let autoWrite = defaults.object(forKey: Keys.autoWriteRemoteToPasteboard) != nil
            ? defaults.bool(forKey: Keys.autoWriteRemoteToPasteboard)
            : true
        let cleanupPolicy = ICloudCleanupPolicy.load(from: defaults)
        return MacSyncPreferences(
            lanEnabled: lan,
            lanPreferPeerToPeer: lanP2P,
            relayEnabled: relay,
            relayURL: url,
            cloudKitEnabled: cloudKit,
            autoSyncLocalCopies: autoSyncLocal,
            autoWriteRemoteToPasteboard: autoWrite,
            iCloudCleanupPolicy: cleanupPolicy
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(lanEnabled, forKey: Keys.lanEnabled)
        defaults.set(lanPreferPeerToPeer, forKey: Keys.lanPreferPeerToPeer)
        defaults.set(relayEnabled, forKey: Keys.relayEnabled)
        defaults.set(relayURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.relayURL)
        defaults.set(cloudKitEnabled, forKey: Keys.cloudKitEnabled)
        defaults.set(autoSyncLocalCopies, forKey: Keys.autoSyncLocalCopies)
        defaults.set(autoWriteRemoteToPasteboard, forKey: Keys.autoWriteRemoteToPasteboard)
        let targets = [defaults, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
        iCloudCleanupPolicy.save(to: targets)
    }

    var normalizedRelayURL: URL? {
        RelayEndpoint.baseURL(from: relayURL)
    }

    var activeChannelsSummary: String {
        var names: [String] = []
        if lanEnabled { names.append(lanPreferPeerToPeer ? "局域网(仅P2P)" : "局域网") }
        if relayEnabled, normalizedRelayURL != nil { names.append("云中继") }
        if cloudKitEnabled { names.append("iCloud") }
        return names.isEmpty ? "仅本地模式" : names.joined(separator: " · ")
    }
}

private func macChannelDisplayName(_ channel: SyncChannelKind) -> String {
    switch channel {
    case .lan: return "局域网"
    case .relay: return "云中继"
    case .cloudKit: return "iCloud"
    }
}

private struct NetworkPathSignature: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case satisfied
        case unsatisfied
        case requiresConnection
    }

    let status: Status
    let interfaces: [String]

    init(path: NWPath) {
        switch path.status {
        case .satisfied:
            self.status = .satisfied
        case .unsatisfied:
            self.status = .unsatisfied
        case .requiresConnection:
            self.status = .requiresConnection
        @unknown default:
            self.status = .unsatisfied
        }
        self.interfaces = path.availableInterfaces
            .map { "\($0.name):\(Self.typeLabel($0.type))" }
            .sorted()
    }

    private static func typeLabel(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .wiredEthernet: return "wired"
        case .cellular: return "cellular"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - View Model

@MainActor
@Observable
final class MacAppViewModel {
    private static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    var items: [ClipItem] = [] {
        didSet { rebuildDerivedCollections() }
    }
    var searchText = "" {
        didSet { rebuildDerivedCollections() }
    }
    var selectedCategory: MacFilterCategory = .all {
        didSet { rebuildDerivedCollections() }
    }
    var selectedDeviceFilter: MacDeviceFilter = .all {
        didSet { rebuildDerivedCollections() }
    }
    private(set) var knownDevices: [ClipDeviceSummary] = []

    // Precomputed O(1) derived collections so SwiftUI body never scans/filters on every render.
    private(set) var filteredItems: [ClipItem] = []
    private(set) var filteredItemIDs: [UUID] = []
    private(set) var categoryCounts: [MacFilterCategory: Int] = [:]
    private(set) var cachedNextExpiration: Date?
    private(set) var activeLocalPasteboardHash: String?

    var isMonitoring: Bool
    var autoSyncLocalCopies: Bool { isMonitoring }
    var isPulling = false
    var statusText = "正在连接同步通道…"
    var statusTone: MacStatusTone = .neutral
    var showingSettings = false
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var iCloudDiagnostics = ICloudDiagnostics()
    var keyMismatchWarning = false

    // Transient micro-interaction states
    @ObservationIgnored private var recentlyCopiedItemID: UUID?
    @ObservationIgnored private var copiedRowSlots: [UUID: MacRowCopiedSlot] = [:]
    var copiedTarget: MacCopiedTarget?
    var inlineSettingsFeedback: MacInlineFeedback?
    var isApplyingPassphrase = false
    var hasRecentRemoteDelivery = false

    var nextExpiration: Date? { cachedNextExpiration }

    var lanEnabled: Bool
    var lanPreferPeerToPeer: Bool
    var relayEnabled: Bool
    var relayURL: String
    var cloudKitEnabled: Bool
    var autoWriteRemoteToPasteboard: Bool
    var iCloudCleanupPolicy: ICloudCleanupPolicy
    var isCleaningICloud = false
    var launchAtLoginEnabled = false
    var launchAtLoginRequiresApproval = false
    var passphraseInput = ""
    private(set) var appliedRelayURL: String

    private let deviceID: String
    private let deviceName: String
    var localDeviceID: String { deviceID }
    var localDeviceName: String { deviceName }
    private let store = SQLiteClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto
    private let monitor: MacClipboardMonitor

    @ObservationIgnored
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored
    private var thumbnailSlots: [String: MacThumbnailSlot] = [:]
    @ObservationIgnored
    private var inFlightThumbnailKeys: Set<String> = []

    @ObservationIgnored private var coordinator: SyncCoordinator
    @ObservationIgnored private var cloudKitTransport: CloudKitTransport?
    @ObservationIgnored private var coordinatorGeneration: UInt64 = 0
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var statusPollTask: Task<Void, Never>?
    @ObservationIgnored private var periodicICloudPullTask: Task<Void, Never>?
    @ObservationIgnored private var copiedRowResetTask: Task<Void, Never>?
    @ObservationIgnored private var copiedTargetResetTask: Task<Void, Never>?
    @ObservationIgnored private var lastLocalUserCopyAt: Date?
    @ObservationIgnored private var isManualPullInProgress = false
    @ObservationIgnored private var manualPullImportedItems: [ClipItem] = []
    @ObservationIgnored private var pendingManualPullMediaItemID: UUID?
    @ObservationIgnored private var pendingAutoWriteMediaSourceByItemID: [UUID: SyncReceiveSource] = [:]
    @ObservationIgnored private var inlineFeedbackResetTask: Task<Void, Never>?
    @ObservationIgnored private var statusToneResetTask: Task<Void, Never>?
    @ObservationIgnored private var remoteDeliveryPulseResetTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    @ObservationIgnored private var iCloudPolicyObserver: NSObjectProtocol?
    @ObservationIgnored private var backgroundSyncActivity: NSObjectProtocol?
    @ObservationIgnored private let networkMonitor = NWPathMonitor()
    @ObservationIgnored private let networkMonitorQueue = DispatchQueue(
        label: "app.fawen.clipnest.mac.network-monitor",
        qos: .utility
    )
    @ObservationIgnored private var lastNetworkPathSignature: NetworkPathSignature?
    @ObservationIgnored private var networkReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var syncKeyPasteboardExport: (changeCount: Int, identifier: Data)?
    @ObservationIgnored private var syncKeyPasteboardExpiry: Task<Void, Never>?

    init() {
        _ = ICloudCleanupPolicy.reconcileWithICloudKVS()
        _ = ICloudRelayURLSync.reconcileWithICloudKVS()
        let prefs = MacSyncPreferences.load()
        self.lanEnabled = prefs.lanEnabled
        self.lanPreferPeerToPeer = prefs.lanPreferPeerToPeer
        self.relayEnabled = prefs.relayEnabled
        self.relayURL = prefs.relayURL
        self.appliedRelayURL = prefs.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloudKitEnabled = prefs.cloudKitEnabled
        self.isMonitoring = prefs.autoSyncLocalCopies
        self.autoWriteRemoteToPasteboard = prefs.autoWriteRemoteToPasteboard
        self.iCloudCleanupPolicy = prefs.iCloudCleanupPolicy

        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = Host.current().localizedName ?? "Mac"
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))

        self.deviceID = deviceID
        self.deviceName = deviceName
        self.crypto = crypto
        self.roomFingerprint = crypto.roomFingerprint()

        let monitor = MacClipboardMonitor()
        self.monitor = monitor

        let (initialCoordinator, initialCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        self.coordinator = initialCoordinator
        self.cloudKitTransport = initialCloudKit
        self.statusText = prefs.autoSyncLocalCopies
            ? "同步就绪：\(prefs.activeChannelsSummary)"
            : "已关闭复制自动同步（已停止剪贴板轮询）"
        self.statusTone = .neutral
        self.refreshLaunchAtLoginStatus()

        MacAppDelegate.activeViewModel = self
        updateBackgroundSyncActivity()
        startNetworkMonitor()

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearExportedSyncKey()
                self?.endBackgroundSyncActivity()
                self?.stopNetworkMonitor()
            }
        }

        iCloudPolicyObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileICloudSettingsFromCloud() }
        }

        monitor.onLocalCopy = { [weak self] text, forceBroadcast in
            guard let self else { return }
            let capturedAt = Date()
            Task { @MainActor in
                do {
                    let report = try await self.coordinator.captureLocalText(text, forceBroadcast: forceBroadcast)
                    self.activeLocalPasteboardHash = report.item.contentHash
                    if report.item.originDeviceID != self.deviceID {
                        syncLogger.debug("Suppressed echoed remote text on local pasteboard")
                        await self.reload()
                        return
                    }
                    self.lastLocalUserCopyAt = max(self.lastLocalUserCopyAt ?? capturedAt, capturedAt)
                    await self.refreshRuntimeStatus()
                    let delivered = !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit
                    self.setStatus(
                        self.deliveryStatusText(for: report, mediaPrefix: nil),
                        tone: delivered ? .success : (report.cloudError != nil ? .warning : .neutral),
                        autoResetSuccess: delivered
                    )
                    if delivered {
                        syncLogger.info("Synced local text (room=\(self.roomFingerprint, privacy: .private))")
                    } else {
                        syncLogger.warning("Captured local text locally only; no sync channel succeeded (room=\(self.roomFingerprint, privacy: .private))")
                    }
                } catch {
                    self.setStatus("同步失败：\(error.localizedDescription)", tone: .warning)
                    syncLogger.error("Failed to capture/sync local text: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
            }
        }

        monitor.onLocalImageCopy = { [weak self] media, forceBroadcast in
            guard let self else { return }
            let capturedAt = Date()
            Task { @MainActor in
                self.setStatus("正在同步图片…", tone: .progress)
                do {
                    let report = try await self.coordinator.captureLocalImage(
                        media.data,
                        thumbnailData: media.thumbnailData,
                        fileName: media.fileName,
                        mimeType: media.mimeType,
                        forceBroadcast: forceBroadcast
                    )
                    self.activeLocalPasteboardHash = report.item.contentHash
                    if report.item.originDeviceID != self.deviceID {
                        syncLogger.debug("Suppressed echoed remote image on local pasteboard")
                        await self.reload()
                        return
                    }
                    self.lastLocalUserCopyAt = max(self.lastLocalUserCopyAt ?? capturedAt, capturedAt)
                    await self.refreshRuntimeStatus()
                    let delivered = !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit
                    self.setStatus(
                        self.deliveryStatusText(for: report, mediaPrefix: "图片"),
                        tone: delivered ? .success : (report.cloudError != nil ? .warning : .neutral),
                        autoResetSuccess: delivered
                    )
                    if delivered {
                        syncLogger.info("Synced local image (\(media.data.count) B)")
                    } else {
                        syncLogger.warning("Saved local image (\(media.data.count) B) locally only")
                    }
                } catch {
                    self.setStatus("图片同步失败：\(error.localizedDescription)", tone: .warning)
                    syncLogger.error("Failed to capture/sync local image: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
            }
        }

        monitor.onManualCaptureFailed = { [weak self] message in
            self?.setStatus(message, tone: .warning)
        }

        monitor.onLocalVideoCopy = { [weak self] media, forceBroadcast in
            guard let self else { return }
            let capturedAt = Date()
            Task { @MainActor in
                self.setStatus("正在加密同步视频（\(media.fileName)）…", tone: .progress)
                do {
                    let report = try await self.coordinator.captureLocalVideo(
                        media.data,
                        thumbnailData: media.thumbnailData,
                        fileName: media.fileName,
                        mimeType: media.mimeType,
                        forceBroadcast: forceBroadcast
                    )
                    self.activeLocalPasteboardHash = report.item.contentHash
                    if report.item.originDeviceID != self.deviceID {
                        syncLogger.debug("Suppressed echoed remote video on local pasteboard")
                        await self.reload()
                        return
                    }
                    self.lastLocalUserCopyAt = max(self.lastLocalUserCopyAt ?? capturedAt, capturedAt)
                    let delivered = !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit
                    self.setStatus(
                        self.deliveryStatusText(for: report, mediaPrefix: "视频"),
                        tone: delivered ? .success : (report.cloudError != nil ? .warning : .neutral),
                        autoResetSuccess: delivered
                    )
                    if delivered {
                        syncLogger.info("Synced local video (\(media.data.count) B)")
                    } else {
                        syncLogger.warning("Saved local video (\(media.data.count) B) locally only")
                    }
                } catch {
                    self.setStatus("视频同步失败：\(error.localizedDescription)", tone: .warning)
                    syncLogger.error("Failed to capture/sync local video: \(error.localizedDescription, privacy: .public)")
                }
                await self.reload()
                await self.refreshRuntimeStatus()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discardExpiredItems()
                syncLogger.info("Mac woke from sleep; restarting sync coordinator")
                self.restartCoordinator(with: self.currentPreferences, statusMessage: "唤醒重连同步通道…")
            }
        }

        Task {
            await reload()
            if isMonitoring {
                monitor.start()
            }
            await startCurrentCoordinator()
            await reload()
            await refreshRuntimeStatus()
            startStatusPolling()
        }
    }

    deinit {
        networkMonitor.pathUpdateHandler = nil
        networkMonitor.cancel()
    }

    // MARK: - Background Activity, Network Reconnect & Push

    private func updateBackgroundSyncActivity() {
        if hasAnySyncChannelEnabled {
            guard backgroundSyncActivity == nil else { return }
            backgroundSyncActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                reason: "Keep ClipNest background clipboard sync active"
            )
            syncLogger.info("Enabled macOS App Nap prevention for background sync")
        } else {
            endBackgroundSyncActivity()
        }
    }

    private func endBackgroundSyncActivity() {
        guard let activity = backgroundSyncActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        backgroundSyncActivity = nil
        syncLogger.info("Ended macOS App Nap prevention activity")
    }

    private func startNetworkMonitor() {
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let signature = NetworkPathSignature(path: path)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(signature)
            }
        }
        networkMonitor.start(queue: networkMonitorQueue)
    }

    private func stopNetworkMonitor() {
        networkReconnectTask?.cancel()
        networkReconnectTask = nil
        networkMonitor.pathUpdateHandler = nil
        networkMonitor.cancel()
    }

    private func handleNetworkPathUpdate(_ signature: NetworkPathSignature) {
        guard let previous = lastNetworkPathSignature else {
            lastNetworkPathSignature = signature
            return
        }
        guard previous != signature else { return }
        lastNetworkPathSignature = signature

        guard signature.status == .satisfied else {
            networkReconnectTask?.cancel()
            networkReconnectTask = nil
            return
        }

        let recoveredFromOffline = previous.status != .satisfied
        let interfacesChanged = previous.interfaces != signature.interfaces
        guard recoveredFromOffline || interfacesChanged else { return }
        guard hasAnySyncChannelEnabled else { return }

        networkReconnectTask?.cancel()
        networkReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self else { return }
            guard self.hasAnySyncChannelEnabled else { return }
            syncLogger.info("Network path changed (recovered=\(recoveredFromOffline, privacy: .public), interfacesChanged=\(interfacesChanged, privacy: .public)); restarting sync coordinator")
            self.restartCoordinator(with: self.currentPreferences, statusMessage: "网络变化，重连同步通道…")
        }
    }

    func handleRemoteNotification() async {
        guard cloudKitEnabled else { return }
        await restartTask?.value
        guard cloudKitEnabled else { return }
        let ingested = await ingestSilentCloudKitPull(limit: 8, userInitiated: false)
        syncLogger.info("Processed CloudKit remote notification (ingested=\(ingested, privacy: .public))")
    }

    private func pulseRecentRemoteDelivery() {
        remoteDeliveryPulseResetTask?.cancel()
        if !hasRecentRemoteDelivery {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                hasRecentRemoteDelivery = true
            }
        }
        remoteDeliveryPulseResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled, let self else { return }
            if self.hasRecentRemoteDelivery {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                    self.hasRecentRemoteDelivery = false
                }
            }
        }
    }

    // MARK: - Derived Collections & Helpers

    private func matchesSelectedDevice(_ item: ClipItem) -> Bool {
        switch selectedDeviceFilter {
        case .all:
            return true
        case .local:
            return item.originDeviceID == deviceID
        case .device(let targetID, _):
            return item.originDeviceID == targetID
        }
    }

    private func rebuildDerivedCollections() {
        var counts: [MacFilterCategory: Int] = [
            .all: 0,
            .pinned: 0,
            .text: 0,
            .link: 0,
            .media: 0,
        ]

        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !trimmedQuery.isEmpty

        var nextFiltered: [ClipItem] = []
        nextFiltered.reserveCapacity(items.count)

        var earliestExpiration: Date?
        for item in items {
            if let exp = item.expiresAt {
                earliestExpiration = earliestExpiration.map { min($0, exp) } ?? exp
            }
            guard matchesSelectedDevice(item) else { continue }

            counts[.all, default: 0] += 1
            if item.isPinned { counts[.pinned, default: 0] += 1 }
            switch item.kind {
            case .text, .color:
                counts[.text, default: 0] += 1
            case .url:
                counts[.link, default: 0] += 1
            case .image, .video, .file:
                counts[.media, default: 0] += 1
            }

            guard selectedCategory.matches(item) else { continue }
            if hasQuery, !MacRowDisplayMetaCache.matchesSearch(item, query: trimmedQuery) { continue }
            nextFiltered.append(item)
        }

        if categoryCounts != counts {
            categoryCounts = counts
        }
        if filteredItems != nextFiltered {
            filteredItems = nextFiltered
            filteredItemIDs = nextFiltered.map(\.id)
        }
        if cachedNextExpiration != earliestExpiration {
            cachedNextExpiration = earliestExpiration
        }
    }

    func count(for category: MacFilterCategory) -> Int {
        categoryCounts[category] ?? 0
    }

    var localDeviceItemCount: Int {
        knownDevices.first(where: { $0.deviceID == deviceID })?.itemCount
            ?? items.reduce(0) { $0 + ($1.originDeviceID == deviceID ? 1 : 0) }
    }

    var remoteKnownDevices: [ClipDeviceSummary] {
        knownDevices.filter { $0.deviceID != deviceID }
    }

    var deviceFilterTitle: String {
        switch selectedDeviceFilter {
        case .all:
            return "全部设备"
        case .local:
            return "本机"
        case .device(_, let name):
            return name.isEmpty ? "其他设备" : name
        }
    }

    var deviceFilterCompactTitle: String {
        switch selectedDeviceFilter {
        case .all:
            return "全部"
        case .local:
            return "本机"
        case .device(_, let name):
            return name.isEmpty ? "其他设备" : name
        }
    }

    var deviceFilterSymbol: String {
        switch selectedDeviceFilter {
        case .all:
            return "laptopcomputer.and.iphone"
        case .local:
            return macDeviceSymbol(for: deviceName, isLocal: true)
        case .device(_, let name):
            return macDeviceSymbol(for: name, isLocal: false)
        }
    }

    func selectDeviceFilter(_ filter: MacDeviceFilter) {
        guard selectedDeviceFilter != filter else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.tactile)) {
            selectedDeviceFilter = filter
        }
    }

    func selectCategory(_ category: MacFilterCategory) {
        guard selectedCategory != category else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.tactile)) {
            selectedCategory = category
        }
    }

    func clearSearch() {
        guard !searchText.isEmpty else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            searchText = ""
        }
    }

    private func setStatus(_ text: String, tone: MacStatusTone = .neutral, autoResetSuccess: Bool = false) {
        statusToneResetTask?.cancel()
        guard statusText != text || statusTone != tone else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            statusText = text
            statusTone = tone
        }
        if autoResetSuccess && tone == .success {
            statusToneResetTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(2400))
                guard !Task.isCancelled, let self else { return }
                if self.statusTone == .success && self.statusText == text {
                    withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                        self.statusTone = .neutral
                    }
                }
            }
        }
    }

    private func showInlineSettingsFeedback(_ message: String, symbol: String, tone: MacStatusTone) {
        inlineFeedbackResetTask?.cancel()
        let feedback = MacInlineFeedback(message: message, symbol: symbol, tone: tone)
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            inlineSettingsFeedback = feedback
        }
        inlineFeedbackResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, let self else { return }
            if self.inlineSettingsFeedback?.id == feedback.id {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                    self.inlineSettingsFeedback = nil
                }
            }
        }
    }

    private func markCopiedTarget(_ target: MacCopiedTarget) {
        copiedTargetResetTask?.cancel()
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.micro)) {
            copiedTarget = target
        }
        copiedTargetResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self else { return }
            if self.copiedTarget == target {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                    self.copiedTarget = nil
                }
            }
        }
    }

    func copiedSlot(for itemID: UUID) -> MacRowCopiedSlot {
        if let existing = copiedRowSlots[itemID] {
            return existing
        }
        let slot = MacRowCopiedSlot()
        slot.isCopied = (recentlyCopiedItemID == itemID)
        copiedRowSlots[itemID] = slot
        return slot
    }

    private func markRecentlyCopiedItem(_ itemID: UUID) {
        copiedRowResetTask?.cancel()
        let previousID = recentlyCopiedItemID
        recentlyCopiedItemID = itemID
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            if let previousID, previousID != itemID {
                copiedRowSlots[previousID]?.isCopied = false
            }
            copiedSlot(for: itemID).isCopied = true
        }
        copiedRowResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1050))
            guard !Task.isCancelled, let self else { return }
            if self.recentlyCopiedItemID == itemID {
                self.recentlyCopiedItemID = nil
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                    self.copiedRowSlots[itemID]?.isCopied = false
                }
            }
        }
    }

    // MARK: - Isolated Async Thumbnails

    private func thumbnailCacheKey(for item: ClipItem) -> String {
        "\(item.id.uuidString)|\(item.contentHash)|\(item.localMediaFileName ?? "")"
    }

    /// Pure O(1) slot lookup — never decodes images or reads disk on `@MainActor`,
    /// and never mutates an already-observed `MacThumbnailSlot` synchronously during `body`.
    /// Each `MacMediaThumbnail` observes only its own `MacThumbnailSlot`, eliminating dictionary broadcast storms.
    func thumbnailSlot(for item: ClipItem) -> MacThumbnailSlot {
        let key = thumbnailCacheKey(for: item)
        let cached = thumbnailCache.object(forKey: key as NSString)

        let slot: MacThumbnailSlot
        if let existing = thumbnailSlots[key] {
            slot = existing
            if existing.image == nil, let cached {
                Task { @MainActor in
                    guard existing.image == nil else { return }
                    existing.image = cached
                }
                return existing
            }
        } else {
            slot = MacThumbnailSlot(image: cached)
            thumbnailSlots[key] = slot
        }

        if slot.image != nil {
            return slot
        }

        guard !inFlightThumbnailKeys.contains(key) else {
            return slot
        }

        let thumbData = item.thumbnailData
        let payloadData = item.kind == .image ? item.payloadData : nil
        let localURL: URL? = (item.kind == .image ? item.localMediaFileName : nil)
            .flatMap { mediaStore.validatedURL(for: $0) }

        guard thumbData != nil || localURL != nil || payloadData != nil else {
            return slot
        }

        inFlightThumbnailKeys.insert(key)
        Task.detached(priority: .utility) { [weak self, key, thumbData, localURL, payloadData] in
            let cgImage: CGImage?
            if let thumbData {
                cgImage = MacThumbnailDecoder.decodeThumbnailCGImage(from: thumbData)
            } else if let localURL {
                cgImage = MacThumbnailDecoder.decodeThumbnailCGImage(fromFileAt: localURL)
            } else if let payloadData {
                cgImage = MacThumbnailDecoder.decodeThumbnailCGImage(from: payloadData)
            } else {
                cgImage = nil
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightThumbnailKeys.remove(key)
                guard let cgImage else { return }
                let nsImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                self.thumbnailCache.setObject(nsImage, forKey: key as NSString)
                if let targetSlot = self.thumbnailSlots[key] {
                    withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                        targetSlot.image = nsImage
                    }
                }
            }
        }

        return slot
    }

    private func pruneStaleThumbnailSlots() {
        guard thumbnailSlots.count > 96 else { return }
        let activeKeys = Set(items.map(thumbnailCacheKey(for:)))
        thumbnailSlots = thumbnailSlots.filter { activeKeys.contains($0.key) }
    }

    // MARK: - Sync Preference Computed Properties

    /// Validity of the address being edited; drives the settings form.
    var isRelayURLValid: Bool {
        RelayEndpoint.baseURL(from: relayURL) != nil
    }

    /// Validity of the address sync actually uses; an unsaved edit must not affect live status.
    var isAppliedRelayURLValid: Bool {
        currentPreferences.normalizedRelayURL != nil
    }

    var hasUnsavedRelayURL: Bool {
        relayURL.trimmingCharacters(in: .whitespacesAndNewlines) != appliedRelayURL
    }

    var isDefaultRelayURL: Bool {
        relayURL.trimmingCharacters(in: .whitespacesAndNewlines) == AppGroupConfig.defaultRelayURLString
    }

    var hasAnySyncChannelEnabled: Bool {
        lanEnabled || (relayEnabled && isAppliedRelayURLValid) || cloudKitEnabled
    }

    var isAnySyncChannelConnected: Bool {
        (lanEnabled && runtimeStatus.lanConnected)
            || (relayEnabled && isAppliedRelayURLValid && runtimeStatus.relayConnected)
            || (cloudKitEnabled && runtimeStatus.cloudKitAvailable)
    }

    var activeChannelsSummary: String {
        currentPreferences.activeChannelsSummary
    }

    private var currentPreferences: MacSyncPreferences {
        MacSyncPreferences(
            lanEnabled: lanEnabled,
            lanPreferPeerToPeer: lanPreferPeerToPeer,
            relayEnabled: relayEnabled,
            relayURL: appliedRelayURL,
            cloudKitEnabled: cloudKitEnabled,
            autoSyncLocalCopies: isMonitoring,
            autoWriteRemoteToPasteboard: autoWriteRemoteToPasteboard,
            iCloudCleanupPolicy: iCloudCleanupPolicy
        )
    }

    private func deliveryStatusText(for report: SyncDeliveryReport, mediaPrefix: String?) -> String {
        var channels: [String] = []
        if report.realtimeChannelsUsed.contains(.lan) { channels.append("局域网") }
        if report.realtimeChannelsUsed.contains(.relay) { channels.append("云中继") }
        if report.archivedToCloudKit { channels.append("iCloud") }
        let prefix = mediaPrefix ?? ""
        if !channels.isEmpty {
            return "\(prefix)已同步至 \(channels.joined(separator: " · "))"
        }
        if report.cloudError != nil {
            return "\(prefix)已保存到本地（iCloud 同步暂不可用）"
        }
        if !hasAnySyncChannelEnabled {
            return "\(prefix)已保存到本地（仅本地模式）"
        }
        return "\(prefix)已保存到本地（等待通道连接）"
    }

    // MARK: - Pull & Diagnostics

    /// Actively pulls the latest encrypted records from ALL currently enabled sync channels
    /// (云中继 + iCloud; 局域网 uses real-time peer-to-peer push).
    func pullLatestFromEnabledChannels() {
        guard !isPulling else { return }
        guard hasAnySyncChannelEnabled else {
            setStatus("当前为仅本地模式，请先开启至少一种同步方式", tone: .warning)
            return
        }
        Task {
            let startedAt = ContinuousClock.now
            isManualPullInProgress = true
            manualPullImportedItems.removeAll(keepingCapacity: true)
            pendingManualPullMediaItemID = nil
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                isPulling = true
            }
            defer {
                isManualPullInProgress = false
                manualPullImportedItems.removeAll(keepingCapacity: false)
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                    isPulling = false
                }
            }

            setStatus("正在拉取最新内容…", tone: .progress)
            // Ensure any in-flight channel switch / wake restart has finished starting transports before pulling.
            await restartTask?.value

            let beforeIDs = Set(items.map(\.id))
            let beforeUpdatedAt = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.updatedAt) })
            let activeCoordinator = coordinator
            let activeCloudKit = cloudKitTransport
            let relayBaseURL = currentPreferences.normalizedRelayURL
            let roomAuth = try? crypto.deriveRoomAuthToken()
            let roomID = try? crypto.deriveRoomID()
            let expectedRoom = roomID?.lowercased()
            let (doLAN, doRelay, doCloud, myID) = (lanEnabled, relayEnabled, cloudKitEnabled, deviceID)

            var pulledChannels: [String] = []
            if doLAN { pulledChannels.append("局域网") }
            if doRelay, relayBaseURL != nil, roomAuth != nil, roomID != nil { pulledChannels.append("云中继") }
            if doCloud, activeCloudKit != nil { pulledChannels.append("iCloud") }

            async let lanPullCount: Int = doLAN ? await activeCoordinator.pullFromLANPeers() : 0
            async let relayPullEnvelopes: [SyncEnvelope] = {
                guard doRelay, let relayBaseURL, let roomAuth, let roomID,
                      let client = RelayBlobClient(relayBaseURL: relayBaseURL, roomAuthToken: roomAuth) else { return [] }
                return (try? await client.fetchRecentEnvelopes(
                    roomID: roomID,
                    deviceID: myID,
                    roomAuthToken: roomAuth,
                    limit: 8
                )) ?? []
            }()
            async let cloudPullOutcome: (envelopes: [SyncEnvelope], error: String?) = {
                guard doCloud, let activeCloudKit else { return ([], nil) }
                do {
                    let report = try await activeCloudKit.pullRecentWithReport(limit: 8, userInitiated: true)
                    return (report.envelopes, report.cloudKitError)
                } catch {
                    return ([], error.localizedDescription)
                }
            }()

            let (lanImported, relayEnvelopes, cloudOutcome) = await (lanPullCount, relayPullEnvelopes, cloudPullOutcome)
            var otherRoomCount = 0
            let filterRoom: ([SyncEnvelope]) -> [SyncEnvelope] = { list in
                list.filter { env in
                    guard env.senderDeviceID != myID else { return false }
                    if let expectedRoom, env.roomID.lowercased() != expectedRoom { otherRoomCount += 1; return false }
                    return true
                }
            }
            let relayValid = filterRoom(relayEnvelopes)
            let relayImported: [ClipItem] = if !relayValid.isEmpty {
                await activeCoordinator.handleIncomingBatch(relayValid, via: .relay, source: .backfill)
            } else {
                []
            }
            let cloudValid = filterRoom(cloudOutcome.envelopes)
            let cloudImported: [ClipItem] = if !cloudValid.isEmpty {
                await activeCoordinator.handleIncomingBatch(cloudValid, via: .cloudKit, source: .backfill)
            } else {
                []
            }

            await reload()
            await refreshRuntimeStatus()

            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let newlyVisibleItems = items.filter { item in
                !beforeIDs.contains(item.id) || (beforeUpdatedAt[item.id].map { item.updatedAt > $0 } ?? false)
            }

            var remoteCandidatesByID: [UUID: ClipItem] = [:]
            for candidate in relayImported + cloudImported + manualPullImportedItems + newlyVisibleItems {
                let resolved = itemsByID[candidate.id] ?? candidate
                guard !resolved.isDeleted, resolved.canUseContent(), resolved.originDeviceID != myID else {
                    continue
                }
                remoteCandidatesByID[resolved.id] = resolved
            }
            let importedRemoteItems = Array(remoteCandidatesByID.values)

            var wroteLatest = false
            if let newestRemote = importedRemoteItems.max(by: { $0.createdAt < $1.createdAt }),
               shouldAutoWriteRemoteItemToPasteboard(newestRemote, source: .backfill, forceManualPull: true) {
                if (newestRemote.kind == .image || newestRemote.kind == .video), newestRemote.localMediaFileName == nil {
                    pendingManualPullMediaItemID = newestRemote.id
                    pendingAutoWriteMediaSourceByItemID[newestRemote.id] = .backfill
                } else {
                    wroteLatest = await writeRemoteItemToPasteboard(newestRemote)
                }
            }

            let elapsed = ContinuousClock.now - startedAt
            if elapsed < .milliseconds(260) { try? await Task.sleep(for: .milliseconds(260) - elapsed) }

            let imported = max(lanImported, importedRemoteItems.count)
            if imported > 0 {
                let deviceNames = Array(
                    Set(
                        importedRemoteItems
                            .map { $0.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                    )
                ).sorted()
                let sourceTag: String
                if deviceNames.count == 1, let singleName = deviceNames.first {
                    sourceTag = "（来自 \(singleName)）"
                } else if deviceNames.count > 1 {
                    sourceTag = "（来自 \(deviceNames.count) 台设备）"
                } else {
                    sourceTag = ""
                }
                if wroteLatest {
                    setStatus("已拉取 \(imported) 条\(sourceTag) · 最新 1 条已写入剪贴板", tone: .success, autoResetSuccess: true)
                } else if pendingManualPullMediaItemID != nil {
                    setStatus("已拉取 \(imported) 条\(sourceTag) · 最新媒体下载中", tone: .progress)
                } else {
                    setStatus("已同步 \(imported) 条历史记录\(sourceTag)", tone: .success, autoResetSuccess: true)
                }
            } else if otherRoomCount > 0 {
                setStatus("发现其他设备记录，但房间指纹不一致（本机 \(roomFingerprint)）", tone: .warning)
            } else if let cloudErr = cloudOutcome.error, doCloud, !doRelay || relayBaseURL == nil {
                setStatus("iCloud 拉取异常：\(cloudErr)", tone: .warning)
            } else if pulledChannels.isEmpty {
                setStatus("当前仅开启局域网，同网复制将自动秒传", tone: .neutral)
            } else {
                setStatus("已是最新（已检查 \(pulledChannels.joined(separator: " · "))）", tone: .success, autoResetSuccess: true)
            }
        }
    }

    func syncICloudSilentlyIfNeeded() {
        guard cloudKitEnabled, cloudKitTransport != nil else { return }
        Task {
            _ = await ingestSilentCloudKitPull(limit: 8, userInitiated: false)
        }
    }

    @discardableResult
    private func ingestSilentCloudKitPull(
        limit: Int = 8,
        userInitiated: Bool = false,
        transport overrideTransport: CloudKitTransport? = nil,
        coordinator overrideCoordinator: SyncCoordinator? = nil
    ) async -> Int {
        guard cloudKitEnabled else { return 0 }
        guard let activeCloudKit = overrideTransport ?? cloudKitTransport else { return 0 }
        let activeCoordinator = overrideCoordinator ?? coordinator
        let myID = deviceID
        let expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
        guard let report = try? await activeCloudKit.pullRecentWithReport(limit: limit, userInitiated: userInitiated) else {
            await refreshRuntimeStatus()
            return 0
        }
        let valid = report.envelopes.filter { env in
            guard env.senderDeviceID != myID else { return false }
            if let expectedRoom, env.roomID.lowercased() != expectedRoom { return false }
            return true
        }
        var importedCount = 0
        if !valid.isEmpty {
            importedCount = await activeCoordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill).count
        }
        if importedCount > 0 || !valid.isEmpty || report.newKVSCount > 0 || report.cloudKitCount > 0 {
            await reload()
        }
        await refreshRuntimeStatus()
        return max(importedCount, report.newKVSCount + report.cloudKitCount)
    }

    func copyDebugDiagnostics() {
        let lanIface = runtimeStatus.lanDetails.interfaceNames.isEmpty
            ? ""
            : " [\(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))]"
        let lanDesc = runtimeStatus.lanConnected
            ? "\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(lanIface)）"
            : (lanEnabled ? "等待设备" : "已关闭")
        let text = """
        [ClipNest Mac Debug]
        房间指纹: \(roomFingerprint)
        已开启通道: \(activeChannelsSummary)
        复制自动同步: \(isMonitoring ? "开启" : "关闭")
        连接状态: 局域网=\(lanDesc) · 云中继=\(runtimeStatus.relayConnected) · iCloud=\(runtimeStatus.cloudKitAvailable)
        iCloud 账户: \(iCloudDiagnostics.accountStatus)
        iCloud 缓存键数: \(iCloudDiagnostics.kvsKeyCount)
        iCloud 自动清理: \(iCloudCleanupPolicy.summaryText)
        iCloud 最近清理: \(iCloudDiagnostics.lastCleanupResult)
        iCloud 最近上传: \(iCloudDiagnostics.lastUploadResult)
        iCloud 最近拉取: \(iCloudDiagnostics.lastPullResult)
        """
        monitor.writeTextLocally(text)
        markCopiedTarget(.debugInfo)
        setStatus("已复制调试信息", tone: .success, autoResetSuccess: true)
        showInlineSettingsFeedback("已复制调试信息", symbol: "checkmark.circle.fill", tone: .success)
    }

    func copyRelayHostToPasteboard(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "未配置" else { return }
        monitor.writeTextLocally(trimmed)
        markCopiedTarget(.relayHost)
        setStatus("已复制中继地址 \(trimmed)", tone: .success, autoResetSuccess: true)
    }

    // MARK: - Settings & Channels

    func setChannelEnabled(_ channel: SyncChannelKind, _ enabled: Bool) {
        let displayName = macChannelDisplayName(channel)
        let changed: Bool = withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            switch channel {
            case .lan:
                let diff = lanEnabled != enabled
                lanEnabled = enabled
                return diff
            case .relay:
                let diff = relayEnabled != enabled
                relayEnabled = enabled
                return diff
            case .cloudKit:
                let diff = cloudKitEnabled != enabled
                cloudKitEnabled = enabled
                return diff
            }
        }
        guard changed else { return }

        let previousRelayURL = appliedRelayURL
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmedURL
        appliedRelayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()
        if trimmedURL != previousRelayURL {
            let targets = [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
            ICloudRelayURLSync.saveAndSyncToICloud(trimmedURL, targets: targets)
        }

        let action = enabled ? "已开启" : "已关闭"
        let message: String
        let tone: MacStatusTone
        if channel == .relay, enabled, prefs.normalizedRelayURL == nil {
            message = "云中继地址须使用 wss:// 或 https://"
            tone = .warning
        } else if !hasAnySyncChannelEnabled {
            message = "\(action)\(displayName) · 仅本地模式"
            tone = .neutral
        } else {
            message = "\(action)\(displayName) · 当前：\(prefs.activeChannelsSummary)"
            tone = .success
        }
        updateBackgroundSyncActivity()
        restartCoordinator(with: prefs, statusMessage: message, tone: tone)
    }

    func setLANPreferPeerToPeer(_ enabled: Bool) {
        guard lanPreferPeerToPeer != enabled else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            lanPreferPeerToPeer = enabled
        }
        let prefs = currentPreferences
        prefs.save()
        let msg = enabled
            ? "已开启局域网 P2P 优先（仅 AWDL，不尝试 Wi-Fi）"
            : "已恢复局域网 Wi-Fi / P2P 自动模式"
        restartCoordinator(with: prefs, statusMessage: msg, tone: .success)
    }

    func updateICloudCleanupPolicy(_ policy: ICloudCleanupPolicy) {
        guard iCloudCleanupPolicy != policy else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            iCloudCleanupPolicy = policy
        }
        let targets = [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
        policy.saveAndSyncToICloud(targets: targets)
        setStatus("iCloud 自动清理：\(policy.summaryText)", tone: .success, autoResetSuccess: true)
        if let activeCloudKit = cloudKitTransport {
            Task {
                await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
                await refreshRuntimeStatus()
            }
        } else {
            let nextDiag = ICloudDiagnostics(
                accountStatus: "已关闭",
                cleanupPolicy: policy,
                lastCleanupResult: policy.isEnabled ? "等待开启 iCloud" : "已关闭"
            )
            if iCloudDiagnostics != nextDiag {
                iCloudDiagnostics = nextDiag
            }
        }
    }

    func reconcileICloudSettingsFromCloud() {
        if let syncedPolicy = ICloudCleanupPolicy.reconcileWithICloudKVS() {
            applyRemoteICloudCleanupPolicy(syncedPolicy)
        }
        if let syncedRelayURL = ICloudRelayURLSync.reconcileWithICloudKVS() {
            applyRemoteRelayURL(syncedRelayURL)
        }
    }

    private func applyRemoteRelayURL(_ remoteURL: String) {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != appliedRelayURL else { return }
        let hadLocalUnsavedEdit = hasUnsavedRelayURL
        appliedRelayURL = trimmed
        if !hadLocalUnsavedEdit {
            relayURL = trimmed
        }
        if relayEnabled {
            restartCoordinator(with: currentPreferences, statusMessage: "已从 iCloud 同步云中继地址", tone: .success)
        }
    }

    private func applyRemoteICloudCleanupPolicy(_ policy: ICloudCleanupPolicy) {
        guard iCloudCleanupPolicy != policy else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            iCloudCleanupPolicy = policy
        }
        if let activeCloudKit = cloudKitTransport {
            Task {
                if await activeCloudKit.currentCleanupPolicy() != policy {
                    await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
                }
                await refreshRuntimeStatus()
            }
        } else {
            let nextDiag = ICloudDiagnostics(
                accountStatus: "已关闭",
                cleanupPolicy: policy,
                lastCleanupResult: policy.isEnabled ? "等待开启 iCloud" : "已关闭"
            )
            if iCloudDiagnostics != nextDiag {
                iCloudDiagnostics = nextDiag
            }
        }
    }

    func runICloudCleanupNow() {
        guard !isCleaningICloud else { return }
        guard cloudKitEnabled, let activeCloudKit = cloudKitTransport else {
            setStatus("请先开启 iCloud 同步", tone: .warning)
            showInlineSettingsFeedback("请先开启 iCloud 同步", symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        guard iCloudCleanupPolicy.isEnabled else {
            setStatus("请先选择按条数或按天数自动清理", tone: .warning)
            showInlineSettingsFeedback("请先选择清理策略", symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        let policy = iCloudCleanupPolicy
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            isCleaningICloud = true
        }
        setStatus("正在清理 iCloud 旧记录…", tone: .progress)
        Task {
            defer {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                    isCleaningICloud = false
                }
            }
            await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
            let report = await activeCloudKit.runCleanupNow()
            await refreshRuntimeStatus()
            if let error = report.errorDescription {
                setStatus("iCloud 清理失败：\(error)", tone: .warning)
                showInlineSettingsFeedback("iCloud 清理失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
            } else if report.totalDeletedCount > 0 {
                let message = "已清理 \(report.totalDeletedCount) 条 iCloud 记录"
                setStatus(message, tone: .success, autoResetSuccess: true)
                showInlineSettingsFeedback(message, symbol: "checkmark.circle.fill", tone: .success)
            } else {
                let message = "当前没有需要清理的 iCloud 记录"
                setStatus(message, tone: .success, autoResetSuccess: true)
                showInlineSettingsFeedback(message, symbol: "checkmark.circle.fill", tone: .success)
            }
        }
    }

    func toggleChannel(_ channel: SyncChannelKind) {
        switch channel {
        case .lan:
            setChannelEnabled(.lan, !lanEnabled)
        case .relay:
            setChannelEnabled(.relay, !relayEnabled)
        case .cloudKit:
            setChannelEnabled(.cloudKit, !cloudKitEnabled)
        }
    }

    func resetDefaultRelayURL() {
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            relayURL = AppGroupConfig.defaultRelayURLString
        }
        applySyncSettings()
    }

    func commitPendingRelayURLIfNeeded() {
        guard hasUnsavedRelayURL else { return }
        applySyncSettings()
    }

    func setAutoWriteRemoteToPasteboard(_ enabled: Bool) {
        guard autoWriteRemoteToPasteboard != enabled else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            autoWriteRemoteToPasteboard = enabled
        }
        currentPreferences.save()
        let msg = enabled
            ? "已开启自动写入本机剪贴板"
            : "已改为仅保存到历史列表，不自动覆盖剪贴板"
        setStatus(msg, tone: .success, autoResetSuccess: true)
        if showingSettings {
            showInlineSettingsFeedback(msg, symbol: "doc.on.clipboard", tone: .success)
        }
    }

    func copyRoomFingerprintToPasteboard() {
        monitor.writeTextLocally(roomFingerprint)
        markCopiedTarget(.roomFingerprint)
        setStatus("已复制房间指纹 \(roomFingerprint)", tone: .success, autoResetSuccess: true)
        if showingSettings {
            showInlineSettingsFeedback("已复制房间指纹 \(roomFingerprint)", symbol: "checkmark.circle.fill", tone: .success)
        }
    }

    func refreshLaunchAtLoginStatus() {
        let nextEnabled: Bool
        let nextRequiresApproval: Bool
        switch SMAppService.mainApp.status {
        case .enabled:
            nextEnabled = true
            nextRequiresApproval = false
        case .requiresApproval:
            nextEnabled = true
            nextRequiresApproval = true
        case .notRegistered, .notFound:
            nextEnabled = false
            nextRequiresApproval = false
        @unknown default:
            nextEnabled = false
            nextRequiresApproval = false
        }
        if launchAtLoginEnabled != nextEnabled || launchAtLoginRequiresApproval != nextRequiresApproval {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
                launchAtLoginEnabled = nextEnabled
                launchAtLoginRequiresApproval = nextRequiresApproval
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
            if launchAtLoginRequiresApproval {
                setStatus("请在「系统设置 → 登录项」中允许剪存开机启动", tone: .warning)
                showInlineSettingsFeedback("需在系统设置中允许开机启动", symbol: "exclamationmark.triangle.fill", tone: .warning)
            } else {
                let message = launchAtLoginEnabled ? "已开启开机自动启动" : "已关闭开机自动启动"
                setStatus(message, tone: .success, autoResetSuccess: true)
                showInlineSettingsFeedback(message, symbol: "checkmark.circle.fill", tone: .success)
            }
        } catch {
            refreshLaunchAtLoginStatus()
            setStatus("开机启动设置失败：\(error.localizedDescription)", tone: .warning)
            showInlineSettingsFeedback("开机启动设置失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
            syncLogger.error("Failed to update SMAppService.mainApp (\(enabled, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func applySyncSettings() {
        let previousRelayURL = appliedRelayURL
        let trimmedURL = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmedURL
        appliedRelayURL = trimmedURL

        let prefs = currentPreferences
        prefs.save()
        if trimmedURL != previousRelayURL {
            let targets = [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
            ICloudRelayURLSync.saveAndSyncToICloud(trimmedURL, targets: targets)
        }

        let invalidRelay = prefs.relayEnabled && prefs.normalizedRelayURL == nil
        let msg = invalidRelay
            ? "云中继地址须使用 wss:// 或 https://"
            : "同步已更新：\(prefs.activeChannelsSummary)"
        updateBackgroundSyncActivity()
        restartCoordinator(with: prefs, statusMessage: msg, tone: invalidRelay ? .warning : .success)
        if showingSettings {
            showInlineSettingsFeedback(
                invalidRelay ? "请检查云中继地址格式" : "已应用云中继地址",
                symbol: invalidRelay ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                tone: invalidRelay ? .warning : .success
            )
        }
    }

    // MARK: - Pairing Key & Passphrase

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            setStatus("导出同步密钥失败", tone: .warning)
            showInlineSettingsFeedback("导出同步密钥失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        let item = NSPasteboardItem()
        let identifier = Data(UUID().uuidString.utf8)
        item.setString(ClipItem.syncKeyPrefix + keyBase64, forType: .string)
        item.setData(identifier, forType: Self.concealedPasteboardType)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            setStatus("复制同步密钥失败", tone: .warning)
            showInlineSettingsFeedback("复制同步密钥失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        syncKeyPasteboardExport = (pasteboard.changeCount, identifier)
        syncKeyPasteboardExpiry?.cancel()
        syncKeyPasteboardExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ClipItem.syncKeyPasteboardLifetime))
            guard !Task.isCancelled else { return }
            self?.clearExportedSyncKey()
        }
        monitor.markCurrentPasteboardHandled()
        markCopiedTarget(.syncKey)
        setStatus("已复制同步密钥，请在 2 分钟内到其他设备导入", tone: .success, autoResetSuccess: true)
        showInlineSettingsFeedback("已复制同步密钥（2 分钟后自动清空）", symbol: "key.fill", tone: .success)
    }

    private func clearExportedSyncKey() {
        guard let export = syncKeyPasteboardExport else { return }
        syncKeyPasteboardExport = nil
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == export.changeCount,
              pasteboard.data(forType: Self.concealedPasteboardType) == export.identifier,
              pasteboard.changeCount == export.changeCount else { return }
        pasteboard.clearContents()
        monitor.markCurrentPasteboardHandled()
    }

    func importSyncKeyFromPasteboard() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            setStatus("剪贴板里没有同步密钥", tone: .warning)
            showInlineSettingsFeedback("剪贴板里没有同步密钥", symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        let payload = ClipItem.isExcludedSecretText(raw) ? String(raw.dropFirst(ClipItem.syncKeyPrefix.count)) : raw
        do {
            try crypto.importMasterKeyBase64(payload)
            CloudKitTransport.clearStoredChangeToken()
            let nextFingerprint = crypto.roomFingerprint()
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                roomFingerprint = nextFingerprint
                keyMismatchWarning = false
            }
            restartCoordinator(with: currentPreferences, statusMessage: "已导入同步密钥 · 房间 \(roomFingerprint)", tone: .success)
            showInlineSettingsFeedback("密钥导入成功 · 房间 \(roomFingerprint)", symbol: "checkmark.circle.fill", tone: .success)
        } catch {
            setStatus("无效的同步密钥格式", tone: .warning)
            showInlineSettingsFeedback("无效的同步密钥格式", symbol: "exclamationmark.triangle.fill", tone: .warning)
        }
    }

    func applyPassphrase() {
        guard !isApplyingPassphrase else { return }
        let trimmed = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            let msg = "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符"
            setStatus(msg, tone: .warning)
            showInlineSettingsFeedback(msg, symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        let activeCrypto = crypto
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
            isApplyingPassphrase = true
        }
        setStatus("正在安全派生密钥…", tone: .progress)
        Task {
            defer {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                    isApplyingPassphrase = false
                }
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try activeCrypto.applyPassphrase(trimmed)
                }.value
                CloudKitTransport.clearStoredChangeToken()
                let nextFingerprint = crypto.roomFingerprint()
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                    passphraseInput = ""
                    roomFingerprint = nextFingerprint
                    keyMismatchWarning = false
                }
                restartCoordinator(with: currentPreferences, statusMessage: "口令已生效 · 房间 \(roomFingerprint)", tone: .success)
                showInlineSettingsFeedback("口令已生效 · 房间 \(roomFingerprint)", symbol: "lock.fill", tone: .success)
            } catch E2EEError.passphraseTooShort(let minLen) {
                let msg = "同步口令至少需要 \(minLen) 位字符"
                setStatus(msg, tone: .warning)
                showInlineSettingsFeedback(msg, symbol: "exclamationmark.triangle.fill", tone: .warning)
            } catch {
                setStatus("设置同步口令失败", tone: .warning)
                showInlineSettingsFeedback("设置同步口令失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
            }
        }
    }

    // MARK: - Monitoring & Item Actions (Optimistic & Animated)

    func setAutoSyncLocalCopies(_ enabled: Bool) {
        guard isMonitoring != enabled else { return }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            isMonitoring = enabled
        }
        currentPreferences.save()
        if enabled {
            monitor.start()
            let msg = "已开启复制自动同步 · \(activeChannelsSummary)"
            setStatus(msg, tone: .success, autoResetSuccess: true)
            if showingSettings {
                showInlineSettingsFeedback(msg, symbol: "arrow.up.doc", tone: .success)
            }
        } else {
            monitor.stop()
            let msg = "已关闭复制自动同步（已停止剪贴板轮询）"
            setStatus(msg, tone: .warning)
            if showingSettings {
                showInlineSettingsFeedback(msg, symbol: "arrow.up.doc", tone: .neutral)
            }
        }
    }

    func toggleMonitoring() {
        setAutoSyncLocalCopies(!isMonitoring)
    }

    func captureCurrentPasteboardManually() {
        if !monitor.captureCurrentPasteboardNow() {
            setStatus("当前剪贴板没有可同步的内容", tone: .neutral)
        }
    }

    func copyToPasteboard(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        let activeCoordinator = coordinator
        if item.kind == .image || item.kind == .video {
            Task {
                guard let url = await activeCoordinator.ensureLocalMediaURL(for: item), item.canUseContent() else {
                    setStatus("媒体仍在下载中，请稍候", tone: .warning)
                    return
                }
                let image = item.kind == .image ? NSImage(contentsOf: url) : nil
                guard item.canUseContent() else { return }
                await activeCoordinator.suppressLocalEcho(for: item)
                monitor.writeMediaLocally(image: image, fileURL: url)
                lastLocalUserCopyAt = Date()
                activeLocalPasteboardHash = item.contentHash
                markRecentlyCopiedItem(item.id)
                if image != nil {
                    setStatus("已复制图片到本机剪贴板", tone: .success, autoResetSuccess: true)
                } else {
                    setStatus("已复制视频文件到本机剪贴板，可直接 Cmd+V 粘贴", tone: .success, autoResetSuccess: true)
                }
            }
            return
        }
        guard let text = item.text else { return }
        Task {
            await activeCoordinator.suppressLocalEcho(for: item)
        }
        monitor.writeTextLocally(text)
        lastLocalUserCopyAt = Date()
        activeLocalPasteboardHash = item.contentHash
        markRecentlyCopiedItem(item.id)
        setStatus("已复制到本机剪贴板", tone: .success, autoResetSuccess: true)
    }

    func revealMediaInFinder(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        Task {
            guard let url = await coordinator.ensureLocalMediaURL(for: item) else {
                setStatus("媒体文件尚未就绪", tone: .warning)
                return
            }
            guard item.canUseContent() else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func togglePin(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }

        // Optimistic immediate animated reorder so pin never waits on disk I/O
        var next = items
        next[idx].isPinned.toggle()
        next[idx].updatedAt = Date()
        let becamePinned = next[idx].isPinned
        next.sort(by: Self.isOrderedBefore)
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.reorder)) {
            items = next
        }
        setStatus(becamePinned ? "已置顶该条记录" : "已取消置顶", tone: .neutral)

        Task {
            _ = try? await coordinator.togglePinAndSync(id: item.id)
            await reload()
        }
    }

    func delete(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        if recentlyCopiedItemID == item.id {
            recentlyCopiedItemID = nil
        }
        copiedRowSlots.removeValue(forKey: item.id)
        pendingAutoWriteMediaSourceByItemID.removeValue(forKey: item.id)
        if pendingManualPullMediaItemID == item.id {
            pendingManualPullMediaItemID = nil
        }

        // Optimistic immediate animated removal
        var next = items
        next.removeAll { $0.id == item.id }
        withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
            items = next
        }
        setStatus("已删除记录", tone: .neutral)

        Task {
            await coordinator.cancelMediaDownload(for: item.id)
            if let localName = item.localMediaFileName {
                mediaStore.delete(fileName: localName)
            }
            try? await coordinator.deleteAndSync(id: item.id)
            await reload()
        }
    }

    func reload() async {
        let recent: [ClipItem]
        do {
            recent = try await coordinator.recentItems(limit: 200)
        } catch {
            syncLogger.error("Failed to load recent items from store: \(String(describing: error), privacy: .public)")
            // Keep showing what is already loaded instead of flashing an empty history.
            setStatus("本地历史读取异常：\(error.localizedDescription)", tone: .warning)
            return
        }
        let now = Date()
        let nextItems = recent.filter { $0.canUseContent(at: now) }
        syncLogger.info("reload() loaded \(recent.count, privacy: .public) raw items, \(nextItems.count, privacy: .public) usable")

        var loadedDevices = (try? await store.listDevices()) ?? knownDevices
        let localCount = nextItems.reduce(0) { $0 + ($1.originDeviceID == deviceID ? 1 : 0) }
        if localCount > 0 && !loadedDevices.contains(where: { $0.deviceID == deviceID }) {
            let localLastSeen = nextItems.filter { $0.originDeviceID == deviceID }.map(\.createdAt).max() ?? now
            loadedDevices.append(
                ClipDeviceSummary(
                    deviceID: deviceID,
                    deviceName: deviceName,
                    itemCount: localCount,
                    lastSeenAt: localLastSeen
                )
            )
            loadedDevices.sort { lhs, rhs in
                if lhs.lastSeenAt != rhs.lastSeenAt { return lhs.lastSeenAt > rhs.lastSeenAt }
                return lhs.deviceID < rhs.deviceID
            }
        }
        if knownDevices != loadedDevices {
            knownDevices = loadedDevices
        }

        // Gracefully reset device filter if the selected device no longer has any items.
        switch selectedDeviceFilter {
        case .all:
            break
        case .local:
            if !loadedDevices.contains(where: { $0.deviceID == deviceID }) {
                selectedDeviceFilter = .all
            }
        case .device(let targetID, let currentName):
            if let match = loadedDevices.first(where: { $0.deviceID == targetID }) {
                let latestName = match.deviceName.isEmpty ? currentName : match.deviceName
                if latestName != currentName {
                    selectedDeviceFilter = .device(id: targetID, name: latestName)
                }
            } else {
                selectedDeviceFilter = .all
            }
        }

        if items != nextItems {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.reorder)) {
                items = nextItems
            }
            pruneStaleThumbnailSlots()
        }
    }

    func discardExpiredItems() {
        let now = Date()
        guard let expiration = nextExpiration, expiration <= now else { return }
        let next = items.filter { $0.canUseContent(at: now) }
        if next != items {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.fluid)) {
                items = next
            }
            pruneStaleThumbnailSlots()
        }
    }

    func refreshRuntimeStatus() async {
        let nextRuntimeStatus = await coordinator.runtimeStatus()
        let nextFingerprint = crypto.roomFingerprint()
        let nextDiagnostics: ICloudDiagnostics
        if let activeCloudKit = cloudKitTransport {
            nextDiagnostics = await activeCloudKit.diagnostics()
        } else {
            nextDiagnostics = ICloudDiagnostics(
                accountStatus: "已关闭",
                cleanupPolicy: iCloudCleanupPolicy,
                lastCleanupResult: iCloudCleanupPolicy.isEnabled ? "等待开启 iCloud" : "已关闭"
            )
        }

        // Guard every @Observable write with equality checks to prevent 3-second polling storms
        if runtimeStatus != nextRuntimeStatus {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                runtimeStatus = nextRuntimeStatus
            }
        }
        if roomFingerprint != nextFingerprint {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                roomFingerprint = nextFingerprint
            }
        }
        if iCloudDiagnostics != nextDiagnostics {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.smooth)) {
                iCloudDiagnostics = nextDiagnostics
            }
        }
    }

    private func restartCoordinator(
        with prefs: MacSyncPreferences,
        statusMessage: String,
        tone: MacStatusTone = .neutral
    ) {
        coordinatorGeneration &+= 1
        let generation = coordinatorGeneration
        let priorTask = restartTask
        let previousCoordinator = coordinator
        let (nextCoordinator, nextCloudKit) = Self.makeCoordinator(
            preferences: prefs,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        coordinator = nextCoordinator
        cloudKitTransport = nextCloudKit
        updateBackgroundSyncActivity()
        setStatus(statusMessage, tone: tone, autoResetSuccess: tone == .success)

        restartTask = Task {
            await priorTask?.value
            await previousCoordinator.stop()
            guard self.coordinatorGeneration == generation else { return }
            await startCurrentCoordinator()
            guard self.coordinatorGeneration == generation else { return }
            await reload()
            await refreshRuntimeStatus()
        }
    }

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3), tolerance: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                if self.hasAnySyncChannelEnabled {
                    await self.refreshRuntimeStatus()
                }
                tick += 1
                // Non-blocking periodic incremental iCloud sync poll (~12s) so UI status updates
                // are never stalled and in-flight CloudKit pulls never overlap.
                if tick % 4 == 0,
                   self.cloudKitEnabled,
                   self.cloudKitTransport != nil,
                   !self.isManualPullInProgress,
                   self.periodicICloudPullTask == nil {
                    self.periodicICloudPullTask = Task { [weak self] in
                        defer {
                            Task { @MainActor [weak self] in
                                self?.periodicICloudPullTask = nil
                            }
                        }
                        guard let self else { return }
                        _ = await self.ingestSilentCloudKitPull(limit: 8, userInitiated: false)
                    }
                }
            }
        }
    }

    private func startCurrentCoordinator() async {
        let activeCoordinator = coordinator
        let activeCloudKit = cloudKitTransport
        await activeCoordinator.setOnRemoteItemReceivedWithSource { [weak self] item, channel, source in
            await self?.handleRemoteItem(item, via: channel, source: source)
        }
        await activeCoordinator.setOnDiagnosticEvent { [weak self] event in
            await self?.handleDiagnosticEvent(event)
        }
        if let activeCloudKit {
            await activeCloudKit.setOnCleanupPolicySynced { [weak self] policy in
                await MainActor.run {
                    self?.applyRemoteICloudCleanupPolicy(policy)
                }
            }
            await activeCloudKit.setOnRelayURLSynced { [weak self] url in
                await MainActor.run {
                    self?.applyRemoteRelayURL(url)
                }
            }
        }
        await activeCoordinator.start()
        if let activeCloudKit {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.ingestSilentCloudKitPull(
                    limit: 8,
                    userInitiated: true,
                    transport: activeCloudKit,
                    coordinator: activeCoordinator
                )
            }
        }
    }

    private func latestExistingItemCreatedAt(excluding itemID: UUID) -> Date? {
        items
            .filter { !$0.isDeleted && $0.id != itemID }
            .map(\.createdAt)
            .max()
    }

    private func latestLocalItemCreatedAt(excluding itemID: UUID) -> Date? {
        items
            .filter { !$0.isDeleted && $0.id != itemID && $0.originDeviceID == deviceID }
            .map(\.createdAt)
            .max()
    }

    private func shouldAutoWriteRemoteItemToPasteboard(
        _ item: ClipItem,
        source: SyncReceiveSource,
        forceManualPull: Bool = false
    ) -> Bool {
        guard !item.isDeleted, item.canUseContent(), item.originDeviceID != deviceID else {
            return false
        }
        if !forceManualPull && !autoWriteRemoteToPasteboard {
            return false
        }
        if let lastLocalUserCopyAt, lastLocalUserCopyAt > item.createdAt {
            return false
        }
        if source == .backfill && !forceManualPull {
            guard Date().timeIntervalSince(item.createdAt) <= 120 else {
                return false
            }
            if let newestExisting = latestExistingItemCreatedAt(excluding: item.id),
               item.createdAt < newestExisting {
                return false
            }
        } else if forceManualPull {
            if let newestLocal = latestLocalItemCreatedAt(excluding: item.id),
               item.createdAt < newestLocal {
                return false
            }
        }
        return true
    }

    @discardableResult
    private func writeRemoteItemToPasteboard(_ item: ClipItem) async -> Bool {
        guard !item.isDeleted, item.canUseContent() else { return false }
        if item.kind == .image || item.kind == .video {
            guard let localName = item.localMediaFileName else { return false }
            let url = mediaStore.fileURL(for: localName)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let image = item.kind == .image ? NSImage(contentsOf: url) : nil
            guard item.canUseContent() else { return false }
            await coordinator.suppressLocalEcho(for: item)
            monitor.writeMediaLocally(image: image, fileURL: url)
            activeLocalPasteboardHash = item.contentHash
            return true
        } else if let text = item.text {
            await coordinator.suppressLocalEcho(for: item)
            monitor.writeTextLocally(text)
            activeLocalPasteboardHash = item.contentHash
            return true
        }
        return false
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            if !keyMismatchWarning {
                withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                    keyMismatchWarning = true
                }
            }
            setStatus("收到设备消息但密钥不一致，请在设置中同步口令/密钥", tone: .warning)
        case .mediaReady(let itemID, let localFileName):
            await reload()
            guard let item = items.first(where: { $0.id == itemID }), item.canUseContent(),
                  item.localMediaFileName == localFileName else { return }
            let isManualTarget = (pendingManualPullMediaItemID == itemID)
            if isManualTarget {
                pendingManualPullMediaItemID = nil
            }
            let pendingSource = pendingAutoWriteMediaSourceByItemID.removeValue(forKey: itemID) ?? .realtime
            let newestItemID = items
                .filter { !$0.isDeleted }
                .max(by: { $0.createdAt < $1.createdAt })?
                .id
            let isTargetForPasteboard = isManualTarget || (newestItemID == itemID)
            if isTargetForPasteboard,
               shouldAutoWriteRemoteItemToPasteboard(item, source: pendingSource, forceManualPull: isManualTarget),
               await writeRemoteItemToPasteboard(item) {
                setStatus("远程媒体已下载完成，可直接 Cmd+V 粘贴", tone: .success, autoResetSuccess: true)
            } else {
                setStatus("远程媒体已缓存到本地历史", tone: .success, autoResetSuccess: true)
            }
        case .mediaTransferFailed(_, let reason):
            setStatus("媒体传输失败：\(reason)", tone: .warning)
        case .ocrCompleted:
            await reload()
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind, source: SyncReceiveSource) async {
        if item.isDeleted {
            await reload()
            await refreshRuntimeStatus()
            return
        }
        guard item.canUseContent() else { return }
        pulseRecentRemoteDelivery()
        if keyMismatchWarning {
            withAnimation(MacClipMotion.systemAdaptive(MacClipMotion.snappy)) {
                keyMismatchWarning = false
            }
        }
        if isManualPullInProgress {
            if item.originDeviceID != deviceID {
                manualPullImportedItems.append(item)
            }
            return
        }

        let shouldWrite = shouldAutoWriteRemoteItemToPasteboard(item, source: source, forceManualPull: false)
        if item.kind == .image || item.kind == .video {
            if item.localMediaFileName != nil {
                if shouldWrite, await writeRemoteItemToPasteboard(item) {
                    setStatus(
                        "刚经 \(macChannelDisplayName(channel)) 收到\(item.kind == .video ? "视频" : "图片")（来自 \(item.originDeviceName)）",
                        tone: .success,
                        autoResetSuccess: true
                    )
                } else {
                    setStatus(
                        "已同步来自 \(item.originDeviceName) 的\(item.kind == .video ? "视频" : "图片")到历史",
                        tone: .neutral
                    )
                }
            } else {
                if pendingAutoWriteMediaSourceByItemID.count > 64 {
                    pendingAutoWriteMediaSourceByItemID.removeAll(keepingCapacity: true)
                }
                pendingAutoWriteMediaSourceByItemID[item.id] = source
                if source == .realtime || shouldWrite {
                    setStatus(
                        "收到来自 \(item.originDeviceName) 的\(item.kind == .video ? "视频" : "大图")，正在解密下载…",
                        tone: .progress
                    )
                }
            }
        } else if item.text != nil {
            if shouldWrite, await writeRemoteItemToPasteboard(item) {
                setStatus(
                    "刚经 \(macChannelDisplayName(channel)) 收到来自 \(item.originDeviceName)",
                    tone: .success,
                    autoResetSuccess: true
                )
            } else {
                let message = source == .realtime
                    ? "已同步来自 \(item.originDeviceName) 的内容到历史"
                    : "已同步来自 \(item.originDeviceName) 的历史记录"
                setStatus(message, tone: .neutral)
            }
        }
        await reload()
        await refreshRuntimeStatus()
    }

    private static func isOrderedBefore(_ lhs: ClipItem, _ rhs: ClipItem) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.createdAt > rhs.createdAt
    }

    private static func makeCoordinator(
        preferences: MacSyncPreferences,
        deviceID: String,
        deviceName: String,
        store: SQLiteClipStore,
        mediaStore: MediaFileStore,
        crypto: E2EECrypto
    ) -> (SyncCoordinator, CloudKitTransport?) {
        let credentials = try? crypto.transportCredentials()

        let lan: LANTransport? = if preferences.lanEnabled, let credentials {
            LANTransport(
                deviceID: deviceID,
                credentials: credentials.lan,
                preferPeerToPeer: preferences.lanPreferPeerToPeer
            )
        } else {
            nil
        }

        let relay: (any SyncTransport)?
        let blobClient: RelayBlobClient?
        if preferences.relayEnabled, let credentials, let relayURL = preferences.normalizedRelayURL {
            relay = RelayTransport(
                baseURL: relayURL,
                roomID: credentials.roomID,
                deviceID: deviceID,
                roomAuthToken: credentials.roomAuthToken
            )
            blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: credentials.roomAuthToken)
        } else {
            relay = nil
            blobClient = nil
        }

        let cloudKit: CloudKitTransport? = preferences.cloudKitEnabled && credentials != nil
            ? CloudKitTransport(cleanupPolicy: preferences.iCloudCleanupPolicy)
            : nil

        let coordinator = SyncCoordinator(
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            lanTransport: lan,
            relayTransport: relay,
            cloudKitTransport: cloudKit,
            blobClient: blobClient
        )
        return (coordinator, cloudKit)
    }

    private static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

// MARK: - App Delegate & Push Registration

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    static weak var activeViewModel: MacAppViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.registerForRemoteNotifications()
        syncLogger.info("Requested macOS remote notification registration")
    }

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        syncLogger.info("Registered for macOS remote notifications (tokenLength=\(deviceToken.count, privacy: .public))")
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        syncLogger.warning("Failed to register for macOS remote notifications: \(error.localizedDescription, privacy: .public)")
    }

    func application(
        _ application: NSApplication,
        didReceiveRemoteNotification userInfo: [String: Any]
    ) {
        guard CloudKitTransport.isCloudKitRemoteNotification(userInfo) else { return }
        syncLogger.info("Received CloudKit remote notification; forwarding to view model")
        Task { @MainActor in
            await Self.activeViewModel?.handleRemoteNotification()
        }
    }
}

// MARK: - App Entry Point

@main
struct ClipNestMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var viewModel = MacAppViewModel()

    var body: some Scene {
        MenuBarExtra {
            MacMenuBarRootView(viewModel: viewModel)
        } label: {
            if viewModel.hasRecentRemoteDelivery {
                Image(systemName: "arrow.down.circle.fill")
                    .accessibilityLabel("剪存")
            } else {
                Image("MenuBarIcon")
                    .accessibilityLabel("剪存")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Menu Bar Root View

private struct MacMenuBarRootView: View {
    @Bindable var viewModel: MacAppViewModel
    @State private var inspectedChannel: SyncChannelKind?
    @Namespace private var channelIndicatorNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let expiration = viewModel.nextExpiration
        VStack(alignment: .leading, spacing: 9) {
            headerBar

            channelBar

            if let selected = inspectedChannel {
                MacChannelDetailCard(
                    channel: selected,
                    viewModel: viewModel,
                    onClose: {
                        withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                            inspectedChannel = nil
                        }
                    }
                )
                .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
            }

            MacObservedStatusBanner(viewModel: viewModel) {
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    inspectedChannel = nil
                    viewModel.showingSettings = true
                }
            }

            Divider()
                .opacity(0.6)

            ZStack(alignment: .top) {
                if viewModel.showingSettings {
                    MacSyncSettingsView(viewModel: viewModel)
                        .transition(MacClipTransition.pageSwitch(leading: false, reduceMotion: reduceMotion))
                } else {
                    MacClipboardListView(viewModel: viewModel)
                        .transition(MacClipTransition.pageSwitch(leading: true, reduceMotion: reduceMotion))
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .clipped()

            Divider()
                .opacity(0.6)

            footerBar
        }
        .frame(width: 368, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 396, alignment: .center)
        .animation(
            MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
            value: viewModel.showingSettings
        )
        .animation(
            MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
            value: inspectedChannel
        )
        .onAppear {
            viewModel.discardExpiredItems()
            Task { await viewModel.reload() }
            viewModel.syncICloudSilentlyIfNeeded()
        }
        .task(id: expiration) {
            guard let expiration else { return }
            while expiration > .now, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow), tolerance: .zero)
            }
            guard !Task.isCancelled else { return }
            viewModel.discardExpiredItems()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                ZStack(alignment: .leading) {
                    Text(viewModel.showingSettings ? "设置" : "剪存 ClipNest")
                        .font(.headline)
                        .lineLimit(1)
                        .id(viewModel.showingSettings)
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                }

                if !viewModel.showingSettings && !viewModel.items.isEmpty {
                    Text("\(viewModel.items.count)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(.quaternary.opacity(0.75), in: Capsule())
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                }
            }
            .animation(
                MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                value: viewModel.showingSettings
            )
            .animation(
                MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                value: viewModel.items.count
            )

            Spacer(minLength: 4)

            if !viewModel.showingSettings {
                HStack(spacing: 4) {
                    if !viewModel.isMonitoring {
                        Button {
                            viewModel.captureCurrentPasteboardManually()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "arrow.up.circle")
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(width: 14, height: 14)

                                Text("推送")
                                    .font(.callout)
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(
                            MacScalePressButtonStyle(
                                pressedScale: 0.94,
                                hoverFillOpacity: 0.09,
                                hoverTint: .accentColor,
                                cornerRadius: 6,
                                horizontalPadding: 6,
                                verticalPadding: 3
                            )
                        )
                        .help("手动同步当前剪贴板内容到其他设备")
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                    }

                    Button {
                        viewModel.pullLatestFromEnabledChannels()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: viewModel.isPulling ? "arrow.clockwise" : "arrow.down.circle")
                                .font(.system(size: 12, weight: .medium))
                                .symbolEffect(.rotate, options: .repeating, isActive: viewModel.isPulling && !reduceMotion)
                                .macSymbolReplace(reduceMotion: reduceMotion)
                                .frame(width: 14, height: 14)

                            Text(viewModel.isPulling ? "拉取中" : "拉取")
                                .font(.callout)
                                .lineLimit(1)
                                .contentTransition(.interpolate)
                        }
                        .foregroundStyle(viewModel.isPulling ? Color.accentColor : .primary)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(
                        MacScalePressButtonStyle(
                            pressedScale: 0.94,
                            hoverFillOpacity: 0.09,
                            cornerRadius: 6,
                            horizontalPadding: 6,
                            verticalPadding: 3
                        )
                    )
                    .disabled(viewModel.isPulling)
                    .help("从所有已开启的同步方式拉取最新内容")

                    Button {
                        viewModel.toggleMonitoring()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: viewModel.isMonitoring ? "pause.circle" : "play.circle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .macSymbolReplace(reduceMotion: reduceMotion)
                                .frame(width: 14, height: 14)
                            Text(viewModel.isMonitoring ? "暂停" : "恢复")
                                .font(.callout)
                                .lineLimit(1)
                                .contentTransition(.interpolate)
                        }
                        .foregroundStyle(viewModel.isMonitoring ? Color.primary : Color.orange)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(
                        MacScalePressButtonStyle(
                            pressedScale: 0.94,
                            hoverFillOpacity: 0.09,
                            hoverTint: viewModel.isMonitoring ? .primary : .orange,
                            cornerRadius: 6,
                            horizontalPadding: 6,
                            verticalPadding: 3
                        )
                    )
                    .animation(
                        MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion),
                        value: viewModel.isMonitoring
                    )
                    .help(viewModel.isMonitoring ? "关闭复制自动同步（停止剪贴板轮询）" : "开启复制自动同步")
                }
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                    value: viewModel.isMonitoring
                )
                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            }

            Button {
                if viewModel.showingSettings {
                    viewModel.commitPendingRelayURLIfNeeded()
                }
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    if !viewModel.showingSettings {
                        inspectedChannel = nil
                    }
                    viewModel.showingSettings.toggle()
                }
            } label: {
                Image(systemName: viewModel.showingSettings ? "xmark" : "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .macSymbolReplace(reduceMotion: reduceMotion)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(
                MacScalePressButtonStyle(
                    pressedScale: 0.90,
                    hoverFillOpacity: 0.10,
                    cornerRadius: 6
                )
            )
            .help(viewModel.showingSettings ? "返回剪贴板列表" : "设置")
        }
    }

    private var channelBar: some View {
        let isFingerprintCopied = viewModel.copiedTarget == .roomFingerprint
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                MacChannelIconButton(
                    symbol: (viewModel.lanEnabled && (viewModel.lanPreferPeerToPeer || (viewModel.runtimeStatus.lanConnected && viewModel.runtimeStatus.lanDetails.isPurePeerToPeer)))
                        ? "dot.radiowaves.left.and.right"
                        : "wifi",
                    label: "局域网",
                    enabled: viewModel.lanEnabled,
                    connected: viewModel.runtimeStatus.lanConnected,
                    isSelected: inspectedChannel == .lan,
                    indicatorNamespace: channelIndicatorNamespace,
                    helpText: viewModel.lanEnabled
                        ? "局域网（\(viewModel.runtimeStatus.lanConnected ? viewModel.runtimeStatus.lanDetails.detailLabel : (viewModel.lanPreferPeerToPeer ? "等待 P2P 设备" : "等待设备"))）· 点击查看详情"
                        : "局域网（已关闭）· 点击查看详情"
                ) {
                    withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                        inspectedChannel = (inspectedChannel == .lan) ? nil : .lan
                    }
                }

                MacChannelIconButton(
                    symbol: viewModel.relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle",
                    label: "云中继",
                    enabled: viewModel.relayEnabled,
                    connected: viewModel.runtimeStatus.relayConnected,
                    isSelected: inspectedChannel == .relay,
                    indicatorNamespace: channelIndicatorNamespace,
                    helpText: viewModel.relayEnabled
                        ? "云中继（\(viewModel.runtimeStatus.relayConnected ? "已连接" : (viewModel.isAppliedRelayURLValid ? "连接中" : "地址无效"))）· 点击查看详情"
                        : "云中继（已关闭）· 点击查看详情"
                ) {
                    withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                        inspectedChannel = (inspectedChannel == .relay) ? nil : .relay
                    }
                }

                MacChannelIconButton(
                    symbol: viewModel.cloudKitEnabled ? "icloud.fill" : "icloud",
                    label: "iCloud",
                    enabled: viewModel.cloudKitEnabled,
                    connected: viewModel.runtimeStatus.cloudKitAvailable,
                    isSelected: inspectedChannel == .cloudKit,
                    indicatorNamespace: channelIndicatorNamespace,
                    helpText: viewModel.cloudKitEnabled
                        ? "iCloud（\(viewModel.runtimeStatus.cloudKitAvailable ? "已就绪" : "检测中")）· 点击查看详情"
                        : "iCloud（已关闭）· 点击查看详情"
                ) {
                    withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                        inspectedChannel = (inspectedChannel == .cloudKit) ? nil : .cloudKit
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                viewModel.copyRoomFingerprintToPasteboard()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isFingerprintCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5, weight: .semibold))
                        .macSymbolReplace(reduceMotion: reduceMotion)
                        .foregroundStyle(isFingerprintCopied ? .green : .secondary)

                    Text(isFingerprintCopied ? "已复制 \(viewModel.roomFingerprint)" : "房间 \(viewModel.roomFingerprint)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(isFingerprintCopied ? .green : .secondary)
                        .contentTransition(.interpolate)
                }
            }
            .buttonStyle(
                MacScalePressButtonStyle(
                    pressedScale: 0.94,
                    hoverFillOpacity: 0.08,
                    hoverTint: isFingerprintCopied ? .green : .primary,
                    cornerRadius: 6,
                    horizontalPadding: 6,
                    verticalPadding: 3
                )
            )
            .animation(
                MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                value: isFingerprintCopied
            )
            .help("点击复制房间指纹")
        }
    }

    private var footerBar: some View {
        let dotColor: Color = {
            if !viewModel.hasAnySyncChannelEnabled { return .secondary.opacity(0.6) }
            return viewModel.isAnySyncChannelConnected ? .green : .orange
        }()

        return HStack(spacing: 6) {
            MacLiveStatusDot(
                color: dotColor,
                isPulsing: viewModel.hasAnySyncChannelEnabled && !viewModel.isAnySyncChannelConnected,
                size: 5.5
            )

            Text(viewModel.activeChannelsSummary)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .contentTransition(.interpolate)
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion),
                    value: viewModel.activeChannelsSummary
                )

            Spacer()

            Button("退出剪存") {
                NSApplication.shared.terminate(nil)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .buttonStyle(
                MacScalePressButtonStyle(
                    pressedScale: 0.94,
                    hoverFillOpacity: 0.09,
                    cornerRadius: 5,
                    horizontalPadding: 6,
                    verticalPadding: 2.5
                )
            )
        }
    }
}

// MARK: - Animated Status Banner

/// Isolated observer for `statusText`/`statusTone` so transient status updates never
/// invalidate `MacMenuBarRootView` or the clipboard list subtree.
private struct MacObservedStatusBanner: View {
    let viewModel: MacAppViewModel
    let onOpenSettings: () -> Void

    var body: some View {
        MacStatusBanner(
            text: viewModel.statusText,
            tone: viewModel.keyMismatchWarning ? .warning : viewModel.statusTone,
            showPairingShortcut: viewModel.keyMismatchWarning && !viewModel.showingSettings,
            onOpenSettings: onOpenSettings
        )
    }
}

private struct MacStatusBanner: View {
    let text: String
    let tone: MacStatusTone
    let showPairingShortcut: Bool
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var backgroundTint: Color {
        switch tone {
        case .neutral: return Color.primary.opacity(0.04)
        case .success: return Color.green.opacity(0.11)
        case .warning: return Color.orange.opacity(0.13)
        case .progress: return Color.accentColor.opacity(0.10)
        }
    }

    private var borderTint: Color {
        switch tone {
        case .neutral: return Color.primary.opacity(0.06)
        case .success: return Color.green.opacity(0.24)
        case .warning: return Color.orange.opacity(0.28)
        case .progress: return Color.accentColor.opacity(0.22)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: tone.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tone.tint)
                .symbolEffect(.rotate, options: .repeating, isActive: tone == .progress && !reduceMotion)
                .macSymbolReplace(reduceMotion: reduceMotion)
                .frame(width: 13, height: 13)

            ZStack(alignment: .leading) {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(tone == .neutral ? Color.secondary : (tone == .warning ? Color.orange : Color.primary))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(text)
                    .transition(MacClipTransition.banner(reduceMotion: reduceMotion))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()

            if showPairingShortcut {
                Button("去配对") {
                    onOpenSettings()
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .frame(minHeight: 26)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(backgroundTint)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(borderTint, lineWidth: 0.75)
        }
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: text)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: tone)
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: showPairingShortcut)
    }
}

// MARK: - Clipboard List, Search & Gliding Category Filter

private struct MacClipboardListView: View {
    @Bindable var viewModel: MacAppViewModel
    @Namespace private var categoryNamespace
    @FocusState private var isSearchFocused: Bool
    @State private var measuredContentHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visibleCategories: [MacFilterCategory] {
        let pinnedCount = viewModel.count(for: .pinned)
        return MacFilterCategory.allCases.filter { category in
            if category == .pinned {
                return pinnedCount > 0 || viewModel.selectedCategory == .pinned
            }
            return true
        }
    }

    private var showDeviceFilter: Bool {
        viewModel.knownDevices.count > 1 || viewModel.selectedDeviceFilter != .all
    }

    private var emptyStateKey: String {
        if viewModel.items.isEmpty {
            return viewModel.isMonitoring ? "all-empty-auto" : "all-empty-manual"
        }
        if !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "search-empty" }
        if viewModel.selectedDeviceFilter != .all && viewModel.selectedCategory == .all {
            return "device-empty-\(viewModel.deviceFilterTitle)"
        }
        return "category-empty-\(viewModel.selectedCategory.rawValue)-\(viewModel.deviceFilterTitle)"
    }

    private static let maxScrollHeight: CGFloat = 346

    /// Fits short lists to their real height so no blank band is left below one-line rows.
    private var targetScrollHeight: CGFloat {
        // Even single-line rows overflow the viewport from here on; skip measuring a lazy stack.
        guard viewModel.filteredItems.count < 8 else { return Self.maxScrollHeight }
        let estimated = CGFloat(8 + viewModel.filteredItems.count * 62)
        return min(measuredContentHeight ?? estimated, Self.maxScrollHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !viewModel.items.isEmpty || !viewModel.searchText.isEmpty {
                HStack(spacing: 6) {
                    searchBar
                    if showDeviceFilter {
                        deviceFilterMenu
                            .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                    }
                }
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                    value: showDeviceFilter
                )
                .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
            }

            if !viewModel.items.isEmpty {
                categoryFilterBar
                    .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
            }

            ZStack(alignment: .top) {
                if viewModel.filteredItems.isEmpty {
                    emptyStateView
                        .id(emptyStateKey)
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(viewModel.filteredItems) { item in
                                MacClipItemRow(
                                    item: item,
                                    localDeviceID: viewModel.localDeviceID,
                                    isCurrentOnPasteboard: item.contentHash == viewModel.activeLocalPasteboardHash,
                                    copiedSlot: viewModel.copiedSlot(for: item.id),
                                    thumbnailSlot: (item.kind == .image || item.kind == .video)
                                        ? viewModel.thumbnailSlot(for: item)
                                        : nil,
                                    onCopy: { viewModel.copyToPasteboard(item) },
                                    onRevealInFinder: { viewModel.revealMediaInFinder(item) },
                                    onTogglePin: { viewModel.togglePin(item) },
                                    onDelete: { viewModel.delete(item) }
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.opacity)
                            }
                        }
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            measuredContentHeight = height
                        }
                        .animation(
                            MacClipMotion.adaptive(MacClipMotion.reorder, reduceMotion: reduceMotion),
                            value: viewModel.filteredItemIDs
                        )
                    }
                    .scrollIndicators(.hidden, axes: .horizontal)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .frame(maxWidth: .infinity)
                    .frame(height: targetScrollHeight)
                    .animation(
                        MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
                        value: targetScrollHeight
                    )
                    .transition(.opacity)
                }
            }
            .clipped()
        }
        .animation(
            MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
            value: viewModel.items.isEmpty
        )
        .animation(
            MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
            value: viewModel.filteredItems.isEmpty
        )
        .animation(
            MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
            value: emptyStateKey
        )
    }

    private var deviceFilterMenu: some View {
        let isFiltered = viewModel.selectedDeviceFilter != .all
        return Menu {
            Button {
                viewModel.selectDeviceFilter(.all)
            } label: {
                if viewModel.selectedDeviceFilter == .all {
                    Label("全部设备（\(viewModel.items.count)）", systemImage: "checkmark")
                } else {
                    Label("全部设备（\(viewModel.items.count)）", systemImage: "laptopcomputer.and.iphone")
                }
            }

            Divider()

            if viewModel.localDeviceItemCount > 0 || viewModel.selectedDeviceFilter == .local {
                Button {
                    viewModel.selectDeviceFilter(.local)
                } label: {
                    let symbol = viewModel.selectedDeviceFilter == .local
                        ? "checkmark"
                        : macDeviceSymbol(for: viewModel.localDeviceName, isLocal: true)
                    Label("本机（\(viewModel.localDeviceItemCount)）", systemImage: symbol)
                }
            }

            ForEach(viewModel.remoteKnownDevices) { device in
                let displayName = device.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "其他设备"
                    : device.deviceName
                let targetFilter = MacDeviceFilter.device(id: device.deviceID, name: displayName)
                let isSelected = viewModel.selectedDeviceFilter == targetFilter
                Button {
                    viewModel.selectDeviceFilter(targetFilter)
                } label: {
                    let symbol = isSelected ? "checkmark" : macDeviceSymbol(for: displayName, isLocal: false)
                    Label("\(displayName)（\(device.itemCount)）", systemImage: symbol)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: viewModel.deviceFilterSymbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(viewModel.deviceFilterCompactTitle)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .opacity(0.7)
            }
            .foregroundStyle(isFiltered ? Color.accentColor : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: 104)
            .background {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(isFiltered ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(
                        isFiltered ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("按来源设备筛选（当前：\(viewModel.deviceFilterTitle)）")
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isSearchFocused ? Color.accentColor : .secondary)

            TextField("搜索剪贴板、链接或设备…", text: $viewModel.searchText)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isSearchFocused)

            if !viewModel.searchText.isEmpty {
                Button {
                    viewModel.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(
                    MacScalePressButtonStyle(
                        pressedScale: 0.85,
                        hoverFillOpacity: 0.08,
                        cornerRadius: 10
                    )
                )
                .help("清除搜索")
                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(Color.primary.opacity(isSearchFocused ? 0.065 : 0.045))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .strokeBorder(
                    isSearchFocused ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: isSearchFocused ? 1.1 : 0.75
                )
        }
        .animation(MacClipMotion.adaptive(MacClipMotion.micro, reduceMotion: reduceMotion), value: isSearchFocused)
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: viewModel.searchText.isEmpty)
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(visibleCategories) { category in
                    MacCategoryChip(
                        category: category,
                        count: viewModel.count(for: category),
                        isSelected: viewModel.selectedCategory == category,
                        namespace: categoryNamespace
                    ) {
                        viewModel.selectCategory(category)
                    }
                    .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                }
            }
            .padding(.vertical, 1)
            .animation(
                MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                value: visibleCategories
            )
            .animation(
                MacClipMotion.adaptive(MacClipMotion.tactile, reduceMotion: reduceMotion),
                value: viewModel.selectedCategory
            )
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private var emptyStateView: some View {
        VStack(spacing: 7) {
            if viewModel.items.isEmpty {
                Image(systemName: viewModel.isMonitoring ? "doc.on.clipboard" : "pause.circle")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(
                        viewModel.isMonitoring
                            ? AnyShapeStyle(HierarchicalShapeStyle.tertiary)
                            : AnyShapeStyle(Color.orange.opacity(0.75))
                    )
                    .macSymbolReplace(reduceMotion: reduceMotion)
                Text(
                    viewModel.isMonitoring
                        ? "暂无记录，复制文字、截图或在访达复制视频即可自动同步。"
                        : "复制自动同步已关闭，本机复制不会自动上传。可重新开启或点击顶部「推送」手动同步。"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                if !viewModel.isMonitoring {
                    HStack(spacing: 6) {
                        Button("手动推送当前剪贴板") {
                            viewModel.captureCurrentPasteboardManually()
                        }
                        .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))

                        Button("开启自动同步") {
                            viewModel.setAutoSyncLocalCopies(true)
                        }
                        .buttonStyle(MacActionButtonStyle(emphasis: .prominent, compact: true))
                    }
                    .padding(.top, 2)
                    .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                }
            } else if !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                Text("没有匹配「\(viewModel.searchText)」的记录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("清除搜索") {
                    viewModel.clearSearch()
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
            } else if viewModel.selectedDeviceFilter != .all && viewModel.selectedCategory == .all {
                Image(systemName: viewModel.deviceFilterSymbol)
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                Text("「\(viewModel.deviceFilterTitle)」暂无记录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("查看全部设备") {
                    viewModel.selectDeviceFilter(.all)
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
            } else {
                Image(systemName: viewModel.selectedCategory.symbol)
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(
                    viewModel.selectedDeviceFilter == .all
                        ? "「\(viewModel.selectedCategory.title)」分类下暂无记录"
                        : "「\(viewModel.deviceFilterTitle)」的「\(viewModel.selectedCategory.title)」分类下暂无记录"
                )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 6) {
                    Button("查看全部分类") {
                        viewModel.selectCategory(.all)
                    }
                    .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))

                    if viewModel.selectedDeviceFilter != .all {
                        Button("全部设备") {
                            viewModel.selectDeviceFilter(.all)
                        }
                        .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 102)
        .padding(.vertical, 6)
    }
}

private struct MacCategoryChip: View {
    let category: MacFilterCategory
    let count: Int
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(category.title)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                    .opacity(isSelected ? 0.9 : 0.65)
            }
            .foregroundStyle(isSelected ? Color.accentColor : (isHovered ? .primary : .secondary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                ZStack {
                    if isSelected {
                        Capsule()
                            .fill(Color.accentColor.opacity(0.15))
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                            }
                            .macMatchedGeometry(
                                id: "macActiveCategoryPill",
                                in: namespace,
                                enabled: !reduceMotion
                            )
                    } else {
                        Capsule()
                            .fill(Color.primary.opacity(isHovered ? 0.08 : 0.035))
                    }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(MacScalePressButtonStyle(pressedScale: 0.94))
        .animation(MacClipMotion.hover(isHovered, reduceMotion: reduceMotion), value: isHovered)
        .animation(MacClipMotion.adaptive(MacClipMotion.tactile, reduceMotion: reduceMotion), value: isSelected)
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: count)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Clipboard Item Row

private struct MacClipItemRow: View {
    let item: ClipItem
    let localDeviceID: String
    let isCurrentOnPasteboard: Bool
    let copiedSlot: MacRowCopiedSlot
    let thumbnailSlot: MacThumbnailSlot?
    let onCopy: () -> Void
    let onRevealInFinder: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isCopied: Bool {
        copiedSlot.isCopied
    }

    private var meta: MacClipRowDisplayMeta {
        MacRowDisplayMetaCache.meta(for: item)
    }

    private var isLocalOrigin: Bool {
        item.originDeviceID == localDeviceID
    }

    private var originLabel: String {
        if isLocalOrigin {
            return "本机"
        }
        let trimmed = item.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "其他设备" : trimmed
    }

    private var originDeviceSymbol: String {
        macDeviceSymbol(for: item.originDeviceName, isLocal: isLocalOrigin)
    }

    private var isMedia: Bool {
        item.kind == .image || item.kind == .video
    }

    private var isPendingMediaDownload: Bool {
        isMedia && item.localMediaFileName == nil && item.payloadData == nil && item.remoteBlobID != nil
    }

    private var parsedColor: HexColor? {
        meta.parsedColor
    }

    private var surfaceFill: Color {
        if isCopied {
            return Color.green.opacity(0.15)
        }
        if isHovered {
            return Color.primary.opacity(0.085)
        }
        return Color.primary.opacity(0.045)
    }

    private var borderStroke: Color {
        if isCopied {
            return Color.green.opacity(0.45)
        }
        if isHovered {
            return Color.primary.opacity(0.14)
        }
        return item.isPinned ? Color.orange.opacity(0.22) : Color.primary.opacity(0.06)
    }

    var body: some View {
        Button(action: onCopy) {
            HStack(spacing: 8) {
                if isMedia, let thumbnailSlot {
                    MacMediaThumbnail(
                        slot: thumbnailSlot,
                        isVideo: item.kind == .video,
                        isPendingDownload: isPendingMediaDownload,
                        isParentHovered: isHovered
                    )
                } else if let parsedColor {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(parsedColor.swiftUIColor)
                        .frame(width: 28, height: 28)
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                        }
                        .scaleEffect(isHovered && !reduceMotion ? 1.05 : 1.0)
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(meta.previewText)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 4) {
                        if item.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                        if item.kind == .url {
                            Image(systemName: "link")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.blue.opacity(0.85))
                        }
                        HStack(spacing: 2.5) {
                            Image(systemName: originDeviceSymbol)
                                .font(.system(size: 9, weight: .medium))
                            Text(originLabel)
                                .font(.caption2.weight(isLocalOrigin ? .medium : .regular))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isLocalOrigin ? Color.secondary : Color.accentColor.opacity(0.9))

                        Text("· \(meta.timeText)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if isCurrentOnPasteboard {
                            Text("当前")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.13), in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.5)
                                }
                                .fixedSize()
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MacScalePressButtonStyle(pressedScale: 0.985))
        .accessibilityHint("复制到剪贴板")
        .accessibilityAction(named: item.isPinned ? "取消置顶" : "置顶", onTogglePin)
        .accessibilityAction(named: "删除", onDelete)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(surfaceFill)
        }
        .overlay(alignment: .trailing) {
            trailingControls
                .padding(.trailing, 7)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: isCopied ? 1.2 : 0.75)
        }
        .clipped()
        .animation(MacClipMotion.hover(isHovered, reduceMotion: reduceMotion), value: isHovered)
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: isCopied)
        .animation(MacClipMotion.adaptive(MacClipMotion.micro, reduceMotion: reduceMotion), value: item.isPinned)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button {
                onCopy()
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }

            if isMedia {
                Button {
                    onRevealInFinder()
                } label: {
                    Label("在访达中显示", systemImage: "folder")
                }
            }

            Button {
                onTogglePin()
            } label: {
                Label(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin")
            }

            Divider()

            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        // All action icons appear together on hover (never permanently floating in the middle);
        // overlaid with a soft backing capsule so text never reflows when hovering or copying.
        let showActions = isHovered && !isCopied

        ZStack(alignment: .trailing) {
            HStack(spacing: 2) {
                if isMedia {
                    Button(action: onRevealInFinder) {
                        Image(systemName: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(
                        MacScalePressButtonStyle(
                            pressedScale: 0.88,
                            hoverFillOpacity: 0.12,
                            cornerRadius: 5.5
                        )
                    )
                    .help("在访达中显示")
                }

                Button(action: onTogglePin) {
                    Image(systemName: item.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(item.isPinned ? .orange : .secondary)
                        .macSymbolReplace(reduceMotion: reduceMotion)
                        .rotationEffect(.degrees(item.isPinned || reduceMotion ? 0 : 12))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(
                    MacScalePressButtonStyle(
                        pressedScale: 0.86,
                        hoverFillOpacity: 0.12,
                        hoverTint: item.isPinned ? .orange : .primary,
                        cornerRadius: 5.5
                    )
                )
                .help(item.isPinned ? "取消置顶" : "置顶")

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(
                    MacScalePressButtonStyle(
                        pressedScale: 0.86,
                        hoverFillOpacity: 0.14,
                        hoverTint: .red,
                        cornerRadius: 5.5
                    )
                )
                .help("删除此条记录")
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6)
            }
            .opacity(showActions ? 1 : 0)
            .scaleEffect(showActions || reduceMotion ? 1.0 : 0.90, anchor: .trailing)
            .allowsHitTesting(showActions)

            if isCopied {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .macSymbolReplace(reduceMotion: reduceMotion)
                    Text("已复制")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(.regularMaterial, in: Capsule())
                .background(Color.green.opacity(0.16), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.green.opacity(0.30), lineWidth: 0.75)
                )
                .fixedSize()
                .allowsHitTesting(false)
                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            }
        }
    }
}

// MARK: - Media Thumbnail (Isolated Observation + Smooth Reveal)

private struct MacMediaThumbnail: View {
    let slot: MacThumbnailSlot
    let isVideo: Bool
    let isPendingDownload: Bool
    var isParentHovered: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.quaternary.opacity(0.85))

            if let image = slot.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(isParentHovered && !reduceMotion ? 1.05 : 1.0)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .scale(scale: 0.95))
                    )
            } else {
                Image(systemName: isVideo ? "video.fill" : "photo")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            if isPendingDownload {
                ZStack {
                    Circle()
                        .fill(.black.opacity(0.46))
                        .frame(width: 22, height: 22)
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            } else if isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .scaleEffect(isParentHovered && !reduceMotion ? 1.08 : 1.0)
                    .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
        }
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: slot.image != nil)
        .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: isPendingDownload)
        .animation(MacClipMotion.hover(isParentHovered, reduceMotion: reduceMotion), value: isParentHovered)
    }
}

// MARK: - Channel Icon Button & Detail Card

private struct MacChannelIconButton: View {
    let symbol: String
    let label: String
    let enabled: Bool
    let connected: Bool
    let isSelected: Bool
    let indicatorNamespace: Namespace.ID
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var iconColor: Color {
        guard enabled else { return .secondary.opacity(0.42) }
        return connected ? .green : .green.opacity(0.75)
    }

    private var statusDotColor: Color {
        connected ? .green : .orange
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack(alignment: .bottomTrailing) {
                    if enabled && connected {
                        Circle()
                            .fill(Color.green.opacity(isHovered || isSelected ? 0.14 : 0.08))
                            .frame(width: 24, height: 22)
                            .transition(.opacity)
                    }

                    Image(systemName: symbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .macSymbolReplace(reduceMotion: reduceMotion)
                        .frame(width: 24, height: 20)

                    if enabled {
                        MacLiveStatusDot(
                            color: statusDotColor,
                            isPulsing: !connected,
                            size: 4.5
                        )
                        .offset(x: 2, y: 1)
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            isSelected
                                ? iconColor.opacity(0.14)
                                : Color.primary.opacity(isHovered ? 0.08 : 0)
                        )
                }

                ZStack {
                    Capsule()
                        .fill(.clear)
                        .frame(width: 14, height: 2)

                    if isSelected {
                        Capsule()
                            .fill(iconColor)
                            .frame(width: 14, height: 2)
                            .macMatchedGeometry(
                                id: "macSelectedChannelBar",
                                in: indicatorNamespace,
                                enabled: !reduceMotion
                            )
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.45))
                            )
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MacScalePressButtonStyle(pressedScale: 0.90))
        .animation(MacClipMotion.hover(isHovered, reduceMotion: reduceMotion), value: isHovered)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: enabled)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: connected)
        .animation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion), value: isSelected)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
        .accessibilityLabel("\(label)，\(enabled ? (connected ? "已开启并连接" : "已开启等待连接") : "已关闭")")
        .accessibilityHint("点击查看通道详情")
    }
}

private struct MacChannelDetailCard: View {
    let channel: SyncChannelKind
    @Bindable var viewModel: MacAppViewModel
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isEnabled: Bool {
        switch channel {
        case .lan: return viewModel.lanEnabled
        case .relay: return viewModel.relayEnabled
        case .cloudKit: return viewModel.cloudKitEnabled
        }
    }

    private var isConnected: Bool {
        switch channel {
        case .lan: return viewModel.runtimeStatus.lanConnected
        case .relay: return viewModel.runtimeStatus.relayConnected
        case .cloudKit: return viewModel.runtimeStatus.cloudKitAvailable
        }
    }

    private var title: String {
        switch channel {
        case .lan: return "局域网直连"
        case .relay: return "加密云中继"
        case .cloudKit: return "iCloud 同步"
        }
    }

    private var symbol: String {
        switch channel {
        case .lan:
            return (isEnabled && (viewModel.lanPreferPeerToPeer || (isConnected && viewModel.runtimeStatus.lanDetails.isPurePeerToPeer)))
                ? "dot.radiowaves.left.and.right"
                : "wifi"
        case .relay:
            return isEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
        case .cloudKit:
            return isEnabled ? "icloud.fill" : "icloud"
        }
    }

    private var statusBadge: (text: String, color: Color) {
        guard isEnabled else { return ("已关闭", .secondary) }
        switch channel {
        case .lan:
            return isConnected
                ? (viewModel.runtimeStatus.lanDetails.shortLabel, .green)
                : (viewModel.lanPreferPeerToPeer ? "等待 P2P" : "等待设备", .orange)
        case .relay:
            if !viewModel.isAppliedRelayURLValid { return ("地址无效", .orange) }
            return isConnected ? ("已连接", .green) : ("连接中", .orange)
        case .cloudKit:
            return isConnected ? ("已就绪", .green) : ("检测中", .orange)
        }
    }

    private var relayHostDisplay: String {
        let trimmed = viewModel.appliedRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = RelayEndpoint.baseURL(from: trimmed), let host = url.host {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return trimmed.isEmpty ? "未配置" : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isEnabled ? (isConnected ? .green : .green.opacity(0.8)) : .secondary)
                    .macSymbolReplace(reduceMotion: reduceMotion)

                Text(title)
                    .font(.caption.weight(.semibold))

                HStack(spacing: 3) {
                    if isEnabled {
                        MacLiveStatusDot(
                            color: statusBadge.color,
                            isPulsing: !isConnected,
                            size: 4.5
                        )
                    }
                    Text(statusBadge.text)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(statusBadge.color)
                        .contentTransition(.interpolate)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(statusBadge.color.opacity(0.13), in: Capsule())

                Spacer(minLength: 4)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(
                    MacScalePressButtonStyle(
                        pressedScale: 0.86,
                        hoverFillOpacity: 0.12,
                        cornerRadius: 5
                    )
                )
                .help("收起详情")
            }

            Divider()
                .opacity(0.6)

            VStack(alignment: .leading, spacing: 4) {
                switch channel {
                case .lan:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("连接策略", value: viewModel.lanPreferPeerToPeer ? "P2P 优先（不尝试 Wi-Fi）" : "Wi-Fi / P2P 自动")
                    detailRow(
                        "连接链路",
                        value: isEnabled
                            ? (isConnected
                                ? viewModel.runtimeStatus.lanDetails.detailLabel
                                : (viewModel.lanPreferPeerToPeer ? "等待近距离 AWDL 设备" : "等待同房间设备（Wi-Fi / P2P）"))
                            : "未启用"
                    )
                    if isEnabled && isConnected {
                        numericDetailRow("已连设备", count: viewModel.runtimeStatus.lanDetails.readyPeerCount, unit: "台")
                            .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                        if !viewModel.runtimeStatus.lanDetails.interfaceNames.isEmpty {
                            detailRow("底层接口", value: viewModel.runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))
                                .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                        }
                    }
                    detailRow("传输加密", value: "TLS 1.2 PSK · AES-256-GCM")

                case .relay:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("连接状态", value: statusBadge.text)
                    copyableDetailRow(
                        "中继地址",
                        value: relayHostDisplay,
                        isCopied: viewModel.copiedTarget == .relayHost
                    ) {
                        viewModel.copyRelayHostToPasteboard(relayHostDisplay)
                    }
                    detailRow("传输加密", value: "WSS / HTTPS · AES-256-GCM")

                case .cloudKit:
                    detailRow("开关状态", value: isEnabled ? "已开启" : "已关闭")
                    detailRow("账户状态", value: viewModel.iCloudDiagnostics.accountStatus)
                    numericDetailRow("KVS 缓存", count: viewModel.iCloudDiagnostics.kvsKeyCount, unit: "条")
                    detailRow("自动清理", value: viewModel.iCloudCleanupPolicy.summaryText)
                    detailRow("最近清理", value: viewModel.iCloudDiagnostics.lastCleanupResult)
                    detailRow("最近上传", value: viewModel.iCloudDiagnostics.lastUploadResult)
                    detailRow("最近拉取", value: viewModel.iCloudDiagnostics.lastPullResult)
                }
            }
            .id(channel)
            .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
        }
        .padding(9)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(statusBadge.color.opacity(isEnabled ? 0.18 : 0.08), lineWidth: 0.75)
        )
        .clipped()
        .animation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion), value: channel)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: isEnabled)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: isConnected)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: viewModel.runtimeStatus)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: viewModel.iCloudDiagnostics)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .contentTransition(.interpolate)
        }
    }

    private func numericDetailRow(_ label: String, count: Int, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            HStack(spacing: 2) {
                Text("\(count)")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .contentTransition(.numericText())
                Text(unit)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.primary)
        }
    }

    private func copyableDetailRow(
        _ label: String,
        value: String,
        isCopied: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(isCopied ? "已复制" : value)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isCopied ? .green : .primary)
                        .lineLimit(1)
                        .contentTransition(.interpolate)
                    if value != "未配置" {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isCopied ? .green : .secondary)
                            .macSymbolReplace(reduceMotion: reduceMotion)
                    }
                }
            }
            .buttonStyle(
                MacScalePressButtonStyle(
                    pressedScale: 0.95,
                    hoverFillOpacity: 0.08,
                    hoverTint: isCopied ? .green : .primary,
                    cornerRadius: 4.5,
                    horizontalPadding: 4,
                    verticalPadding: 1.5
                )
            )
            .disabled(value == "未配置")
            .help("点击复制中继地址")
            .animation(MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion), value: isCopied)
        }
    }
}

// MARK: - Settings Cards & View

private struct ChannelSettingCard<ExtraContent: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    let statusLabel: String
    let statusColor: Color
    @Binding var isOn: Bool
    let isExpanded: Binding<Bool>?
    let hasInlineExtraContent: Bool
    @ViewBuilder let extraContent: () -> ExtraContent

    @State private var isHeaderHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        icon: String,
        title: String,
        subtitle: String,
        statusLabel: String,
        statusColor: Color,
        isOn: Binding<Bool>,
        isExpanded: Binding<Bool>? = nil,
        hasInlineExtraContent: Bool = true,
        @ViewBuilder extraContent: @escaping () -> ExtraContent = { EmptyView() }
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.statusLabel = statusLabel
        self.statusColor = statusColor
        self._isOn = isOn
        self.isExpanded = isExpanded
        self.hasInlineExtraContent = hasInlineExtraContent
        self.extraContent = extraContent
    }

    private var canExpand: Bool {
        isExpanded != nil && isOn
    }

    private var showsExtraContent: Bool {
        if let isExpanded {
            return isOn && isExpanded.wrappedValue
        }
        return hasInlineExtraContent
    }

    private func toggleExpansion() {
        guard let isExpanded, isOn else { return }
        withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
            isExpanded.wrappedValue.toggle()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: icon)
                        .font(.callout)
                        .foregroundStyle(isOn ? statusColor : .secondary)
                        .macSymbolReplace(reduceMotion: reduceMotion)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .font(.callout.weight(.medium))
                            Text(statusLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(statusColor)
                                .contentTransition(.interpolate)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(statusColor.opacity(0.14), in: Capsule())
                        }
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentTransition(.interpolate)
                    }

                    Spacer(minLength: 4)

                    if let isExpanded, isOn {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isHeaderHovered ? .primary : .secondary)
                            .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                            .frame(width: 14, height: 14)
                            .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 3)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(canExpand && isHeaderHovered ? 0.06 : 0))
                }
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHeaderHovered = hovering
                }
                .onTapGesture { toggleExpansion() }
                .help(canExpand ? "点击展开或收起配置" : "")
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(canExpand ? .isButton : [])
                .accessibilityValue(canExpand ? (showsExtraContent ? "已展开" : "已收起") : "")
                .accessibilityAction { toggleExpansion() }

                Toggle(title, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if showsExtraContent {
                VStack(alignment: .leading, spacing: 8) {
                    if isExpanded != nil {
                        Divider()
                            .opacity(0.5)
                    }
                    extraContent()
                }
                .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
            }
        }
        .padding(9)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(canExpand && isHeaderHovered ? 0.068 : 0.048))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    canExpand && isHeaderHovered
                        ? Color.primary.opacity(0.13)
                        : (isOn ? statusColor.opacity(0.14) : Color.primary.opacity(0.06)),
                    lineWidth: 0.75
                )
        }
        .clipped()
        .animation(MacClipMotion.hover(isHeaderHovered, reduceMotion: reduceMotion), value: isHeaderHovered)
        .animation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion), value: showsExtraContent)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: isOn)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: statusLabel)
        .animation(MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion), value: statusColor)
    }
}

private struct MacSyncSettingsView: View {
    @Bindable var viewModel: MacAppViewModel
    @State private var showDebugSection = false
    @State private var isDebugHeaderHovered = false
    @State private var expandedChannels: Set<SyncChannelKind> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func expansionBinding(for channel: SyncChannelKind) -> Binding<Bool> {
        Binding(
            get: { expandedChannels.contains(channel) },
            set: { shouldExpand in
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    if shouldExpand {
                        expandedChannels.insert(channel)
                    } else {
                        expandedChannels.remove(channel)
                    }
                }
            }
        )
    }

    private var relaySubtitle: String {
        guard viewModel.relayEnabled else {
            return "跨网络端到端加密实时同步"
        }
        let trimmed = viewModel.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = RelayEndpoint.baseURL(from: trimmed), let host = url.host {
            if let port = url.port {
                return "中继：\(host):\(port)"
            }
            return "中继：\(host)"
        }
        return "地址无效，请点击展开修改"
    }

    private var iCloudSubtitle: String {
        guard viewModel.cloudKitEnabled else {
            return "通过 Apple 账户私人云端同步"
        }
        return "自动清理：\(viewModel.iCloudCleanupPolicy.summaryText)"
    }

    private var lanBinding: Binding<Bool> {
        Binding(
            get: { viewModel.lanEnabled },
            set: { viewModel.setChannelEnabled(.lan, $0) }
        )
    }

    private var lanP2PBinding: Binding<Bool> {
        Binding(
            get: { viewModel.lanPreferPeerToPeer },
            set: { viewModel.setLANPreferPeerToPeer($0) }
        )
    }

    private var relayBinding: Binding<Bool> {
        Binding(
            get: { viewModel.relayEnabled },
            set: { viewModel.setChannelEnabled(.relay, $0) }
        )
    }

    private var cloudKitBinding: Binding<Bool> {
        Binding(
            get: { viewModel.cloudKitEnabled },
            set: { viewModel.setChannelEnabled(.cloudKit, $0) }
        )
    }

    private var iCloudCleanupModeBinding: Binding<ICloudCleanupMode> {
        Binding(
            get: { viewModel.iCloudCleanupPolicy.mode },
            set: { newMode in
                var updated = viewModel.iCloudCleanupPolicy
                updated.mode = newMode
                viewModel.updateICloudCleanupPolicy(updated)
            }
        )
    }

    private var iCloudCleanupCountBinding: Binding<Int> {
        Binding(
            get: { viewModel.iCloudCleanupPolicy.maxCount },
            set: { newCount in
                var updated = viewModel.iCloudCleanupPolicy
                updated.maxCount = newCount
                viewModel.updateICloudCleanupPolicy(updated)
            }
        )
    }

    private var iCloudCleanupDaysBinding: Binding<Int> {
        Binding(
            get: { viewModel.iCloudCleanupPolicy.maxDays },
            set: { newDays in
                var updated = viewModel.iCloudCleanupPolicy
                updated.maxDays = newDays
                viewModel.updateICloudCleanupPolicy(updated)
            }
        )
    }

    private var iCloudCountOptions: [Int] {
        let current = viewModel.iCloudCleanupPolicy.maxCount
        if ICloudCleanupPolicy.presetCounts.contains(current) {
            return ICloudCleanupPolicy.presetCounts
        }
        return (ICloudCleanupPolicy.presetCounts + [current]).sorted()
    }

    private var iCloudDaysOptions: [Int] {
        let current = viewModel.iCloudCleanupPolicy.maxDays
        if ICloudCleanupPolicy.presetDays.contains(current) {
            return ICloudCleanupPolicy.presetDays
        }
        return (ICloudCleanupPolicy.presetDays + [current]).sorted()
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { viewModel.launchAtLoginEnabled },
            set: { viewModel.setLaunchAtLogin($0) }
        )
    }

    private var autoSyncLocalCopiesBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isMonitoring },
            set: { viewModel.setAutoSyncLocalCopies($0) }
        )
    }

    private var autoWriteRemoteBinding: Binding<Bool> {
        Binding(
            get: { viewModel.autoWriteRemoteToPasteboard },
            set: { viewModel.setAutoWriteRemoteToPasteboard($0) }
        )
    }

    private var launchAtLoginStatus: (String, Color) {
        if viewModel.launchAtLoginRequiresApproval { return ("需系统允许", .orange) }
        return viewModel.launchAtLoginEnabled ? ("已开启", .green) : ("已关闭", .secondary)
    }

    private var lanStatus: (String, Color) {
        guard viewModel.lanEnabled else { return ("已关闭", .secondary) }
        return viewModel.runtimeStatus.lanConnected
            ? (viewModel.runtimeStatus.lanDetails.shortLabel, .green)
            : (viewModel.lanPreferPeerToPeer ? "等待 P2P" : "等待设备", .orange)
    }

    private var relayStatus: (String, Color) {
        guard viewModel.relayEnabled else { return ("已关闭", .secondary) }
        if !viewModel.isRelayURLValid { return ("地址无效", .orange) }
        return viewModel.runtimeStatus.relayConnected ? ("已连接", .green) : ("连接中", .orange)
    }

    private var cloudKitStatus: (String, Color) {
        guard viewModel.cloudKitEnabled else { return ("已关闭", .secondary) }
        return viewModel.runtimeStatus.cloudKitAvailable ? ("已就绪", .green) : ("检测中", .orange)
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                if let feedback = viewModel.inlineSettingsFeedback {
                    HStack(spacing: 6) {
                        Image(systemName: feedback.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(feedback.tone.tint)
                            .macSymbolReplace(reduceMotion: reduceMotion)
                        Text(feedback.message)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(feedback.tone == .warning ? .orange : .primary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(feedback.tone.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(feedback.tone.tint.opacity(0.24), lineWidth: 0.75)
                    )
                    .id(feedback.id)
                    .transition(MacClipTransition.banner(reduceMotion: reduceMotion))
                }

                HStack {
                    Text("同步连接方式")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("开启后点击展开配置")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                ChannelSettingCard(
                    icon: (viewModel.lanEnabled && (viewModel.lanPreferPeerToPeer || (viewModel.runtimeStatus.lanConnected && viewModel.runtimeStatus.lanDetails.isPurePeerToPeer)))
                        ? "dot.radiowaves.left.and.right"
                        : "wifi",
                    title: "局域网",
                    subtitle: viewModel.runtimeStatus.lanConnected
                        ? "\(viewModel.runtimeStatus.lanDetails.detailLabel)（\(viewModel.runtimeStatus.lanDetails.readyPeerCount) 台设备）"
                        : (viewModel.lanPreferPeerToPeer ? "仅 AWDL 近距离 P2P 直连，不尝试 Wi-Fi" : "同 Wi-Fi 或近距离 AWDL P2P 极速直连"),
                    statusLabel: lanStatus.0,
                    statusColor: lanStatus.1,
                    isOn: lanBinding,
                    isExpanded: expansionBinding(for: .lan)
                ) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("P2P 优先（不尝试 Wi-Fi）")
                                .font(.caption.weight(.medium))
                            Text("开启后仅使用近距离 AWDL 点对点直连，跳过公司/路由器 Wi-Fi")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Toggle("P2P 优先", isOn: lanP2PBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                }

                ChannelSettingCard(
                    icon: "bolt.horizontal.circle",
                    title: "云中继",
                    subtitle: relaySubtitle,
                    statusLabel: relayStatus.0,
                    statusColor: relayStatus.1,
                    isOn: relayBinding,
                    isExpanded: expansionBinding(for: .relay)
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField(AppGroupConfig.relayURLPlaceholder, text: $viewModel.relayURL)
                                .textFieldStyle(.plain)
                                .font(.caption)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(0.055))
                                }
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                                }
                                .onSubmit {
                                    viewModel.applySyncSettings()
                                }

                            Button("应用") {
                                viewModel.applySyncSettings()
                            }
                            .buttonStyle(MacActionButtonStyle(emphasis: .secondary))
                            .disabled(!viewModel.hasUnsavedRelayURL)

                            if AppGroupConfig.hasDefaultRelayURL && !viewModel.isDefaultRelayURL {
                                Button("默认") {
                                    viewModel.resetDefaultRelayURL()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .buttonStyle(
                                    MacScalePressButtonStyle(
                                        pressedScale: 0.94,
                                        hoverFillOpacity: 0.09,
                                        cornerRadius: 5,
                                        horizontalPadding: 5,
                                        verticalPadding: 2.5
                                    )
                                )
                                .help("恢复默认中继地址")
                                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                            }
                        }
                        .animation(
                            MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                            value: viewModel.isDefaultRelayURL
                        )

                        ZStack(alignment: .leading) {
                            if !viewModel.isRelayURLValid {
                                Text("请输入有效的 wss:// 或 https:// 地址（明文仅限本机回环）。")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                            } else {
                                Text("所有文字、图片与视频均在本机完成 AES-256-GCM 端到端加密后再转发；此地址会自动通过 iCloud 同步至你的其他 Apple 设备。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                            }
                        }
                        .animation(
                            MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion),
                            value: viewModel.isRelayURLValid
                        )
                    }
                }

                ChannelSettingCard(
                    icon: "icloud",
                    title: "iCloud",
                    subtitle: iCloudSubtitle,
                    statusLabel: cloudKitStatus.0,
                    statusColor: cloudKitStatus.1,
                    isOn: cloudKitBinding,
                    isExpanded: expansionBinding(for: .cloudKit)
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("自动清理")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Picker("自动清理", selection: iCloudCleanupModeBinding) {
                                ForEach(ICloudCleanupMode.allCases, id: \.self) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .frame(maxWidth: 185)
                        }

                        if viewModel.iCloudCleanupPolicy.isEnabled {
                            ZStack(alignment: .leading) {
                                if viewModel.iCloudCleanupPolicy.mode == .byCount {
                                    HStack(spacing: 8) {
                                        Text("保留最新")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Picker("保留条数", selection: iCloudCleanupCountBinding) {
                                            ForEach(iCloudCountOptions, id: \.self) { count in
                                                Text("\(count) 条").tag(count)
                                            }
                                        }
                                        .labelsHidden()
                                        .controlSize(.small)
                                        .frame(width: 92)

                                        Spacer(minLength: 4)

                                        cleanupNowButton
                                    }
                                    .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                                } else if viewModel.iCloudCleanupPolicy.mode == .byDays {
                                    HStack(spacing: 8) {
                                        Text("保留最近")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Picker("保留天数", selection: iCloudCleanupDaysBinding) {
                                            ForEach(iCloudDaysOptions, id: \.self) { days in
                                                Text("\(days) 天").tag(days)
                                            }
                                        }
                                        .labelsHidden()
                                        .controlSize(.small)
                                        .frame(width: 92)

                                        Spacer(minLength: 4)

                                        cleanupNowButton
                                    }
                                    .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                                }
                            }
                            .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                        }

                        Text("自动清理仅移除云端旧同步记录以节省个人 iCloud 空间，不会删除本机历史；此配置会自动通过 iCloud 同步至你的其他 Apple 设备。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .animation(
                        MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
                        value: viewModel.iCloudCleanupPolicy.mode
                    )
                }

                if !viewModel.hasAnySyncChannelEnabled {
                    Label("所有连接方式已关闭，当前仅在本地保存剪贴板历史。", systemImage: "internaldrive")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                }

                Divider()
                    .opacity(0.6)

                Text("通用设置")
                    .font(.caption.weight(.semibold))

                ChannelSettingCard(
                    icon: "arrow.up.doc",
                    title: "复制自动同步",
                    subtitle: viewModel.isMonitoring
                        ? "复制文字、截图或视频后自动捕获并推送至其他设备"
                        : "已关闭剪贴板轮询，本机复制不会自动上传，可在顶部手动推送",
                    statusLabel: viewModel.isMonitoring ? "已开启" : "已关闭",
                    statusColor: viewModel.isMonitoring ? .green : .secondary,
                    isOn: autoSyncLocalCopiesBinding,
                    hasInlineExtraContent: false
                )

                ChannelSettingCard(
                    icon: "doc.on.clipboard",
                    title: "自动写入本机剪贴板",
                    subtitle: viewModel.autoWriteRemoteToPasteboard
                        ? "收到其他设备新内容后自动写入，可直接 Cmd+V"
                        : "仅保存到历史列表，不自动覆盖当前剪贴板",
                    statusLabel: viewModel.autoWriteRemoteToPasteboard ? "已开启" : "仅存历史",
                    statusColor: viewModel.autoWriteRemoteToPasteboard ? .green : .secondary,
                    isOn: autoWriteRemoteBinding,
                    hasInlineExtraContent: false
                )

                ChannelSettingCard(
                    icon: "power",
                    title: "开机自动启动",
                    subtitle: "登录 macOS 后自动在菜单栏后台常驻",
                    statusLabel: launchAtLoginStatus.0,
                    statusColor: launchAtLoginStatus.1,
                    isOn: launchAtLoginBinding,
                    hasInlineExtraContent: viewModel.launchAtLoginRequiresApproval
                ) {
                    if viewModel.launchAtLoginRequiresApproval {
                        HStack {
                            Text("需要在系统「登录项与扩展」中允许剪存。")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("打开系统设置") {
                                viewModel.openLoginItemsSettings()
                            }
                            .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
                        }
                        .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                    }
                }

                Divider()
                    .opacity(0.6)

                pairingSection

                Divider()
                    .opacity(0.6)

                debugSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(
                MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion),
                value: viewModel.hasAnySyncChannelEnabled
            )
            .animation(
                MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                value: viewModel.inlineSettingsFeedback?.id
            )
        }
        .scrollIndicators(.hidden, axes: .horizontal)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: .infinity)
        .frame(height: 396)
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus()
            viewModel.reconcileICloudSettingsFromCloud()
            if viewModel.relayEnabled && !viewModel.isRelayURLValid {
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    _ = expandedChannels.insert(.relay)
                }
            }
        }
        .onChange(of: viewModel.lanEnabled) { _, enabled in
            if !enabled {
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    _ = expandedChannels.remove(.lan)
                }
            }
        }
        .onChange(of: viewModel.relayEnabled) { _, enabled in
            withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                if !enabled {
                    _ = expandedChannels.remove(.relay)
                } else if !viewModel.isRelayURLValid {
                    _ = expandedChannels.insert(.relay)
                }
            }
        }
        .onChange(of: viewModel.cloudKitEnabled) { _, enabled in
            if !enabled {
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    _ = expandedChannels.remove(.cloudKit)
                }
            }
        }
    }

    private var cleanupNowButton: some View {
        Button {
            viewModel.runICloudCleanupNow()
        } label: {
            HStack(spacing: 4) {
                if viewModel.isCleaningICloud {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
                        .symbolEffectsRemoved(reduceMotion)
                        .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                }
                Text(viewModel.isCleaningICloud ? "清理中" : "立即清理")
                    .contentTransition(.interpolate)
            }
        }
        .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
        .disabled(viewModel.isCleaningICloud)
        .animation(
            MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
            value: viewModel.isCleaningICloud
        )
    }

    private var pairingSection: some View {
        let isFingerprintCopied = viewModel.copiedTarget == .roomFingerprint
        let isSyncKeyCopied = viewModel.copiedTarget == .syncKey

        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("多设备配对（房间指纹：\(viewModel.roomFingerprint)）")
                    .font(.caption.weight(.semibold))
                    .contentTransition(.interpolate)
                Spacer()
                Button {
                    viewModel.copyRoomFingerprintToPasteboard()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: isFingerprintCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5, weight: .semibold))
                            .macSymbolReplace(reduceMotion: reduceMotion)
                        Text(isFingerprintCopied ? "已复制" : "复制指纹")
                            .font(.caption2.weight(.medium))
                            .contentTransition(.interpolate)
                    }
                    .foregroundStyle(isFingerprintCopied ? .green : Color.accentColor)
                }
                .buttonStyle(
                    MacScalePressButtonStyle(
                        pressedScale: 0.94,
                        hoverFillOpacity: 0.09,
                        hoverTint: isFingerprintCopied ? .green : .accentColor,
                        cornerRadius: 5,
                        horizontalPadding: 5,
                        verticalPadding: 2
                    )
                )
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                    value: isFingerprintCopied
                )
            }

            Text("确保 Mac 与手机/iPad 的「房间指纹」一致即可秒传文字、图片和视频。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                SecureField("输入自定义同步口令", text: $viewModel.passphraseInput)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    }
                    .onSubmit {
                        viewModel.applyPassphrase()
                    }
                Button {
                    viewModel.applyPassphrase()
                } label: {
                    HStack(spacing: 4) {
                        if viewModel.isApplyingPassphrase {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10, weight: .semibold))
                                .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
                                .symbolEffectsRemoved(reduceMotion)
                                .transition(MacClipTransition.pop(reduceMotion: reduceMotion))
                        }
                        Text(viewModel.isApplyingPassphrase ? "派生中" : "应用口令")
                            .contentTransition(.interpolate)
                    }
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary))
                .disabled(
                    viewModel.isApplyingPassphrase
                        || viewModel.passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                    value: viewModel.isApplyingPassphrase
                )
            }

            HStack(spacing: 7) {
                Button {
                    viewModel.copySyncKeyToPasteboard()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSyncKeyCopied ? "checkmark" : "key")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isSyncKeyCopied ? .green : .primary)
                            .macSymbolReplace(reduceMotion: reduceMotion)
                        Text(isSyncKeyCopied ? "已复制密钥" : "复制同步密钥")
                            .foregroundStyle(isSyncKeyCopied ? .green : .primary)
                            .contentTransition(.interpolate)
                    }
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary))
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                    value: isSyncKeyCopied
                )

                Button("粘贴导入密钥") {
                    viewModel.importSyncKeyFromPasteboard()
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .secondary))

                Spacer()

                Button("完成") {
                    viewModel.commitPendingRelayURLIfNeeded()
                    withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                        viewModel.showingSettings = false
                    }
                }
                .buttonStyle(MacActionButtonStyle(emphasis: .prominent))
            }
            .padding(.top, 2)
        }
    }

    private var debugSection: some View {
        let isDebugCopied = viewModel.copiedTarget == .debugInfo
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion)) {
                    showDebugSection.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showDebugSection ? 90 : 0))
                        .frame(width: 12, height: 12)
                    Text("Debug 调试信息")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isDebugHeaderHovered || showDebugSection ? .primary : .secondary)
                    Spacer()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isDebugHeaderHovered ? 0.065 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MacScalePressButtonStyle(pressedScale: 0.985))
            .onHover { hovering in
                isDebugHeaderHovered = hovering
            }
            .animation(MacClipMotion.hover(isDebugHeaderHovered, reduceMotion: reduceMotion), value: isDebugHeaderHovered)
            .animation(MacClipMotion.adaptive(MacClipMotion.fluid, reduceMotion: reduceMotion), value: showDebugSection)

            if showDebugSection {
                VStack(alignment: .leading, spacing: 4) {
                    Text("通道状态：局域网 \(viewModel.runtimeStatus.lanConnected ? "✓ (\(viewModel.runtimeStatus.lanDetails.shortLabel))" : "✗") · 云中继 \(viewModel.runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(viewModel.runtimeStatus.cloudKitAvailable ? "✓" : "✗")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .contentTransition(.interpolate)

                    if viewModel.runtimeStatus.lanConnected {
                        let ifaces = viewModel.runtimeStatus.lanDetails.interfaceNames.isEmpty
                            ? ""
                            : " · \(viewModel.runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))"
                        Text("局域网链路：\(viewModel.runtimeStatus.lanDetails.detailLabel)（\(viewModel.runtimeStatus.lanDetails.readyPeerCount) 台\(ifaces)）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                    }

                    HStack(spacing: 4) {
                        Text("iCloud 账户：\(viewModel.iCloudDiagnostics.accountStatus) · 缓存")
                        Text("\(viewModel.iCloudDiagnostics.kvsKeyCount)")
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        Text("条")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    Text("自动清理：\(viewModel.iCloudCleanupPolicy.summaryText) · \(viewModel.iCloudDiagnostics.lastCleanupResult)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .contentTransition(.interpolate)

                    Text("最近上传：\(viewModel.iCloudDiagnostics.lastUploadResult)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .contentTransition(.interpolate)

                    Text("最近拉取：\(viewModel.iCloudDiagnostics.lastPullResult)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .contentTransition(.interpolate)

                    Button {
                        viewModel.copyDebugDiagnostics()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isDebugCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(isDebugCopied ? .green : .primary)
                                .macSymbolReplace(reduceMotion: reduceMotion)
                            Text(isDebugCopied ? "已复制调试信息" : "复制调试信息")
                                .foregroundStyle(isDebugCopied ? .green : .primary)
                                .contentTransition(.interpolate)
                        }
                    }
                    .buttonStyle(MacActionButtonStyle(emphasis: .secondary, compact: true))
                    .padding(.top, 3)
                    .animation(
                        MacClipMotion.adaptive(MacClipMotion.snappy, reduceMotion: reduceMotion),
                        value: isDebugCopied
                    )
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
                )
                .transition(MacClipTransition.disclosure(reduceMotion: reduceMotion))
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion),
                    value: viewModel.runtimeStatus
                )
                .animation(
                    MacClipMotion.adaptive(MacClipMotion.smooth, reduceMotion: reduceMotion),
                    value: viewModel.iCloudDiagnostics
                )
            }
        }
        .clipped()
    }
}
