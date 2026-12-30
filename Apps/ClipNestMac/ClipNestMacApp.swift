import AppKit
import ClipNestCore
import Network
import OSLog
import ServiceManagement
import SwiftUI

private let syncLogger = Logger(subsystem: "app.fawen.clipnest", category: "mac-sync")

// MARK: - Unified Motion, Surface & Button System

private enum MacClipMotion {
    case tactile, snappy, fluid, smooth, micro, reorder

    var animation: Animation {
        switch self {
        case .tactile: .interactiveSpring(response: 0.22, dampingFraction: 0.78, blendDuration: 0.08)
        case .snappy: .snappy(duration: 0.24, extraBounce: 0.06)
        case .fluid: .spring(response: 0.34, dampingFraction: 0.86, blendDuration: 0.10)
        case .smooth: .smooth(duration: 0.28)
        case .micro: .spring(response: 0.20, dampingFraction: 0.74, blendDuration: 0.05)
        case .reorder: .spring(response: 0.38, dampingFraction: 0.84, blendDuration: 0.12)
        }
    }

    func resolved(_ reduce: Bool) -> Animation { reduce ? .easeInOut(duration: 0.16) : animation }
    static func hover(_ hovered: Bool, reduce: Bool) -> Animation {
        reduce ? .easeInOut(duration: 0.12) : (hovered ? .easeOut(duration: 0.13) : .easeInOut(duration: 0.18))
    }
    @MainActor static func run<R>(_ curve: Self, _ body: () throws -> R) rethrows -> R {
        try withAnimation(curve.resolved(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion), body)
    }
}

private enum MacClipTransition {
    static func disclosure(_ r: Bool) -> AnyTransition {
        r ? .opacity : .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)).combined(with: .offset(y: -4)),
                                   removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }
    static func banner(_ r: Bool) -> AnyTransition {
        r ? .opacity : .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.97, anchor: .top)).combined(with: .offset(y: -5)),
                                   removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)).combined(with: .offset(y: 4)))
    }
    static func pop(_ r: Bool) -> AnyTransition { r ? .opacity : .opacity.combined(with: .scale(scale: 0.84)) }
    static func pageSwitch(leading: Bool, reduce r: Bool) -> AnyTransition {
        if r { return .opacity }
        let dx: CGFloat = leading ? -14 : 14
        return .asymmetric(insertion: .opacity.combined(with: .offset(x: dx)).combined(with: .scale(scale: 0.985)),
                           removal: .opacity.combined(with: .offset(x: -dx * 0.6)).combined(with: .scale(scale: 0.985)))
    }
}

private extension View {
    @ViewBuilder func macMatchedGeometry<ID: Hashable>(id: ID, in ns: Namespace.ID, enabled: Bool) -> some View {
        if enabled { matchedGeometryEffect(id: id, in: ns) } else { self }
    }
    func macSymbolReplace(_ reduce: Bool) -> some View {
        contentTransition(reduce ? .opacity : .symbolEffect(.replace.downUp)).symbolEffectsRemoved(reduce)
    }
    func macAnim<V: Equatable>(_ curve: MacClipMotion, value: V, reduce: Bool) -> some View {
        animation(curve.resolved(reduce), value: value)
    }
    func macRoundedSurface(radius: CGFloat, fill: Color, stroke: Color, lineWidth: CGFloat = 0.75) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(stroke, lineWidth: lineWidth))
    }
    func macInputField() -> some View {
        textFieldStyle(.plain).font(.caption).padding(.horizontal, 7).padding(.vertical, 5)
            .macRoundedSurface(radius: 6, fill: Color.primary.opacity(0.055), stroke: Color.primary.opacity(0.12))
    }
}

private struct MacUnifiedButtonStyle: ButtonStyle {
    enum Variant {
        case tactile(scale: CGFloat, hover: Double, tint: Color, radius: CGFloat, hPad: CGFloat, vPad: CGFloat)
        case action(prominent: Bool, compact: Bool)
    }
    let variant: Variant
    func makeBody(configuration: Configuration) -> some View { Content(variant: variant, config: configuration) }

    private struct Content: View {
        let variant: Variant, config: Configuration
        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduce
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let (radius, hPad, vPad, scale, bg, border, fg, font, pressedOpacity):
                (CGFloat, CGFloat, CGFloat, CGFloat, Color, Color?, Color?, Font?, Double) = switch variant {
            case let .tactile(s, hover, tint, r, hp, vp):
                (r, hp, vp, s,
                 hover > 0 && isEnabled ? tint.opacity(config.isPressed ? min(hover * 1.45, 0.24) : (isHovered ? hover : 0)) : .clear,
                 nil, nil, nil, 0.84)
            case let .action(prominent, compact):
                (compact ? 5 : 6.5, compact ? 7 : 9, compact ? 3 : 4.5, 0.955,
                 prominent
                    ? (config.isPressed ? Color.accentColor.opacity(0.82) : Color.accentColor.opacity(isHovered && isEnabled ? 0.92 : 1))
                    : (config.isPressed ? Color.primary.opacity(0.14) : Color.primary.opacity(isHovered && isEnabled ? 0.105 : 0.06)),
                 prominent ? Color.white.opacity(isHovered && isEnabled ? 0.22 : 0.12) : Color.primary.opacity(isHovered && isEnabled ? 0.16 : 0.09),
                 prominent ? .white : .primary,
                 compact ? .caption2.weight(.medium) : .caption.weight(.medium), 1)
            }
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            config.label
                .font(font)
                .foregroundStyle(fg.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground))
                .padding(.horizontal, hPad).padding(.vertical, vPad)
                .background(shape.fill(bg))
                .overlay { if let border { shape.strokeBorder(border, lineWidth: 0.75) } }
                .contentShape(shape)
                .scaleEffect(config.isPressed && !reduce && isEnabled ? scale : 1)
                .opacity(!isEnabled ? 0.45 : (config.isPressed ? pressedOpacity : 1))
                .animation(MacClipMotion.hover(isHovered, reduce: reduce), value: isHovered)
                .macAnim(.tactile, value: config.isPressed, reduce: reduce)
                .macAnim(.smooth, value: isEnabled, reduce: reduce)
                .onHover { isHovered = $0 }
        }
    }
}

private extension ButtonStyle where Self == MacUnifiedButtonStyle {
    static func macTactile(scale: CGFloat = 0.94, hover: Double = 0.09, tint: Color = .primary,
                           radius: CGFloat = 6, hPad: CGFloat = 0, vPad: CGFloat = 0) -> Self {
        MacUnifiedButtonStyle(variant: .tactile(scale: scale, hover: hover, tint: tint, radius: radius, hPad: hPad, vPad: vPad))
    }
    static func macAction(prominent: Bool = false, compact: Bool = false) -> Self {
        MacUnifiedButtonStyle(variant: .action(prominent: prominent, compact: compact))
    }
}

private struct MacLiveStatusDot: View {
    let color: Color, isPulsing: Bool
    var size: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        ZStack {
            if isPulsing && !reduce {
                PhaseAnimator([false, true]) { exp in
                    Circle().fill(color.opacity(exp ? 0 : 0.42)).frame(width: size, height: size).scaleEffect(exp ? 2.2 : 1)
                } animation: { $0 ? .easeOut(duration: 1.55) : .easeInOut(duration: 0.9) }
            }
            Circle().fill(color).frame(width: size, height: size)
        }
        .frame(width: size + 4, height: size + 4).macAnim(.smooth, value: color, reduce: reduce).accessibilityHidden(true)
    }
}

private struct MacCopyLabel: View {
    let isCopied: Bool, idleIcon: String, idleText: String, copiedText: String
    var iconSize: CGFloat = 9.5, idleTint: Color = .primary, font: Font? = nil
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isCopied ? "checkmark" : idleIcon).font(.system(size: iconSize, weight: .semibold)).macSymbolReplace(reduce)
            Text(isCopied ? copiedText : idleText).font(font).contentTransition(.interpolate)
        }
        .foregroundStyle(isCopied ? .green : idleTint)
    }
}

private struct MacSpinnerLabel: View {
    let isBusy: Bool, busyText: String, idleText: String
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        HStack(spacing: 4) {
            if isBusy {
                Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold))
                    .symbolEffect(.rotate, options: .repeating, isActive: !reduce).symbolEffectsRemoved(reduce)
                    .transition(MacClipTransition.pop(reduce))
            }
            Text(isBusy ? busyText : idleText).contentTransition(.interpolate)
        }
    }
}

typealias MacThumbnailSlot = ClipThumbnailCache<NSImage>.Slot

@MainActor @Observable final class MacRowCopiedSlot { var isCopied = false }

private struct MacClipRowDisplayMeta: Equatable { let previewText: String, timeText: String, parsedColor: HexColor? }

@MainActor
private enum MacRowDisplayMetaCache {
    private struct Key: Hashable { let id: UUID, hash: String, sec: Int, size: Int, textLen: Int, isToday: Bool, isYesterday: Bool }
    private static var cache: [Key: MacClipRowDisplayMeta] = [:]
    private static let timeFmt: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; return f }()
    private static let dateFmt: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f }()

    static func meta(for item: ClipItem) -> MacClipRowDisplayMeta {
        let cal = Calendar.current
        let k = Key(id: item.id, hash: item.contentHash, sec: Int(item.copiedAt.timeIntervalSince1970),
                    size: item.mediaByteSize ?? 0, textLen: item.text?.utf8.count ?? 0,
                    isToday: cal.isDateInToday(item.copiedAt), isYesterday: cal.isDateInYesterday(item.copiedAt))
        if let hit = cache[k] { return hit }
        let time = timeFmt.string(from: item.copiedAt)
        let computed = MacClipRowDisplayMeta(
            previewText: item.previewSnippet(maxLength: 200),
            timeText: k.isToday ? time : (k.isYesterday ? "昨天 \(time)" : dateFmt.string(from: item.copiedAt)),
            parsedColor: item.kind == .color ? item.text.flatMap(HexColor.init(hexString:)) : nil
        )
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        cache[k] = computed
        return computed
    }
}

// MARK: - Supporting Models & Lifecycle

enum MacDeviceFilter: Hashable { case all, local, device(id: String, name: String) }

private func macDeviceSymbol(for deviceName: String, isLocal: Bool) -> String {
    let s = ClipDeviceSymbol.systemName(for: deviceName)
    return isLocal && s == ClipDeviceSymbol.unknown ? "laptopcomputer" : s
}

enum MacFilterCategory: String, CaseIterable, Identifiable {
    case all, pinned, text, link, media
    var id: Self { self }
    var title: String { switch self { case .all: "全部"; case .pinned: "置顶"; case .text: "文本"; case .link: "链接"; case .media: "媒体" } }
    var symbol: String { switch self { case .all: "square.grid.2x2"; case .pinned: "pin.fill"; case .text: "text.alignleft"; case .link: "link"; case .media: "photo" } }
    func matches(_ item: ClipItem) -> Bool {
        switch self {
        case .all: true; case .pinned: item.isPinned; case .text: item.kind == .text || item.kind == .color
        case .link: item.kind == .url; case .media: item.kind == .image || item.kind == .video || item.kind == .file
        }
    }
}

enum MacStatusTone: Equatable {
    case neutral, success, warning, progress
    var tint: Color { switch self { case .neutral: .secondary; case .success: .green; case .warning: .orange; case .progress: .accentColor } }
    var symbol: String {
        switch self { case .neutral: "checkmark.shield"; case .success: "checkmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .progress: "arrow.clockwise" }
    }
    var bannerFill: Color {
        switch self { case .neutral: Color.primary.opacity(0.04); case .success: Color.green.opacity(0.11); case .warning: Color.orange.opacity(0.13); case .progress: Color.accentColor.opacity(0.10) }
    }
    var bannerStroke: Color {
        switch self { case .neutral: Color.primary.opacity(0.06); case .success: Color.green.opacity(0.24); case .warning: Color.orange.opacity(0.28); case .progress: Color.accentColor.opacity(0.22) }
    }
}

enum MacCopiedTarget: Equatable { case roomFingerprint, syncKey, debugInfo, relayHost }
struct MacInlineFeedback: Equatable, Identifiable {
    let id = UUID()
    let message: String, symbol: String, tone: MacStatusTone
}
private extension HexColor { var swiftUIColor: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) } }

private struct NetworkPathSignature: Equatable, Sendable {
    enum Status: Equatable, Sendable { case satisfied, unsatisfied, requiresConnection }
    let status: Status, interfaces: [String]
    init(path: NWPath) {
        status = switch path.status { case .satisfied: .satisfied; case .requiresConnection: .requiresConnection; default: .unsatisfied }
        interfaces = path.availableInterfaces.map { iface in
            let k = switch iface.type { case .wifi: "wifi"; case .wiredEthernet: "wired"; case .cellular: "cellular"; case .loopback: "loopback"; case .other: "other"; @unknown default: "unknown" }
            return "\(iface.name):\(k)"
        }.sorted()
    }
}

/// Thread-safe teardown holder so observers, App Nap activity, and `NWPathMonitor` are released deterministically.
private final class MacLifecycleBag: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var backgroundActivity: NSObjectProtocol?
    let networkMonitor = NWPathMonitor()

    func observe(_ center: NotificationCenter, name: NSNotification.Name, object: Any? = nil, using block: @escaping @Sendable (Notification) -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main, using: block)
        lock.withLock { observers.append((center, token)) }
    }

    func setBackgroundActivity(active: Bool) {
        lock.withLock {
            if active {
                guard backgroundActivity == nil else { return }
                backgroundActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                    reason: "Keep ClipNest background clipboard sync active"
                )
                syncLogger.info("Enabled macOS App Nap prevention for background sync")
            } else if let activity = backgroundActivity {
                ProcessInfo.processInfo.endActivity(activity)
                backgroundActivity = nil
                syncLogger.info("Ended macOS App Nap prevention activity")
            }
        }
    }

    func tearDown() {
        let (obs, activity) = lock.withLock {
            defer { observers.removeAll(); backgroundActivity = nil }
            return (observers, backgroundActivity)
        }
        obs.forEach { $0.0.removeObserver($0.1) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        networkMonitor.pathUpdateHandler = nil; networkMonitor.cancel()
    }
    deinit { tearDown() }
}

// MARK: - View Model

@MainActor
@Observable
final class MacAppViewModel {
    private enum ResetKey { case copiedRow, copiedTarget, inlineFeedback, statusTone, remotePulse, networkReconnect, syncKeyExpiry }

    private struct PendingMediaWrite {
        let id: UUID
        let stamp: String
        let changeCount: Int
        let manual: Bool
    }

    private struct RuntimeState {
        var searchTextByID: [UUID: String] = [:], copiedRowSlots: [UUID: MacRowCopiedSlot] = [:]
        var recentlyCopiedItemID: UUID?, coordinatorGeneration: UInt64 = 0
        var restartTask: Task<Void, Never>?, statusPollTask: Task<Void, Never>?, periodicICloudPullTask: Task<Void, Never>?
        var resetTasks: [ResetKey: Task<Void, Never>] = [:]
        var lastLocalUserCopyAt: Date?, isManualPullInProgress = false, manualPullImportedItems: [ClipItem] = []
        var pendingMediaWrite: PendingMediaWrite?
        var lastAppliedCopy: String?
        var historySelection: UUID?
        var lastNetworkPathSignature: NetworkPathSignature?, syncKeyPasteboardExport: (changeCount: Int, identifier: Data)?
    }

    private static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    var items: [ClipItem] = [] { didSet { rt.searchTextByID.removeAll(keepingCapacity: true); rebuildDerivedCollections() } }
    var searchText = "" { didSet { rebuildDerivedCollections() } }
    var selectedCategory: MacFilterCategory = .all { didSet { rebuildDerivedCollections() } }
    var selectedDeviceFilter: MacDeviceFilter = .all { didSet { rebuildDerivedCollections() } }
    private(set) var knownDevices: [ClipDeviceSummary] = []
    private(set) var filteredItems: [ClipItem] = []
    private(set) var filteredItemIDs: [UUID] = []
    private(set) var totalItemCount = 0
    private(set) var categoryCounts: [MacFilterCategory: Int] = [:]
    private(set) var cachedNextExpiration: Date?
    private(set) var activeLocalPasteboardHash: String?

    var prefs: AppleSyncPreferences
    var relayURL: String
    var isPulling = false
    var statusText = "正在连接同步通道…"
    var statusTone: MacStatusTone = .neutral
    var showingSettings = false
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var iCloudDiagnostics = ICloudDiagnostics()
    var keyMismatchWarning = false
    private(set) var automaticReadDenied = false
    var copiedTarget: MacCopiedTarget?
    var inlineSettingsFeedback: MacInlineFeedback?
    var isApplyingPassphrase = false
    var hasRecentRemoteDelivery = false
    var isCleaningICloud = false
    var launchAtLoginEnabled = false
    var launchAtLoginRequiresApproval = false
    var passphraseInput = ""

    var isMonitoring: Bool { prefs.autoCapture }
    var lanEnabled: Bool { prefs.lanEnabled }
    var lanPreferPeerToPeer: Bool { prefs.lanPreferPeerToPeer }
    var relayEnabled: Bool { prefs.relayEnabled }
    var cloudKitEnabled: Bool { prefs.cloudKitEnabled }
    var autoWriteRemoteToPasteboard: Bool { prefs.autoWriteRemoteToPasteboard }
    var iCloudCleanupPolicy: ICloudCleanupPolicy { prefs.iCloudCleanupPolicy }
    var appliedRelayURL: String { prefs.relayURL }
    var nextExpiration: Date? { cachedNextExpiration }

    let deviceID: String
    let deviceName: String
    private let store = SQLiteClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto
    private let monitor = MacClipboardMonitor()

    @ObservationIgnored private var rt = RuntimeState()
    @ObservationIgnored private var coordinator: SyncCoordinator
    @ObservationIgnored private var cloudKitTransport: CloudKitTransport?
    @ObservationIgnored private let lifecycle = MacLifecycleBag()
    @ObservationIgnored private let networkMonitorQueue = DispatchQueue(label: "app.fawen.clipnest.mac.network-monitor", qos: .utility)
    @ObservationIgnored private let thumbnails = ClipThumbnailCache<NSImage>(maxPixelSize: 132, count: 80) { slot, image in
        MacClipMotion.run(.smooth) { slot.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)) }
    }

    init() {
        _ = ICloudCleanupPolicy.reconcileWithICloudKVS()
        _ = ICloudRelayURLSync.reconcileWithICloudKVS()
        var loaded = AppleSyncPreferences.load()
        loaded.relayURL = loaded.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        prefs = loaded; relayURL = loaded.relayURL
        deviceID = AppGroupConfig.loadOrCreateDeviceID(); deviceName = Host.current().localizedName ?? "Mac"
        crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true)); roomFingerprint = crypto.roomFingerprint()
        (coordinator, cloudKitTransport) = loaded.makeCoordinator(deviceID: deviceID, deviceName: deviceName, store: store, mediaStore: mediaStore, crypto: crypto)
        statusText = loaded.autoCapture ? "同步就绪：\(loaded.activeChannelsSummary)" : "已关闭复制自动同步（已停止剪贴板轮询）"
        refreshLaunchAtLoginStatus()
        MacAppDelegate.activeViewModel = self
        lifecycle.setBackgroundActivity(active: hasAnySyncChannelEnabled)
        startNetworkMonitor(); registerObservers(); bindMonitorCallbacks()
        Task {
            await reload()
            rt.lastAppliedCopy = try? await store.newestItems(limit: 1).first?.copyOrder
            if isMonitoring { monitor.start() }
            await startCurrentCoordinator(); await reload(); await refreshRuntimeStatus(); startStatusPolling()
        }
    }
    private func registerObservers() {
        lifecycle.observe(.default, name: NSApplication.willTerminateNotification) { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } }
        lifecycle.observe(.default, name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: NSUbiquitousKeyValueStore.default) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileICloudSettingsFromCloud() }
        }
        lifecycle.observe(NSWorkspace.shared.notificationCenter, name: NSWorkspace.didWakeNotification) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discardExpiredItems()
                syncLogger.info("Mac woke from sleep; restarting sync coordinator")
                self.restartCoordinator(with: self.prefs, statusMessage: "唤醒重连同步通道…")
            }
        }
    }
    private func shutdown() {
        clearExportedSyncKey(); monitor.stop()
        rt.statusPollTask?.cancel(); rt.periodicICloudPullTask?.cancel(); rt.restartTask?.cancel()
        rt.resetTasks.values.forEach { $0.cancel() }; rt.resetTasks.removeAll(); lifecycle.tearDown()
    }
    private func bindMonitorCallbacks() {
        // A new pasteboard generation is an explicit gesture, including another copy of the same text.
        // The monitor already excludes our writes and remote clipboard markers.
        monitor.onLocalCopy = { [weak self] text, _ in
            self?.handleLocalCapture(mediaPrefix: nil, progress: nil, failurePrefix: "同步失败", label: "text") {
                try await $0.captureLocalText(text, forceBroadcast: true, onStored: $1)
            }
        }
        monitor.onLocalImageCopy = { [weak self] m, _ in
            self?.handleLocalCapture(mediaPrefix: "图片", progress: "正在同步图片…", failurePrefix: "图片同步失败", label: "image (\(m.data.count) B)") {
                try await $0.captureLocalImage(m.data, thumbnailData: m.thumbnailData, fileName: m.fileName, mimeType: m.mimeType, forceBroadcast: true, onStored: $1)
            }
        }
        monitor.onLocalVideoCopy = { [weak self] m, _ in
            self?.handleLocalCapture(mediaPrefix: "视频", progress: "正在加密同步视频（\(m.fileName)）…", failurePrefix: "视频同步失败", label: "video (\(m.data.count) B)") {
                try await $0.captureLocalVideo(m.data, thumbnailData: m.thumbnailData, fileName: m.fileName, mimeType: m.mimeType, forceBroadcast: true, onStored: $1)
            }
        }
        monitor.onManualCaptureFailed = { [weak self] in self?.setStatus($0, tone: .warning) }
    }

    private func handleLocalCapture(
        mediaPrefix: String?, progress: String?, failurePrefix: String, label: String,
        capture: @escaping (SyncCoordinator, @escaping SyncCoordinator.LocalSaveHandler) async throws -> SyncDeliveryReport
    ) {
        let token = monitor.generation
        let coord = coordinator
        rt.lastLocalUserCopyAt = Date()
        rt.pendingMediaWrite = nil
        rt.historySelection = nil
        let stored: SyncCoordinator.LocalSaveHandler = { [weak self] item in
            await self?.localCaptureSaved(item, token: token)
        }
        Task {
            defer {
                if monitor.isCurrent(token), monitor.captureInProgress {
                    monitor.finishCapture(token, stamp: nil)
                }
            }
            if let progress { setStatus(progress, tone: .progress) }
            do {
                let report = try await capture(coord, stored)
                guard coord === coordinator, monitor.isCurrent(token) else { await reload(); return }
                if monitor.captureInProgress { localCaptureSaved(report.item, token: token) }
                guard report.item.copiedByDeviceID == deviceID else { await reload(); return }
                let delivered = !report.realtimeChannelsUsed.isEmpty || report.archivedToCloudKit
                setStatus(deliveryStatusText(for: report, mediaPrefix: mediaPrefix),
                          tone: delivered ? .success : (report.cloudError != nil ? .warning : .neutral), autoResetSuccess: delivered)
                await refreshRuntimeStatus()
            } catch {
                guard coord === coordinator, monitor.isCurrent(token) else { return }
                setStatus("\(failurePrefix)：\(error.localizedDescription)", tone: .warning)
                syncLogger.error("Failed to capture/sync local \(label, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
            await reload()
        }
    }

    private func localCaptureSaved(_ item: ClipItem, token: UInt64) {
        // Reconnecting changes the coordinator, but a committed copy is still
        // valid in the shared store. Re-pairing invalidates the monitor token.
        guard monitor.isCurrent(token) else { return }
        let valid = !item.isDeleted && item.canUseContent() && item.copiedByDeviceID == deviceID
        monitor.finishCapture(token, stamp: valid ? item.copyTimestamp : nil)
        activeLocalPasteboardHash = item.contentHash
        Task { await reload() }
    }

    // MARK: - Network Reconnect & Push

    private func startNetworkMonitor() {
        lifecycle.networkMonitor.pathUpdateHandler = { [weak self] path in
            let sig = NetworkPathSignature(path: path)
            Task { @MainActor [weak self] in self?.handleNetworkPathUpdate(sig) }
        }
        lifecycle.networkMonitor.start(queue: networkMonitorQueue)
    }
    private func handleNetworkPathUpdate(_ sig: NetworkPathSignature) {
        guard let prev = rt.lastNetworkPathSignature else { rt.lastNetworkPathSignature = sig; return }
        guard prev != sig else { return }
        rt.lastNetworkPathSignature = sig
        guard sig.status == .satisfied else { rt.resetTasks.removeValue(forKey: .networkReconnect)?.cancel(); return }
        let recovered = prev.status != .satisfied, ifChanged = prev.interfaces != sig.interfaces
        guard (recovered || ifChanged) && hasAnySyncChannelEnabled else { return }
        scheduleReset(.networkReconnect, after: .milliseconds(1500)) { vm in
            guard vm.hasAnySyncChannelEnabled else { return }
            syncLogger.info("Network path changed (recovered=\(recovered, privacy: .public), interfacesChanged=\(ifChanged, privacy: .public)); restarting sync coordinator")
            vm.restartCoordinator(with: vm.prefs, statusMessage: "网络变化，重连同步通道…")
        }
    }
    func handleRemoteNotification() async {
        guard cloudKitEnabled else { return }
        await rt.restartTask?.value
        guard cloudKitEnabled else { return }
        let ingested = await ingestSilentCloudKitPull(limit: 8, userInitiated: false)
        syncLogger.info("Processed CloudKit remote notification (ingested=\(ingested, privacy: .public))")
    }
    private func pulseRecentRemoteDelivery() {
        if !hasRecentRemoteDelivery { MacClipMotion.run(.snappy) { hasRecentRemoteDelivery = true } }
        scheduleReset(.remotePulse, after: .milliseconds(2200)) { vm in
            if vm.hasRecentRemoteDelivery { MacClipMotion.run(.smooth) { vm.hasRecentRemoteDelivery = false } }
        }
    }

    // MARK: - Derived Collections, Filters & Transient Slots

    private func matchesSelectedDevice(_ item: ClipItem) -> Bool {
        switch selectedDeviceFilter {
        case .all: true; case .local: item.originDeviceID == deviceID; case .device(let id, _): item.originDeviceID == id
        }
    }

    private func rebuildDerivedCollections() {
        var counts: [MacFilterCategory: Int] = [.all: 0, .pinned: 0, .text: 0, .link: 0, .media: 0]
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), hasQuery = !query.isEmpty
        var nextFiltered: [ClipItem] = []; nextFiltered.reserveCapacity(items.count)
        var earliestExp: Date?

        for item in items {
            if let exp = item.expiresAt { earliestExp = earliestExp.map { min($0, exp) } ?? exp }
            guard matchesSelectedDevice(item) else { continue }
            counts[.all, default: 0] += 1
            if item.isPinned { counts[.pinned, default: 0] += 1 }
            switch item.kind {
            case .text, .color: counts[.text, default: 0] += 1
            case .url: counts[.link, default: 0] += 1
            case .image, .video, .file: counts[.media, default: 0] += 1
            }
            guard selectedCategory.matches(item) else { continue }
            if hasQuery {
                let hay = rt.searchTextByID[item.id] ?? {
                    let s = [item.text ?? "", item.previewSnippet(maxLength: 200), item.mediaFileName ?? "",
                             item.originDeviceName, item.tags.joined(separator: " ")].joined(separator: "\n").lowercased()
                    rt.searchTextByID[item.id] = s; return s
                }()
                guard hay.contains(query) else { continue }
            }
            nextFiltered.append(item)
        }
        if totalItemCount != items.count { totalItemCount = items.count }
        if categoryCounts != counts { categoryCounts = counts }
        if filteredItems != nextFiltered { filteredItems = nextFiltered; filteredItemIDs = nextFiltered.map(\.id) }
        if cachedNextExpiration != earliestExp { cachedNextExpiration = earliestExp }
        if rt.copiedRowSlots.count > items.count + 32 {
            let live = Set(items.map(\.id))
            rt.copiedRowSlots = rt.copiedRowSlots.filter { live.contains($0.key) || $0.key == rt.recentlyCopiedItemID }
        }
    }

    func count(for category: MacFilterCategory) -> Int { categoryCounts[category] ?? 0 }
    var localDeviceItemCount: Int {
        knownDevices.first(where: { $0.deviceID == deviceID })?.itemCount ?? items.reduce(0) { $0 + ($1.originDeviceID == deviceID ? 1 : 0) }
    }
    var remoteKnownDevices: [ClipDeviceSummary] { knownDevices.filter { $0.deviceID != deviceID } }
    var deviceFilterTitle: String { deviceFilterName(compact: false) }
    var deviceFilterCompactTitle: String { deviceFilterName(compact: true) }
    private func deviceFilterName(compact: Bool) -> String {
        switch selectedDeviceFilter {
        case .all: compact ? "全部" : "全部设备"; case .local: "本机"; case .device(_, let n): n.isEmpty ? "其他设备" : n
        }
    }
    var deviceFilterSymbol: String {
        switch selectedDeviceFilter {
        case .all: "laptopcomputer.and.iphone"; case .local: macDeviceSymbol(for: deviceName, isLocal: true)
        case .device(_, let n): macDeviceSymbol(for: n, isLocal: false)
        }
    }
    func selectDeviceFilter(_ f: MacDeviceFilter) { if selectedDeviceFilter != f { MacClipMotion.run(.tactile) { selectedDeviceFilter = f } } }
    func selectCategory(_ c: MacFilterCategory) { if selectedCategory != c { MacClipMotion.run(.tactile) { selectedCategory = c } } }
    func clearSearch() { if !searchText.isEmpty { MacClipMotion.run(.snappy) { searchText = "" } } }

    private func scheduleReset(_ key: ResetKey, after duration: Duration, _ action: @escaping @MainActor (MacAppViewModel) -> Void) {
        rt.resetTasks[key]?.cancel()
        rt.resetTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }
    private func setStatus(_ text: String, tone: MacStatusTone = .neutral, autoResetSuccess: Bool = false) {
        rt.resetTasks.removeValue(forKey: .statusTone)?.cancel()
        guard statusText != text || statusTone != tone else { return }
        MacClipMotion.run(.snappy) { statusText = text; statusTone = tone }
        if autoResetSuccess && tone == .success {
            scheduleReset(.statusTone, after: .milliseconds(2400)) { vm in
                if vm.statusTone == .success && vm.statusText == text { MacClipMotion.run(.smooth) { vm.statusTone = .neutral } }
            }
        }
    }
    private func showInlineSettingsFeedback(_ msg: String, symbol: String, tone: MacStatusTone) {
        let fb = MacInlineFeedback(message: msg, symbol: symbol, tone: tone)
        MacClipMotion.run(.snappy) { inlineSettingsFeedback = fb }
        scheduleReset(.inlineFeedback, after: .milliseconds(2500)) { vm in
            if vm.inlineSettingsFeedback?.id == fb.id { MacClipMotion.run(.smooth) { vm.inlineSettingsFeedback = nil } }
        }
    }
    private func notify(_ text: String, tone: MacStatusTone = .neutral, settingsMessage: String? = nil,
                        symbol: String? = nil, onlyWhenSettingsOpen: Bool = false) {
        setStatus(text, tone: tone, autoResetSuccess: tone == .success)
        if !onlyWhenSettingsOpen || showingSettings { showInlineSettingsFeedback(settingsMessage ?? text, symbol: symbol ?? tone.symbol, tone: tone) }
    }
    private func markCopiedTarget(_ target: MacCopiedTarget) {
        MacClipMotion.run(.micro) { copiedTarget = target }
        scheduleReset(.copiedTarget, after: .milliseconds(1500)) { vm in
            if vm.copiedTarget == target { MacClipMotion.run(.smooth) { vm.copiedTarget = nil } }
        }
    }
    func copiedSlot(for itemID: UUID) -> MacRowCopiedSlot {
        if let existing = rt.copiedRowSlots[itemID] { return existing }
        let slot = MacRowCopiedSlot(); slot.isCopied = (rt.recentlyCopiedItemID == itemID)
        rt.copiedRowSlots[itemID] = slot; return slot
    }
    private func markRecentlyCopiedItem(_ itemID: UUID) {
        let prev = rt.recentlyCopiedItemID; rt.recentlyCopiedItemID = itemID
        MacClipMotion.run(.snappy) {
            if let prev, prev != itemID { rt.copiedRowSlots[prev]?.isCopied = false }
            copiedSlot(for: itemID).isCopied = true
        }
        scheduleReset(.copiedRow, after: .milliseconds(1050)) { vm in
            if vm.rt.recentlyCopiedItemID == itemID {
                vm.rt.recentlyCopiedItemID = nil
                MacClipMotion.run(.smooth) { vm.rt.copiedRowSlots[itemID]?.isCopied = false }
            }
        }
    }
    func thumbnailSlot(for item: ClipItem) -> MacThumbnailSlot { thumbnails.slot(for: item, store: mediaStore) }

    // MARK: - Sync Preferences & Channel Presentation

    var isRelayURLValid: Bool { RelayEndpoint.baseURL(from: relayURL) != nil }
    var isAppliedRelayURLValid: Bool { prefs.normalizedRelayURL != nil }
    var hasUnsavedRelayURL: Bool { relayURL.trimmingCharacters(in: .whitespacesAndNewlines) != appliedRelayURL }
    var isDefaultRelayURL: Bool { relayURL.trimmingCharacters(in: .whitespacesAndNewlines) == AppGroupConfig.defaultRelayURLString }
    var hasAnySyncChannelEnabled: Bool { lanEnabled || (relayEnabled && isAppliedRelayURLValid) || cloudKitEnabled }
    var isAnySyncChannelConnected: Bool {
        (lanEnabled && runtimeStatus.lanConnected) || (relayEnabled && isAppliedRelayURLValid && runtimeStatus.relayConnected)
            || (cloudKitEnabled && runtimeStatus.cloudKitAvailable)
    }
    var activeChannelsSummary: String { prefs.activeChannelsSummary }

    func isChannelEnabled(_ ch: SyncChannelKind) -> Bool {
        switch ch { case .lan: lanEnabled; case .relay: relayEnabled; case .cloudKit: cloudKitEnabled }
    }
    func isChannelConnected(_ ch: SyncChannelKind) -> Bool {
        switch ch { case .lan: runtimeStatus.lanConnected; case .relay: runtimeStatus.relayConnected; case .cloudKit: runtimeStatus.cloudKitAvailable }
    }
    func channelSymbol(for ch: SyncChannelKind) -> String {
        switch ch {
        case .lan: (lanEnabled && (lanPreferPeerToPeer || (runtimeStatus.lanConnected && runtimeStatus.lanDetails.isPurePeerToPeer))) ? "dot.radiowaves.left.and.right" : "wifi"
        case .relay: relayEnabled ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
        case .cloudKit: cloudKitEnabled ? "icloud.fill" : "icloud"
        }
    }
    func channelStatus(for ch: SyncChannelKind, useDraftRelayURL: Bool = false) -> (text: String, color: Color) {
        guard isChannelEnabled(ch) else { return ("已关闭", .secondary) }
        switch ch {
        case .lan: return runtimeStatus.lanConnected ? (runtimeStatus.lanDetails.shortLabel, .green) : (lanPreferPeerToPeer ? "等待 P2P" : "等待设备", .orange)
        case .relay: return !(useDraftRelayURL ? isRelayURLValid : isAppliedRelayURLValid) ? ("地址无效", .orange) : (runtimeStatus.relayConnected ? ("已连接", .green) : ("连接中", .orange))
        case .cloudKit: return runtimeStatus.cloudKitAvailable ? ("已就绪", .green) : ("检测中", .orange)
        }
    }
    func relayHostDisplay(draft: Bool = false) -> String {
        let raw = (draft ? relayURL : appliedRelayURL).trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = RelayEndpoint.baseURL(from: raw), let host = url.host { return url.port.map { "\(host):\($0)" } ?? host }
        return raw.isEmpty ? "未配置" : raw
    }

    private var sharedDefaultsTargets: [UserDefaults] { [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 } }
    private var disabledICloudDiagnostics: ICloudDiagnostics {
        ICloudDiagnostics(accountStatus: "已关闭", cleanupPolicy: iCloudCleanupPolicy, lastCleanupResult: iCloudCleanupPolicy.isEnabled ? "等待开启 iCloud" : "已关闭")
    }

    private func deliveryStatusText(for report: SyncDeliveryReport, mediaPrefix: String?) -> String {
        var ch: [String] = []
        if report.realtimeChannelsUsed.contains(.lan) { ch.append("局域网") }
        if report.realtimeChannelsUsed.contains(.relay) { ch.append("云中继") }
        if report.archivedToCloudKit { ch.append("iCloud") }
        let p = mediaPrefix ?? ""
        if !ch.isEmpty { return "\(p)已同步至 \(ch.joined(separator: " · "))" }
        if report.cloudError != nil { return "\(p)已保存到本地（iCloud 同步暂不可用）" }
        return hasAnySyncChannelEnabled ? "\(p)已保存到本地（等待通道连接）" : "\(p)已保存到本地（仅本地模式）"
    }

    // MARK: - Pull & Diagnostics

    private func filterRemoteEnvelopes(_ list: [SyncEnvelope], expectedRoom: String?) -> (valid: [SyncEnvelope], otherRoom: Int) {
        var valid: [SyncEnvelope] = [], otherRoom = 0
        for env in list where env.senderDeviceID != deviceID {
            if let expectedRoom, env.roomID.lowercased() != expectedRoom { otherRoom += 1 } else { valid.append(env) }
        }
        return (valid, otherRoom)
    }

    func pullLatestFromEnabledChannels() {
        guard !isPulling else { return }
        guard hasAnySyncChannelEnabled else { setStatus("当前为仅本地模式，请先开启至少一种同步方式", tone: .warning); return }
        Task {
            let pasteboardCount = monitor.changeCount
            rt.isManualPullInProgress = true; rt.manualPullImportedItems.removeAll(keepingCapacity: true); rt.pendingMediaWrite = nil
            MacClipMotion.run(.snappy) { isPulling = true }
            defer {
                rt.isManualPullInProgress = false; rt.manualPullImportedItems.removeAll(keepingCapacity: false)
                MacClipMotion.run(.snappy) { isPulling = false }
            }
            setStatus("正在拉取最新内容…", tone: .progress)
            await rt.restartTask?.value

            let beforeCopies = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.copyOrder) })
            let coord = coordinator, ck = cloudKitTransport, relayBase = prefs.normalizedRelayURL
            let roomAuth = try? crypto.deriveRoomAuthToken(), roomID = try? crypto.deriveRoomID(), expectedRoom = roomID?.lowercased()
            let (doLAN, doRelay, doCloud, myID) = (lanEnabled, relayEnabled, cloudKitEnabled, deviceID)
            let pulledChannels = [doLAN ? "局域网" : nil, (doRelay && relayBase != nil && roomAuth != nil && roomID != nil) ? "云中继" : nil, (doCloud && ck != nil) ? "iCloud" : nil].compactMap { $0 }

            async let lanCount = doLAN ? coord.pullFromLANPeers() : 0
            async let relayEnvs: [SyncEnvelope] = {
                guard doRelay, let relayBase, let roomAuth, let roomID, let c = RelayBlobClient(relayBaseURL: relayBase, roomAuthToken: roomAuth) else { return [] }
                return (try? await c.fetchRecentEnvelopes(roomID: roomID, deviceID: myID, roomAuthToken: roomAuth, limit: 8)) ?? []
            }()
            async let cloudRes: (envelopes: [SyncEnvelope], error: String?) = {
                guard doCloud, let ck else { return ([], nil) }
                do { let r = try await ck.pullRecentWithReport(limit: 8, userInitiated: true); return (r.envelopes, r.cloudKitError) }
                catch { return ([], error.localizedDescription) }
            }()

            let (lanImported, relayFetched, cloudOutcome) = await (lanCount, relayEnvs, cloudRes)
            let rf = filterRemoteEnvelopes(relayFetched, expectedRoom: expectedRoom)
            let cf = filterRemoteEnvelopes(cloudOutcome.envelopes, expectedRoom: expectedRoom)
            let relayImported = rf.valid.isEmpty ? [] : await coord.handleIncomingBatch(rf.valid, via: .relay, source: .backfill)
            let cloudImported = cf.valid.isEmpty ? [] : await coord.handleIncomingBatch(cf.valid, via: .cloudKit, source: .backfill)
            await reload(); await refreshRuntimeStatus()

            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let updatedVisible = items.filter { beforeCopies[$0.id] != $0.copyOrder }
            var remoteByID: [UUID: ClipItem] = [:]
            for c in relayImported + cloudImported + rt.manualPullImportedItems + updatedVisible {
                let r = itemsByID[c.id] ?? c
                if !r.isDeleted, r.canUseContent(), r.copiedByDeviceID != myID { remoteByID[r.id] = r }
            }
            let importedRemote = Array(remoteByID.values)

            var wroteLatest = false
            if coord === coordinator, let newest = importedRemote.max(by: ClipItem.copiedEarlier) {
                wroteLatest = await applyRemoteCopy(newest, manual: true, expectedChangeCount: pasteboardCount)
            }

            let imported = max(lanImported, importedRemote.count)
            if imported > 0 {
                let names = Set(importedRemote.map { $0.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }).sorted()
                let src = names.count == 1 ? "（来自 \(names[0])）" : (names.count > 1 ? "（来自 \(names.count) 台设备）" : "")
                if wroteLatest { setStatus("已拉取 \(imported) 条\(src) · 最新 1 条已写入剪贴板", tone: .success, autoResetSuccess: true) }
                else if rt.pendingMediaWrite?.manual == true { setStatus("已拉取 \(imported) 条\(src) · 最新媒体下载中", tone: .progress) }
                else { setStatus("已同步 \(imported) 条历史记录\(src)", tone: .success, autoResetSuccess: true) }
            } else if rf.otherRoom + cf.otherRoom > 0 {
                setStatus("发现其他设备记录，但房间指纹不一致（本机 \(roomFingerprint)）", tone: .warning)
            } else if let err = cloudOutcome.error, doCloud, !doRelay || relayBase == nil {
                setStatus("iCloud 拉取异常：\(err)", tone: .warning)
            } else if pulledChannels.isEmpty {
                setStatus("当前仅开启局域网，同网复制将自动秒传", tone: .neutral)
            } else {
                setStatus("已是最新（已检查 \(pulledChannels.joined(separator: " · "))）", tone: .success, autoResetSuccess: true)
            }
        }
    }

    func syncICloudSilentlyIfNeeded() {
        guard cloudKitEnabled, cloudKitTransport != nil else { return }
        Task { _ = await ingestSilentCloudKitPull(limit: 8, userInitiated: false) }
    }
    @discardableResult
    private func ingestSilentCloudKitPull(limit: Int = 8, userInitiated: Bool = false,
                                          transport overrideCK: CloudKitTransport? = nil, coordinator overrideCoord: SyncCoordinator? = nil) async -> Int {
        guard cloudKitEnabled, let ck = overrideCK ?? cloudKitTransport else { return 0 }
        let coord = overrideCoord ?? coordinator, expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
        guard let report = try? await ck.pullRecentWithReport(limit: limit, userInitiated: userInitiated) else { await refreshRuntimeStatus(); return 0 }
        let valid = filterRemoteEnvelopes(report.envelopes, expectedRoom: expectedRoom).valid
        let importedCount = valid.isEmpty ? 0 : await coord.handleIncomingBatch(valid, via: .cloudKit, source: .backfill).count
        if importedCount > 0 || !valid.isEmpty || report.newKVSCount > 0 || report.cloudKitCount > 0 { await reload() }
        await refreshRuntimeStatus()
        return max(importedCount, report.newKVSCount + report.cloudKitCount)
    }
    func copyDebugDiagnostics() {
        let iface = runtimeStatus.lanDetails.interfaceNames.isEmpty ? "" : " [\(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))]"
        let lanDesc = runtimeStatus.lanConnected ? "\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(iface)）" : (lanEnabled ? "等待设备" : "已关闭")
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
        monitor.writeTextLocally(text); markCopiedTarget(.debugInfo); notify("已复制调试信息", tone: .success)
    }
    func copyRelayHostToPasteboard(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "未配置" else { return }
        monitor.writeTextLocally(trimmed); markCopiedTarget(.relayHost)
        setStatus("已复制中继地址 \(trimmed)", tone: .success, autoResetSuccess: true)
    }

    // MARK: - Settings & Channels

    private func persistPreferencesAndSyncRelayURL() -> AppleSyncPreferences {
        let prev = appliedRelayURL, trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        relayURL = trimmed; prefs.relayURL = trimmed; prefs.save()
        if trimmed != prev { ICloudRelayURLSync.saveAndSyncToICloud(trimmed, targets: sharedDefaultsTargets) }
        return prefs
    }
    func setChannelEnabled(_ ch: SyncChannelKind, _ enabled: Bool) {
        let changed: Bool = MacClipMotion.run(.fluid) {
            switch ch {
            case .lan: guard prefs.lanEnabled != enabled else { return false }; prefs.lanEnabled = enabled; return true
            case .relay: guard prefs.relayEnabled != enabled else { return false }; prefs.relayEnabled = enabled; return true
            case .cloudKit: guard prefs.cloudKitEnabled != enabled else { return false }; prefs.cloudKitEnabled = enabled; return true
            }
        }
        guard changed else { return }
        let updated = persistPreferencesAndSyncRelayURL(), action = enabled ? "已开启" : "已关闭"
        let (msg, tone): (String, MacStatusTone) =
            if ch == .relay, enabled, updated.normalizedRelayURL == nil { ("云中继地址须使用 wss:// 或 https://", .warning) }
            else if !hasAnySyncChannelEnabled { ("\(action)\(ch.displayName) · 仅本地模式", .neutral) }
            else { ("\(action)\(ch.displayName) · 当前：\(updated.activeChannelsSummary)", .success) }
        restartCoordinator(with: updated, statusMessage: msg, tone: tone)
    }
    func setLANPreferPeerToPeer(_ enabled: Bool) {
        guard prefs.lanPreferPeerToPeer != enabled else { return }
        MacClipMotion.run(.fluid) { prefs.lanPreferPeerToPeer = enabled }
        prefs.save()
        restartCoordinator(with: prefs, statusMessage: enabled ? "已开启局域网 P2P 优先（仅 AWDL，不尝试 Wi-Fi）" : "已恢复局域网 Wi-Fi / P2P 自动模式", tone: .success)
    }
    func updateICloudCleanupPolicy(_ policy: ICloudCleanupPolicy) { setICloudCleanupPolicy(policy, syncToCloud: true) }
    func reconcileICloudSettingsFromCloud() {
        if let p = ICloudCleanupPolicy.reconcileWithICloudKVS() { setICloudCleanupPolicy(p, syncToCloud: false) }
        if let u = ICloudRelayURLSync.reconcileWithICloudKVS() { applyRemoteRelayURL(u) }
    }
    private func applyRemoteRelayURL(_ remoteURL: String) {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != appliedRelayURL else { return }
        let hadUnsaved = hasUnsavedRelayURL
        prefs.relayURL = trimmed
        if !hadUnsaved { relayURL = trimmed }
        if relayEnabled { restartCoordinator(with: prefs, statusMessage: "已从 iCloud 同步云中继地址", tone: .success) }
    }
    private func setICloudCleanupPolicy(_ policy: ICloudCleanupPolicy, syncToCloud: Bool) {
        guard prefs.iCloudCleanupPolicy != policy else { return }
        MacClipMotion.run(.fluid) { prefs.iCloudCleanupPolicy = policy }
        if syncToCloud {
            policy.saveAndSyncToICloud(targets: sharedDefaultsTargets)
            setStatus("iCloud 自动清理：\(policy.summaryText)", tone: .success, autoResetSuccess: true)
        }
        if let ck = cloudKitTransport {
            Task {
                if await ck.currentCleanupPolicy() != policy { await ck.updateCleanupPolicy(policy, triggerImmediateCleanup: false) }
                await refreshRuntimeStatus()
            }
        } else if iCloudDiagnostics != disabledICloudDiagnostics { iCloudDiagnostics = disabledICloudDiagnostics }
    }
    func runICloudCleanupNow() {
        guard !isCleaningICloud else { return }
        guard cloudKitEnabled, let ck = cloudKitTransport else { notify("请先开启 iCloud 同步", tone: .warning); return }
        guard iCloudCleanupPolicy.isEnabled else { notify("请先选择按条数或按天数自动清理", tone: .warning, settingsMessage: "请先选择清理策略"); return }
        let policy = iCloudCleanupPolicy
        MacClipMotion.run(.snappy) { isCleaningICloud = true }
        setStatus("正在清理 iCloud 旧记录…", tone: .progress)
        Task {
            defer { MacClipMotion.run(.snappy) { isCleaningICloud = false } }
            await ck.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
            let r = await ck.runCleanupNow(); await refreshRuntimeStatus()
            if let err = r.errorDescription { notify("iCloud 清理失败：\(err)", tone: .warning, settingsMessage: "iCloud 清理失败") }
            else if r.totalDeletedCount > 0 { notify("已清理 \(r.totalDeletedCount) 条 iCloud 记录", tone: .success) }
            else { notify("当前没有需要清理的 iCloud 记录", tone: .success) }
        }
    }
    func resetDefaultRelayURL() { MacClipMotion.run(.snappy) { relayURL = AppGroupConfig.defaultRelayURLString }; applySyncSettings() }
    func commitPendingRelayURLIfNeeded() { if hasUnsavedRelayURL { applySyncSettings() } }
    func setAutoWriteRemoteToPasteboard(_ enabled: Bool) {
        guard prefs.autoWriteRemoteToPasteboard != enabled else { return }
        MacClipMotion.run(.fluid) { prefs.autoWriteRemoteToPasteboard = enabled }; prefs.save()
        notify(enabled ? "已开启自动写入本机剪贴板" : "已改为仅保存到历史列表，不自动覆盖剪贴板", tone: .success, symbol: "doc.on.clipboard", onlyWhenSettingsOpen: true)
    }
    func copyRoomFingerprintToPasteboard() {
        monitor.writeTextLocally(roomFingerprint); markCopiedTarget(.roomFingerprint)
        notify("已复制房间指纹 \(roomFingerprint)", tone: .success, onlyWhenSettingsOpen: true)
    }
    func refreshLaunchAtLoginStatus() {
        let (en, approval): (Bool, Bool) = switch SMAppService.mainApp.status {
        case .enabled: (true, false); case .requiresApproval: (true, true); default: (false, false)
        }
        if launchAtLoginEnabled != en || launchAtLoginRequiresApproval != approval {
            MacClipMotion.run(.fluid) { launchAtLoginEnabled = en; launchAtLoginRequiresApproval = approval }
        }
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            refreshLaunchAtLoginStatus()
            if launchAtLoginRequiresApproval { notify("请在「系统设置 → 登录项」中允许剪存开机启动", tone: .warning, settingsMessage: "需在系统设置中允许开机启动") }
            else { notify(launchAtLoginEnabled ? "已开启开机自动启动" : "已关闭开机自动启动", tone: .success) }
        } catch {
            refreshLaunchAtLoginStatus()
            notify("开机启动设置失败：\(error.localizedDescription)", tone: .warning, settingsMessage: "开机启动设置失败")
            syncLogger.error("Failed to update SMAppService.mainApp (\(enabled, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }
    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
    func applySyncSettings() {
        let updated = persistPreferencesAndSyncRelayURL()
        let invalid = updated.relayEnabled && updated.normalizedRelayURL == nil
        restartCoordinator(with: updated, statusMessage: invalid ? "云中继地址须使用 wss:// 或 https://" : "同步已更新：\(updated.activeChannelsSummary)", tone: invalid ? .warning : .success)
        if showingSettings {
            showInlineSettingsFeedback(invalid ? "请检查云中继地址格式" : "已应用云中继地址", symbol: invalid ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", tone: invalid ? .warning : .success)
        }
    }

    // MARK: - Pairing Key & Passphrase

    func makePairingCode() async -> CGImage? {
        guard let uri = prefs.pairingURI(crypto: crypto, deviceName: deviceName) else { return nil }
        return await Task.detached(priority: .userInitiated) { QRPairingCodec.generateQRCodeImage(from: uri) }.value
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else { notify("导出同步密钥失败", tone: .warning); return }
        let item = NSPasteboardItem(), id = Data(UUID().uuidString.utf8)
        item.setString(ClipItem.syncKeyPrefix + keyBase64, forType: .string)
        item.setData(id, forType: Self.concealedPasteboardType)
        let pb = NSPasteboard.general; pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.writeObjects([item]) else { notify("复制同步密钥失败", tone: .warning); return }
        rt.syncKeyPasteboardExport = (pb.changeCount, id)
        scheduleReset(.syncKeyExpiry, after: .seconds(ClipItem.syncKeyPasteboardLifetime)) { $0.clearExportedSyncKey() }
        monitor.markCurrentPasteboardHandled(); markCopiedTarget(.syncKey)
        notify("已复制同步密钥，请在 2 分钟内到其他设备导入", tone: .success, settingsMessage: "已复制同步密钥（2 分钟后自动清空）", symbol: "key.fill")
    }

    private func clearExportedSyncKey() {
        guard let export = rt.syncKeyPasteboardExport else { return }
        rt.syncKeyPasteboardExport = nil
        let pb = NSPasteboard.general
        guard pb.changeCount == export.changeCount, pb.data(forType: Self.concealedPasteboardType) == export.identifier, pb.changeCount == export.changeCount else { return }
        pb.clearContents(); monitor.markCurrentPasteboardHandled()
    }
    private func finishKeyUpdate(statusPrefix: String, feedbackPrefix: String, symbol: String, clearPassphrase: Bool = false) {
        monitor.markCurrentPasteboardHandled()
        rt.pendingMediaWrite = nil
        rt.lastAppliedCopy = nil
        CloudKitTransport.clearStoredChangeToken()
        let nextFP = crypto.roomFingerprint()
        MacClipMotion.run(.snappy) { if clearPassphrase { passphraseInput = "" }; roomFingerprint = nextFP; keyMismatchWarning = false }
        restartCoordinator(with: prefs, statusMessage: "\(statusPrefix) · 房间 \(roomFingerprint)", tone: .success)
        showInlineSettingsFeedback("\(feedbackPrefix) · 房间 \(roomFingerprint)", symbol: symbol, tone: .success)
    }
    func importSyncKeyFromPasteboard() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            notify("剪贴板里没有同步密钥", tone: .warning); return
        }
        do {
            let low = raw.lowercased()
            if low.hasPrefix(ClipItem.pairingURIPrefix) {
                let pairing = try QRPairingCodec.decode(raw)
                try crypto.importMasterKeyBase64(pairing.masterKey.base64EncodedString())
                if let r = pairing.relayURL, RelayEndpoint.baseURL(from: r) != nil { relayURL = r; _ = persistPreferencesAndSyncRelayURL() }
            } else if low.hasPrefix(ClipItem.syncKeyPrefix) {
                try crypto.importMasterKeyBase64(String(raw.dropFirst(ClipItem.syncKeyPrefix.count)))
            } else { try crypto.importMasterKeyBase64(raw) }
            finishKeyUpdate(statusPrefix: "已导入同步密钥", feedbackPrefix: "密钥导入成功", symbol: "checkmark.circle.fill")
        } catch { notify("无效的同步密钥格式", tone: .warning) }
    }
    func applyPassphrase() {
        guard !isApplyingPassphrase else { return }
        let trimmed = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            notify("同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符", tone: .warning); return
        }
        let activeCrypto = crypto
        MacClipMotion.run(.snappy) { isApplyingPassphrase = true }
        setStatus("正在安全派生密钥…", tone: .progress)
        Task {
            defer { MacClipMotion.run(.snappy) { isApplyingPassphrase = false } }
            do {
                try await Task.detached(priority: .userInitiated) { try activeCrypto.applyPassphrase(trimmed) }.value
                finishKeyUpdate(statusPrefix: "口令已生效", feedbackPrefix: "口令已生效", symbol: "lock.fill", clearPassphrase: true)
            } catch E2EEError.passphraseTooShort(let n) { notify("同步口令至少需要 \(n) 位字符", tone: .warning) }
            catch { notify("设置同步口令失败", tone: .warning) }
        }
    }

    // MARK: - Monitoring, Item Actions & Coordinator Lifecycle

    func setAutoSyncLocalCopies(_ enabled: Bool) {
        guard prefs.autoCapture != enabled else { return }
        MacClipMotion.run(.fluid) { prefs.autoCapture = enabled }; prefs.save()
        if enabled {
            monitor.start()
            notify("已开启复制自动同步 · \(activeChannelsSummary)", tone: .success, symbol: "arrow.up.doc", onlyWhenSettingsOpen: true)
        } else {
            monitor.stop()
            let msg = "已关闭复制自动同步（已停止剪贴板轮询）"
            setStatus(msg, tone: .warning)
            if showingSettings { showInlineSettingsFeedback(msg, symbol: "arrow.up.doc", tone: .neutral) }
        }
    }
    func toggleMonitoring() { setAutoSyncLocalCopies(!isMonitoring) }
    func captureCurrentPasteboardManually() {
        guard !monitor.captureCurrentPasteboardNow() else { return }
        if monitor.automaticReadDenied {
            setStatus("请在系统设置中允许剪存访问剪贴板，再重新复制", tone: .warning)
        } else { setStatus("当前剪贴板没有可同步的内容", tone: .neutral) }
    }
    private func loadImageOffMainThread(at url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url, options: .mappedIfSafe) }.value
    }
    private func recordLocalCopyFeedback(_ item: ClipItem, message: String) {
        rt.lastLocalUserCopyAt = Date()
        rt.pendingMediaWrite = nil
        activeLocalPasteboardHash = item.contentHash
        markRecentlyCopiedItem(item.id)
        setStatus(message, tone: .success, autoResetSuccess: true)
        guard isMonitoring else { return }
        monitor.beginHistoryCopy()
        let token = monitor.generation
        let coord = coordinator
        Task { [weak self] in
            let report = try? await coord.recopyStoredItem(id: item.id) { [weak self] stored in
                await self?.localCaptureSaved(stored, token: token)
            }
            if report == nil { self?.monitor.finishCapture(token, stamp: nil) }
        }
    }

    func copyToPasteboard(_ item: ClipItem) {
        guard !item.isDeleted, item.canUseContent() else { return }
        let coord = coordinator
        let count = monitor.changeCount
        rt.historySelection = item.id
        if item.kind == .image || item.kind == .video {
            Task {
                guard let url = await coord.ensureLocalMediaURL(for: item) else {
                    if rt.historySelection == item.id { setStatus("媒体仍在下载中，请稍候", tone: .warning) }
                    return
                }
                let imageData = item.kind == .image ? await loadImageOffMainThread(at: url) : nil
                guard let current = try? await store.item(id: item.id, includeDeleted: false),
                      current.contentHash == item.contentHash, current.canUseContent(), coord === coordinator,
                      rt.historySelection == item.id, monitor.changeCount == count else { return }
                guard (item.kind == .video || imageData != nil), monitor.writeMediaLocally(imageData: imageData, fileURL: url) else {
                    setStatus("未能复制媒体，请重试", tone: .warning)
                    return
                }
                recordLocalCopyFeedback(item, message: imageData != nil ? "已复制图片到本机剪贴板" : "已复制视频文件到本机剪贴板，可直接 Cmd+V 粘贴")
            }
            return
        }
        guard let text = item.text else { return }
        guard monitor.writeTextLocally(text) else { setStatus("未能写入剪贴板，请重试", tone: .warning); return }
        recordLocalCopyFeedback(item, message: "已复制到本机剪贴板")
    }
    func revealMediaInFinder(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        Task {
            guard let url = await coordinator.ensureLocalMediaURL(for: item) else { setStatus("媒体文件尚未就绪", tone: .warning); return }
            if item.canUseContent() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }
    func togglePin(_ item: ClipItem) {
        guard item.canUseContent(), let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        var next = items; next[idx].isPinned.toggle(); next[idx].updatedAt = Date()
        let pinned = next[idx].isPinned
        next.sort { $0.isPinned != $1.isPinned ? $0.isPinned : ClipItem.copiedEarlier($1, $0) }
        MacClipMotion.run(.reorder) { items = next }
        setStatus(pinned ? "已置顶该条记录" : "已取消置顶", tone: .neutral)
        Task { _ = try? await coordinator.togglePinAndSync(id: item.id); await reload() }
    }
    func delete(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        if rt.recentlyCopiedItemID == item.id { rt.recentlyCopiedItemID = nil }
        rt.copiedRowSlots.removeValue(forKey: item.id)
        if rt.pendingMediaWrite?.id == item.id { rt.pendingMediaWrite = nil }
        if rt.historySelection == item.id { rt.historySelection = nil }
        var next = items; next.removeAll { $0.id == item.id }
        MacClipMotion.run(.fluid) { items = next }; setStatus("已删除记录", tone: .neutral)
        Task {
            do { try await coordinator.deleteAndSync(id: item.id) } catch { setStatus("删除失败，请重试", tone: .warning) }
            await reload()
        }
    }
    func reload() async {
        let recent: [ClipItem]
        do { recent = try await coordinator.recentItems(limit: 200) }
        catch {
            syncLogger.error("Failed to load recent items from store: \(String(describing: error), privacy: .public)")
            setStatus("本地历史读取异常：\(error.localizedDescription)", tone: .warning); return
        }
        let now = Date(), nextItems = recent.filter { $0.canUseContent(at: now) }
        syncLogger.info("reload() loaded \(recent.count, privacy: .public) raw items, \(nextItems.count, privacy: .public) usable")
        var devices = (try? await store.listDevices()) ?? knownDevices
        let localItems = nextItems.filter { $0.originDeviceID == deviceID }
        if !localItems.isEmpty && !devices.contains(where: { $0.deviceID == deviceID }) {
            devices.append(ClipDeviceSummary(deviceID: deviceID, deviceName: deviceName, itemCount: localItems.count, lastSeenAt: localItems.map(\.createdAt).max() ?? now))
            devices.sort { $0.lastSeenAt != $1.lastSeenAt ? $0.lastSeenAt > $1.lastSeenAt : $0.deviceID < $1.deviceID }
        }
        if knownDevices != devices { knownDevices = devices }
        switch selectedDeviceFilter {
        case .all: break
        case .local: if !devices.contains(where: { $0.deviceID == deviceID }) { selectedDeviceFilter = .all }
        case .device(let targetID, let cur):
            if let m = devices.first(where: { $0.deviceID == targetID }) {
                let latest = m.deviceName.isEmpty ? cur : m.deviceName
                if latest != cur { selectedDeviceFilter = .device(id: targetID, name: latest) }
            } else { selectedDeviceFilter = .all }
        }
        if items != nextItems { MacClipMotion.run(.reorder) { items = nextItems } }
    }
    func discardExpiredItems() {
        let now = Date()
        guard let exp = nextExpiration, exp <= now else { return }
        let next = items.filter { $0.canUseContent(at: now) }
        if next != items { MacClipMotion.run(.fluid) { items = next } }
    }
    func refreshRuntimeStatus() async {
        let denied = monitor.automaticReadDenied
        if automaticReadDenied != denied { automaticReadDenied = denied }
        let nextStatus = await coordinator.runtimeStatus(), nextFP = crypto.roomFingerprint()
        let nextDiag = if let ck = cloudKitTransport { await ck.diagnostics() } else { disabledICloudDiagnostics }
        if runtimeStatus != nextStatus { MacClipMotion.run(.smooth) { runtimeStatus = nextStatus } }
        if roomFingerprint != nextFP { MacClipMotion.run(.smooth) { roomFingerprint = nextFP } }
        if iCloudDiagnostics != nextDiag { MacClipMotion.run(.smooth) { iCloudDiagnostics = nextDiag } }
    }
    private func restartCoordinator(with nextPrefs: AppleSyncPreferences, statusMessage: String, tone: MacStatusTone = .neutral) {
        rt.coordinatorGeneration &+= 1
        let gen = rt.coordinatorGeneration, prior = rt.restartTask, prev = coordinator
        (coordinator, cloudKitTransport) = nextPrefs.makeCoordinator(deviceID: deviceID, deviceName: deviceName, store: store, mediaStore: mediaStore, crypto: crypto)
        lifecycle.setBackgroundActivity(active: hasAnySyncChannelEnabled)
        setStatus(statusMessage, tone: tone, autoResetSuccess: tone == .success)
        rt.restartTask = Task {
            await prior?.value; await prev.stop()
            guard rt.coordinatorGeneration == gen else { return }
            await startCurrentCoordinator()
            guard rt.coordinatorGeneration == gen else { return }
            await reload(); await refreshRuntimeStatus()
        }
    }
    private func startStatusPolling() {
        rt.statusPollTask?.cancel()
        rt.statusPollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3), tolerance: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                if hasAnySyncChannelEnabled { await refreshRuntimeStatus() }
                tick += 1
                if tick % 4 == 0, cloudKitEnabled, cloudKitTransport != nil, !rt.isManualPullInProgress, rt.periodicICloudPullTask == nil {
                    rt.periodicICloudPullTask = Task { [weak self] in
                        defer { self?.rt.periodicICloudPullTask = nil }
                        guard let self else { return }
                        _ = await ingestSilentCloudKitPull(limit: 8, userInitiated: false)
                    }
                }
            }
        }
    }
    private func startCurrentCoordinator() async {
        let coord = coordinator, ck = cloudKitTransport
        let generation = rt.coordinatorGeneration
        await coord.setOnLatestRequest { [weak self] in
            await self?.monitor.latestCopyStamp()
        }
        await coord.setOnRemoteItemReceivedWithSource { [weak self] item, ch, src in
            guard let self, await self.rt.coordinatorGeneration == generation else { return }
            await self.handleRemoteItem(item, via: ch, source: src)
        }
        await coord.setOnDiagnosticEvent { [weak self] ev in
            guard let self, await self.rt.coordinatorGeneration == generation else { return }
            await self.handleDiagnosticEvent(ev)
        }
        if let ck {
            await ck.setOnCleanupPolicySynced { [weak self] p in await MainActor.run { self?.setICloudCleanupPolicy(p, syncToCloud: false) } }
            await ck.setOnRelayURLSynced { [weak self] u in await MainActor.run { self?.applyRemoteRelayURL(u) } }
        }
        await coord.start()
        if let ck { Task { [weak self] in _ = await self?.ingestSilentCloudKitPull(limit: 8, userInitiated: true, transport: ck, coordinator: coord) } }
    }

    // MARK: - Remote Delivery & Diagnostics

    private func canWrite(_ item: ClipItem, manual: Bool, expectedChangeCount: Int) -> Bool {
        guard manual || autoWriteRemoteToPasteboard, monitor.canReplaceClipboard(expectedCount: expectedChangeCount),
              rt.syncKeyPasteboardExport?.changeCount != expectedChangeCount else { return false }
        let local = [rt.lastLocalUserCopyAt, monitor.lastExternalChange].compactMap { $0 }.max()
        return item.canApplyRemoteCopy(deviceID: deviceID, lastLocalCopy: local,
                                       lastApplied: rt.lastAppliedCopy, manual: manual)
    }

    @discardableResult
    private func applyRemoteCopy(_ item: ClipItem, manual: Bool, expectedChangeCount: Int) async -> Bool {
        let coord = coordinator
        guard canWrite(item, manual: manual, expectedChangeCount: expectedChangeCount),
              await coord.isCurrentCopy(item), coord === coordinator else { return false }
        var imageData: Data?
        var fileURL: URL?
        if item.kind == .image || item.kind == .video {
            guard let name = item.localMediaFileName, let url = mediaStore.validatedURL(for: name),
                  FileManager.default.fileExists(atPath: url.path) else {
                rt.pendingMediaWrite = PendingMediaWrite(id: item.id, stamp: item.copyOrder,
                                                         changeCount: expectedChangeCount, manual: manual)
                return false
            }
            fileURL = url
            if item.kind == .image {
                imageData = await loadImageOffMainThread(at: url)
                guard imageData != nil, await coord.isCurrentCopy(item) else { return false }
            }
        }
        guard coord === coordinator, canWrite(item, manual: manual, expectedChangeCount: expectedChangeCount) else { return false }
        let written: Bool
        if let fileURL { written = monitor.writeMediaLocally(imageData: imageData, fileURL: fileURL) }
        else if let text = item.text { written = monitor.writeTextLocally(text) }
        else { return false }
        guard written else { return false }
        rt.lastAppliedCopy = item.copyOrder
        rt.pendingMediaWrite = nil
        rt.historySelection = nil
        activeLocalPasteboardHash = item.contentHash
        await coord.didApplyCopy(item)
        return true
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            if !keyMismatchWarning { MacClipMotion.run(.snappy) { keyMismatchWarning = true } }
            setStatus("收到设备消息但密钥不一致，请在设置中同步口令/密钥", tone: .warning)
        case .mediaReady(let itemID, let localFileName):
            await reload()
            guard let pending = rt.pendingMediaWrite, pending.id == itemID,
                  let item = try? await store.item(id: itemID, includeDeleted: false),
                  item.copyOrder == pending.stamp, item.localMediaFileName == localFileName else { return }
            rt.pendingMediaWrite = nil
            if await applyRemoteCopy(item, manual: pending.manual, expectedChangeCount: pending.changeCount) {
                setStatus("远程媒体已下载完成，可直接 Cmd+V 粘贴", tone: .success, autoResetSuccess: true)
            }
        case .mediaTransferFailed(let id, let reason):
            if rt.pendingMediaWrite?.id == id { rt.pendingMediaWrite = nil }
            setStatus("媒体传输失败：\(reason)", tone: .warning)
        case .ocrCompleted: await reload()
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind, source: SyncReceiveSource) async {
        if item.isDeleted { await reload(); return }
        guard item.canUseContent() else { return }
        if keyMismatchWarning { MacClipMotion.run(.snappy) { keyMismatchWarning = false } }
        if rt.isManualPullInProgress, source == .backfill {
            if item.copiedByDeviceID != deviceID { rt.manualPullImportedItems.append(item) }
            return
        }
        let count = monitor.changeCount
        let applied = await applyRemoteCopy(item, manual: false, expectedChangeCount: count)
        if applied {
            pulseRecentRemoteDelivery()
            let type = item.kind == .video ? "视频" : (item.kind == .image ? "图片" : "内容")
            setStatus("已通过\(channel.displayName)收到\(type)，可直接 ⌘V 粘贴", tone: .success, autoResetSuccess: true)
        } else if rt.pendingMediaWrite?.id == item.id {
            setStatus("正在下载远程媒体…", tone: .progress)
        } else if source == .realtime && !autoWriteRemoteToPasteboard {
            setStatus("已同步到历史，保留本机剪贴板", tone: .neutral)
        }
        if !applied, rt.pendingMediaWrite?.stamp != item.copyOrder {
            rt.lastAppliedCopy = max(rt.lastAppliedCopy ?? "", item.copyOrder)
        }
        // A receipt only depends on the write. Refreshing UI and iCloud diagnostics can wait.
        Task { await reload(); await refreshRuntimeStatus() }
    }
}

// MARK: - App Delegate & Entry Point

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    static weak var activeViewModel: MacAppViewModel?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.registerForRemoteNotifications()
        syncLogger.info("Requested macOS remote notification registration")
    }
    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        syncLogger.info("Registered for macOS remote notifications (tokenLength=\(deviceToken.count, privacy: .public))")
    }
    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        syncLogger.warning("Failed to register for macOS remote notifications: \(error.localizedDescription, privacy: .public)")
    }
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard CloudKitTransport.isCloudKitRemoteNotification(userInfo) else { return }
        syncLogger.info("Received CloudKit remote notification; forwarding to view model")
        Task { @MainActor in await Self.activeViewModel?.handleRemoteNotification() }
    }
}

@main
struct ClipNestMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var viewModel = MacAppViewModel()
    var body: some Scene {
        MenuBarExtra { MacMenuBarRootView(viewModel: viewModel) } label: {
            Group { if viewModel.hasRecentRemoteDelivery { Image(systemName: "arrow.down.circle.fill") } else { Image("MenuBarIcon") } }
                .accessibilityLabel("剪存")
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Menu Bar Root & Isolated Chrome Bars

private struct MacMenuBarRootView: View {
    @Bindable var viewModel: MacAppViewModel
    @State private var inspectedChannel: SyncChannelKind?
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            MacHeaderBar(viewModel: viewModel) { if !viewModel.showingSettings { inspectedChannel = nil } }
            MacChannelBar(viewModel: viewModel, inspectedChannel: $inspectedChannel)
            if let selected = inspectedChannel {
                MacChannelDetailCard(channel: selected, viewModel: viewModel) {
                    withAnimation(MacClipMotion.fluid.resolved(reduce)) { inspectedChannel = nil }
                }
                .transition(MacClipTransition.disclosure(reduce))
            }
            MacStatusBanner(viewModel: viewModel) {
                withAnimation(MacClipMotion.fluid.resolved(reduce)) { inspectedChannel = nil; viewModel.showingSettings = true }
            }
            Divider().opacity(0.6)
            ZStack(alignment: .top) {
                if viewModel.showingSettings { MacSyncSettingsView(viewModel: viewModel).transition(MacClipTransition.pageSwitch(leading: false, reduce: reduce)) }
                else { MacClipboardListView(viewModel: viewModel).transition(MacClipTransition.pageSwitch(leading: true, reduce: reduce)) }
            }
            .frame(maxWidth: .infinity, alignment: .top).clipped()
            Divider().opacity(0.6)
            MacFooterBar(viewModel: viewModel)
        }
        .background(MacExpirationWatcher(viewModel: viewModel))
        .frame(width: 368, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 12).frame(width: 396, alignment: .center)
        .macAnim(.fluid, value: viewModel.showingSettings, reduce: reduce)
        .macAnim(.fluid, value: inspectedChannel, reduce: reduce)
        .onAppear { viewModel.discardExpiredItems(); Task { await viewModel.reload() }; viewModel.syncICloudSilentlyIfNeeded() }
    }
}

private struct MacExpirationWatcher: View {
    let viewModel: MacAppViewModel
    var body: some View {
        Color.clear.frame(width: 0, height: 0).task(id: viewModel.nextExpiration) {
            guard let exp = viewModel.nextExpiration else { return }
            while exp > .now, !Task.isCancelled { try? await Task.sleep(for: .seconds(exp.timeIntervalSinceNow), tolerance: .zero) }
            if !Task.isCancelled { viewModel.discardExpiredItems() }
        }
    }
}

private struct MacHeaderBar: View {
    let viewModel: MacAppViewModel, onBeforeOpenSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(viewModel.showingSettings ? "设置" : "剪存 ClipNest").font(.headline).lineLimit(1)
                    .id(viewModel.showingSettings).transition(MacClipTransition.pop(reduce))
                if !viewModel.showingSettings && viewModel.totalItemCount > 0 {
                    Text("\(viewModel.totalItemCount)").font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary)
                        .contentTransition(.numericText()).padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(.quaternary.opacity(0.75), in: Capsule()).transition(MacClipTransition.pop(reduce))
                }
            }
            .macAnim(.snappy, value: viewModel.showingSettings, reduce: reduce)
            .macAnim(.snappy, value: viewModel.totalItemCount, reduce: reduce)

            Spacer(minLength: 4)

            if !viewModel.showingSettings {
                HStack(spacing: 4) {
                    if !viewModel.isMonitoring {
                        Button { viewModel.captureCurrentPasteboardManually() } label: { headerLabel("arrow.up.circle", "推送", .accentColor) }
                            .buttonStyle(.macTactile(tint: .accentColor, hPad: 6, vPad: 3))
                            .help("手动同步当前剪贴板内容到其他设备").transition(MacClipTransition.pop(reduce))
                    }
                    Button { viewModel.pullLatestFromEnabledChannels() } label: {
                        headerLabel(viewModel.isPulling ? "arrow.clockwise" : "arrow.down.circle", viewModel.isPulling ? "拉取中" : "拉取",
                                    viewModel.isPulling ? .accentColor : .primary, replace: true, rotating: viewModel.isPulling)
                    }
                    .buttonStyle(.macTactile(hPad: 6, vPad: 3)).disabled(viewModel.isPulling).help("从所有已开启的同步方式拉取最新内容")
                    Button { viewModel.toggleMonitoring() } label: {
                        headerLabel(viewModel.isMonitoring ? "pause.circle" : "play.circle.fill", viewModel.isMonitoring ? "暂停" : "恢复",
                                    viewModel.isMonitoring ? .primary : .orange, replace: true)
                    }
                    .buttonStyle(.macTactile(tint: viewModel.isMonitoring ? .primary : .orange, hPad: 6, vPad: 3))
                    .macAnim(.smooth, value: viewModel.isMonitoring, reduce: reduce)
                    .help(viewModel.isMonitoring ? "关闭复制自动同步（停止剪贴板轮询）" : "开启复制自动同步")
                }
                .macAnim(.snappy, value: viewModel.isMonitoring, reduce: reduce).transition(MacClipTransition.pop(reduce))
            }

            Button {
                if viewModel.showingSettings { viewModel.commitPendingRelayURLIfNeeded() }
                withAnimation(MacClipMotion.fluid.resolved(reduce)) { onBeforeOpenSettings(); viewModel.showingSettings.toggle() }
            } label: {
                Image(systemName: viewModel.showingSettings ? "xmark" : "gearshape").font(.system(size: 13, weight: .medium))
                    .macSymbolReplace(reduce).frame(width: 22, height: 22)
            }
            .buttonStyle(.macTactile(scale: 0.90, hover: 0.10)).help(viewModel.showingSettings ? "返回剪贴板列表" : "设置")
        }
    }

    private func headerLabel(_ symbol: String, _ title: String, _ tint: Color, replace: Bool = false, rotating: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                .symbolEffect(.rotate, options: .repeating, isActive: rotating && !reduce)
                .macSymbolReplace(replace ? reduce : true).frame(width: 14, height: 14)
            Text(title).font(.callout).lineLimit(1).contentTransition(.interpolate)
        }
        .foregroundStyle(tint).fixedSize(horizontal: true, vertical: false)
    }
}

private struct MacChannelBar: View {
    let viewModel: MacAppViewModel
    @Binding var inspectedChannel: SyncChannelKind?
    @Namespace private var channelIndicatorNamespace
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let isCopied = viewModel.copiedTarget == .roomFingerprint
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach([SyncChannelKind.lan, .relay, .cloudKit], id: \.self) { ch in
                    let en = viewModel.isChannelEnabled(ch), conn = viewModel.isChannelConnected(ch)
                    let detail = ch == .lan && en && conn ? viewModel.runtimeStatus.lanDetails.detailLabel : viewModel.channelStatus(for: ch).text
                    MacChannelIconButton(
                        symbol: viewModel.channelSymbol(for: ch), label: ch.displayName, enabled: en, connected: conn,
                        isSelected: inspectedChannel == ch, indicatorNamespace: channelIndicatorNamespace,
                        helpText: "\(ch.displayName)（\(detail)）· 点击查看详情"
                    ) { withAnimation(MacClipMotion.fluid.resolved(reduce)) { inspectedChannel = inspectedChannel == ch ? nil : ch } }
                }
            }
            Spacer(minLength: 4)
            Button { viewModel.copyRoomFingerprintToPasteboard() } label: {
                MacCopyLabel(isCopied: isCopied, idleIcon: "doc.on.doc", idleText: "房间 \(viewModel.roomFingerprint)",
                             copiedText: "已复制 \(viewModel.roomFingerprint)", idleTint: .secondary, font: .caption2.monospaced())
            }
            .buttonStyle(.macTactile(hover: 0.08, tint: isCopied ? .green : .primary, hPad: 6, vPad: 3))
            .macAnim(.snappy, value: isCopied, reduce: reduce).help("点击复制房间指纹")
        }
    }
}

private struct MacFooterBar: View {
    let viewModel: MacAppViewModel
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let dot: Color = !viewModel.hasAnySyncChannelEnabled ? .secondary.opacity(0.6) : (viewModel.isAnySyncChannelConnected ? .green : .orange)
        HStack(spacing: 6) {
            MacLiveStatusDot(color: dot, isPulsing: viewModel.hasAnySyncChannelEnabled && !viewModel.isAnySyncChannelConnected, size: 5.5)
            Text(viewModel.activeChannelsSummary).font(.caption2).foregroundStyle(.secondary).contentTransition(.interpolate)
                .macAnim(.smooth, value: viewModel.activeChannelsSummary, reduce: reduce)
            Spacer()
            Button("退出剪存") { NSApplication.shared.terminate(nil) }
                .font(.caption).foregroundStyle(.secondary).buttonStyle(.macTactile(radius: 5, hPad: 6, vPad: 2.5))
        }
    }
}

private struct MacStatusBanner: View {
    let viewModel: MacAppViewModel, onOpenSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let text = viewModel.statusText
        let tone = viewModel.keyMismatchWarning ? MacStatusTone.warning : viewModel.statusTone
        let showPairing = viewModel.keyMismatchWarning && !viewModel.showingSettings
        HStack(spacing: 6) {
            Image(systemName: tone.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tone.tint)
                .symbolEffect(.rotate, options: .repeating, isActive: tone == .progress && !reduce)
                .macSymbolReplace(reduce).frame(width: 13, height: 13)
            ZStack(alignment: .leading) {
                Text(text).font(.caption)
                    .foregroundStyle(tone == .neutral ? Color.secondary : (tone == .warning ? Color.orange : Color.primary))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).id(text).transition(MacClipTransition.banner(reduce))
            }
            .frame(maxWidth: .infinity, alignment: .leading).clipped()
            if showPairing {
                Button("去配对", action: onOpenSettings).buttonStyle(.macAction(compact: true)).transition(MacClipTransition.pop(reduce))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5.5).frame(minHeight: 26)
        .macRoundedSurface(radius: 7, fill: tone.bannerFill, stroke: tone.bannerStroke)
        .macAnim(.snappy, value: text, reduce: reduce).macAnim(.smooth, value: tone, reduce: reduce)
        .macAnim(.snappy, value: showPairing, reduce: reduce)
    }
}

// MARK: - Clipboard List, Search & Category Filter

private struct MacClipboardListView: View {
    @Bindable var viewModel: MacAppViewModel
    @Namespace private var categoryNamespace
    @FocusState private var isSearchFocused: Bool
    @State private var measuredContentHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduce

    private static let maxScrollHeight: CGFloat = 346
    private var visibleCategories: [MacFilterCategory] {
        let pinnedCount = viewModel.count(for: .pinned)
        return MacFilterCategory.allCases.filter { $0 != .pinned || pinnedCount > 0 || viewModel.selectedCategory == .pinned }
    }
    private var showDeviceFilter: Bool { viewModel.knownDevices.count > 1 || viewModel.selectedDeviceFilter != .all }
    private var emptyStateKey: String {
        if viewModel.totalItemCount == 0 { return viewModel.isMonitoring ? "all-auto" : "all-manual" }
        if !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "search" }
        if viewModel.selectedDeviceFilter != .all && viewModel.selectedCategory == .all { return "dev-\(viewModel.deviceFilterTitle)" }
        return "cat-\(viewModel.selectedCategory.rawValue)-\(viewModel.deviceFilterTitle)"
    }
    private var targetScrollHeight: CGFloat {
        viewModel.filteredItems.count < 8 ? min(measuredContentHeight ?? CGFloat(8 + viewModel.filteredItems.count * 62), Self.maxScrollHeight) : Self.maxScrollHeight
    }

    var body: some View {
        let hasAny = viewModel.totalItemCount > 0
        VStack(alignment: .leading, spacing: 7) {
            if hasAny || !viewModel.searchText.isEmpty {
                HStack(spacing: 6) {
                    searchBar
                    if showDeviceFilter { deviceFilterMenu.transition(MacClipTransition.pop(reduce)) }
                }
                .macAnim(.snappy, value: showDeviceFilter, reduce: reduce).transition(MacClipTransition.disclosure(reduce))
            }
            if hasAny { categoryFilterBar.transition(MacClipTransition.disclosure(reduce)) }
            ZStack(alignment: .top) {
                if viewModel.filteredItems.isEmpty {
                    emptyStateView.id(emptyStateKey).transition(MacClipTransition.pop(reduce))
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(viewModel.filteredItems) { item in
                                MacClipItemRow(
                                    item: item, localDeviceID: viewModel.deviceID,
                                    isCurrentOnPasteboard: item.contentHash == viewModel.activeLocalPasteboardHash,
                                    copiedSlot: viewModel.copiedSlot(for: item.id),
                                    thumbnailSlot: (item.kind == .image || item.kind == .video) ? viewModel.thumbnailSlot(for: item) : nil,
                                    onCopy: { viewModel.copyToPasteboard(item) }, onRevealInFinder: { viewModel.revealMediaInFinder(item) },
                                    onTogglePin: { viewModel.togglePin(item) }, onDelete: { viewModel.delete(item) }
                                )
                                .frame(maxWidth: .infinity, alignment: .leading).transition(.opacity)
                            }
                        }
                        .padding(.vertical, 2).frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                            if abs((measuredContentHeight ?? -1) - h) > 0.5 { measuredContentHeight = h }
                        }
                        .macAnim(.reorder, value: viewModel.filteredItemIDs, reduce: reduce)
                    }
                    .scrollIndicators(.hidden, axes: .horizontal).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .frame(maxWidth: .infinity).frame(height: targetScrollHeight)
                    .macAnim(.fluid, value: targetScrollHeight, reduce: reduce).transition(.opacity)
                }
            }
            .clipped()
        }
        .macAnim(.fluid, value: hasAny, reduce: reduce)
        .macAnim(.fluid, value: viewModel.filteredItems.isEmpty, reduce: reduce)
        .macAnim(.snappy, value: emptyStateKey, reduce: reduce)
    }

    private func deviceMenuItem(_ title: String, symbol: String, filter: MacDeviceFilter) -> some View {
        Button { viewModel.selectDeviceFilter(filter) } label: {
            Label(title, systemImage: viewModel.selectedDeviceFilter == filter ? "checkmark" : symbol)
        }
    }

    private var deviceFilterMenu: some View {
        let filtered = viewModel.selectedDeviceFilter != .all
        return Menu {
            deviceMenuItem("全部设备（\(viewModel.totalItemCount)）", symbol: "laptopcomputer.and.iphone", filter: .all)
            Divider()
            if viewModel.localDeviceItemCount > 0 || viewModel.selectedDeviceFilter == .local {
                deviceMenuItem("本机（\(viewModel.localDeviceItemCount)）", symbol: macDeviceSymbol(for: viewModel.deviceName, isLocal: true), filter: .local)
            }
            ForEach(viewModel.remoteKnownDevices) { dev in
                let trimmed = dev.deviceName.trimmingCharacters(in: .whitespacesAndNewlines), label = trimmed.isEmpty ? "其他设备" : trimmed
                deviceMenuItem("\(label)（\(dev.itemCount)）", symbol: macDeviceSymbol(for: label, isLocal: false), filter: .device(id: dev.deviceID, name: label))
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: viewModel.deviceFilterSymbol).font(.system(size: 10.5, weight: .semibold))
                Text(viewModel.deviceFilterCompactTitle).font(.caption2.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8.5, weight: .semibold)).opacity(0.7)
            }
            .foregroundStyle(filtered ? Color.accentColor : .primary).padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: 104)
            .macRoundedSurface(radius: 7.5, fill: filtered ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045),
                               stroke: filtered ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08))
            .fixedSize(horizontal: true, vertical: false)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).help("按来源设备筛选（当前：\(viewModel.deviceFilterTitle)）")
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isSearchFocused ? Color.accentColor : .secondary)
            TextField("搜索剪贴板、链接或设备…", text: $viewModel.searchText).textFieldStyle(.plain).font(.callout).focused($isSearchFocused)
            if !viewModel.searchText.isEmpty {
                Button { viewModel.clearSearch() } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.secondary) }
                    .buttonStyle(.macTactile(scale: 0.85, hover: 0.08, radius: 10)).help("清除搜索").transition(MacClipTransition.pop(reduce))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5.5)
        .macRoundedSurface(radius: 7.5, fill: Color.primary.opacity(isSearchFocused ? 0.065 : 0.045),
                           stroke: isSearchFocused ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: isSearchFocused ? 1.1 : 0.75)
        .macAnim(.micro, value: isSearchFocused, reduce: reduce).macAnim(.snappy, value: viewModel.searchText.isEmpty, reduce: reduce)
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(visibleCategories) { cat in
                    MacCategoryChip(category: cat, count: viewModel.count(for: cat), isSelected: viewModel.selectedCategory == cat, namespace: categoryNamespace) {
                        viewModel.selectCategory(cat)
                    }
                    .transition(MacClipTransition.pop(reduce))
                }
            }
            .padding(.vertical, 1).macAnim(.snappy, value: visibleCategories, reduce: reduce).macAnim(.tactile, value: viewModel.selectedCategory, reduce: reduce)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if viewModel.totalItemCount == 0 {
            emptyCard(viewModel.isMonitoring ? "doc.on.clipboard" : "pause.circle", size: 22, tint: viewModel.isMonitoring ? nil : .orange.opacity(0.75),
                      msg: viewModel.isMonitoring ? "暂无记录，复制文字、截图或在访达复制视频即可自动同步。" : "复制自动同步已关闭，本机复制不会自动上传。可重新开启或点击顶部「推送」手动同步。") {
                if !viewModel.isMonitoring {
                    HStack(spacing: 6) {
                        Button("手动推送当前剪贴板") { viewModel.captureCurrentPasteboardManually() }.buttonStyle(.macAction(compact: true))
                        Button("开启自动同步") { viewModel.setAutoSyncLocalCopies(true) }.buttonStyle(.macAction(prominent: true, compact: true))
                    }
                    .padding(.top, 2).transition(MacClipTransition.pop(reduce))
                }
            }
        } else if !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            emptyCard("magnifyingglass", msg: "没有匹配「\(viewModel.searchText)」的记录", lineLimit: 1) {
                Button("清除搜索") { viewModel.clearSearch() }.buttonStyle(.macAction(compact: true))
            }
        } else if viewModel.selectedDeviceFilter != .all && viewModel.selectedCategory == .all {
            emptyCard(viewModel.deviceFilterSymbol, msg: "「\(viewModel.deviceFilterTitle)」暂无记录") {
                Button("查看全部设备") { viewModel.selectDeviceFilter(.all) }.buttonStyle(.macAction(compact: true))
            }
        } else {
            let msg = viewModel.selectedDeviceFilter == .all
                ? "「\(viewModel.selectedCategory.title)」分类下暂无记录"
                : "「\(viewModel.deviceFilterTitle)」的「\(viewModel.selectedCategory.title)」分类下暂无记录"
            emptyCard(viewModel.selectedCategory.symbol, msg: msg) {
                HStack(spacing: 6) {
                    Button("查看全部分类") { viewModel.selectCategory(.all) }.buttonStyle(.macAction(compact: true))
                    if viewModel.selectedDeviceFilter != .all { Button("全部设备") { viewModel.selectDeviceFilter(.all) }.buttonStyle(.macAction(compact: true)) }
                }
            }
        }
    }

    private func emptyCard<Actions: View>(_ symbol: String, size: CGFloat = 20, tint: Color? = nil, msg: String, lineLimit: Int? = nil, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: size, weight: .light))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tertiary)).macSymbolReplace(reduce)
            Text(msg).font(.callout).foregroundStyle(.secondary).lineLimit(lineLimit).multilineTextAlignment(.center).padding(.horizontal, 12)
            actions()
        }
        .frame(maxWidth: .infinity, minHeight: 102).padding(.vertical, 6)
    }
}

private struct MacCategoryChip: View {
    let category: MacFilterCategory, count: Int, isSelected: Bool, namespace: Namespace.ID, action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(category.title).font(.caption2.weight(isSelected ? .semibold : .medium))
                Text("\(count)").font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText()).opacity(isSelected ? 0.9 : 0.65)
            }
            .foregroundStyle(isSelected ? Color.accentColor : (isHovered ? .primary : .secondary))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background {
                if isSelected {
                    Capsule().fill(Color.accentColor.opacity(0.15))
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75))
                        .macMatchedGeometry(id: "macActiveCategoryPill", in: namespace, enabled: !reduce)
                } else { Capsule().fill(Color.primary.opacity(isHovered ? 0.08 : 0.035)) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.macTactile(scale: 0.94, hover: 0))
        .animation(MacClipMotion.hover(isHovered, reduce: reduce), value: isHovered)
        .macAnim(.tactile, value: isSelected, reduce: reduce).macAnim(.snappy, value: count, reduce: reduce)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Clipboard Item Row & Media Thumbnail

private struct MacClipItemRow: View {
    let item: ClipItem, localDeviceID: String, isCurrentOnPasteboard: Bool
    let copiedSlot: MacRowCopiedSlot, thumbnailSlot: MacThumbnailSlot?
    let onCopy: () -> Void, onRevealInFinder: () -> Void, onTogglePin: () -> Void, onDelete: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var isCopied: Bool { copiedSlot.isCopied }
    private var meta: MacClipRowDisplayMeta { MacRowDisplayMetaCache.meta(for: item) }
    private var isLocalOrigin: Bool { item.originDeviceID == localDeviceID }
    private var isMedia: Bool { item.kind == .image || item.kind == .video }
    private var isPendingDownload: Bool { isMedia && item.localMediaFileName == nil && item.payloadData == nil && item.remoteBlobID != nil }
    private var originLabel: String {
        if isLocalOrigin { return "本机" }
        let t = item.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "其他设备" : t
    }

    var body: some View {
        let fill: Color = isCopied ? Color.green.opacity(0.15) : Color.primary.opacity(isHovered ? 0.085 : 0.045)
        let stroke: Color = isCopied ? Color.green.opacity(0.45) : (isHovered ? Color.primary.opacity(0.14) : (item.isPinned ? Color.orange.opacity(0.22) : Color.primary.opacity(0.06)))

        Button(action: onCopy) {
            HStack(spacing: 8) {
                if isMedia, let thumbnailSlot {
                    MacMediaThumbnail(slot: thumbnailSlot, isVideo: item.kind == .video, isPendingDownload: isPendingDownload, isParentHovered: isHovered)
                } else if let color = meta.parsedColor {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(color.swiftUIColor).frame(width: 28, height: 28)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75))
                        .scaleEffect(isHovered && !reduce ? 1.05 : 1)
                }
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(meta.previewText).font(.callout).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 4) {
                        if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange) }
                        if item.kind == .url { Image(systemName: "link").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.blue.opacity(0.85)) }
                        HStack(spacing: 2.5) {
                            Image(systemName: macDeviceSymbol(for: item.originDeviceName, isLocal: isLocalOrigin)).font(.system(size: 9, weight: .medium))
                            Text(originLabel).font(.caption2.weight(isLocalOrigin ? .medium : .regular)).lineLimit(1)
                        }
                        .foregroundStyle(isLocalOrigin ? Color.secondary : Color.accentColor.opacity(0.9))
                        Text("· \(meta.timeText)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        if isCurrentOnPasteboard {
                            Text("当前").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4.5).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.13), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.5)).fixedSize()
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.macTactile(scale: 0.985, hover: 0))
        .accessibilityHint("复制到剪贴板").accessibilityAction(named: item.isPinned ? "取消置顶" : "置顶", onTogglePin).accessibilityAction(named: "删除", onDelete)
        .padding(.horizontal, 9).padding(.vertical, 8).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .macRoundedSurface(radius: 9, fill: fill, stroke: stroke, lineWidth: isCopied ? 1.2 : 0.75)
        .overlay(alignment: .trailing) { trailingControls.padding(.trailing, 7) }
        .clipped()
        .animation(MacClipMotion.hover(isHovered, reduce: reduce), value: isHovered)
        .macAnim(.snappy, value: isCopied, reduce: reduce).macAnim(.micro, value: item.isPinned, reduce: reduce)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(action: onCopy) { Label("复制", systemImage: "doc.on.doc") }
            if isMedia { Button(action: onRevealInFinder) { Label("在访达中显示", systemImage: "folder") } }
            Button(action: onTogglePin) { Label(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin") }
            Divider()
            Button(role: .destructive, action: onDelete) { Label("删除", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        let showActions = isHovered && !isCopied
        ZStack(alignment: .trailing) {
            HStack(spacing: 2) {
                if isMedia { rowButton("folder", size: 11.5, help: "在访达中显示", action: onRevealInFinder) }
                rowButton(item.isPinned ? "pin.fill" : "pin", size: 11.5, fg: item.isPinned ? .orange : .secondary,
                          hoverTint: item.isPinned ? .orange : .primary, rotation: item.isPinned || reduce ? 0 : 12,
                          replace: true, help: item.isPinned ? "取消置顶" : "置顶", action: onTogglePin)
                rowButton("trash", size: 11, hover: 0.14, hoverTint: .red, help: "删除此条记录", action: onDelete)
            }
            .padding(.horizontal, 3).padding(.vertical, 2)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6))
            .opacity(showActions ? 1 : 0).scaleEffect(showActions || reduce ? 1 : 0.90, anchor: .trailing).allowsHitTesting(showActions)

            if isCopied {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).macSymbolReplace(reduce)
                    Text("已复制").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.green).padding(.horizontal, 7).padding(.vertical, 3.5)
                .background(.regularMaterial, in: Capsule()).background(Color.green.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.green.opacity(0.30), lineWidth: 0.75))
                .fixedSize().allowsHitTesting(false).transition(MacClipTransition.pop(reduce))
            }
        }
    }

    private func rowButton(_ symbol: String, size: CGFloat, fg: Color = .secondary, hover: Double = 0.12,
                           hoverTint: Color = .primary, rotation: Double = 0, replace: Bool = false,
                           help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .medium)).foregroundStyle(fg)
                .macSymbolReplace(replace ? reduce : true).rotationEffect(.degrees(rotation)).frame(width: 22, height: 22)
        }
        .buttonStyle(.macTactile(scale: 0.86, hover: hover, tint: hoverTint, radius: 5.5)).help(help)
    }
}

private struct MacMediaThumbnail: View {
    let slot: MacThumbnailSlot, isVideo: Bool, isPendingDownload: Bool
    var isParentHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.85))
            if let image = slot.image {
                Image(nsImage: image).resizable().scaledToFill().scaleEffect(isParentHovered && !reduce ? 1.05 : 1)
                    .transition(reduce ? .opacity : .opacity.combined(with: .scale(scale: 0.95)))
            } else {
                Image(systemName: isVideo ? "video.fill" : "photo").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary).transition(.opacity)
            }
            if isPendingDownload {
                ZStack { Circle().fill(.black.opacity(0.46)).frame(width: 22, height: 22); ProgressView().controlSize(.mini).tint(.white) }
                    .transition(MacClipTransition.pop(reduce))
            } else if isVideo {
                Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1).scaleEffect(isParentHovered && !reduce ? 1.08 : 1)
                    .transition(MacClipTransition.pop(reduce))
            }
        }
        .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6))
        .macAnim(.smooth, value: slot.image != nil, reduce: reduce).macAnim(.snappy, value: isPendingDownload, reduce: reduce)
        .animation(MacClipMotion.hover(isParentHovered, reduce: reduce), value: isParentHovered)
    }
}

// MARK: - Channel Icon Button & Detail Card

private struct MacChannelIconButton: View {
    let symbol: String, label: String, enabled: Bool, connected: Bool, isSelected: Bool
    let indicatorNamespace: Namespace.ID, helpText: String, action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var iconColor: Color { enabled ? (connected ? .green : .green.opacity(0.75)) : .secondary.opacity(0.42) }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack(alignment: .bottomTrailing) {
                    if enabled && connected {
                        Circle().fill(Color.green.opacity(isHovered || isSelected ? 0.14 : 0.08)).frame(width: 24, height: 22).transition(.opacity)
                    }
                    Image(systemName: symbol).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(iconColor)
                        .macSymbolReplace(reduce).frame(width: 24, height: 20)
                    if enabled {
                        MacLiveStatusDot(color: connected ? .green : .orange, isPulsing: !connected, size: 4.5)
                            .offset(x: 2, y: 1).transition(MacClipTransition.pop(reduce))
                    }
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isSelected ? iconColor.opacity(0.14) : Color.primary.opacity(isHovered ? 0.08 : 0)))
                ZStack {
                    Capsule().fill(.clear).frame(width: 14, height: 2)
                    if isSelected {
                        Capsule().fill(iconColor).frame(width: 14, height: 2)
                            .macMatchedGeometry(id: "macSelectedChannelBar", in: indicatorNamespace, enabled: !reduce)
                            .transition(reduce ? .opacity : .opacity.combined(with: .scale(scale: 0.45)))
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.macTactile(scale: 0.90, hover: 0))
        .animation(MacClipMotion.hover(isHovered, reduce: reduce), value: isHovered)
        .macAnim(.smooth, value: enabled, reduce: reduce).macAnim(.smooth, value: connected, reduce: reduce).macAnim(.fluid, value: isSelected, reduce: reduce)
        .onHover { isHovered = $0 }.help(helpText)
        .accessibilityLabel("\(label)，\(enabled ? (connected ? "已开启并连接" : "已开启等待连接") : "已关闭")").accessibilityHint("点击查看通道详情")
    }
}

private struct MacChannelDetailCard: View {
    let channel: SyncChannelKind, viewModel: MacAppViewModel, onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var title: String { switch channel { case .lan: "局域网直连"; case .relay: "加密云中继"; case .cloudKit: "iCloud 同步" } }

    var body: some View {
        let en = viewModel.isChannelEnabled(channel), conn = viewModel.isChannelConnected(channel)
        let badge = viewModel.channelStatus(for: channel), relayHost = viewModel.relayHostDisplay()
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: viewModel.channelSymbol(for: channel)).font(.caption.weight(.semibold))
                    .foregroundStyle(en ? (conn ? .green : .green.opacity(0.8)) : .secondary).macSymbolReplace(reduce)
                Text(title).font(.caption.weight(.semibold))
                HStack(spacing: 3) {
                    if en { MacLiveStatusDot(color: badge.color, isPulsing: !conn, size: 4.5) }
                    Text(badge.text).font(.caption2.weight(.medium)).foregroundStyle(badge.color).contentTransition(.interpolate)
                }
                .padding(.horizontal, 6).padding(.vertical, 1.5).background(badge.color.opacity(0.13), in: Capsule())
                Spacer(minLength: 4)
                Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).frame(width: 18, height: 18) }
                    .buttonStyle(.macTactile(scale: 0.86, hover: 0.12, radius: 5)).help("收起详情")
            }
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 4) {
                detailRow("开关状态", en ? "已开启" : "已关闭")
                switch channel {
                case .lan:
                    detailRow("连接策略", viewModel.lanPreferPeerToPeer ? "P2P 优先（不尝试 Wi-Fi）" : "Wi-Fi / P2P 自动")
                    detailRow("连接链路", en ? (conn ? viewModel.runtimeStatus.lanDetails.detailLabel : (viewModel.lanPreferPeerToPeer ? "等待近距离 AWDL 设备" : "等待同房间设备（Wi-Fi / P2P）")) : "未启用")
                    if en && conn {
                        numericRow("已连设备", viewModel.runtimeStatus.lanDetails.readyPeerCount, "台").transition(MacClipTransition.disclosure(reduce))
                        if !viewModel.runtimeStatus.lanDetails.interfaceNames.isEmpty {
                            detailRow("底层接口", viewModel.runtimeStatus.lanDetails.interfaceNames.joined(separator: ", ")).transition(MacClipTransition.disclosure(reduce))
                        }
                    }
                    detailRow("传输加密", "TLS 1.2 PSK · AES-256-GCM")
                case .relay:
                    detailRow("连接状态", badge.text)
                    row("中继地址", align: .center) {
                        let copied = viewModel.copiedTarget == .relayHost
                        Button { viewModel.copyRelayHostToPasteboard(relayHost) } label: {
                            HStack(spacing: 4) {
                                Text(copied ? "已复制" : relayHost).font(.caption2.weight(.medium)).foregroundStyle(copied ? .green : .primary).lineLimit(1).contentTransition(.interpolate)
                                if relayHost != "未配置" {
                                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 9, weight: .semibold)).foregroundStyle(copied ? .green : .secondary).macSymbolReplace(reduce)
                                }
                            }
                        }
                        .buttonStyle(.macTactile(scale: 0.95, hover: 0.08, tint: copied ? .green : .primary, radius: 4.5, hPad: 4, vPad: 1.5))
                        .disabled(relayHost == "未配置").help("点击复制中继地址").macAnim(.snappy, value: copied, reduce: reduce)
                    }
                    detailRow("传输加密", "WSS / HTTPS · AES-256-GCM")
                case .cloudKit:
                    detailRow("账户状态", viewModel.iCloudDiagnostics.accountStatus)
                    numericRow("KVS 缓存", viewModel.iCloudDiagnostics.kvsKeyCount, "条")
                    detailRow("自动清理", viewModel.iCloudCleanupPolicy.summaryText)
                    detailRow("最近清理", viewModel.iCloudDiagnostics.lastCleanupResult)
                    detailRow("最近上传", viewModel.iCloudDiagnostics.lastUploadResult)
                    detailRow("最近拉取", viewModel.iCloudDiagnostics.lastPullResult)
                }
            }
            .id(channel).transition(MacClipTransition.pop(reduce))
        }
        .padding(9).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(badge.color.opacity(en ? 0.18 : 0.08), lineWidth: 0.75))
        .clipped()
        .macAnim(.fluid, value: channel, reduce: reduce).macAnim(.smooth, value: en, reduce: reduce).macAnim(.smooth, value: conn, reduce: reduce)
        .macAnim(.smooth, value: viewModel.runtimeStatus, reduce: reduce).macAnim(.smooth, value: viewModel.iCloudDiagnostics, reduce: reduce)
    }

    private func row<Content: View>(_ label: String, align: VerticalAlignment = .firstTextBaseline, @ViewBuilder trailing: () -> Content) -> some View {
        HStack(alignment: align, spacing: 8) { Text(label).font(.caption2).foregroundStyle(.secondary); Spacer(minLength: 6); trailing() }
    }
    private func detailRow(_ label: String, _ value: String) -> some View {
        row(label) { Text(value).font(.caption2.weight(.medium)).foregroundStyle(.primary).multilineTextAlignment(.trailing).lineLimit(2).contentTransition(.interpolate) }
    }
    private func numericRow(_ label: String, _ count: Int, _ unit: String) -> some View {
        row(label) {
            HStack(spacing: 2) { Text("\(count)").monospacedDigit().contentTransition(.numericText()); Text(unit) }
                .font(.caption2.weight(.medium)).foregroundStyle(.primary)
        }
    }
}

// MARK: - Settings Cards & View

private struct ChannelSettingCard<ExtraContent: View>: View {
    let icon: String, title: String, subtitle: String, statusLabel: String, statusColor: Color
    @Binding var isOn: Bool
    let isExpanded: Binding<Bool>?, hasInlineExtraContent: Bool
    @ViewBuilder let extraContent: () -> ExtraContent
    @State private var isHeaderHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    init(icon: String, title: String, subtitle: String, statusLabel: String, statusColor: Color,
         isOn: Binding<Bool>, isExpanded: Binding<Bool>? = nil, hasInlineExtraContent: Bool = true,
         @ViewBuilder extraContent: @escaping () -> ExtraContent = { EmptyView() }) {
        self.icon = icon; self.title = title; self.subtitle = subtitle
        self.statusLabel = statusLabel; self.statusColor = statusColor; self._isOn = isOn
        self.isExpanded = isExpanded; self.hasInlineExtraContent = hasInlineExtraContent; self.extraContent = extraContent
    }

    private var canExpand: Bool { isExpanded != nil && isOn }
    private var showsExtra: Bool { isExpanded.map { isOn && $0.wrappedValue } ?? hasInlineExtraContent }
    private func toggleExpansion() {
        guard let isExpanded, isOn else { return }
        withAnimation(MacClipMotion.fluid.resolved(reduce)) { isExpanded.wrappedValue.toggle() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: icon).font(.callout).foregroundStyle(isOn ? statusColor : .secondary).macSymbolReplace(reduce).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title).font(.callout.weight(.medium))
                            Text(statusLabel).font(.caption2.weight(.medium)).foregroundStyle(statusColor).contentTransition(.interpolate)
                                .padding(.horizontal, 5.5).padding(.vertical, 1).background(statusColor.opacity(0.14), in: Capsule())
                        }
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true).contentTransition(.interpolate)
                    }
                    Spacer(minLength: 4)
                    if let isExpanded, isOn {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .foregroundStyle(isHeaderHovered ? .primary : .secondary).rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                            .frame(width: 14, height: 14).transition(MacClipTransition.pop(reduce))
                    }
                }
                .padding(.vertical, 2).padding(.horizontal, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(canExpand && isHeaderHovered ? 0.06 : 0)))
                .contentShape(Rectangle()).onHover { isHeaderHovered = $0 }.onTapGesture { toggleExpansion() }
                .help(canExpand ? "点击展开或收起配置" : "")
                .accessibilityElement(children: .combine).accessibilityAddTraits(canExpand ? .isButton : [])
                .accessibilityValue(canExpand ? (showsExtra ? "已展开" : "已收起") : "").accessibilityAction { toggleExpansion() }
                Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if showsExtra {
                VStack(alignment: .leading, spacing: 8) {
                    if isExpanded != nil { Divider().opacity(0.5) }
                    extraContent()
                }
                .transition(MacClipTransition.disclosure(reduce))
            }
        }
        .padding(9)
        .macRoundedSurface(radius: 9, fill: Color.primary.opacity(canExpand && isHeaderHovered ? 0.068 : 0.048),
                           stroke: canExpand && isHeaderHovered ? Color.primary.opacity(0.13) : (isOn ? statusColor.opacity(0.14) : Color.primary.opacity(0.06)))
        .clipped()
        .animation(MacClipMotion.hover(isHeaderHovered, reduce: reduce), value: isHeaderHovered)
        .macAnim(.fluid, value: showsExtra, reduce: reduce).macAnim(.smooth, value: isOn, reduce: reduce)
        .macAnim(.smooth, value: statusLabel, reduce: reduce).macAnim(.smooth, value: statusColor, reduce: reduce)
    }
}

private struct MacPairingCodeView: View {
    let viewModel: MacAppViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var loading = true

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("连接 iPhone 或 iPad").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.controlSize(.small)
            }
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 200, height: 200)
                    .padding(18).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .privacySensitive()
                    .accessibilityLabel("设备配对二维码")
                Text("在手机打开「剪存 → 设置 → 快捷接力 → 连接 Mac」扫码。")
                    .font(.callout)
                Label("配对码包含同步密钥，请只让自己的设备扫描。", systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary)
            } else if loading {
                ProgressView().frame(height: 200)
            } else {
                Text("无法生成配对码，请检查同步设置或使用口令配对。")
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: 256).padding(16)
        .task(id: viewModel.roomFingerprint) {
            loading = true
            image = nil
            let generated = await viewModel.makePairingCode()
            guard !Task.isCancelled else { return }
            image = generated
            loading = false
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            dismiss()
        }
    }
}

private struct MacSyncSettingsView: View {
    @Bindable var viewModel: MacAppViewModel
    @State private var showingPairingCode = false
    @State private var showDebugSection = false
    @State private var expandedChannels: Set<SyncChannelKind> = []
    @Environment(\.accessibilityReduceMotion) private var reduce

    private func channelBinding(_ ch: SyncChannelKind) -> Binding<Bool> {
        Binding(get: { viewModel.isChannelEnabled(ch) }, set: { viewModel.setChannelEnabled(ch, $0) })
    }
    private func expansionBinding(for ch: SyncChannelKind) -> Binding<Bool> {
        Binding(get: { expandedChannels.contains(ch) }, set: { on in
            withAnimation(MacClipMotion.fluid.resolved(reduce)) { if on { expandedChannels.insert(ch) } else { expandedChannels.remove(ch) } }
        })
    }
    private func presetOptions(_ presets: [Int], current: Int) -> [Int] { presets.contains(current) ? presets : (presets + [current]).sorted() }
    private var relaySubtitle: String {
        viewModel.relayEnabled ? (viewModel.isRelayURLValid ? "中继：\(viewModel.relayHostDisplay(draft: true))" : "地址无效，请点击展开修改") : "跨网络端到端加密实时同步"
    }
    private var launchAtLoginStatus: (String, Color) {
        viewModel.launchAtLoginRequiresApproval ? ("需系统允许", .orange) : (viewModel.launchAtLoginEnabled ? ("已开启", .green) : ("已关闭", .secondary))
    }

    var body: some View {
        let lanStatus = viewModel.channelStatus(for: .lan), relayStatus = viewModel.channelStatus(for: .relay, useDraftRelayURL: true), cloudStatus = viewModel.channelStatus(for: .cloudKit)
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                if let fb = viewModel.inlineSettingsFeedback {
                    HStack(spacing: 6) {
                        Image(systemName: fb.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(fb.tone.tint).macSymbolReplace(reduce)
                        Text(fb.message).font(.caption2.weight(.medium)).foregroundStyle(fb.tone == .warning ? .orange : .primary).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5.5)
                    .macRoundedSurface(radius: 7, fill: fb.tone.tint.opacity(0.12), stroke: fb.tone.tint.opacity(0.24))
                    .id(fb.id).transition(MacClipTransition.banner(reduce))
                }
                HStack { Text("同步连接方式").font(.caption.weight(.semibold)); Spacer(); Text("开启后点击展开配置").font(.caption2).foregroundStyle(.secondary) }

                ChannelSettingCard(
                    icon: viewModel.channelSymbol(for: .lan), title: "局域网",
                    subtitle: viewModel.runtimeStatus.lanConnected
                        ? "\(viewModel.runtimeStatus.lanDetails.detailLabel)（\(viewModel.runtimeStatus.lanDetails.readyPeerCount) 台设备）"
                        : (viewModel.lanPreferPeerToPeer ? "仅 AWDL 近距离 P2P 直连，不尝试 Wi-Fi" : "同 Wi-Fi 或近距离 AWDL P2P 极速直连"),
                    statusLabel: lanStatus.text, statusColor: lanStatus.color, isOn: channelBinding(.lan), isExpanded: expansionBinding(for: .lan)
                ) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("P2P 优先（不尝试 Wi-Fi）").font(.caption.weight(.medium))
                            Text("开启后仅使用近距离 AWDL 点对点直连，跳过公司/路由器 Wi-Fi").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Toggle("P2P 优先", isOn: Binding(get: { viewModel.lanPreferPeerToPeer }, set: { viewModel.setLANPreferPeerToPeer($0) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    }
                }

                ChannelSettingCard(
                    icon: "bolt.horizontal.circle", title: "云中继", subtitle: relaySubtitle,
                    statusLabel: relayStatus.text, statusColor: relayStatus.color, isOn: channelBinding(.relay), isExpanded: expansionBinding(for: .relay)
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField(AppGroupConfig.relayURLPlaceholder, text: $viewModel.relayURL).macInputField().onSubmit { viewModel.applySyncSettings() }
                            Button("应用") { viewModel.applySyncSettings() }.buttonStyle(.macAction()).disabled(!viewModel.hasUnsavedRelayURL)
                            if AppGroupConfig.hasDefaultRelayURL && !viewModel.isDefaultRelayURL {
                                Button("默认") { viewModel.resetDefaultRelayURL() }.font(.caption).foregroundStyle(.secondary)
                                    .buttonStyle(.macTactile(radius: 5, hPad: 5, vPad: 2.5)).help("恢复默认中继地址").transition(MacClipTransition.pop(reduce))
                            }
                        }
                        .macAnim(.snappy, value: viewModel.isDefaultRelayURL, reduce: reduce)
                        Text(viewModel.isRelayURLValid
                            ? "所有文字、图片与视频均在本机完成 AES-256-GCM 端到端加密后再转发；此地址会自动通过 iCloud 同步至你的其他 Apple 设备。"
                            : "请输入有效的 wss:// 或 https:// 地址（明文仅限本机回环）。")
                            .font(.caption2).foregroundStyle(viewModel.isRelayURLValid ? Color.secondary : Color.orange)
                            .macAnim(.smooth, value: viewModel.isRelayURLValid, reduce: reduce)
                    }
                }

                ChannelSettingCard(
                    icon: "icloud", title: "iCloud",
                    subtitle: viewModel.cloudKitEnabled ? "自动清理：\(viewModel.iCloudCleanupPolicy.summaryText)" : "通过 Apple 账户私人云端同步",
                    statusLabel: cloudStatus.text, statusColor: cloudStatus.color, isOn: channelBinding(.cloudKit), isExpanded: expansionBinding(for: .cloudKit)
                ) { iCloudCleanupControls }

                if !viewModel.hasAnySyncChannelEnabled {
                    Label("所有连接方式已关闭，当前仅在本地保存剪贴板历史。", systemImage: "internaldrive")
                        .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 4).transition(MacClipTransition.disclosure(reduce))
                }
                Divider().opacity(0.6)
                Text("通用设置").font(.caption.weight(.semibold))

                ChannelSettingCard(
                    icon: "arrow.up.doc", title: "复制自动同步",
                    subtitle: viewModel.isMonitoring ? "复制文字、截图或视频后自动捕获并推送至其他设备" : "已关闭剪贴板轮询，本机复制不会自动上传，可在顶部手动推送",
                    statusLabel: viewModel.isMonitoring ? "已开启" : "已关闭", statusColor: viewModel.isMonitoring ? .green : .secondary,
                    isOn: Binding(get: { viewModel.isMonitoring }, set: { viewModel.setAutoSyncLocalCopies($0) }), hasInlineExtraContent: false
                )
                if viewModel.isMonitoring && viewModel.automaticReadDenied {
                    Label("系统已阻止自动读取。请在系统设置中允许剪存访问剪贴板，再重新复制。", systemImage: "hand.raised")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                ChannelSettingCard(
                    icon: "doc.on.clipboard", title: "自动写入本机剪贴板",
                    subtitle: viewModel.autoWriteRemoteToPasteboard ? "收到其他设备新内容后自动写入，可直接 Cmd+V" : "仅保存到历史列表，不自动覆盖当前剪贴板",
                    statusLabel: viewModel.autoWriteRemoteToPasteboard ? "已开启" : "仅存历史", statusColor: viewModel.autoWriteRemoteToPasteboard ? .green : .secondary,
                    isOn: Binding(get: { viewModel.autoWriteRemoteToPasteboard }, set: { viewModel.setAutoWriteRemoteToPasteboard($0) }), hasInlineExtraContent: false
                )
                ChannelSettingCard(
                    icon: "power", title: "开机自动启动", subtitle: "登录 macOS 后自动在菜单栏后台常驻",
                    statusLabel: launchAtLoginStatus.0, statusColor: launchAtLoginStatus.1,
                    isOn: Binding(get: { viewModel.launchAtLoginEnabled }, set: { viewModel.setLaunchAtLogin($0) }),
                    hasInlineExtraContent: viewModel.launchAtLoginRequiresApproval
                ) {
                    if viewModel.launchAtLoginRequiresApproval {
                        HStack {
                            Text("需要在系统「登录项与扩展」中允许剪存。").font(.caption2).foregroundStyle(.orange); Spacer()
                            Button("打开系统设置") { viewModel.openLoginItemsSettings() }.buttonStyle(.macAction(compact: true))
                        }
                        .transition(MacClipTransition.disclosure(reduce))
                    }
                }
                Divider().opacity(0.6); pairingSection
                Divider().opacity(0.6); debugSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .macAnim(.fluid, value: viewModel.hasAnySyncChannelEnabled, reduce: reduce)
            .macAnim(.snappy, value: viewModel.inlineSettingsFeedback?.id, reduce: reduce)
        }
        .scrollIndicators(.hidden, axes: .horizontal).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: .infinity).frame(height: 396)
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus(); viewModel.reconcileICloudSettingsFromCloud()
            if viewModel.relayEnabled && !viewModel.isRelayURLValid { withAnimation(MacClipMotion.fluid.resolved(reduce)) { _ = expandedChannels.insert(.relay) } }
        }
        .onChange(of: [viewModel.lanEnabled, viewModel.relayEnabled, viewModel.cloudKitEnabled]) { _, _ in
            withAnimation(MacClipMotion.fluid.resolved(reduce)) {
                if !viewModel.lanEnabled { expandedChannels.remove(.lan) }
                if !viewModel.cloudKitEnabled { expandedChannels.remove(.cloudKit) }
                if !viewModel.relayEnabled { expandedChannels.remove(.relay) } else if !viewModel.isRelayURLValid { expandedChannels.insert(.relay) }
            }
        }
    }

    private var iCloudCleanupControls: some View {
        let byCount = viewModel.iCloudCleanupPolicy.mode == .byCount
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("自动清理").font(.caption2).foregroundStyle(.secondary); Spacer(minLength: 4)
                Picker("自动清理", selection: Binding(get: { viewModel.iCloudCleanupPolicy.mode }, set: { m in
                    var p = viewModel.iCloudCleanupPolicy; p.mode = m; viewModel.updateICloudCleanupPolicy(p)
                })) { ForEach(ICloudCleanupMode.allCases, id: \.self) { Text($0.displayName).tag($0) } }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(maxWidth: 185)
            }
            if viewModel.iCloudCleanupPolicy.isEnabled {
                HStack(spacing: 8) {
                    Text(byCount ? "保留最新" : "保留最近").font(.caption2).foregroundStyle(.secondary)
                    Picker(byCount ? "保留条数" : "保留天数", selection: Binding(
                        get: { byCount ? viewModel.iCloudCleanupPolicy.maxCount : viewModel.iCloudCleanupPolicy.maxDays },
                        set: { v in var p = viewModel.iCloudCleanupPolicy; if byCount { p.maxCount = v } else { p.maxDays = v }; viewModel.updateICloudCleanupPolicy(p) }
                    )) {
                        let opts = byCount ? presetOptions(ICloudCleanupPolicy.presetCounts, current: viewModel.iCloudCleanupPolicy.maxCount)
                            : presetOptions(ICloudCleanupPolicy.presetDays, current: viewModel.iCloudCleanupPolicy.maxDays)
                        ForEach(opts, id: \.self) { Text("\($0) \(byCount ? "条" : "天")").tag($0) }
                    }
                    .labelsHidden().controlSize(.small).frame(width: 92)
                    Spacer(minLength: 4)
                    Button { viewModel.runICloudCleanupNow() } label: { MacSpinnerLabel(isBusy: viewModel.isCleaningICloud, busyText: "清理中", idleText: "立即清理") }
                        .buttonStyle(.macAction(compact: true)).disabled(viewModel.isCleaningICloud)
                        .macAnim(.snappy, value: viewModel.isCleaningICloud, reduce: reduce)
                }
                .transition(MacClipTransition.disclosure(reduce))
            }
            Text("自动清理仅移除云端旧同步记录以节省个人 iCloud 空间，不会删除本机历史；此配置会自动通过 iCloud 同步至你的其他 Apple 设备。")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .macAnim(.fluid, value: viewModel.iCloudCleanupPolicy.mode, reduce: reduce)
    }

    private var pairingSection: some View {
        let fpCopied = viewModel.copiedTarget == .roomFingerprint, keyCopied = viewModel.copiedTarget == .syncKey
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("多设备配对（房间指纹：\(viewModel.roomFingerprint)）").font(.caption.weight(.semibold)).contentTransition(.interpolate)
                Spacer()
                Button { viewModel.copyRoomFingerprintToPasteboard() } label: {
                    MacCopyLabel(isCopied: fpCopied, idleIcon: "doc.on.doc", idleText: "复制指纹", copiedText: "已复制", idleTint: .accentColor, font: .caption2.weight(.medium))
                }
                .buttonStyle(.macTactile(tint: fpCopied ? .green : .accentColor, radius: 5, hPad: 5, vPad: 2)).macAnim(.snappy, value: fpCopied, reduce: reduce)
            }
            HStack(spacing: 8) {
                Button { showingPairingCode = true } label: {
                    Label("显示配对码", systemImage: "qrcode")
                }
                .buttonStyle(.macAction())
                .popover(isPresented: $showingPairingCode) {
                    MacPairingCodeView(viewModel: viewModel)
                }
                Text("在手机的「快捷接力」中扫码连接。")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                SecureField("输入自定义同步口令", text: $viewModel.passphraseInput).macInputField().onSubmit { viewModel.applyPassphrase() }
                Button { viewModel.applyPassphrase() } label: { MacSpinnerLabel(isBusy: viewModel.isApplyingPassphrase, busyText: "派生中", idleText: "应用口令") }
                    .buttonStyle(.macAction())
                    .disabled(viewModel.isApplyingPassphrase || viewModel.passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .macAnim(.snappy, value: viewModel.isApplyingPassphrase, reduce: reduce)
            }
            HStack(spacing: 7) {
                Button { viewModel.copySyncKeyToPasteboard() } label: {
                    MacCopyLabel(isCopied: keyCopied, idleIcon: "key", idleText: "复制同步密钥", copiedText: "已复制密钥", iconSize: 10.5)
                }
                .buttonStyle(.macAction()).macAnim(.snappy, value: keyCopied, reduce: reduce)
                Button("粘贴导入密钥") { viewModel.importSyncKeyFromPasteboard() }.buttonStyle(.macAction())
                Spacer()
                Button("完成") {
                    viewModel.commitPendingRelayURLIfNeeded()
                    withAnimation(MacClipMotion.fluid.resolved(reduce)) { viewModel.showingSettings = false }
                }
                .buttonStyle(.macAction(prominent: true))
            }
            .padding(.top, 2)
        }
    }

    private var debugSection: some View {
        let isDebugCopied = viewModel.copiedTarget == .debugInfo
        return VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(MacClipMotion.fluid.resolved(reduce)) { showDebugSection.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showDebugSection ? 90 : 0)).frame(width: 12, height: 12)
                    Text("Debug 调试信息").font(.caption.weight(.medium)).foregroundStyle(showDebugSection ? .primary : .secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.macTactile(scale: 0.985, hover: 0.065, hPad: 6, vPad: 4))
            .macAnim(.fluid, value: showDebugSection, reduce: reduce)

            if showDebugSection {
                VStack(alignment: .leading, spacing: 4) {
                    Text("通道状态：局域网 \(viewModel.runtimeStatus.lanConnected ? "✓ (\(viewModel.runtimeStatus.lanDetails.shortLabel))" : "✗") · 云中继 \(viewModel.runtimeStatus.relayConnected ? "✓" : "✗") · iCloud \(viewModel.runtimeStatus.cloudKitAvailable ? "✓" : "✗")").contentTransition(.interpolate)
                    if viewModel.runtimeStatus.lanConnected {
                        let ifaces = viewModel.runtimeStatus.lanDetails.interfaceNames.isEmpty ? "" : " · \(viewModel.runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))"
                        Text("局域网链路：\(viewModel.runtimeStatus.lanDetails.detailLabel)（\(viewModel.runtimeStatus.lanDetails.readyPeerCount) 台\(ifaces)）").transition(MacClipTransition.disclosure(reduce))
                    }
                    HStack(spacing: 4) {
                        Text("iCloud 账户：\(viewModel.iCloudDiagnostics.accountStatus) · 缓存")
                        Text("\(viewModel.iCloudDiagnostics.kvsKeyCount)").monospacedDigit().contentTransition(.numericText())
                        Text("条")
                    }
                    Text("自动清理：\(viewModel.iCloudCleanupPolicy.summaryText) · \(viewModel.iCloudDiagnostics.lastCleanupResult)").lineLimit(2).contentTransition(.interpolate)
                    Text("最近上传：\(viewModel.iCloudDiagnostics.lastUploadResult)").lineLimit(2).contentTransition(.interpolate)
                    Text("最近拉取：\(viewModel.iCloudDiagnostics.lastPullResult)").lineLimit(2).contentTransition(.interpolate)
                    Button { viewModel.copyDebugDiagnostics() } label: {
                        MacCopyLabel(isCopied: isDebugCopied, idleIcon: "doc.on.doc", idleText: "复制调试信息", copiedText: "已复制调试信息")
                    }
                    .buttonStyle(.macAction(compact: true)).padding(.top, 3).macAnim(.snappy, value: isDebugCopied, reduce: reduce)
                }
                .font(.caption2).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .macRoundedSurface(radius: 7.5, fill: Color.primary.opacity(0.038), stroke: Color.primary.opacity(0.06))
                .transition(MacClipTransition.disclosure(reduce))
                .macAnim(.smooth, value: viewModel.runtimeStatus, reduce: reduce).macAnim(.smooth, value: viewModel.iCloudDiagnostics, reduce: reduce)
            }
        }
        .clipped()
    }
}
