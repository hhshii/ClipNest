import Accessibility
import AVFoundation
import ClipNestCore
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

struct ClipCopyFeedback: Equatable {
    let itemID: UUID
    let title: String
    let subtitle: String?
}

/// Isolated per-item thumbnail state so decoding one image ONLY invalidates
/// the single tile observing its own slot — never sibling tiles or `ContentView.body`.
@MainActor
@Observable
final class ThumbnailSlot {
    var image: UIImage?

    init(image: UIImage? = nil) {
        self.image = image
    }
}

@MainActor
@Observable
final class IOSClipViewModel {
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxImageBytes = 25 * 1024 * 1024
    /// Markers password managers put on secrets and throwaway content (see nspasteboard.org).
    private static let confidentialPasteboardTypes = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
    ]
    private static let maxBackfillAutoWriteAge: TimeInterval = 120
    private static let pullBatchLimit = 8

    var items: [ClipItem] = [] {
        didSet { rebuildDerivedCollections() }
    }
    var searchText = "" {
        didSet { rebuildDerivedCollections() }
    }
    var selectedCategory: ClipFilterCategory = .all {
        didSet { rebuildDerivedCollections() }
    }
    var selectedDeviceFilter: IOSDeviceFilter = .all {
        didSet { rebuildDerivedCollections() }
    }
    var knownDevices: [ClipDeviceSummary] = []
    /// `false` until the first successful store read, so launch never flashes the "no clips yet" state.
    private(set) var hasLoadedOnce = false
    var currentLocalPasteboardHash: String?
    var toast: ToastBanner?
    var syncPreferences: IOSSyncPreferences
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var iCloudDiagnostics = ICloudDiagnostics()
    var keyMismatchWarning = false
    var previewTarget: MediaPreviewTarget?
    var bigBangItem: ClipItem?
    var isUploadingMedia = false
    var isPulling = false
    var copyFeedback: ClipCopyFeedback?

    // Precomputed O(1) derived collections so ContentView.body never sorts/filters/groups or maps IDs on every render.
    private(set) var cachedFilteredItems: [ClipItem] = []
    private(set) var cachedVisibleHomeItems: [ClipItem] = []
    private(set) var visibleHomeItemIDs: [UUID] = []
    private(set) var cachedHomeSections: [ClipTimeSection] = []
    private(set) var cachedCategoryCounts: [ClipFilterCategory: Int] = [:]
    private(set) var cachedHiddenArchiveCount: Int = 0
    private(set) var cachedLocalItemCount: Int = 0

    var localDeviceID: String { deviceID }
    var localDeviceName: String { deviceName }
    var remoteDevices: [ClipDeviceSummary] {
        knownDevices.filter { $0.deviceID != deviceID }
    }
    var totalDeviceItemCount: Int {
        knownDevices.isEmpty ? items.count : knownDevices.reduce(0) { $0 + $1.itemCount }
    }
    var localDeviceItemCount: Int {
        knownDevices.first(where: { $0.deviceID == deviceID })?.itemCount ?? cachedLocalItemCount
    }
    func isLocalOrigin(_ item: ClipItem) -> Bool {
        item.originDeviceID == deviceID
    }

    var recentlyCopiedItemID: UUID? {
        copyFeedback?.itemID
    }

    // Sensory feedback counters (consumed by SwiftUI .sensoryFeedback)
    var successFeedbackCount = 0
    var selectionFeedbackCount = 0
    var warningFeedbackCount = 0

    @ObservationIgnored private let deviceID: String
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let store = SQLiteClipStore()
    @ObservationIgnored private let mediaStore = MediaFileStore()
    @ObservationIgnored private let crypto: E2EECrypto
    @ObservationIgnored private let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var thumbnailSlots: [UUID: ThumbnailSlot] = [:]
    @ObservationIgnored private var thumbnailSlotKeys: [UUID: String] = [:]
    @ObservationIgnored private var inFlightThumbnailKeys: Set<String> = []

    @ObservationIgnored private var coordinator: SyncCoordinator
    @ObservationIgnored private var cloudKitTransport: CloudKitTransport?
    @ObservationIgnored nonisolated(unsafe) private var toastTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var copiedResetTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var statusPollTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var intentObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var iCloudPolicyObserver: NSObjectProtocol?
    @ObservationIgnored private var lastHandledPasteboardChangeCount: Int
    @ObservationIgnored private var lastLocalUserCopyAt: Date?
    @ObservationIgnored private var isCapturingPasteboard = false
    @ObservationIgnored private var isBroadcastingExtensionItems = false
    @ObservationIgnored private var isUnifiedPullInProgress = false
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var hasStartedOnce = false
    @ObservationIgnored private var didEnterBackground = false

    private func animate(_ animation: Animation, _ updates: () -> Void) {
        withAnimation(ClipMotion.adaptive(animation, reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
            updates()
        }
    }

    private func setKeyMismatchWarning(_ active: Bool) {
        guard keyMismatchWarning != active else { return }
        animate(ClipMotion.fluid) {
            keyMismatchWarning = active
        }
    }

    private func setPulling(_ active: Bool) {
        guard isPulling != active else { return }
        animate(ClipMotion.tactile) {
            isPulling = active
        }
    }

    private func setUploadingMedia(_ active: Bool) {
        guard isUploadingMedia != active else { return }
        animate(ClipMotion.tactile) {
            isUploadingMedia = active
        }
    }

    private enum PendingLocalPasteboard {
        case text(String, Int)
        case image(Data, Data?, Int)
    }

    var filteredItems: [ClipItem] {
        cachedFilteredItems
    }

    private func rebuildDerivedCollections() {
        var counts: [ClipFilterCategory: Int] = [
            .all: 0,
            .pinned: 0,
            .text: 0,
            .link: 0,
            .media: 0,
        ]
        var localCount = 0
        var filtered: [ClipItem] = []
        filtered.reserveCapacity(items.count)

        for item in items {
            if item.originDeviceID == deviceID {
                localCount += 1
            }
            guard selectedDeviceFilter.matches(item, localDeviceID: deviceID) else {
                continue
            }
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
            if selectedCategory.matches(item) {
                filtered.append(item)
            }
        }

        filtered.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.updatedAt > rhs.updatedAt
        }

        let visible = Array(filtered.prefix(100))
        let hiddenCount = max(0, filtered.count - 100)
        let sections = ClipTimeSection.group(visible)
        let visibleIDs = visible.map(\.id)

        if cachedLocalItemCount != localCount { cachedLocalItemCount = localCount }
        if cachedCategoryCounts != counts { cachedCategoryCounts = counts }
        if cachedFilteredItems != filtered { cachedFilteredItems = filtered }
        if cachedVisibleHomeItems != visible { cachedVisibleHomeItems = visible }
        if visibleHomeItemIDs != visibleIDs { visibleHomeItemIDs = visibleIDs }
        if cachedHiddenArchiveCount != hiddenCount { cachedHiddenArchiveCount = hiddenCount }
        if cachedHomeSections != sections { cachedHomeSections = sections }

        // Keep per-item thumbnail slots bounded to active items.
        if thumbnailSlots.count > 160 {
            let liveIDs = Set(items.map(\.id))
            thumbnailSlots = thumbnailSlots.filter { liveIDs.contains($0.key) }
            thumbnailSlotKeys = thumbnailSlotKeys.filter { liveIDs.contains($0.key) }
        }
    }

    var nextExpiration: Date? {
        let itemExpiration = items.lazy.compactMap(\.expiresAt).min()
        guard let previewExpiration = previewTarget?.item.expiresAt else { return itemExpiration }
        return itemExpiration.map { min($0, previewExpiration) } ?? previewExpiration
    }

    func discardExpiredContent() {
        let now = Date()
        if let expiration = nextExpiration, expiration <= now {
            let remaining = items.filter { $0.canUseContent(at: now) }
            if remaining.count != items.count {
                animate(ClipMotion.reorder) {
                    items = remaining
                }
            }
        }
        if let previewTarget, !previewTarget.item.canUseContent(at: now) {
            animate(ClipMotion.gentle) {
                self.previewTarget = nil
            }
        }
    }

    var isAnySyncChannelConnected: Bool {
        runtimeStatus.lanConnected || runtimeStatus.relayConnected || runtimeStatus.cloudKitAvailable
    }

    var liveStatusTitle: String {
        var active: [String] = []
        if runtimeStatus.lanConnected {
            active.append(runtimeStatus.lanDetails.usesPeerToPeer ? "P2P 直连" : "局域网")
        }
        if runtimeStatus.relayConnected { active.append("云中继") }
        if runtimeStatus.cloudKitAvailable { active.append("iCloud") }
        if !active.isEmpty {
            return active.joined(separator: " · ")
        }
        if !syncPreferences.lanEnabled && !syncPreferences.relayEnabled && !syncPreferences.cloudKitEnabled {
            return "仅本地"
        }
        return "连接中"
    }

    func setChannelEnabled(_ channel: SyncChannelKind, _ enabled: Bool) {
        var updated = syncPreferences
        switch channel {
        case .lan:
            guard updated.lanEnabled != enabled else { return }
            updated.lanEnabled = enabled
        case .relay:
            guard updated.relayEnabled != enabled else { return }
            updated.relayEnabled = enabled
        case .cloudKit:
            guard updated.cloudKitEnabled != enabled else { return }
            updated.cloudKitEnabled = enabled
        }
        applySyncPreferences(updated)
    }

    private func channelDisplayName(_ channel: SyncChannelKind) -> String {
        switch channel {
        case .lan: return "局域网"
        case .relay: return "云中继"
        case .cloudKit: return "iCloud"
        }
    }

    private func formattedChannelNames(for report: SyncDeliveryReport) -> String? {
        var names: [String] = []
        if report.realtimeChannelsUsed.contains(.lan) { names.append("局域网") }
        if report.realtimeChannelsUsed.contains(.relay) { names.append("云中继") }
        if report.archivedToCloudKit { names.append("iCloud") }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    init() {
        _ = ICloudCleanupPolicy.reconcileWithICloudKVS()
        _ = ICloudRelayURLSync.reconcileWithICloudKVS()
        let prefs = IOSSyncPreferences.load()
        self.syncPreferences = prefs

        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = UIDevice.current.name
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))

        self.deviceID = deviceID
        self.deviceName = deviceName
        self.crypto = crypto
        self.roomFingerprint = crypto.roomFingerprint()
        self.lastHandledPasteboardChangeCount = ClipNestIntentHelper.lastHandledPasteboardChangeCount() ?? -1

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
        self.intentObserver = NotificationCenter.default.addObserver(
            forName: .clipNestIntentDidUpdateStore,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reload()
                await self?.refreshRuntimeStatus()
            }
        }
        self.iCloudPolicyObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileICloudSettingsFromCloud()
            }
        }
        IOSAppDelegate.onCloudKitRemoteNotification = { [weak self] in
            guard let self else { return false }
            return await self.handleRemoteNotification()
        }
    }

    deinit {
        if let intentObserver {
            NotificationCenter.default.removeObserver(intentObserver)
        }
        if let iCloudPolicyObserver {
            NotificationCenter.default.removeObserver(iCloudPolicyObserver)
        }
        statusPollTask?.cancel()
        toastTask?.cancel()
        copiedResetTask?.cancel()
    }

    func startIfNeeded() async {
        guard !hasStartedOnce else { return }
        hasStartedOnce = true
        await runForegroundSyncSequence(shouldReconnect: false, startInitialCoordinator: true)
        startStatusPolling()
    }

    func handleRemoteNotification() async -> Bool {
        guard syncPreferences.cloudKitEnabled else { return false }
        if !hasStartedOnce {
            hasStartedOnce = true
            await startCurrentCoordinator(skipInitialCloudPull: true)
        }
        guard let activeCloudKit = cloudKitTransport else { return false }
        let report = try? await activeCloudKit.pullRecentWithReport(limit: Self.pullBatchLimit, userInitiated: false)
        let valid = filterRemoteEnvelopes(report?.envelopes ?? []).valid
        var batchImported = 0
        if !valid.isEmpty {
            batchImported = await coordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill).count
        }
        let received = (report?.cloudKitCount ?? 0) > 0 || (report?.newKVSCount ?? 0) > 0 || batchImported > 0
        await reload()
        await refreshRuntimeStatus()
        if received {
            WidgetCenter.shared.reloadAllTimelines()
        }
        return received
    }

    func handleScenePhaseChange(to newPhase: ScenePhase) {
        if newPhase == .background {
            didEnterBackground = true
            statusPollTask?.cancel()
            statusPollTask = nil
            return
        }
        if newPhase == .inactive {
            statusPollTask?.cancel()
            statusPollTask = nil
            return
        }
        guard newPhase == .active, hasStartedOnce else { return }
        reconcileICloudSettingsFromCloud()
        startStatusPolling()
        discardExpiredContent()
        // Re-evaluates the 今天/昨天 section titles after the app was suspended past midnight.
        rebuildDerivedCollections()
        let returningFromBackground = didEnterBackground
        didEnterBackground = false

        Task {
            // Only tear down & rebuild transports after a real background suspension (NOT when dismissing
            // PhotosPicker / system paste sheet / Control Center, which only transitions through `.inactive`).
            await runForegroundSyncSequence(
                shouldReconnect: returningFromBackground && !isUploadingMedia,
                startInitialCoordinator: false
            )
        }
    }

    /// Snapshots any newly copied local pasteboard content (e.g. iOS Screenshot -> "Copy and Delete")
    /// BEFORE starting or reconnecting transports so Relay hot-cache replays can never overwrite it,
    /// then pushes the captured item over the freshly connected transports.
    private func runForegroundSyncSequence(shouldReconnect: Bool, startInitialCoordinator: Bool) async {
        let pendingLocal: PendingLocalPasteboard?
        if hasUnhandledLocalPasteboardChange() {
            isCapturingPasteboard = true
            pendingLocal = await snapshotLocalPasteboardIfChanged()
            if pendingLocal == nil {
                isCapturingPasteboard = false
            }
        } else {
            pendingLocal = nil
        }
        defer { isCapturingPasteboard = false }

        if startInitialCoordinator {
            // Show local history right away instead of waiting for every transport to come up.
            await reload()
            await startCurrentCoordinator()
        } else if shouldReconnect {
            await reconnectTransports()
        }

        if let pendingLocal {
            await publishPendingLocalPasteboard(pendingLocal)
            isCapturingPasteboard = false
        }

        await broadcastItemsSavedByExtensions()
        await reload()
        await refreshRuntimeStatus()
    }

    /// Delivers clips the keyboard or share extension could only save locally. Items stay queued
    /// until a channel accepts them, so an offline launch retries on the next one.
    private func broadcastItemsSavedByExtensions() async {
        guard !isBroadcastingExtensionItems else { return }
        isBroadcastingExtensionItems = true
        defer { isBroadcastingExtensionItems = false }

        let queue = PendingBroadcastQueue()
        for id in queue.pendingIDs() {
            do {
                let report = try await coordinator.broadcastStoredItem(id: id)
                if let report, report.realtimeChannelsUsed.isEmpty, !report.archivedToCloudKit { continue }
                queue.remove(id)
            } catch {
                continue
            }
        }
    }

    func selectCategory(_ category: ClipFilterCategory) {
        guard selectedCategory != category else { return }
        selectionFeedbackCount += 1
        animate(ClipMotion.fluid) {
            selectedCategory = category
        }
    }

    func selectDeviceFilter(_ filter: IOSDeviceFilter) {
        guard selectedDeviceFilter != filter else { return }
        selectionFeedbackCount += 1
        animate(ClipMotion.fluid) {
            selectedDeviceFilter = filter
        }
    }

    func count(for category: ClipFilterCategory) -> Int {
        cachedCategoryCounts[category] ?? 0
    }

    /// Returns an isolated per-item `ThumbnailSlot` without registering any observation
    /// dependency on `IOSClipViewModel`. Views observing `slot.image` only invalidate when
    /// that specific item's thumbnail finishes decoding.
    func thumbnailSlot(for item: ClipItem) -> ThumbnailSlot {
        let keyString = Self.thumbnailCacheKey(for: item)
        let cached = imageCache.object(forKey: keyString as NSString)

        if let existing = thumbnailSlots[item.id] {
            let previousKey = thumbnailSlotKeys[item.id]
            if previousKey != keyString {
                thumbnailSlotKeys[item.id] = keyString
                if let cached {
                    if existing.image !== cached {
                        Task { @MainActor in
                            existing.image = cached
                        }
                    }
                } else if item.kind == .image || item.kind == .video {
                    prefetchThumbnailIfNeeded(for: item)
                }
            } else if existing.image == nil {
                if let cached {
                    Task { @MainActor in
                        if existing.image == nil {
                            existing.image = cached
                        }
                    }
                } else if item.kind == .image || item.kind == .video {
                    prefetchThumbnailIfNeeded(for: item)
                }
            }
            return existing
        }

        let slot = ThumbnailSlot(image: cached)
        thumbnailSlots[item.id] = slot
        thumbnailSlotKeys[item.id] = keyString
        if cached == nil && (item.kind == .image || item.kind == .video) {
            prefetchThumbnailIfNeeded(for: item)
        }
        return slot
    }

    /// Pure O(1) memory cache lookup — NEVER performs disk I/O, image decoding,
    /// or broad ViewModel Observation invalidations on `@MainActor`.
    func cachedThumbnail(for item: ClipItem) -> UIImage? {
        let cacheKey = Self.thumbnailCacheKey(for: item) as NSString
        if let hit = imageCache.object(forKey: cacheKey) {
            return hit
        }
        return thumbnailSlots[item.id]?.image
    }

    /// Decodes and downsamples thumbnails off the main thread (`Task.detached`) with `preparingForDisplay()`
    /// so scrolling 100+ media tiles stays locked at 120fps.
    func prefetchThumbnailIfNeeded(for item: ClipItem) {
        guard item.kind == .image || item.kind == .video else { return }
        let keyString = Self.thumbnailCacheKey(for: item)
        if let cached = imageCache.object(forKey: keyString as NSString) {
            if let existing = thumbnailSlots[item.id], existing.image !== cached {
                existing.image = cached
                thumbnailSlotKeys[item.id] = keyString
            }
            return
        }
        if inFlightThumbnailKeys.contains(keyString) {
            return
        }
        inFlightThumbnailKeys.insert(keyString)

        let itemID = item.id
        let kind = item.kind
        let thumbData = item.thumbnailData
        let localName = item.localMediaFileName
        let payloadData = item.payloadData
        let activeMediaStore = mediaStore

        Task.detached(priority: .userInitiated) { [weak self] in
            let decoded: UIImage?
            if let thumbData {
                let raw = Self.downsampledImage(from: thumbData, maxPixelSize: 320) ?? UIImage(data: thumbData)
                decoded = raw?.preparingForDisplay() ?? raw
            } else if kind == .image {
                if let localName, let data = activeMediaStore.loadData(fileName: localName) {
                    let raw = Self.downsampledImage(from: data, maxPixelSize: 320) ?? UIImage(data: data)
                    decoded = raw?.preparingForDisplay() ?? raw
                } else if let payloadData {
                    let raw = Self.downsampledImage(from: payloadData, maxPixelSize: 320) ?? UIImage(data: payloadData)
                    decoded = raw?.preparingForDisplay() ?? raw
                } else {
                    decoded = nil
                }
            } else {
                decoded = nil
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightThumbnailKeys.remove(keyString)
                if let decoded {
                    let cost = Int(decoded.size.width * decoded.size.height * decoded.scale * decoded.scale * 4)
                    self.imageCache.setObject(decoded, forKey: keyString as NSString, cost: max(1, cost))
                    if let slot = self.thumbnailSlots[itemID] {
                        slot.image = decoded
                    } else {
                        self.thumbnailSlots[itemID] = ThumbnailSlot(image: decoded)
                    }
                    self.thumbnailSlotKeys[itemID] = keyString
                }
            }
        }
    }

    private func prefetchVisibleMediaThumbnails() {
        for item in cachedVisibleHomeItems.prefix(20) where item.kind == .image || item.kind == .video {
            prefetchThumbnailIfNeeded(for: item)
        }
    }

    private static func thumbnailCacheKey(for item: ClipItem) -> String {
        "thumb-\(item.id.uuidString)-\(item.localMediaFileName ?? "none")-\(item.thumbnailData?.count ?? 0)"
    }

    /// Backward-compatible per-item thumbnail accessor backed by `ThumbnailSlot`.
    /// For grid tiles, prefer passing `thumbnailSlot(for:)` to a narrow leaf view so
    /// parent containers never re-evaluate when a single image finishes decoding.
    func thumbnailImage(for item: ClipItem) -> UIImage? {
        thumbnailSlot(for: item).image
    }

    func heroImage(for item: ClipItem) -> UIImage? {
        thumbnailImage(for: item)
    }

    func resolveLocalMediaURL(for item: ClipItem) async -> URL? {
        guard item.canUseContent() else { return nil }
        return await coordinator.ensureLocalMediaURL(for: item)
    }

    private nonisolated static func downsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func filterRemoteEnvelopes(_ envelopes: [SyncEnvelope]) -> (valid: [SyncEnvelope], otherRoomCount: Int) {
        let expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
        let myID = deviceID
        var otherRoomCount = 0
        let valid = envelopes.filter { env in
            guard env.senderDeviceID != myID else { return false }
            if let expectedRoom, env.roomID.lowercased() != expectedRoom {
                otherRoomCount += 1
                return false
            }
            return true
        }
        return (valid, otherRoomCount)
    }

    func pullLatestFromDevices() {
        guard !isPulling else { return }
        Task {
            await performUnifiedPull(
                reconnectFirst: false,
                captureLocalFirst: false,
                userInitiated: true
            )
        }
    }

    private func performUnifiedPull(
        reconnectFirst: Bool,
        captureLocalFirst: Bool,
        userInitiated: Bool
    ) async {
        guard !isPulling else { return }
        let startedAt = ContinuousClock.now
        setPulling(true)
        isUnifiedPullInProgress = true
        defer {
            isUnifiedPullInProgress = false
            setPulling(false)
        }

        if captureLocalFirst {
            let pendingLocal: PendingLocalPasteboard?
            if hasUnhandledLocalPasteboardChange() {
                isCapturingPasteboard = true
                pendingLocal = snapshotLocalPasteboardIfChanged()
                if pendingLocal == nil {
                    isCapturingPasteboard = false
                }
            } else {
                pendingLocal = nil
            }
            if reconnectFirst {
                await reconnectTransports(skipInitialCloudPull: true)
            }
            if let pendingLocal {
                await publishPendingLocalPasteboard(pendingLocal)
            }
            isCapturingPasteboard = false
        } else if reconnectFirst {
            await reconnectTransports(skipInitialCloudPull: true)
        }

        let beforeIDs = Set(items.map(\.id))
        let beforeUpdatedAt = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.updatedAt) })
        let activeCoordinator = coordinator
        let activeCloudKit = cloudKitTransport
        let relayURL = syncPreferences.normalizedRelayURL
        let roomAuth = try? crypto.deriveRoomAuthToken()
        let roomID = try? crypto.deriveRoomID()
        let (doLAN, doRelay, myID) = (syncPreferences.lanEnabled, syncPreferences.relayEnabled, deviceID)
        let pullLimit = Self.pullBatchLimit
        let lanDiscoveryWait: Duration = reconnectFirst ? .milliseconds(500) : .milliseconds(350)
        let lanResponseTimeout: Duration = reconnectFirst ? .milliseconds(700) : .milliseconds(400)

        async let lanPullCount: Int = doLAN
            ? await activeCoordinator.pullFromLANPeers(
                discoveryWait: lanDiscoveryWait,
                responseTimeout: lanResponseTimeout
            )
            : 0
        async let relayPullEnvelopes: [SyncEnvelope] = {
            guard doRelay, let relayURL, let roomAuth, let roomID,
                  let client = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: roomAuth) else {
                return []
            }
            return (try? await client.fetchRecentEnvelopes(
                roomID: roomID,
                deviceID: myID,
                roomAuthToken: roomAuth,
                limit: pullLimit
            )) ?? []
        }()
        async let cloudPullOutcome: (envelopes: [SyncEnvelope], error: String?) = {
            guard let activeCloudKit else { return ([], nil) }
            do {
                let report = try await activeCloudKit.pullRecentWithReport(limit: pullLimit, userInitiated: userInitiated)
                return (report.envelopes, report.cloudKitError)
            } catch {
                return ([], error.localizedDescription)
            }
        }()

        let (lanImportedCount, relayEnvelopes, cloudOutcome) = await (lanPullCount, relayPullEnvelopes, cloudPullOutcome)
        let cloudPullError = cloudOutcome.error
        let relayFiltered = filterRemoteEnvelopes(relayEnvelopes)
        let cloudFiltered = filterRemoteEnvelopes(cloudOutcome.envelopes)
        let otherRoomCount = relayFiltered.otherRoomCount + cloudFiltered.otherRoomCount

        if !relayFiltered.valid.isEmpty {
            _ = await activeCoordinator.handleIncomingBatch(relayFiltered.valid, via: .relay, source: .backfill)
        }
        if !cloudFiltered.valid.isEmpty {
            _ = await activeCoordinator.handleIncomingBatch(cloudFiltered.valid, via: .cloudKit, source: .backfill)
        }

        await reload()
        await refreshRuntimeStatus()

        // Keep the spin animation crisp without adding unnecessary waiting latency.
        let elapsed = ContinuousClock.now - startedAt
        if elapsed < .milliseconds(260) {
            try? await Task.sleep(for: .milliseconds(260) - elapsed)
        }

        let newlyImportedRemote = items.filter { item in
            item.originDeviceID != deviceID && (
                !beforeIDs.contains(item.id)
                || (beforeUpdatedAt[item.id].map { item.updatedAt > $0 } ?? false)
            )
        }
        let importedCount = max(lanImportedCount, newlyImportedRemote.count)
        let newestImported = newlyImportedRemote.max(by: { $0.createdAt < $1.createdAt })
        let latestRemote = items
            .filter { $0.originDeviceID != deviceID }
            .max(by: { $0.createdAt < $1.createdAt })

        if importedCount > 0 {
            let sourceName = newestImported?.originDeviceName ?? latestRemote?.originDeviceName
            let sourceSuffix: String
            if let sourceName, !sourceName.isEmpty {
                sourceSuffix = "（来自 \(sourceName)）"
            } else {
                sourceSuffix = ""
            }

            var copiedNewest = false
            if let candidate = newestImported ?? latestRemote,
               candidate.kind != .video,
               shouldAutoWriteRemoteItemToPasteboard(candidate, source: .backfill, isManualPull: userInitiated) {
                copiedNewest = await writeRemoteItemToLocalPasteboard(candidate)
            }

            successFeedbackCount += 1
            if copiedNewest {
                showToast(
                    "已拉取 \(importedCount) 条\(sourceSuffix) · 最新 1 条已复制",
                    systemImage: "arrow.down",
                    tone: .success
                )
            } else {
                showToast(
                    "已同步 \(importedCount) 条历史\(sourceSuffix)（保留本机剪贴板）",
                    systemImage: "arrow.down",
                    tone: .info
                )
            }
        } else if otherRoomCount > 0 {
            warningFeedbackCount += 1
            showToast("发现新记录，但房间指纹不一致（本机 \(roomFingerprint)）", systemImage: "exclamationmark.triangle", tone: .warning)
        } else if let latestRemote {
            if latestRemote.kind != .video,
               currentLocalPasteboardHash != latestRemote.contentHash,
               shouldAutoWriteRemoteItemToPasteboard(latestRemote, source: .backfill, isManualPull: userInitiated),
               await writeRemoteItemToLocalPasteboard(latestRemote) {
                successFeedbackCount += 1
                showToast("已是最新 · 最新 1 条已复制", systemImage: "checkmark", tone: .success)
            } else {
                selectionFeedbackCount += 1
                showToast("已是最新", systemImage: "checkmark", tone: .info)
            }
        } else if syncPreferences.lanEnabled && !syncPreferences.relayEnabled && !syncPreferences.cloudKitEnabled && !runtimeStatus.lanConnected {
            warningFeedbackCount += 1
            showToast("局域网暂未发现同房间设备，请确认对方已打开剪存", systemImage: "wifi.exclamationmark", tone: .warning)
        } else if cloudPullError != nil && !syncPreferences.relayEnabled {
            warningFeedbackCount += 1
            showToast("iCloud 拉取失败，可在 Debug 中查看详情", systemImage: "exclamationmark.triangle", tone: .warning)
        } else {
            selectionFeedbackCount += 1
            showToast("暂未收到其他设备的新记录", systemImage: "tray", tone: .info)
        }
    }

    func handlePickedPhotoItems(_ pickerItems: [PhotosPickerItem]) {
        guard !pickerItems.isEmpty else { return }
        Task {
            setUploadingMedia(true)
            defer { setUploadingMedia(false) }

            for pickerItem in pickerItems {
                let isVideo = pickerItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                if isVideo, let picked = try? await pickerItem.loadTransferable(type: PickedMovieTransferable.self) {
                    defer { try? FileManager.default.removeItem(at: picked.url) }
                    let byteCount = (try? picked.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    guard byteCount <= Self.maxVideoBytes else {
                        announceFailure("视频超过 50 MB 上限")
                        continue
                    }
                    guard let data = await Self.readFile(at: picked.url), !data.isEmpty else {
                        announceFailure("无法读取所选视频")
                        continue
                    }
                    showToast("正在加密同步视频…", systemImage: "lock", tone: .info)
                    let thumb = await Self.generateVideoThumbnail(for: picked.url)
                    let ext = picked.url.pathExtension.lowercased()
                    let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
                    let report = try? await coordinator.captureLocalVideo(
                        data,
                        thumbnailData: thumb,
                        fileName: "video.\(ext.isEmpty ? "mp4" : ext)",
                        mimeType: mime
                    )
                    if let report, let label = formattedChannelNames(for: report) {
                        successFeedbackCount += 1
                        showToast("视频已同步（\(label)）", systemImage: "checkmark", tone: .success)
                    } else if report == nil {
                        announceFailure()
                    } else {
                        showToast("视频已保存到本地", systemImage: "tray.and.arrow.down", tone: .info)
                    }
                } else if let rawData = try? await pickerItem.loadTransferable(type: Data.self),
                          let image = UIImage(data: rawData),
                          let encoded = await Self.encodeForSync(
                              image,
                              maxBytes: (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled)
                                  ? CloudKitTransport.maxKVSRawImageBytes
                                  : Self.maxImageBytes
                          ) {
                    showToast("正在加密同步图片…", systemImage: "lock", tone: .info)
                    let report = try? await coordinator.captureLocalImage(
                        encoded.jpeg,
                        thumbnailData: encoded.thumbnail,
                        fileName: "photo.jpg",
                        mimeType: "image/jpeg",
                        forceBroadcast: true
                    )
                    await refreshRuntimeStatus()
                    if let report, let label = formattedChannelNames(for: report) {
                        successFeedbackCount += 1
                        showToast("图片已同步（\(label)）", systemImage: "checkmark", tone: .success)
                    } else if report == nil {
                        announceFailure()
                    } else if report?.cloudError != nil {
                        warningFeedbackCount += 1
                        showToast("图片已保存到本地（同步暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
                    } else {
                        showToast("图片已保存到本地", systemImage: "tray.and.arrow.down", tone: .info)
                    }
                } else {
                    announceFailure("无法读取所选项目")
                }
            }
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func openMediaPreview(_ item: ClipItem, sourceFrame: CGRect? = nil) {
        guard item.canUseContent() else { return }
        let resolvedFrame = sourceFrame ?? ThumbnailFrameRegistry.shared.frame(for: item.id)
        // Fast path: local media file already on disk — open immediately with zero toast flash!
        if let localName = item.localMediaFileName, mediaStore.exists(fileName: localName) {
            let localURL = mediaStore.fileURL(for: localName)
            previewTarget = MediaPreviewTarget(item: item, fileURL: localURL, sourceFrame: resolvedFrame)
            return
        }
        Task {
            showToast("正在准备\(item.kind == .video ? "视频" : "图片")…", systemImage: "arrow.down", tone: .info)
            guard let url = await coordinator.ensureLocalMediaURL(for: item), item.canUseContent() else {
                warningFeedbackCount += 1
                showToast("媒体暂不可用或已过期", systemImage: "exclamationmark.triangle", tone: .warning)
                return
            }
            clearToast()
            previewTarget = MediaPreviewTarget(item: item, fileURL: url, sourceFrame: resolvedFrame)
            await reload()
        }
    }

    func openBigBang(for item: ClipItem) {
        guard item.canUseContent(),
              item.kind != .image,
              item.kind != .video,
              let text = item.text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        bigBangItem = item
    }

    func copyBigBangText(_ text: String, from item: ClipItem, isFullCopy: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isFullCopy {
            copy(item, showBannerToast: true)
            return
        }

        writeStringToLocalPasteboard(text)
        lastLocalUserCopyAt = Date()
        successFeedbackCount += 1

        guard !ClipItem.isExcludedSecretText(trimmed) else {
            currentLocalPasteboardHash = nil
            showToast("已复制选中内容", systemImage: "checkmark", tone: .success)
            return
        }

        Task {
            let report = try? await coordinator.captureLocalText(text)
            if let hash = report?.item.contentHash {
                currentLocalPasteboardHash = hash
            }
            await reload()
            await refreshRuntimeStatus()
            if let report, let label = formattedChannelNames(for: report) {
                showToast("已复制选中并同步（\(label)）", systemImage: "checkmark", tone: .success)
            } else {
                showToast("已复制选中内容", systemImage: "checkmark", tone: .success)
            }
        }
    }

    private func writeStringToLocalPasteboard(
        _ text: String,
        extraOptions: [UIPasteboard.OptionsKey: Any] = [:]
    ) {
        var options = extraOptions
        options[.localOnly] = true
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: options)
        markPasteboardHandled()
    }

    private func writeImageToLocalPasteboard(_ image: UIImage) {
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true])
        markPasteboardHandled()
    }

    @discardableResult
    private func writeRemoteItemToLocalPasteboard(_ item: ClipItem) async -> Bool {
        guard item.canUseContent() else { return false }
        if item.kind == .image {
            guard let url = await coordinator.ensureLocalMediaURL(for: item),
                  let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data),
                  item.canUseContent() else {
                return false
            }
            await coordinator.suppressLocalEcho(for: item)
            writeImageToLocalPasteboard(image)
            currentLocalPasteboardHash = item.contentHash
            return true
        }
        guard let text = item.text, !ClipItem.isExcludedSecretText(text) else { return false }
        await coordinator.suppressLocalEcho(for: item)
        writeStringToLocalPasteboard(text)
        currentLocalPasteboardHash = item.contentHash
        return true
    }

    private func syncPersistedPasteboardChangeCount() {
        let currentCount = UIPasteboard.general.changeCount
        if let persisted = ClipNestIntentHelper.lastHandledPasteboardChangeCount() {
            if persisted > currentCount {
                // Device reboot reset UIPasteboard.general.changeCount below the persisted watermark.
                lastHandledPasteboardChangeCount = currentCount
                ClipNestIntentHelper.markPasteboardChangeCountHandled(currentCount)
                return
            }
            if persisted > lastHandledPasteboardChangeCount {
                lastHandledPasteboardChangeCount = persisted
            }
        }
        if currentCount < lastHandledPasteboardChangeCount {
            lastHandledPasteboardChangeCount = currentCount
            ClipNestIntentHelper.markPasteboardChangeCountHandled(currentCount)
        }
    }

    /// Returns `true` when the user manually copied something on this device since ClipNest last
    /// read or wrote `UIPasteboard.general`. Checking `changeCount` never triggers the iOS paste banner.
    private func hasUnhandledLocalPasteboardChange() -> Bool {
        syncPersistedPasteboardChangeCount()
        let currentCount = UIPasteboard.general.changeCount
        guard currentCount > 0 else { return false }
        return currentCount != lastHandledPasteboardChangeCount
    }

    private func markPasteboardHandled(_ count: Int = UIPasteboard.general.changeCount) {
        lastHandledPasteboardChangeCount = count
        ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
    }

    /// Guardrail ensuring incoming remote items or Relay/CloudKit replays NEVER clobber a manual local copy
    /// (such as Screenshot -> "Copy and Delete") or silently overwrite the pasteboard while inactive/backgrounded.
    private func shouldAutoWriteRemoteItemToPasteboard(
        _ item: ClipItem,
        source: SyncReceiveSource,
        isManualPull: Bool = false
    ) -> Bool {
        guard syncPreferences.autoWriteRemoteToPasteboard else { return false }
        guard UIApplication.shared.applicationState == .active else { return false }
        guard !isCapturingPasteboard, !isUploadingMedia, !isReconnecting else { return false }
        guard !hasUnhandledLocalPasteboardChange() else { return false }
        if let localCopyAt = lastLocalUserCopyAt, item.createdAt < localCopyAt {
            return false
        }
        let newestExisting = items.max(by: { $0.createdAt < $1.createdAt })
        if source == .backfill && !isManualPull {
            guard Date().timeIntervalSince(item.createdAt) <= Self.maxBackfillAutoWriteAge else {
                return false
            }
            if let newestExisting, newestExisting.id != item.id, item.createdAt <= newestExisting.createdAt {
                return false
            }
        } else {
            if let newestExisting, newestExisting.id != item.id, item.createdAt < newestExisting.createdAt {
                return false
            }
        }
        return true
    }

    private func snapshotLocalPasteboardIfChanged() async -> PendingLocalPasteboard? {
        guard syncPreferences.autoCaptureOnForeground else { return nil }
        guard hasUnhandledLocalPasteboardChange() else { return nil }

        let pasteboard = UIPasteboard.general
        let currentCount = pasteboard.changeCount

        if pasteboard.contains(pasteboardTypes: Self.confidentialPasteboardTypes) {
            markPasteboardHandled(currentCount)
            lastLocalUserCopyAt = Date()
            return nil
        }

        if pasteboard.hasStrings || pasteboard.hasURLs {
            if let text = Self.readText(from: pasteboard) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    markPasteboardHandled(currentCount)
                    lastLocalUserCopyAt = Date()
                    guard !ClipItem.isExcludedSecretText(text) else { return nil }
                    return .text(text, currentCount)
                }
            }
            // Fall through to images if pasteboard had an empty/unreadable string alongside an image.
        }

        if pasteboard.hasImages {
            let maxBytes = (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled)
                ? CloudKitTransport.maxKVSRawImageBytes
                : Self.maxImageBytes
            if let image = pasteboard.image {
                markPasteboardHandled(currentCount)
                lastLocalUserCopyAt = Date()
                guard let encoded = await Self.encodeForSync(image, maxBytes: maxBytes) else { return nil }
                return .image(encoded.jpeg, encoded.thumbnail, currentCount)
            }
        }

        // Do NOT mark `currentCount` as handled if reading returned nil (e.g. user dismissed/denied
        // the iOS paste prompt), so `hasUnhandledLocalPasteboardChange()` keeps protecting it.
        return nil
    }

    private func publishPendingLocalPasteboard(_ pending: PendingLocalPasteboard) async {
        switch pending {
        case .text(let text, _):
            let report = try? await coordinator.captureLocalText(text)
            if let hash = report?.item.contentHash {
                currentLocalPasteboardHash = hash
            }
            await refreshRuntimeStatus()
            if let report, let label = formattedChannelNames(for: report) {
                successFeedbackCount += 1
                showToast("已同步（\(label)）", systemImage: "arrow.up", tone: .success)
            } else if report == nil {
                announceFailure()
            } else if report?.cloudError != nil {
                warningFeedbackCount += 1
                showToast("已保存到本地（iCloud 同步暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
            }
        case .image(let data, let thumb, _):
            let report = try? await coordinator.captureLocalImage(data, thumbnailData: thumb, fileName: "clipboard.jpg")
            if let hash = report?.item.contentHash {
                currentLocalPasteboardHash = hash
            }
            await refreshRuntimeStatus()
            if let report, let label = formattedChannelNames(for: report) {
                successFeedbackCount += 1
                showToast("图片已同步（\(label)）", systemImage: "arrow.up", tone: .success)
            } else if report == nil {
                announceFailure()
            } else if report?.cloudError != nil {
                warningFeedbackCount += 1
                showToast("图片已保存到本地（iCloud 同步暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
            }
        }
    }

    func captureSystemPasteboardIfChanged() async {
        guard !isCapturingPasteboard else { return }
        isCapturingPasteboard = true
        defer { isCapturingPasteboard = false }
        guard let pending = await snapshotLocalPasteboardIfChanged() else { return }
        await publishPendingLocalPasteboard(pending)
        await reload()
    }

    func applySyncPreferences(_ updated: IOSSyncPreferences) {
        let previous = syncPreferences
        var sanitized = updated
        sanitized.relayURL = updated.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.save()
        if syncPreferences != sanitized {
            animate(ClipMotion.fluid) {
                syncPreferences = sanitized
            }
        }

        let targets = [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
        let cleanupPolicyChanged = previous.iCloudCleanupPolicy != sanitized.iCloudCleanupPolicy
        if cleanupPolicyChanged {
            sanitized.iCloudCleanupPolicy.saveAndSyncToICloud(targets: targets)
        }
        if previous.relayURL != sanitized.relayURL {
            ICloudRelayURLSync.saveAndSyncToICloud(sanitized.relayURL, targets: targets)
        }

        let transportsChanged =
            previous.lanEnabled != sanitized.lanEnabled
            || previous.lanPreferPeerToPeer != sanitized.lanPreferPeerToPeer
            || previous.relayEnabled != sanitized.relayEnabled
            || previous.relayURL != sanitized.relayURL
            || previous.cloudKitEnabled != sanitized.cloudKitEnabled

        if !transportsChanged {
            if cleanupPolicyChanged {
                if let activeCloudKit = cloudKitTransport {
                    let policy = sanitized.iCloudCleanupPolicy
                    Task {
                        await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
                        await refreshRuntimeStatus()
                    }
                } else {
                    iCloudDiagnostics = ICloudDiagnostics(
                        accountStatus: "已关闭",
                        cleanupPolicy: sanitized.iCloudCleanupPolicy,
                        lastCleanupResult: sanitized.iCloudCleanupPolicy.isEnabled ? "等待开启 iCloud" : "已关闭"
                    )
                }
            }
            showToast("设置已保存", systemImage: "checkmark", tone: .success)
            return
        }

        let invalidRelay = sanitized.relayEnabled && sanitized.normalizedRelayURL == nil
        let message = invalidRelay
            ? "云中继地址须使用 wss:// 或 https://"
            : "同步已更新：\(sanitized.activeChannelsSummary)"
        restartCoordinator(
            with: sanitized,
            toast: message,
            systemImage: invalidRelay ? "exclamationmark.triangle" : "checkmark",
            tone: invalidRelay ? .warning : .success
        )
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
        guard !trimmed.isEmpty, syncPreferences.relayURL != trimmed else { return }
        syncPreferences.relayURL = trimmed
        if syncPreferences.relayEnabled {
            restartCoordinator(
                with: syncPreferences,
                toast: "已从 iCloud 同步云中继地址",
                systemImage: "icloud",
                tone: .info
            )
        }
    }

    private func applyRemoteICloudCleanupPolicy(_ policy: ICloudCleanupPolicy) {
        guard syncPreferences.iCloudCleanupPolicy != policy else { return }
        syncPreferences.iCloudCleanupPolicy = policy
        if let activeCloudKit = cloudKitTransport {
            Task {
                if await activeCloudKit.currentCleanupPolicy() != policy {
                    await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
                }
                await refreshRuntimeStatus()
            }
        } else {
            iCloudDiagnostics = ICloudDiagnostics(
                accountStatus: "已关闭",
                cleanupPolicy: policy,
                lastCleanupResult: policy.isEnabled ? "等待开启 iCloud" : "已关闭"
            )
        }
    }

    func runICloudCleanupNow(policy: ICloudCleanupPolicy) async -> ICloudCleanupReport? {
        guard policy.isEnabled else { return nil }
        let changed = syncPreferences.iCloudCleanupPolicy != policy
        var updatedPrefs = syncPreferences
        updatedPrefs.iCloudCleanupPolicy = policy
        updatedPrefs.save()
        syncPreferences = updatedPrefs
        if changed {
            let targets = [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 }
            policy.saveAndSyncToICloud(targets: targets)
        }

        if let activeCloudKit = cloudKitTransport {
            await activeCloudKit.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
            let report = await activeCloudKit.runCleanupNow()
            await refreshRuntimeStatus()
            return report
        }

        let temporary = CloudKitTransport(cleanupPolicy: policy)
        try? await temporary.start()
        let report = await temporary.runCleanupNow()
        let diagnostics = await temporary.diagnostics()
        await temporary.stop()
        iCloudDiagnostics = diagnostics
        return report
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            warningFeedbackCount += 1
            showToast("导出同步密钥失败", systemImage: "exclamationmark.triangle", tone: .warning)
            return
        }
        writeStringToLocalPasteboard(
            ClipItem.syncKeyPrefix + keyBase64,
            extraOptions: [.expirationDate: Date().addingTimeInterval(ClipItem.syncKeyPasteboardLifetime)]
        )
        currentLocalPasteboardHash = nil
        successFeedbackCount += 1
        showToast("已复制同步密钥，请在 2 分钟内到其他设备导入", systemImage: "key", tone: .success)
    }

    func copyRoomFingerprint() {
        writeStringToLocalPasteboard(roomFingerprint)
        currentLocalPasteboardHash = nil
        successFeedbackCount += 1
        showToast("已复制房间指纹 \(roomFingerprint)", systemImage: "doc.on.doc", tone: .success)
    }

    /// Accepts a raw key, a `clipnest-key:` string, or a full `clipnest-pair://` pairing link.
    @discardableResult
    func importSyncKey(from text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("clipnest-pair:") {
            return importPairingURI(trimmed)
        }
        let payload = ClipItem.isExcludedSecretText(trimmed)
            ? String(trimmed.dropFirst(ClipItem.syncKeyPrefix.count))
            : trimmed
        do {
            try crypto.importMasterKeyBase64(payload)
            CloudKitTransport.clearStoredChangeToken()
            roomFingerprint = crypto.roomFingerprint()
            setKeyMismatchWarning(false)
            successFeedbackCount += 1
            restartCoordinator(
                with: syncPreferences,
                toast: "已导入密钥 · 房间 \(roomFingerprint)",
                systemImage: "key",
                tone: .success
            )
            return true
        } catch {
            announceFailure("同步密钥格式无效")
            return false
        }
    }

    func makePairingURI() -> String {
        guard let b64 = try? crypto.exportMasterKeyBase64(),
              let keyData = Data(base64Encoded: b64) else {
            return ""
        }
        let relayURL = syncPreferences.normalizedRelayURL?.absoluteString
        let payload = QRPairingPayload(
            masterKey: keyData,
            relayURL: relayURL,
            deviceName: deviceName
        )
        return (try? QRPairingCodec.encode(payload)) ?? ""
    }

    @discardableResult
    func importPairingURI(_ rawURI: String) -> Bool {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasPrefix("clipnest-key:") {
            return importSyncKey(from: trimmed)
        }
        do {
            let payload = try QRPairingCodec.decode(trimmed)
            try crypto.importMasterKeyBase64(payload.masterKey.base64EncodedString())
            CloudKitTransport.clearStoredChangeToken()
            roomFingerprint = crypto.roomFingerprint()
            setKeyMismatchWarning(false)

            var updatedPreferences = syncPreferences
            if let relayURL = payload.relayURL, !relayURL.isEmpty {
                updatedPreferences.relayURL = relayURL
                updatedPreferences.relayEnabled = true
                updatedPreferences.save()
                syncPreferences = updatedPreferences
            }

            successFeedbackCount += 1
            restartCoordinator(
                with: updatedPreferences,
                toast: "扫码配对成功 · 房间 \(roomFingerprint)",
                systemImage: "qrcode",
                tone: .success
            )
            return true
        } catch {
            announceFailure("配对二维码无效")
            return false
        }
    }

    /// Returns `nil` on success, otherwise a message to show next to the passphrase field.
    @discardableResult
    func applyPassphrase(_ passphrase: String) async -> String? {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            let message = "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符"
            announceFailure(message)
            return message
        }
        let activeCrypto = crypto
        showToast("正在安全派生密钥…", systemImage: "lock", tone: .info)
        do {
            try await Task.detached(priority: .userInitiated) {
                try activeCrypto.applyPassphrase(trimmed)
            }.value
        } catch {
            let message = "设置同步口令失败"
            announceFailure(message)
            return message
        }
        CloudKitTransport.clearStoredChangeToken()
        roomFingerprint = crypto.roomFingerprint()
        setKeyMismatchWarning(false)
        successFeedbackCount += 1
        restartCoordinator(
            with: syncPreferences,
            toast: "口令已生效 · 房间 \(roomFingerprint)",
            systemImage: "lock",
            tone: .success
        )
        return nil
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func reload(forSearch query: String? = nil) async {
        let requestedQuery = query ?? searchText
        guard !Task.isCancelled, requestedQuery == searchText else { return }
        // `nil` means the read failed: keep what is on screen instead of showing an empty history.
        async let fetchedItemsTask = try? await coordinator.recentItems(
            limit: 500,
            query: requestedQuery.isEmpty ? nil : requestedQuery,
            pinnedOnly: false
        )
        async let fetchedDevicesTask = try? await store.listDevices()
        let (refreshedItems, refreshedDevices) = await (fetchedItemsTask, fetchedDevicesTask)
        guard !Task.isCancelled else { return }
        if let refreshedDevices, knownDevices != refreshedDevices {
            animate(ClipMotion.fluid) {
                knownDevices = refreshedDevices
            }
        }
        if let refreshedItems, requestedQuery == searchText {
            let now = Date()
            let nextItems = refreshedItems.filter { $0.canUseContent(at: now) }
            if items != nextItems {
                let transitionAnim = query != nil ? ClipMotion.fluid : ClipMotion.reorder
                animate(transitionAnim) {
                    items = nextItems
                }
            }
            hasLoadedOnce = true
            prefetchVisibleMediaThumbnails()
        }
        if query == nil {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    func refresh() async {
        await performUnifiedPull(
            reconnectFirst: true,
            captureLocalFirst: true,
            userInitiated: true
        )
    }

    func refreshRuntimeStatus() async {
        let nextStatus = await coordinator.runtimeStatus()
        if runtimeStatus != nextStatus {
            animate(ClipMotion.gentle) {
                runtimeStatus = nextStatus
            }
        }
        let nextFingerprint = crypto.roomFingerprint()
        if roomFingerprint != nextFingerprint {
            animate(ClipMotion.gentle) {
                roomFingerprint = nextFingerprint
            }
        }
        let nextDiagnostics: ICloudDiagnostics
        if let activeCloudKit = cloudKitTransport {
            nextDiagnostics = await activeCloudKit.diagnostics()
        } else {
            nextDiagnostics = ICloudDiagnostics(
                accountStatus: "已关闭",
                cleanupPolicy: syncPreferences.iCloudCleanupPolicy,
                lastCleanupResult: syncPreferences.iCloudCleanupPolicy.isEnabled ? "等待开启 iCloud" : "已关闭"
            )
        }
        if iCloudDiagnostics != nextDiagnostics {
            iCloudDiagnostics = nextDiagnostics
        }
    }

    func copyICloudDiagnostics() {
        let lanIface = runtimeStatus.lanDetails.interfaceNames.isEmpty
            ? ""
            : " [\(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))]"
        let lanDesc = runtimeStatus.lanConnected
            ? "\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(lanIface)）"
            : (syncPreferences.lanEnabled ? "等待设备" : "已关闭")
        let text = """
        [ClipNest iOS Debug]
        房间指纹: \(roomFingerprint)
        已开启通道: \(syncPreferences.activeChannelsSummary)
        连接状态: 局域网=\(lanDesc) · 云中继=\(runtimeStatus.relayConnected) · iCloud=\(runtimeStatus.cloudKitAvailable)
        iCloud 账户: \(iCloudDiagnostics.accountStatus)
        iCloud 缓存键数: \(iCloudDiagnostics.kvsKeyCount)
        iCloud 自动清理: \(syncPreferences.iCloudCleanupPolicy.summaryText)
        iCloud 最近清理: \(iCloudDiagnostics.lastCleanupResult)
        iCloud 最近上传: \(iCloudDiagnostics.lastUploadResult)
        iCloud 最近拉取: \(iCloudDiagnostics.lastPullResult)
        """
        writeStringToLocalPasteboard(text)
        currentLocalPasteboardHash = nil
        lastLocalUserCopyAt = Date()
        successFeedbackCount += 1
        showToast("已复制调试信息", systemImage: "doc.on.doc", tone: .success)
    }

    func pushCurrentPasteboard() {
        guard !isUploadingMedia else { return }
        Task {
            setUploadingMedia(true)
            defer { setUploadingMedia(false) }

            let pasteboard = UIPasteboard.general
            let currentCount = pasteboard.changeCount

            if pasteboard.hasStrings || pasteboard.hasURLs,
               let text = Self.readText(from: pasteboard) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    guard !ClipItem.isExcludedSecretText(trimmed) else {
                        warningFeedbackCount += 1
                        showToast("检测到同步密钥，已忽略推送", systemImage: "exclamationmark.triangle", tone: .warning)
                        return
                    }
                    markPasteboardHandled(currentCount)
                    lastLocalUserCopyAt = Date()
                    let report = try? await coordinator.captureLocalText(text, forceBroadcast: true)
                    if let hash = report?.item.contentHash {
                        currentLocalPasteboardHash = hash
                    }
                    await reload()
                    await refreshRuntimeStatus()
                    if let report, let label = formattedChannelNames(for: report) {
                        successFeedbackCount += 1
                        showToast("已推送剪贴板（\(label)）", systemImage: "arrow.up", tone: .success)
                    } else if report == nil {
                        announceFailure()
                    } else if report?.cloudError != nil {
                        warningFeedbackCount += 1
                        showToast("已保存到本地（云端暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
                    } else {
                        selectionFeedbackCount += 1
                        showToast("已保存到本地", systemImage: "checkmark", tone: .info)
                    }
                    return
                }
            }

            if pasteboard.hasImages, let image = pasteboard.image {
                let maxBytes = (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled)
                    ? CloudKitTransport.maxKVSRawImageBytes
                    : Self.maxImageBytes
                markPasteboardHandled(currentCount)
                lastLocalUserCopyAt = Date()
                showToast("正在加密推送图片…", systemImage: "lock", tone: .info)
                if let encoded = await Self.encodeForSync(image, maxBytes: maxBytes) {
                    let report = try? await coordinator.captureLocalImage(
                        encoded.jpeg,
                        thumbnailData: encoded.thumbnail,
                        fileName: "clipboard.jpg",
                        forceBroadcast: true
                    )
                    if let hash = report?.item.contentHash {
                        currentLocalPasteboardHash = hash
                    }
                    await reload()
                    await refreshRuntimeStatus()
                    if let report, let label = formattedChannelNames(for: report) {
                        successFeedbackCount += 1
                        showToast("图片已推送（\(label)）", systemImage: "arrow.up", tone: .success)
                    } else if report == nil {
                        announceFailure()
                    } else if report?.cloudError != nil {
                        warningFeedbackCount += 1
                        showToast("图片已保存到本地（云端暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
                    } else {
                        showToast("图片已保存到本地", systemImage: "tray.and.arrow.down", tone: .info)
                    }
                    return
                }
                announceFailure("无法读取剪贴板中的图片")
                return
            }

            warningFeedbackCount += 1
            showToast("当前系统剪贴板为空或未允许粘贴", systemImage: "exclamationmark.triangle", tone: .warning)
        }
    }

    func savePastedStrings(_ strings: [String]) {
        Task {
            for text in strings {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !ClipItem.isExcludedSecretText(trimmed) else { continue }
                let report = try? await coordinator.captureLocalText(text)
                if let hash = report?.item.contentHash {
                    currentLocalPasteboardHash = hash
                }
                await refreshRuntimeStatus()
                if let report, let label = formattedChannelNames(for: report) {
                    successFeedbackCount += 1
                    showToast("已保存并同步（\(label)）", systemImage: "arrow.up", tone: .success)
                } else if report == nil {
                    announceFailure()
                } else if report?.cloudError != nil {
                    warningFeedbackCount += 1
                    showToast("已保存到本地（iCloud 同步暂不可用）", systemImage: "exclamationmark.triangle", tone: .warning)
                } else {
                    selectionFeedbackCount += 1
                    showToast("已保存到本地历史", systemImage: "checkmark", tone: .info)
                }
            }
            markPasteboardHandled()
            lastLocalUserCopyAt = Date()
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func handleTap(on item: ClipItem) {
        if item.kind == .video {
            openMediaPreview(item)
        } else {
            copy(item, showBannerToast: false)
        }
    }

    func copy(
        _ item: ClipItem,
        cleanURL: Bool = false,
        localOnly: Bool = true,
        silent: Bool = false,
        showBannerToast: Bool = true
    ) {
        _ = localOnly
        guard item.canUseContent() else { return }
        if item.kind == .image {
            Task {
                if let url = await coordinator.ensureLocalMediaURL(for: item),
                   let data = try? Data(contentsOf: url),
                   let image = UIImage(data: data),
                   item.canUseContent() {
                    await coordinator.suppressLocalEcho(for: item)
                    writeImageToLocalPasteboard(image)
                    currentLocalPasteboardHash = item.contentHash
                    if !silent {
                        lastLocalUserCopyAt = Date()
                        markRecentlyCopied(
                            item.id,
                            title: "已复制图片",
                            subtitle: item.formattedMediaSize ?? "已复制到本机剪贴板"
                        )
                        successFeedbackCount += 1
                        if showBannerToast {
                            showToast("已复制到本机剪贴板", systemImage: "doc.on.doc", tone: .success)
                        }
                    }
                } else if !silent {
                    showToast("图片正在加载中…", systemImage: "arrow.down", tone: .info)
                }
            }
            return
        }
        guard var text = item.text else { return }
        if cleanURL && item.kind == .url {
            text = ContentClassifier.cleanTrackingParameters(from: text)
        }
        guard item.canUseContent(), !ClipItem.isExcludedSecretText(text) else { return }
        let finalText = text
        Task {
            await coordinator.suppressLocalEcho(for: item)
            if cleanURL && finalText != item.text {
                let cleanedHash = ClipItem.computeHash(kind: item.kind, text: finalText, payloadData: nil)
                await coordinator.suppressLocalEcho(contentHash: cleanedHash, normalizedText: finalText)
            }
            guard item.canUseContent() else { return }
            writeStringToLocalPasteboard(finalText)
            currentLocalPasteboardHash = item.contentHash
            if !silent {
                lastLocalUserCopyAt = Date()
                let cardTitle = cleanURL ? "已复制净化链接" : "已复制"
                let cardSubtitle: String?
                if cleanURL {
                    cardSubtitle = "已移除追踪参数"
                } else if item.kind == .url {
                    cardSubtitle = ClipFormatting.extractedHost(from: finalText)
                } else if item.kind == .color {
                    cardSubtitle = finalText.uppercased()
                } else {
                    cardSubtitle = "已复制到本机剪贴板"
                }
                markRecentlyCopied(item.id, title: cardTitle, subtitle: cardSubtitle)
                successFeedbackCount += 1
                if showBannerToast {
                    showToast(cleanURL ? "已复制净化链接" : "已复制到本机剪贴板", systemImage: "doc.on.doc", tone: .success)
                }
            }
        }
    }

    func copyText(_ text: String, toastMessage: String = "已复制到本机剪贴板") {
        guard !text.isEmpty, !ClipItem.isExcludedSecretText(text) else { return }
        let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        Task {
            await coordinator.suppressLocalEcho(contentHash: hash, normalizedText: text)
            writeStringToLocalPasteboard(text)
            currentLocalPasteboardHash = nil
            lastLocalUserCopyAt = Date()
            successFeedbackCount += 1
            showToast(toastMessage, systemImage: "doc.on.doc", tone: .success)
        }
    }

    private func markRecentlyCopied(_ itemID: UUID, title: String, subtitle: String?) {
        copiedResetTask?.cancel()
        let nextFeedback = ClipCopyFeedback(itemID: itemID, title: title, subtitle: subtitle)
        animate(ClipMotion.fluid) {
            copyFeedback = nextFeedback
        }
        copiedResetTask = Task { [weak self] in
            // 0.28s bottom-up rise + ~0.68s crisp hold before 0.28s top-down drain begins
            try? await Task.sleep(for: .milliseconds(960))
            guard !Task.isCancelled, let self else { return }
            if self.copyFeedback?.itemID == itemID {
                self.animate(ClipMotion.fluid) {
                    self.copyFeedback = nil
                }
            }
        }
    }

    func togglePin(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1
        // Optimistic instant animated mutation so pin badge and Pinned tab respond at 0ms latency.
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            var next = items
            next[idx].isPinned.toggle()
            next[idx].updatedAt = Date()
            animate(ClipMotion.fluid) {
                items = next
            }
        }
        Task {
            _ = try? await coordinator.togglePinAndSync(id: item.id)
            await reload()
        }
    }

    func delete(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1

        // Cancel any in-flight feedback for the deleted item and animate it out immediately.
        if copyFeedback?.itemID == item.id {
            copiedResetTask?.cancel()
            animate(ClipMotion.gentle) {
                copyFeedback = nil
            }
        }
        if previewTarget?.item.id == item.id {
            animate(ClipMotion.gentle) {
                previewTarget = nil
            }
        }
        thumbnailSlots.removeValue(forKey: item.id)
        thumbnailSlotKeys.removeValue(forKey: item.id)

        if items.contains(where: { $0.id == item.id }) {
            let next = items.filter { $0.id != item.id }
            animate(ClipMotion.reorder) {
                items = next
            }
        }

        Task {
            await coordinator.cancelMediaDownload(for: item.id)
            do {
                try await coordinator.deleteAndSync(id: item.id)
            } catch {
                announceFailure("删除失败，请重试")
            }
            await reload()
        }
    }

    // MARK: - Private Coordinator & Helpers

    private func reconnectTransports(skipInitialCloudPull: Bool = false) async {
        // When running in iCloud-only mode, keep the existing CloudKitTransport alive so we preserve
        // KVS notifications and upload/pull diagnostics instead of tearing it down on every foreground resume.
        if !syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled,
           let activeCloudKit = cloudKitTransport,
           await activeCloudKit.isAvailable() {
            if !skipInitialCloudPull {
                if let report = try? await activeCloudKit.pullRecentWithReport(limit: Self.pullBatchLimit, userInitiated: false),
                   !report.envelopes.isEmpty {
                    let valid = filterRemoteEnvelopes(report.envelopes).valid
                    if !valid.isEmpty {
                        _ = await coordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill)
                    }
                }
                await reload()
                await refreshRuntimeStatus()
            }
            return
        }
        isReconnecting = true
        defer { isReconnecting = false }
        let previous = coordinator
        let (next, nextCloudKit) = Self.makeCoordinator(
            preferences: syncPreferences,
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        coordinator = next
        cloudKitTransport = nextCloudKit
        await previous.stop()
        await startCurrentCoordinator(skipInitialCloudPull: skipInitialCloudPull)
    }

    private func restartCoordinator(
        with prefs: IOSSyncPreferences,
        toast message: String,
        systemImage: String,
        tone: ToastBanner.Tone
    ) {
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
        showToast(message, systemImage: systemImage, tone: tone)

        Task {
            await previousCoordinator.stop()
            await startCurrentCoordinator()
            await reload()
            await refreshRuntimeStatus()
        }
    }

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.refreshRuntimeStatus()
            }
        }
    }

    private func startCurrentCoordinator(skipInitialCloudPull: Bool = false) async {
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
        if let activeCloudKit, !skipInitialCloudPull {
            Task { [weak self] in
                guard let self else { return }
                let envelopes = (try? await activeCloudKit.pullRecent(limit: Self.pullBatchLimit, userInitiated: false)) ?? []
                let valid = self.filterRemoteEnvelopes(envelopes).valid
                if !valid.isEmpty {
                    _ = await activeCoordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill)
                }
                await self.reload()
                await self.refreshRuntimeStatus()
            }
        }
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            setKeyMismatchWarning(true)
            warningFeedbackCount += 1
            showToast("设备密钥不一致，请在设置中统一口令", systemImage: "exclamationmark.triangle", tone: .warning)
        case .mediaReady(let itemID, let localFileName):
            await reload()
            guard let item = items.first(where: { $0.id == itemID }), item.canUseContent(),
                  item.localMediaFileName == localFileName else { return }
            // Only overwrite the system pasteboard if this downloaded media is the newest item by createdAt
            // (never `items.first`, which could be a pinned item) and the user does not have an unhandled local copy.
            let newestItemID = items.max(by: { $0.createdAt < $1.createdAt })?.id
            if newestItemID == itemID,
               shouldAutoWriteRemoteItemToPasteboard(item, source: .backfill),
               let data = mediaStore.loadData(fileName: localFileName),
               let image = UIImage(data: data),
               item.canUseContent() {
                await coordinator.suppressLocalEcho(for: item)
                writeImageToLocalPasteboard(image)
                currentLocalPasteboardHash = item.contentHash
            }
            guard item.canUseContent() else { return }
            successFeedbackCount += 1
            showToast("远程媒体已就绪", systemImage: "checkmark", tone: .success)
        case .mediaTransferFailed(_, let reason):
            warningFeedbackCount += 1
            showToast("媒体同步失败：\(reason)", systemImage: "exclamationmark.triangle", tone: .warning)
        case .ocrCompleted:
            await reload()
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind, source: SyncReceiveSource) async {
        if item.isDeleted {
            if !isUnifiedPullInProgress {
                await reload()
                await refreshRuntimeStatus()
            }
            return
        }
        guard item.canUseContent() else { return }
        setKeyMismatchWarning(false)

        // During a unified pull, suppress per-item toasts and pasteboard writes;
        // performUnifiedPull emits ONE consolidated summary toast and writes only the single newest item.
        if isUnifiedPullInProgress && source == .backfill {
            return
        }

        let ch = channelDisplayName(channel)
        let canAutoWrite = shouldAutoWriteRemoteItemToPasteboard(item, source: source)

        if item.kind == .video {
            successFeedbackCount += 1
            showToast("收到 \(item.originDeviceName) 的视频（\(ch)）", systemImage: "video", tone: .success)
        } else if item.kind == .image {
            if let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let image = UIImage(data: data),
               item.canUseContent() {
                if canAutoWrite {
                    await coordinator.suppressLocalEcho(for: item)
                    writeImageToLocalPasteboard(image)
                    currentLocalPasteboardHash = item.contentHash
                    successFeedbackCount += 1
                    showToast("已接收图片并写入剪贴板（\(ch)）", systemImage: "photo", tone: .success)
                } else {
                    showToast("收到 \(item.originDeviceName) 的图片（已保留本机剪贴板）", systemImage: "photo", tone: .info)
                }
            } else {
                guard item.canUseContent() else { return }
                showToast("收到 \(item.originDeviceName) 的图片，加载中…", systemImage: "photo", tone: .info)
            }
        } else if let text = item.text {
            if canAutoWrite {
                await coordinator.suppressLocalEcho(for: item)
                writeStringToLocalPasteboard(text)
                currentLocalPasteboardHash = item.contentHash
                successFeedbackCount += 1
                showToast("已同步来自 \(item.originDeviceName)（\(ch)）", systemImage: "arrow.down", tone: .success)
            } else if syncPreferences.autoWriteRemoteToPasteboard {
                showToast("收到来自 \(item.originDeviceName)（已保留本机剪贴板）", systemImage: "arrow.down", tone: .info)
            } else {
                showToast("收到来自 \(item.originDeviceName)（\(ch)）", systemImage: "arrow.down", tone: .info)
            }
        } else {
            showToast("收到来自 \(item.originDeviceName)（\(ch)）", systemImage: "arrow.down", tone: .info)
        }
        await reload()
        await refreshRuntimeStatus()
    }

    private func clearToast() {
        toastTask?.cancel()
        guard toast != nil else { return }
        animate(ClipMotion.fluid) {
            toast = nil
        }
    }

    private func announceFailure(_ message: String = "保存失败，请重试") {
        warningFeedbackCount += 1
        showToast(message, systemImage: "exclamationmark.triangle", tone: .warning)
    }

    private func showToast(_ message: String, systemImage: String, tone: ToastBanner.Tone) {
        toastTask?.cancel()
        AccessibilityNotification.Announcement(message).post()
        let next = ToastBanner(message: message, systemImage: systemImage, tone: tone)
        animate(ClipMotion.fluid) {
            toast = next
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled, let self else { return }
            if self.toast?.id == next.id {
                self.animate(ClipMotion.fluid) {
                    self.toast = nil
                }
            }
        }
    }

    private static func generateVideoThumbnail(for url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let cgImage = try? await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image else {
            return nil
        }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.65)
    }

    /// Encodes off the main actor so large photos never stall scrolling or launch.
    private nonisolated static func encodeForSync(
        _ image: UIImage,
        maxBytes: Int
    ) async -> (jpeg: Data, thumbnail: Data?)? {
        await Task.detached(priority: .userInitiated) { () -> (jpeg: Data, thumbnail: Data?)? in
            guard let jpeg = ClipImageEncoding.jpegData(from: image, maxBytes: maxBytes) else { return nil }
            return (jpeg, ClipImageEncoding.thumbnailJPEGData(from: image))
        }.value
    }

    private nonisolated static func readFile(at url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url)
        }.value
    }

    /// Reads text or a URL-only pasteboard with a single access, so iOS shows at most one paste prompt.
    private static func readText(from pasteboard: UIPasteboard) -> String? {
        if pasteboard.hasStrings { return pasteboard.string }
        guard pasteboard.hasURLs, let url = pasteboard.url, !url.isFileURL else { return nil }
        return url.absoluteString
    }

    private static func makeCoordinator(
        preferences: IOSSyncPreferences,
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
        let shared = UserDefaults(suiteName: AppGroupConfig.appGroupID)
        if let existing = shared?.string(forKey: key) ?? UserDefaults.standard.string(forKey: key) {
            shared?.set(existing, forKey: key)
            UserDefaults.standard.set(existing, forKey: key)
            return existing
        }
        let fresh = UUID().uuidString
        shared?.set(fresh, forKey: key)
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}
