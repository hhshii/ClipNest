import Accessibility
import ClipNestCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

struct ClipCopyFeedback: Equatable { let itemID: UUID, title: String, subtitle: String? }
typealias ThumbnailSlot = ClipThumbnailCache<UIImage>.Slot

@MainActor
@Observable
final class IOSClipViewModel {
    private static let maxVideoBytes = 50 * 1024 * 1024, maxImageBytes = 25 * 1024 * 1024
    private static let pullBatchLimit = 8

    var items: [ClipItem] = [] { didSet { rebuildDerivedCollections() } }
    var searchText = ""
    var selectedCategory: ClipFilterCategory = .all { didSet { rebuildDerivedCollections() } }
    var selectedDeviceFilter: IOSDeviceFilter = .all { didSet { rebuildDerivedCollections() } }
    var knownDevices: [ClipDeviceSummary] = [] { didSet { rebuildDeviceCache() } }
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
    var successFeedbackCount = 0
    var selectionFeedbackCount = 0
    var warningFeedbackCount = 0

    private(set) var cachedFilteredItems: [ClipItem] = []
    private(set) var cachedVisibleHomeItems: [ClipItem] = []
    private(set) var visibleHomeItemIDs: [UUID] = []
    private(set) var cachedHomeSections: [ClipTimeSection] = []
    private(set) var cachedCategoryCounts: [ClipFilterCategory: Int] = [:]
    private(set) var cachedHiddenArchiveCount = 0
    private(set) var cachedLocalItemCount = 0
    private(set) var remoteDevices: [ClipDeviceSummary] = []
    private(set) var cachedTotalDeviceCount = 0
    private(set) var cachedKnownLocalDeviceCount: Int?
    private(set) var cachedNextItemExpiration: Date?

    var localDeviceID: String { deviceID }
    var localDeviceName: String { deviceName }
    var totalDeviceItemCount: Int { knownDevices.isEmpty ? items.count : cachedTotalDeviceCount }
    var localDeviceItemCount: Int { cachedKnownLocalDeviceCount ?? cachedLocalItemCount }
    func isLocalOrigin(_ item: ClipItem) -> Bool { item.originDeviceID == deviceID }

    @ObservationIgnored private let deviceID: String
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let store = SQLiteClipStore()
    @ObservationIgnored private let mediaStore = MediaFileStore()
    @ObservationIgnored private let crypto: E2EECrypto
    @ObservationIgnored private let thumbnails = ClipThumbnailCache<UIImage>(maxPixelSize: 320, count: 120) { $0.image = UIImage(cgImage: $1) }
    @ObservationIgnored private var coordinator: SyncCoordinator
    @ObservationIgnored private var cloudKitTransport: CloudKitTransport?
    @ObservationIgnored nonisolated(unsafe) private var toastTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var copiedResetTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var statusPollTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var intentObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var iCloudPolicyObserver: NSObjectProtocol?
    @ObservationIgnored private var lastHandledPasteboardChangeCount: Int
    @ObservationIgnored private var lastLocalUserCopyAt: Date?
    @ObservationIgnored private var lastAppliedCopy: String?
    @ObservationIgnored private var pendingMediaWrite: (id: UUID, order: String, count: Int, manual: Bool)?
    @ObservationIgnored private var historySelection: UUID?
    @ObservationIgnored nonisolated(unsafe) private var pasteboardObserver: NSObjectProtocol?
    @ObservationIgnored private var isCapturingPasteboard = false
    @ObservationIgnored private var isBroadcastingExtensionItems = false
    @ObservationIgnored private var isUnifiedPullInProgress = false
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var hasStartedOnce = false
    @ObservationIgnored private var didEnterBackground = false

    private struct EncodedImage: Sendable {
        let data: Data
        let thumbnail: Data?
        let fileName: String
        let mimeType: String
    }

    private enum PendingLocalPasteboard { case text(String, Int), image(EncodedImage, Int) }

    private var defaultsTargets: [UserDefaults] { [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 } }
    private var effectiveMaxImageBytes: Int {
        (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled) ? SyncCoordinator.maxCloudKitImageBytes : Self.maxImageBytes
    }

    private func animate(_ animation: Animation, _ updates: () -> Void) {
        withAnimation(ClipMotion.adaptive(animation, reduceMotion: UIAccessibility.isReduceMotionEnabled), updates)
    }

    private func rebuildDeviceCache() {
        let remotes = knownDevices.filter { $0.deviceID != deviceID }
        let total = knownDevices.reduce(0) { $0 + $1.itemCount }
        let localKnown = knownDevices.first(where: { $0.deviceID == deviceID })?.itemCount
        if remoteDevices != remotes { remoteDevices = remotes }
        if cachedTotalDeviceCount != total { cachedTotalDeviceCount = total }
        if cachedKnownLocalDeviceCount != localKnown { cachedKnownLocalDeviceCount = localKnown }
    }

    private func rebuildDerivedCollections() {
        var counts: [ClipFilterCategory: Int] = [.all: 0, .pinned: 0, .text: 0, .link: 0, .media: 0]
        var localCount = 0, earliestExpiration: Date?, filtered: [ClipItem] = []
        filtered.reserveCapacity(items.count)
        for item in items {
            if item.originDeviceID == deviceID { localCount += 1 }
            if let exp = item.expiresAt { earliestExpiration = earliestExpiration.map { min($0, exp) } ?? exp }
            guard selectedDeviceFilter.matches(item, localDeviceID: deviceID) else { continue }
            counts[.all, default: 0] += 1
            if item.isPinned { counts[.pinned, default: 0] += 1 }
            switch item.kind {
            case .text, .color: counts[.text, default: 0] += 1
            case .url: counts[.link, default: 0] += 1
            case .image, .video, .file: counts[.media, default: 0] += 1
            }
            if selectedCategory.matches(item) { filtered.append(item) }
        }
        filtered.sort { ClipItem.copiedEarlier($1, $0) }
        let visible = Array(filtered.prefix(100)), hidden = max(0, filtered.count - 100)
        let sections = ClipTimeSection.group(visible), visibleIDs = visible.map(\.id)
        if cachedLocalItemCount != localCount { cachedLocalItemCount = localCount }
        if cachedNextItemExpiration != earliestExpiration { cachedNextItemExpiration = earliestExpiration }
        if cachedCategoryCounts != counts { cachedCategoryCounts = counts }
        if cachedFilteredItems != filtered { cachedFilteredItems = filtered }
        if cachedVisibleHomeItems != visible { cachedVisibleHomeItems = visible }
        if visibleHomeItemIDs != visibleIDs { visibleHomeItemIDs = visibleIDs }
        if cachedHiddenArchiveCount != hidden { cachedHiddenArchiveCount = hidden }
        if cachedHomeSections != sections { cachedHomeSections = sections }
    }

    var nextExpiration: Date? {
        guard let previewExp = previewTarget?.item.expiresAt else { return cachedNextItemExpiration }
        return cachedNextItemExpiration.map { min($0, previewExp) } ?? previewExp
    }

    func discardExpiredContent() {
        let now = Date()
        if let exp = nextExpiration, exp <= now {
            let remaining = items.filter { $0.canUseContent(at: now) }
            if remaining.count != items.count { animate(ClipMotion.reorder) { items = remaining } }
        }
        if let previewTarget, !previewTarget.item.canUseContent(at: now) { animate(ClipMotion.gentle) { self.previewTarget = nil } }
    }

    var isAnySyncChannelConnected: Bool { runtimeStatus.lanConnected || runtimeStatus.relayConnected || runtimeStatus.cloudKitAvailable }

    var liveStatusTitle: String {
        var active: [String] = []
        if runtimeStatus.lanConnected { active.append(runtimeStatus.lanDetails.usesPeerToPeer ? "P2P 直连" : "局域网") }
        if runtimeStatus.relayConnected { active.append("云中继") }
        if runtimeStatus.cloudKitAvailable { active.append("iCloud") }
        if !active.isEmpty { return active.joined(separator: " · ") }
        return (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && !syncPreferences.cloudKitEnabled) ? "仅本地" : "连接中"
    }

    private func formattedChannelNames(for report: SyncDeliveryReport) -> String? {
        var names: [String] = []
        if report.realtimeChannelsUsed.contains(.lan) { names.append("局域网") }
        if report.realtimeChannelsUsed.contains(.relay) { names.append("云中继") }
        if report.archivedToCloudKit { names.append("iCloud") }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    private func disabledICloudDiagnostics(for policy: ICloudCleanupPolicy) -> ICloudDiagnostics {
        ICloudDiagnostics(accountStatus: "已关闭", cleanupPolicy: policy, lastCleanupResult: policy.isEnabled ? "等待开启 iCloud" : "已关闭")
    }

    init() {
        _ = ICloudCleanupPolicy.reconcileWithICloudKVS(); _ = ICloudRelayURLSync.reconcileWithICloudKVS()
        let prefs = IOSSyncPreferences.load(), id = AppGroupConfig.loadOrCreateDeviceID(), name = UIDevice.current.name
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        self.syncPreferences = prefs; self.deviceID = id; self.deviceName = name; self.crypto = crypto
        self.roomFingerprint = crypto.roomFingerprint()
        self.lastHandledPasteboardChangeCount = ClipNestIntentHelper.lastHandledPasteboardChangeCount() ?? -1
        (self.coordinator, self.cloudKitTransport) = prefs.makeCoordinator(deviceID: id, deviceName: name, store: store, mediaStore: mediaStore, crypto: crypto)

        intentObserver = NotificationCenter.default.addObserver(forName: .clipNestIntentDidUpdateStore, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.reload(); await self?.refreshRuntimeStatus() }
        }
        pasteboardObserver = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: UIPasteboard.general, queue: .main
        ) { [weak self] _ in Task { @MainActor in await self?.captureForegroundChange() } }
        iCloudPolicyObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: NSUbiquitousKeyValueStore.default, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.reconcileICloudSettingsFromCloud() } }
        IOSAppDelegate.onCloudKitRemoteNotification = { [weak self] in await self?.handleRemoteNotification() ?? false }
    }

    deinit {
        if let o = intentObserver { NotificationCenter.default.removeObserver(o) }
        if let o = pasteboardObserver { NotificationCenter.default.removeObserver(o) }
        if let o = iCloudPolicyObserver { NotificationCenter.default.removeObserver(o) }
        statusPollTask?.cancel(); toastTask?.cancel(); copiedResetTask?.cancel()
    }

    // MARK: - Lifecycle & Foreground Sync

    func startIfNeeded() async {
        guard !hasStartedOnce else { return }
        hasStartedOnce = true
        await runForegroundSyncSequence(shouldReconnect: false, startInitialCoordinator: true)
        startStatusPolling()
    }

    func handleRemoteNotification() async -> Bool {
        guard syncPreferences.cloudKitEnabled else { return false }
        if !hasStartedOnce { hasStartedOnce = true; await startCurrentCoordinator(skipInitialCloudPull: true) }
        guard let active = cloudKitTransport else { return false }
        let report = try? await active.pullRecentWithReport(limit: Self.pullBatchLimit, userInitiated: false)
        let valid = filterRemoteEnvelopes(report?.envelopes ?? []).valid
        let batchImported = valid.isEmpty ? 0 : await coordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill).count
        let received = (report?.cloudKitCount ?? 0) > 0 || (report?.newKVSCount ?? 0) > 0 || batchImported > 0
        await reload(); await refreshRuntimeStatus()
        if received { WidgetCenter.shared.reloadAllTimelines() }
        return received
    }

    func handleScenePhaseChange(to newPhase: ScenePhase) {
        guard newPhase == .active else {
            if newPhase == .background { didEnterBackground = true }
            statusPollTask?.cancel(); statusPollTask = nil; return
        }
        guard hasStartedOnce else { return }
        reconcileICloudSettingsFromCloud(); startStatusPolling(); discardExpiredContent(); rebuildDerivedCollections()
        let returning = didEnterBackground; didEnterBackground = false
        Task { await runForegroundSyncSequence(shouldReconnect: returning && !isUploadingMedia, startInitialCoordinator: false) }
    }

    private func captureForegroundChange() async {
        guard hasStartedOnce, !isReconnecting, !isUnifiedPullInProgress, !isUploadingMedia else { return }
        let count = UIPasteboard.general.changeCount
        guard let pending = await capturePendingLocalPasteboardIfNeeded() else { return }
        await publishPendingLocalPasteboard(pending)
        isCapturingPasteboard = false
        await reload()
        if count != UIPasteboard.general.changeCount {
            Task { [weak self] in await self?.captureForegroundChange() }
        }
    }

    private func capturePendingLocalPasteboardIfNeeded() async -> PendingLocalPasteboard? {
        guard syncPreferences.autoCapture, UIApplication.shared.applicationState == .active,
              !isCapturingPasteboard, hasUnhandledLocalPasteboardChange() else { return nil }
        isCapturingPasteboard = true
        let pending = await snapshotLocalPasteboardIfChanged()
        if pending == nil { isCapturingPasteboard = false }
        return pending
    }

    private func runForegroundSyncSequence(shouldReconnect: Bool, startInitialCoordinator: Bool) async {
        let pending = await capturePendingLocalPasteboardIfNeeded()
        defer { isCapturingPasteboard = false }
        if startInitialCoordinator {
            await reload()
            lastAppliedCopy = try? await store.newestItems(limit: 1).first?.copyOrder
            await startCurrentCoordinator()
        }
        else if shouldReconnect { await reconnectTransports() }
        if let pending { await publishPendingLocalPasteboard(pending); isCapturingPasteboard = false }
        await broadcastItemsSavedByExtensions(); await reload(); await refreshRuntimeStatus()
    }

    private func broadcastItemsSavedByExtensions() async {
        guard !isBroadcastingExtensionItems else { return }
        isBroadcastingExtensionItems = true; defer { isBroadcastingExtensionItems = false }
        await coordinator.retryPendingHandoffs()
        let queue = PendingBroadcastQueue()
        for id in queue.pendingIDs() {
            if let r = try? await coordinator.broadcastStoredItem(id: id), !(r.realtimeChannelsUsed.isEmpty && !r.archivedToCloudKit) { queue.remove(id) }
        }
    }

    // MARK: - Filters, Thumbnails & Pull

    func selectCategory(_ category: ClipFilterCategory) {
        if selectedCategory != category { selectionFeedbackCount += 1; animate(ClipMotion.fluid) { selectedCategory = category } }
    }
    func selectDeviceFilter(_ filter: IOSDeviceFilter) {
        if selectedDeviceFilter != filter { selectionFeedbackCount += 1; animate(ClipMotion.fluid) { selectedDeviceFilter = filter } }
    }
    func count(for category: ClipFilterCategory) -> Int { cachedCategoryCounts[category] ?? 0 }
    func thumbnailSlot(for item: ClipItem) -> ThumbnailSlot { thumbnails.slot(for: item, store: mediaStore) }
    func cachedThumbnail(for item: ClipItem) -> UIImage? { thumbnails.cachedImage(for: item) }
    func resolveLocalMediaURL(for item: ClipItem) async -> URL? { item.canUseContent() ? await coordinator.ensureLocalMediaURL(for: item) : nil }
    private func prefetchVisibleMediaThumbnails() {
        for item in cachedVisibleHomeItems.prefix(20) where item.kind == .image || item.kind == .video { _ = thumbnailSlot(for: item) }
    }

    private func filterRemoteEnvelopes(_ envelopes: [SyncEnvelope]) -> (valid: [SyncEnvelope], otherRoomCount: Int) {
        let expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
        var otherRoomCount = 0
        let valid = envelopes.filter { env in
            guard env.senderDeviceID != deviceID else { return false }
            if let expectedRoom, env.roomID.lowercased() != expectedRoom { otherRoomCount += 1; return false }
            return true
        }
        return (valid, otherRoomCount)
    }

    func pullLatestFromDevices() {
        guard !isPulling else { return }
        Task { await performUnifiedPull(reconnectFirst: false, captureLocalFirst: false, userInitiated: true) }
    }

    private func performUnifiedPull(reconnectFirst: Bool, captureLocalFirst: Bool, userInitiated: Bool) async {
        guard !isPulling else { return }
        let pasteboardCount = UIPasteboard.general.changeCount
        animate(ClipMotion.tactile) { isPulling = true }; isUnifiedPullInProgress = true
        defer { isUnifiedPullInProgress = false; animate(ClipMotion.tactile) { isPulling = false } }

        if captureLocalFirst {
            let pending = await capturePendingLocalPasteboardIfNeeded()
            if reconnectFirst { await reconnectTransports(skipInitialCloudPull: true) }
            if let pending { await publishPendingLocalPasteboard(pending) }
            isCapturingPasteboard = false
        } else if reconnectFirst { await reconnectTransports(skipInitialCloudPull: true) }

        let before = try? await store.newestItems(limit: 1).first
        let activeCoord = coordinator, activeCloud = cloudKitTransport, creds = try? crypto.sessionCredentials()
        let relayClient = syncPreferences.relayClient(roomAuthToken: creds?.roomAuthToken)
        let (doLAN, myID, limit) = (syncPreferences.lanEnabled, deviceID, Self.pullBatchLimit)

        // The pull button asks for the current clipboard. Pull-to-refresh still imports history.
        if doLAN, !captureLocalFirst {
            let response = await activeCoord.requestLatestFromLAN(discoveryWait: .milliseconds(450))
            guard activeCoord === coordinator else { return }
            switch response {
            case .item(let latest):
                let copied = await writeRemoteItemToLocalPasteboard(latest, expectedCount: pasteboardCount,
                                                                     manual: true, previousOrder: before?.copyOrder)
                if copied { successFeedbackCount += 1 }
                let message = copied ? "已取回最新内容，可以粘贴" : "已更新历史，保留了本机剪贴板"
                showToast(message, systemImage: copied ? "checkmark" : "tray", tone: copied ? .success : .info)
                await reload()
                return
            case .empty:
                showToast("对方暂无可取回的内容", systemImage: "tray", tone: .info)
                return
            case .unavailable: break
            }
        }

        async let lanPull: Int = doLAN && captureLocalFirst ? await activeCoord.pullFromLANPeers(
            discoveryWait: reconnectFirst ? .milliseconds(500) : .milliseconds(350),
            responseTimeout: reconnectFirst ? .milliseconds(700) : .milliseconds(400)
        ) : 0
        async let relayPull: [SyncEnvelope] = {
            guard let relayClient, let creds else { return [] }
            return (try? await relayClient.fetchRecentEnvelopes(roomID: creds.roomID, deviceID: myID, roomAuthToken: creds.roomAuthToken, limit: limit)) ?? []
        }()
        async let cloudPull: (envelopes: [SyncEnvelope], error: String?) = {
            guard let activeCloud else { return ([], nil) }
            do { let r = try await activeCloud.pullRecentWithReport(limit: limit, userInitiated: userInitiated); return (r.envelopes, r.cloudKitError) }
            catch { return ([], error.localizedDescription) }
        }()

        let (lanImported, relayBatch, cloudResult) = await (lanPull, relayPull, cloudPull)
        guard activeCoord === coordinator, !Task.isCancelled else { return }
        let relayF = filterRemoteEnvelopes(relayBatch), cloudF = filterRemoteEnvelopes(cloudResult.envelopes)
        let relayItems = await activeCoord.handleIncomingBatch(relayF.valid, via: .relay, source: .backfill)
        let cloudItems = await activeCoord.handleIncomingBatch(cloudF.valid, via: .cloudKit, source: .backfill)
        guard activeCoord === coordinator else { return }
        let latest = try? await store.newestItems(limit: 1).first
        let imported = Set((relayItems + cloudItems).map(\.id)).count + lanImported
        let newCopy = latest.map { current in before.map { ClipItem.copiedEarlier($0, current) } ?? true } ?? false
        let isRemote = latest?.copiedByDeviceID != deviceID
        if newCopy, isRemote, let latest {
            let copied = await writeRemoteItemToLocalPasteboard(latest, expectedCount: pasteboardCount, manual: !captureLocalFirst)
            if copied { successFeedbackCount += 1 }
            showToast(copied ? "已取回最新内容，可以粘贴" : "已更新历史，保留了本机剪贴板",
                      systemImage: "arrow.down", tone: copied ? .success : .info)
        } else if imported > 0 {
            showToast("已更新剪存历史", systemImage: "checkmark", tone: .success)
        } else if relayF.otherRoomCount + cloudF.otherRoomCount > 0 {
            warningFeedbackCount += 1
            showToast("发现其他房间的记录，请核对配对信息", systemImage: "exclamationmark.triangle", tone: .warning)
        } else if syncPreferences.lanEnabled && !syncPreferences.relayEnabled && !syncPreferences.cloudKitEnabled && !runtimeStatus.lanConnected {
            warningFeedbackCount += 1; showToast("局域网暂未发现同房间设备，请确认对方已打开剪存", systemImage: "wifi.exclamationmark", tone: .warning)
        } else if cloudResult.error != nil && !syncPreferences.relayEnabled {
            warningFeedbackCount += 1; showToast("iCloud 拉取失败，可在 Debug 中查看详情", systemImage: "exclamationmark.triangle", tone: .warning)
        } else {
            selectionFeedbackCount += 1; showToast("暂无新内容", systemImage: "tray", tone: .info)
        }
        await reload()
        await refreshRuntimeStatus()
    }

    func handlePickedPhotoItems(_ pickerItems: [PhotosPickerItem]) {
        guard !pickerItems.isEmpty else { return }
        Task {
            animate(ClipMotion.tactile) { isUploadingMedia = true }
            defer { animate(ClipMotion.tactile) { isUploadingMedia = false } }
            for pickerItem in pickerItems {
                let isVideo = pickerItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                if isVideo, let picked = try? await pickerItem.loadTransferable(type: PickedMovieTransferable.self) {
                    defer { try? FileManager.default.removeItem(at: picked.url) }
                    guard ((try? picked.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= Self.maxVideoBytes else {
                        announceFailure("视频超过 50 MB 上限"); continue
                    }
                    guard let data = await Self.readFile(at: picked.url), !data.isEmpty else { announceFailure("无法读取所选视频"); continue }
                    showToast("正在加密同步视频…", systemImage: "lock", tone: .info)
                    let thumb = await ClipImageEncoding.videoThumbnail(for: picked.url), ext = picked.url.pathExtension.lowercased()
                    let report = try? await coordinator.captureLocalVideo(data, thumbnailData: thumb, fileName: "video.\(ext.isEmpty ? "mp4" : ext)",
                                                                          mimeType: ext == "mov" ? "video/quicktime" : "video/mp4")
                    await finishLocalCapture(report, syncedPrefix: "视频已同步", localOnly: "视频已保存到本地", cloudUnavailable: nil, symbol: "checkmark", refreshStatus: false)
                } else if let raw = try? await pickerItem.loadTransferable(type: Data.self),
                          let encoded = await Self.encodeForSync(data: raw, maxBytes: effectiveMaxImageBytes) {
                    showToast("正在加密同步图片…", systemImage: "lock", tone: .info)
                    let report = try? await coordinator.captureLocalImage(encoded.data, thumbnailData: encoded.thumbnail, fileName: encoded.fileName, mimeType: encoded.mimeType, forceBroadcast: true)
                    await finishLocalCapture(report, syncedPrefix: "图片已同步", localOnly: "图片已保存到本地", cloudUnavailable: "图片已保存到本地（同步暂不可用）", symbol: "checkmark")
                } else { announceFailure("无法读取所选项目") }
            }
            await reload(); await refreshRuntimeStatus()
        }
    }

    // MARK: - Preview, Big Bang, Copy, Pin & Delete

    func openMediaPreview(_ item: ClipItem, sourceFrame: CGRect? = nil) {
        guard item.canUseContent() else { return }
        let frame = sourceFrame ?? ThumbnailFrameRegistry.shared.frame(for: item.id)
        if let localName = item.localMediaFileName, mediaStore.exists(fileName: localName) {
            previewTarget = MediaPreviewTarget(item: item, fileURL: mediaStore.fileURL(for: localName), sourceFrame: frame); return
        }
        Task {
            showToast("正在准备\(item.kind == .video ? "视频" : "图片")…", systemImage: "arrow.down", tone: .info)
            guard let url = await coordinator.ensureLocalMediaURL(for: item), item.canUseContent() else {
                warningFeedbackCount += 1; showToast("媒体暂不可用或已过期", systemImage: "exclamationmark.triangle", tone: .warning); return
            }
            clearToast(); previewTarget = MediaPreviewTarget(item: item, fileURL: url, sourceFrame: frame); await reload()
        }
    }

    func openBigBang(for item: ClipItem) {
        guard item.canUseContent(), item.kind != .image, item.kind != .video,
              let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        bigBangItem = item
    }

    func copyBigBangText(_ text: String, from item: ClipItem, isFullCopy: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isFullCopy { copy(item, showBannerToast: true); return }
        writeStringToLocalPasteboard(text); lastLocalUserCopyAt = Date(); successFeedbackCount += 1
        guard !ClipItem.isExcludedSecretText(trimmed) else {
            currentLocalPasteboardHash = nil; showToast("已复制选中内容", systemImage: "checkmark", tone: .success); return
        }
        Task {
            let report = try? await coordinator.captureLocalText(text)
            if let h = report?.item.contentHash { currentLocalPasteboardHash = h }
            await reload(); await refreshRuntimeStatus()
            if let report, let label = formattedChannelNames(for: report) { showToast("已复制选中并同步（\(label)）", systemImage: "checkmark", tone: .success) }
            else { showToast("已复制选中内容", systemImage: "checkmark", tone: .success) }
        }
    }

    func handleTap(on item: ClipItem) { if item.kind == .video { openMediaPreview(item) } else { copy(item, showBannerToast: false) } }

    func copy(_ item: ClipItem, cleanURL: Bool = false, localOnly: Bool = true, silent: Bool = false, showBannerToast: Bool = true) {
        guard !item.isDeleted, item.canUseContent() else { return }
        let count = UIPasteboard.general.changeCount
        let source = coordinator
        historySelection = item.id
        pendingMediaWrite = nil
        Task {
            var imageData: Data?
            var text: String?
            if item.kind == .image {
                guard let url = await source.ensureLocalMediaURL(for: item), let loaded = await Self.readFile(at: url) else {
                    if !silent, historySelection == item.id { showToast("图片仍在下载，请稍后再试", systemImage: "arrow.down", tone: .info) }
                    return
                }
                imageData = loaded
            } else if let value = item.text {
                text = cleanURL && item.kind == .url ? ContentClassifier.cleanTrackingParameters(from: value) : value
            } else { return }
            guard let stored = try? await store.item(id: item.id, includeDeleted: false), stored.contentHash == item.contentHash,
                  historySelection == item.id, source === coordinator, UIApplication.shared.applicationState == .active,
                  UIPasteboard.general.changeCount == count else { return }
            guard ClipNestIntentHelper.writeToPasteboard(stored, text: text, imageData: imageData, localOnly: localOnly, expectedCount: count) else {
                if !silent { announceFailure("未能复制，请重试") }
                return
            }
            markPasteboardHandled()
            currentLocalPasteboardHash = stored.contentHash
            lastLocalUserCopyAt = Date()
            guard !silent else { return }
            successFeedbackCount += 1
            let title = cleanURL ? "已复制净化链接" : (imageData == nil ? "已复制" : "已复制图片")
            let subtitle: String?
            if cleanURL { subtitle = "已移除追踪参数" }
            else if item.kind == .url, let text { subtitle = ClipFormatting.extractedHost(from: text) }
            else if item.kind == .color { subtitle = text?.uppercased() }
            else { subtitle = item.formattedMediaSize ?? "已复制到本机剪贴板" }
            markRecentlyCopied(item.id, title: title, subtitle: subtitle)
            if showBannerToast { showToast(title, systemImage: "doc.on.doc", tone: .success) }
        }
    }

    func copyText(_ text: String, toastMessage: String = "已复制到本机剪贴板") {
        guard !text.isEmpty, !ClipItem.isExcludedSecretText(text) else { return }
        writeStringToLocalPasteboard(text)
        currentLocalPasteboardHash = nil
        successFeedbackCount += 1
        showToast(toastMessage, systemImage: "doc.on.doc", tone: .success)
    }

    private func markRecentlyCopied(_ itemID: UUID, title: String, subtitle: String?) {
        copiedResetTask?.cancel()
        animate(ClipMotion.fluid) { copyFeedback = ClipCopyFeedback(itemID: itemID, title: title, subtitle: subtitle) }
        copiedResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(960))
            if !Task.isCancelled, let self, self.copyFeedback?.itemID == itemID { self.animate(ClipMotion.fluid) { self.copyFeedback = nil } }
        }
    }

    func togglePin(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            var next = items; next[idx].isPinned.toggle(); next[idx].updatedAt = Date()
            animate(ClipMotion.fluid) { items = next }
        }
        Task { _ = try? await coordinator.togglePinAndSync(id: item.id); await reload() }
    }

    func delete(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1
        if copyFeedback?.itemID == item.id { copiedResetTask?.cancel(); animate(ClipMotion.gentle) { copyFeedback = nil } }
        if previewTarget?.item.id == item.id { animate(ClipMotion.gentle) { previewTarget = nil } }
        thumbnails.remove(item)
        if items.contains(where: { $0.id == item.id }) { let next = items.filter { $0.id != item.id }; animate(ClipMotion.reorder) { items = next } }
        Task { do { try await coordinator.deleteAndSync(id: item.id) } catch { announceFailure("删除失败，请重试") }; await reload() }
    }

    // MARK: - Pasteboard Management & Push

    private func writeStringToLocalPasteboard(_ text: String, extraOptions: [UIPasteboard.OptionsKey: Any] = [:]) {
        historySelection = nil
        pendingMediaWrite = nil
        lastLocalUserCopyAt = Date()
        var opts = extraOptions; opts[.localOnly] = true
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: opts)
        markPasteboardHandled()
    }

    private func canWrite(_ item: ClipItem, count: Int, manual: Bool) -> Bool {
        guard manual || syncPreferences.autoWriteRemoteToPasteboard, UIApplication.shared.applicationState == .active,
              !isCapturingPasteboard, !isUploadingMedia, !isReconnecting,
              UIPasteboard.general.changeCount == count,
              !UIPasteboard.general.contains(pasteboardTypes: ClipNestIntentHelper.protectedTypes),
              manual || !hasUnhandledLocalPasteboardChange() else { return false }
        return item.canApplyRemoteCopy(deviceID: deviceID, lastLocalCopy: manual ? nil : lastLocalUserCopyAt,
                                       lastApplied: lastAppliedCopy, manual: manual)
    }

    @discardableResult
    private func writeRemoteItemToLocalPasteboard(_ item: ClipItem, expectedCount: Int, manual: Bool = false,
                                                   previousOrder: String? = nil) async -> Bool {
        let source = coordinator
        guard item.kind != .video, item.kind != .file, canWrite(item, count: expectedCount, manual: manual),
              await source.isCurrentCopy(item, previousOrder: previousOrder), source === coordinator else { return false }
        var imageData: Data?
        if item.kind == .image {
            guard let name = item.localMediaFileName, let url = mediaStore.validatedURL(for: name) else {
                pendingMediaWrite = (item.id, item.copyOrder, expectedCount, manual)
                return false
            }
            imageData = await Self.readFile(at: url)
            guard imageData != nil, await source.isCurrentCopy(item, previousOrder: previousOrder) else { return false }
        }
        guard source === coordinator, canWrite(item, count: expectedCount, manual: manual),
              ClipNestIntentHelper.writeToPasteboard(item, imageData: imageData, expectedCount: expectedCount) else { return false }
        markPasteboardHandled()
        historySelection = nil
        lastAppliedCopy = item.copyOrder
        pendingMediaWrite = nil
        currentLocalPasteboardHash = item.contentHash
        await source.didApplyCopy(item)
        return true
    }

    private func hasUnhandledLocalPasteboardChange() -> Bool {
        let current = UIPasteboard.general.changeCount
        if let persisted = ClipNestIntentHelper.lastHandledPasteboardChangeCount() {
            if persisted > current { markPasteboardHandled(current); return false }
            if persisted > lastHandledPasteboardChangeCount { lastHandledPasteboardChangeCount = persisted }
        }
        if current < lastHandledPasteboardChangeCount || UIPasteboard.general.numberOfItems == 0 {
            markPasteboardHandled(current)
        }
        return current > 0 && current != lastHandledPasteboardChangeCount
    }

    private func markPasteboardHandled(_ count: Int = UIPasteboard.general.changeCount) {
        lastHandledPasteboardChangeCount = count; ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
    }

    private func snapshotLocalPasteboardIfChanged() async -> PendingLocalPasteboard? {
        guard syncPreferences.autoCapture, hasUnhandledLocalPasteboardChange() else { return nil }
        let pb = UIPasteboard.general, count = pb.changeCount
        if pb.contains(pasteboardTypes: ClipNestIntentHelper.protectedTypes) { markPasteboardHandled(count); lastLocalUserCopyAt = Date(); return nil }
        if pb.hasStrings || pb.hasURLs, let text = Self.readText(from: pb), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            markPasteboardHandled(count); lastLocalUserCopyAt = Date()
            return ClipItem.isExcludedSecretText(text) ? nil : .text(text, count)
        }
        if pb.hasImages {
            markPasteboardHandled(count); lastLocalUserCopyAt = Date()
            return await encodePasteboardImage(pb).map { .image($0, count) }
        }
        return nil
    }

    private func publishPendingLocalPasteboard(_ pending: PendingLocalPasteboard) async {
        switch pending {
        case .text(let text, let count):
            guard UIPasteboard.general.changeCount == count, syncPreferences.autoCapture else { return }
            let report = try? await coordinator.captureLocalText(text)
            await finishLocalCapture(report, syncedPrefix: "已同步", localOnly: nil, cloudUnavailable: "已保存到本地（iCloud 同步暂不可用）")
        case .image(let image, let count):
            guard UIPasteboard.general.changeCount == count, syncPreferences.autoCapture else { return }
            let report = try? await coordinator.captureLocalImage(image.data, thumbnailData: image.thumbnail,
                                                                 fileName: image.fileName, mimeType: image.mimeType)
            await finishLocalCapture(report, syncedPrefix: "图片已同步", localOnly: nil, cloudUnavailable: "图片已保存到本地（iCloud 同步暂不可用）")
        }
    }

    func pushCurrentPasteboard() {
        guard !isUploadingMedia else { return }
        Task {
            animate(ClipMotion.tactile) { isUploadingMedia = true }
            defer { animate(ClipMotion.tactile) { isUploadingMedia = false } }
            let pb = UIPasteboard.general, count = pb.changeCount
            guard !pb.contains(pasteboardTypes: ClipNestIntentHelper.protectedTypes) else {
                announceFailure("当前内容受保护，已跳过推送")
                return
            }
            if pb.hasStrings || pb.hasURLs, let text = Self.readText(from: pb), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard !ClipItem.isExcludedSecretText(text) else {
                    warningFeedbackCount += 1; showToast("检测到同步密钥，已忽略推送", systemImage: "exclamationmark.triangle", tone: .warning); return
                }
                markPasteboardHandled(count); lastLocalUserCopyAt = Date()
                let report = try? await coordinator.captureLocalText(text, forceBroadcast: true)
                await finishLocalCapture(report, syncedPrefix: "已推送剪贴板", localOnly: "已保存到本地", cloudUnavailable: "已保存到本地（云端暂不可用）",
                                         localSymbol: "checkmark", localHaptic: true, reloadFirst: true)
                return
            }
            if pb.hasImages {
                markPasteboardHandled(count); lastLocalUserCopyAt = Date()
                showToast("正在加密推送图片…", systemImage: "lock", tone: .info)
                guard let encoded = await encodePasteboardImage(pb) else {
                    announceFailure("无法读取剪贴板中的图片"); return
                }
                guard count == pb.changeCount else { announceFailure("剪贴板已变化，请重新推送"); return }
                let report = try? await coordinator.captureLocalImage(encoded.data, thumbnailData: encoded.thumbnail,
                                                                     fileName: encoded.fileName, mimeType: encoded.mimeType, forceBroadcast: true)
                await finishLocalCapture(report, syncedPrefix: "图片已推送", localOnly: "图片已保存到本地", cloudUnavailable: "图片已保存到本地（云端暂不可用）", reloadFirst: true)
                return
            }
            warningFeedbackCount += 1; showToast("当前系统剪贴板为空或未允许粘贴", systemImage: "exclamationmark.triangle", tone: .warning)
        }
    }

    // MARK: - Settings, Pairing & Diagnostics

    func applySyncPreferences(_ updated: IOSSyncPreferences) {
        let prev = syncPreferences; var sanitized = updated
        sanitized.relayURL = updated.relayURL.trimmingCharacters(in: .whitespacesAndNewlines); sanitized.save()
        if syncPreferences != sanitized { animate(ClipMotion.fluid) { syncPreferences = sanitized } }
        let cleanupChanged = prev.iCloudCleanupPolicy != sanitized.iCloudCleanupPolicy
        if cleanupChanged { sanitized.iCloudCleanupPolicy.saveAndSyncToICloud(targets: defaultsTargets) }
        if prev.relayURL != sanitized.relayURL { ICloudRelayURLSync.saveAndSyncToICloud(sanitized.relayURL, targets: defaultsTargets) }

        let transportsChanged = prev.lanEnabled != sanitized.lanEnabled || prev.lanPreferPeerToPeer != sanitized.lanPreferPeerToPeer
            || prev.relayEnabled != sanitized.relayEnabled || prev.relayURL != sanitized.relayURL || prev.cloudKitEnabled != sanitized.cloudKitEnabled
        guard transportsChanged else {
            if cleanupChanged { applyLocalOrDisabledCleanupPolicy(sanitized.iCloudCleanupPolicy) }
            showToast("设置已保存", systemImage: "checkmark", tone: .success); return
        }
        let invalidRelay = sanitized.relayEnabled && sanitized.normalizedRelayURL == nil
        restartCoordinator(with: sanitized, toast: invalidRelay ? "云中继地址须使用 wss:// 或 https://" : "同步已更新：\(sanitized.activeChannelsSummary)",
                           systemImage: invalidRelay ? "exclamationmark.triangle" : "checkmark", tone: invalidRelay ? .warning : .success)
    }

    func reconcileICloudSettingsFromCloud() {
        if let policy = ICloudCleanupPolicy.reconcileWithICloudKVS() { applyRemoteICloudCleanupPolicy(policy) }
        if let url = ICloudRelayURLSync.reconcileWithICloudKVS() { applyRemoteRelayURL(url) }
    }

    private func applyRemoteRelayURL(_ remoteURL: String) {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, syncPreferences.relayURL != trimmed else { return }
        syncPreferences.relayURL = trimmed
        if syncPreferences.relayEnabled { restartCoordinator(with: syncPreferences, toast: "已从 iCloud 同步云中继地址", systemImage: "icloud", tone: .info) }
    }

    private func applyRemoteICloudCleanupPolicy(_ policy: ICloudCleanupPolicy) {
        guard syncPreferences.iCloudCleanupPolicy != policy else { return }
        syncPreferences.iCloudCleanupPolicy = policy; applyLocalOrDisabledCleanupPolicy(policy)
    }

    private func applyLocalOrDisabledCleanupPolicy(_ policy: ICloudCleanupPolicy) {
        if let active = cloudKitTransport {
            Task {
                if await active.currentCleanupPolicy() != policy { await active.updateCleanupPolicy(policy, triggerImmediateCleanup: false) }
                await refreshRuntimeStatus()
            }
        } else { iCloudDiagnostics = disabledICloudDiagnostics(for: policy) }
    }

    func runICloudCleanupNow(policy: ICloudCleanupPolicy) async -> ICloudCleanupReport? {
        guard policy.isEnabled else { return nil }
        let changed = syncPreferences.iCloudCleanupPolicy != policy
        syncPreferences.iCloudCleanupPolicy = policy; syncPreferences.save()
        if changed { policy.saveAndSyncToICloud(targets: defaultsTargets) }
        if let active = cloudKitTransport {
            await active.updateCleanupPolicy(policy, triggerImmediateCleanup: false)
            let report = await active.runCleanupNow(); await refreshRuntimeStatus(); return report
        }
        let temp = CloudKitTransport(cleanupPolicy: policy); try? await temp.start()
        let report = await temp.runCleanupNow(); iCloudDiagnostics = await temp.diagnostics(); await temp.stop()
        return report
    }

    func copySyncKeyToPasteboard() {
        guard let b64 = try? crypto.exportMasterKeyBase64() else {
            warningFeedbackCount += 1; showToast("导出同步密钥失败", systemImage: "exclamationmark.triangle", tone: .warning); return
        }
        writeStringToLocalPasteboard(ClipItem.syncKeyPrefix + b64, extraOptions: [.expirationDate: Date().addingTimeInterval(ClipItem.syncKeyPasteboardLifetime)])
        currentLocalPasteboardHash = nil; successFeedbackCount += 1
        showToast("已复制同步密钥，请在 2 分钟内到其他设备导入", systemImage: "key", tone: .success)
    }

    func copyRoomFingerprint() {
        writeStringToLocalPasteboard(roomFingerprint); currentLocalPasteboardHash = nil; successFeedbackCount += 1
        showToast("已复制房间指纹 \(roomFingerprint)", systemImage: "doc.on.doc", tone: .success)
    }

    @discardableResult
    func importSyncKey(from text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("clipnest-pair:") { return importPairingURI(trimmed) }
        let payload = ClipItem.isExcludedSecretText(trimmed) ? String(trimmed.dropFirst(ClipItem.syncKeyPrefix.count)) : trimmed
        do { try crypto.importMasterKeyBase64(payload); finishKeyUpdate(prefs: syncPreferences, toastPrefix: "已导入密钥", systemImage: "key"); return true }
        catch { announceFailure("同步密钥格式无效"); return false }
    }

    func makePairingURI() -> String {
        syncPreferences.pairingURI(crypto: crypto, deviceName: deviceName) ?? ""
    }

    @discardableResult
    func importPairingURI(_ rawURI: String) -> Bool {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasPrefix("clipnest-key:") { return importSyncKey(from: trimmed) }
        do {
            let payload = try QRPairingCodec.decode(trimmed)
            try crypto.importMasterKeyBase64(payload.masterKey.base64EncodedString())
            var updated = syncPreferences
            if let relayURL = payload.relayURL, !relayURL.isEmpty { updated.relayURL = relayURL; updated.relayEnabled = true; updated.save(); syncPreferences = updated }
            finishKeyUpdate(prefs: updated, toastPrefix: "扫码配对成功", systemImage: "qrcode"); return true
        } catch { announceFailure("配对二维码无效"); return false }
    }

    @discardableResult
    func applyPassphrase(_ passphrase: String) async -> String? {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            let msg = "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符"; announceFailure(msg); return msg
        }
        let activeCrypto = crypto
        showToast("正在安全派生密钥…", systemImage: "lock", tone: .info)
        do { try await Task.detached(priority: .userInitiated) { try activeCrypto.applyPassphrase(trimmed) }.value }
        catch { let msg = "设置同步口令失败"; announceFailure(msg); return msg }
        finishKeyUpdate(prefs: syncPreferences, toastPrefix: "口令已生效", systemImage: "lock")
        return nil
    }

    private func finishKeyUpdate(prefs: IOSSyncPreferences, toastPrefix: String, systemImage: String) {
        pendingMediaWrite = nil
        lastAppliedCopy = nil
        CloudKitTransport.clearStoredChangeToken(); roomFingerprint = crypto.roomFingerprint()
        if keyMismatchWarning { animate(ClipMotion.fluid) { keyMismatchWarning = false } }
        successFeedbackCount += 1
        restartCoordinator(with: prefs, toast: "\(toastPrefix) · 房间 \(roomFingerprint)", systemImage: systemImage, tone: .success)
    }

    func openAppSettings() { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }

    func reload(forSearch query: String? = nil) async {
        let requested = query ?? searchText
        guard !Task.isCancelled, requested == searchText else { return }
        async let fetchedItems = try? await coordinator.recentItems(limit: 500, query: requested.isEmpty ? nil : requested, pinnedOnly: false)
        async let fetchedDevices = try? await store.listDevices()
        let (refreshedItems, refreshedDevices) = await (fetchedItems, fetchedDevices)
        guard !Task.isCancelled else { return }
        if let refreshedDevices, knownDevices != refreshedDevices { animate(ClipMotion.fluid) { knownDevices = refreshedDevices } }
        if let refreshedItems, requested == searchText {
            let now = Date(), next = refreshedItems.filter { $0.canUseContent(at: now) }
            if items != next { animate(query != nil ? ClipMotion.fluid : ClipMotion.reorder) { items = next } }
            hasLoadedOnce = true; prefetchVisibleMediaThumbnails()
        }
        if query == nil { WidgetCenter.shared.reloadAllTimelines() }
    }

    func refresh() async { await performUnifiedPull(reconnectFirst: true, captureLocalFirst: true, userInitiated: true) }

    func refreshRuntimeStatus() async {
        let nextStatus = await coordinator.runtimeStatus()
        if runtimeStatus != nextStatus { animate(ClipMotion.gentle) { runtimeStatus = nextStatus } }
        let nextFP = crypto.roomFingerprint()
        if roomFingerprint != nextFP { animate(ClipMotion.gentle) { roomFingerprint = nextFP } }
        let nextDiag = if let active = cloudKitTransport { await active.diagnostics() } else { disabledICloudDiagnostics(for: syncPreferences.iCloudCleanupPolicy) }
        if iCloudDiagnostics != nextDiag { iCloudDiagnostics = nextDiag }
    }

    func copyICloudDiagnostics() {
        let lanIface = runtimeStatus.lanDetails.interfaceNames.isEmpty ? "" : " [\(runtimeStatus.lanDetails.interfaceNames.joined(separator: ", "))]"
        let lanDesc = runtimeStatus.lanConnected ? "\(runtimeStatus.lanDetails.detailLabel)（\(runtimeStatus.lanDetails.readyPeerCount) 台\(lanIface)）" : (syncPreferences.lanEnabled ? "等待设备" : "已关闭")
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
        writeStringToLocalPasteboard(text); currentLocalPasteboardHash = nil; lastLocalUserCopyAt = Date(); successFeedbackCount += 1
        showToast("已复制调试信息", systemImage: "doc.on.doc", tone: .success)
    }

    // MARK: - Coordinator Lifecycle & Remote Events

    private func swapCoordinator(with prefs: IOSSyncPreferences) -> SyncCoordinator {
        let prev = coordinator
        pendingMediaWrite = nil
        (coordinator, cloudKitTransport) = prefs.makeCoordinator(deviceID: deviceID, deviceName: deviceName, store: store, mediaStore: mediaStore, crypto: crypto)
        return prev
    }

    private func reconnectTransports(skipInitialCloudPull: Bool = false) async {
        if !syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled,
           let active = cloudKitTransport, await active.isAvailable() {
            if !skipInitialCloudPull {
                if let report = try? await active.pullRecentWithReport(limit: Self.pullBatchLimit, userInitiated: false), !report.envelopes.isEmpty {
                    let valid = filterRemoteEnvelopes(report.envelopes).valid
                    if !valid.isEmpty { _ = await coordinator.handleIncomingBatch(valid, via: .cloudKit, source: .backfill) }
                }
                await reload(); await refreshRuntimeStatus()
            }
            return
        }
        isReconnecting = true; defer { isReconnecting = false }
        let prev = swapCoordinator(with: syncPreferences)
        await prev.stop(); await startCurrentCoordinator(skipInitialCloudPull: skipInitialCloudPull)
    }

    private func restartCoordinator(with prefs: IOSSyncPreferences, toast message: String, systemImage: String, tone: ToastBanner.Tone) {
        let prev = swapCoordinator(with: prefs)
        showToast(message, systemImage: systemImage, tone: tone)
        Task { await prev.stop(); await startCurrentCoordinator(); await reload(); await refreshRuntimeStatus() }
    }

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3)); await self?.refreshRuntimeStatus() }
        }
    }

    private func startCurrentCoordinator(skipInitialCloudPull: Bool = false) async {
        let activeCoord = coordinator, activeCloud = cloudKitTransport
        await activeCoord.setOnRemoteItemReceivedWithSource { [weak self, weak activeCoord] item, channel, source in
            guard let self, await self.coordinator === activeCoord else { return }
            await self.handleRemoteItem(item, via: channel, source: source)
        }
        await activeCoord.setOnDiagnosticEvent { [weak self, weak activeCoord] event in
            guard let self, await self.coordinator === activeCoord else { return }
            await self.handleDiagnosticEvent(event)
        }
        if let activeCloud {
            await activeCloud.setOnCleanupPolicySynced { [weak self] p in await MainActor.run { self?.applyRemoteICloudCleanupPolicy(p) } }
            await activeCloud.setOnRelayURLSynced { [weak self] u in await MainActor.run { self?.applyRemoteRelayURL(u) } }
        }
        await activeCoord.start()
        if let activeCloud, !skipInitialCloudPull {
            Task { [weak self] in
                guard let self else { return }
                let envelopes = (try? await activeCloud.pullRecent(limit: Self.pullBatchLimit, userInitiated: false)) ?? []
                let valid = self.filterRemoteEnvelopes(envelopes).valid
                if !valid.isEmpty { _ = await activeCoord.handleIncomingBatch(valid, via: .cloudKit, source: .backfill) }
                await self.reload(); await self.refreshRuntimeStatus()
            }
        }
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            if !keyMismatchWarning { animate(ClipMotion.fluid) { keyMismatchWarning = true } }
            warningFeedbackCount += 1; showToast("设备密钥不一致，请在设置中统一口令", systemImage: "exclamationmark.triangle", tone: .warning)
        case .mediaReady(let itemID, let localFileName):
            await reload()
            guard let pending = pendingMediaWrite, pending.id == itemID,
                  let item = try? await store.item(id: itemID, includeDeleted: false),
                  item.copyOrder == pending.order, item.localMediaFileName == localFileName else { return }
            pendingMediaWrite = nil
            if await writeRemoteItemToLocalPasteboard(item, expectedCount: pending.count, manual: pending.manual) {
                successFeedbackCount += 1
                showToast("已取回图片，可以粘贴", systemImage: "photo", tone: .success)
            }
        case .mediaTransferFailed(let id, let reason):
            if pendingMediaWrite?.id == id { pendingMediaWrite = nil }
            warningFeedbackCount += 1
            showToast("媒体同步失败：\(reason)", systemImage: "exclamationmark.triangle", tone: .warning)
        case .ocrCompleted: await reload()
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind, source: SyncReceiveSource) async {
        if item.isDeleted {
            if pendingMediaWrite?.id == item.id { pendingMediaWrite = nil }
            if !isUnifiedPullInProgress { await reload() }
            return
        }
        guard item.canUseContent() else { return }
        if keyMismatchWarning { animate(ClipMotion.fluid) { keyMismatchWarning = false } }
        if isUnifiedPullInProgress && source == .backfill { return }
        let count = UIPasteboard.general.changeCount
        let applied = await writeRemoteItemToLocalPasteboard(item, expectedCount: count)
        if applied {
            successFeedbackCount += 1
            showToast("已通过\(channel.displayName)接收，可以粘贴", systemImage: item.kind == .image ? "photo" : "arrow.down", tone: .success)
        } else if source == .realtime, UIApplication.shared.applicationState == .active {
            let message = pendingMediaWrite?.id == item.id ? "正在下载图片…" : "已同步到历史，保留了本机剪贴板"
            showToast(message, systemImage: item.kind == .video ? "video" : "tray", tone: .info)
        }
        if !applied, pendingMediaWrite?.order != item.copyOrder {
            lastAppliedCopy = max(lastAppliedCopy ?? "", item.copyOrder)
        }
        Task { await reload(); await refreshRuntimeStatus() }
    }

    // MARK: - Toasts & Off-Main-Actor Media Helpers

    private func finishLocalCapture(
        _ report: SyncDeliveryReport?, syncedPrefix: String, localOnly: String?, cloudUnavailable: String?,
        symbol: String = "arrow.up", localSymbol: String = "tray.and.arrow.down",
        localHaptic: Bool = false, reloadFirst: Bool = false, refreshStatus: Bool = true
    ) async {
        if let h = report?.item.contentHash { currentLocalPasteboardHash = h }
        if reloadFirst { await reload() }
        if refreshStatus { await refreshRuntimeStatus() }
        if let report, let label = formattedChannelNames(for: report) {
            successFeedbackCount += 1; showToast("\(syncedPrefix)（\(label)）", systemImage: symbol, tone: .success)
        } else if report == nil {
            announceFailure()
        } else if let cloudMsg = cloudUnavailable, report?.cloudError != nil {
            warningFeedbackCount += 1; showToast(cloudMsg, systemImage: "exclamationmark.triangle", tone: .warning)
        } else if let localOnly {
            if localHaptic { selectionFeedbackCount += 1 }
            showToast(localOnly, systemImage: localSymbol, tone: .info)
        }
    }

    private func clearToast() { toastTask?.cancel(); if toast != nil { animate(ClipMotion.fluid) { toast = nil } } }
    private func announceFailure(_ message: String = "保存失败，请重试") { warningFeedbackCount += 1; showToast(message, systemImage: "exclamationmark.triangle", tone: .warning) }

    private func showToast(_ message: String, systemImage: String, tone: ToastBanner.Tone) {
        toastTask?.cancel(); AccessibilityNotification.Announcement(message).post()
        let next = ToastBanner(message: message, systemImage: systemImage, tone: tone)
        animate(ClipMotion.fluid) { toast = next }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled, let self, self.toast?.id == next.id { self.animate(ClipMotion.fluid) { self.toast = nil } }
        }
    }

    private func encodePasteboardImage(_ board: UIPasteboard) async -> EncodedImage? {
        for type in [UTType.png, .jpeg] {
            if let raw = board.data(forPasteboardType: type.identifier) {
                return await Self.encodeForSync(data: raw, maxBytes: effectiveMaxImageBytes)
            }
        }
        guard let image = board.image else { return nil }
        let maxBytes = effectiveMaxImageBytes
        return await Task.detached(priority: .userInitiated) { Self.compress(image, maxBytes: maxBytes) }.value
    }

    private nonisolated static func compress(_ image: UIImage, maxBytes: Int) -> EncodedImage? {
        guard let jpeg = ClipImageEncoding.jpegData(from: image, maxBytes: maxBytes) else { return nil }
        return EncodedImage(data: jpeg, thumbnail: ClipImageEncoding.thumbnailJPEGData(from: image), fileName: "image.jpg", mimeType: "image/jpeg")
    }

    private nonisolated static func encodeForSync(data: Data, maxBytes: Int) async -> EncodedImage? {
        await Task.detached(priority: .userInitiated) {
            if let raw = ClipImageEncoding.originalImage(data, fileName: "image", maxBytes: maxBytes) {
                return EncodedImage(data: raw.data, thumbnail: raw.thumbnail, fileName: raw.fileName, mimeType: raw.mimeType)
            }
            guard let image = UIImage(data: data) else { return nil }
            return compress(image, maxBytes: maxBytes)
        }.value
    }

    private nonisolated static func readFile(at url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url, options: .mappedIfSafe) }.value
    }
    private static func readText(from pasteboard: UIPasteboard) -> String? {
        if pasteboard.hasStrings { return pasteboard.string }
        guard pasteboard.hasURLs, let url = pasteboard.url, !url.isFileURL else { return nil }
        return url.absoluteString
    }
}
