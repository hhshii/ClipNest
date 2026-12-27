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
    private static let confidentialPasteboardTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
    private static let maxBackfillAutoWriteAge: TimeInterval = 120, pullBatchLimit = 8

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
    @ObservationIgnored private var isCapturingPasteboard = false
    @ObservationIgnored private var isBroadcastingExtensionItems = false
    @ObservationIgnored private var isUnifiedPullInProgress = false
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var hasStartedOnce = false
    @ObservationIgnored private var didEnterBackground = false

    private enum PendingLocalPasteboard { case text(String, Int), image(Data, Data?, Int) }

    private var defaultsTargets: [UserDefaults] { [UserDefaults.standard, UserDefaults(suiteName: AppGroupConfig.appGroupID)].compactMap { $0 } }
    private var effectiveMaxImageBytes: Int {
        (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled) ? CloudKitTransport.maxKVSRawImageBytes : Self.maxImageBytes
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
        filtered.sort { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.updatedAt > $1.updatedAt }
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
        iCloudPolicyObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: NSUbiquitousKeyValueStore.default, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.reconcileICloudSettingsFromCloud() } }
        IOSAppDelegate.onCloudKitRemoteNotification = { [weak self] in await self?.handleRemoteNotification() ?? false }
    }

    deinit {
        if let o = intentObserver { NotificationCenter.default.removeObserver(o) }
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

    private func capturePendingLocalPasteboardIfNeeded() async -> PendingLocalPasteboard? {
        guard hasUnhandledLocalPasteboardChange() else { return nil }
        isCapturingPasteboard = true
        let pending = await snapshotLocalPasteboardIfChanged()
        if pending == nil { isCapturingPasteboard = false }
        return pending
    }

    private func runForegroundSyncSequence(shouldReconnect: Bool, startInitialCoordinator: Bool) async {
        let pending = await capturePendingLocalPasteboardIfNeeded()
        defer { isCapturingPasteboard = false }
        if startInitialCoordinator { await reload(); await startCurrentCoordinator() }
        else if shouldReconnect { await reconnectTransports() }
        if let pending { await publishPendingLocalPasteboard(pending); isCapturingPasteboard = false }
        await broadcastItemsSavedByExtensions(); await reload(); await refreshRuntimeStatus()
    }

    private func broadcastItemsSavedByExtensions() async {
        guard !isBroadcastingExtensionItems else { return }
        isBroadcastingExtensionItems = true; defer { isBroadcastingExtensionItems = false }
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
        let startedAt = ContinuousClock.now
        animate(ClipMotion.tactile) { isPulling = true }; isUnifiedPullInProgress = true
        defer { isUnifiedPullInProgress = false; animate(ClipMotion.tactile) { isPulling = false } }

        if captureLocalFirst {
            let pending = await capturePendingLocalPasteboardIfNeeded()
            if reconnectFirst { await reconnectTransports(skipInitialCloudPull: true) }
            if let pending { await publishPendingLocalPasteboard(pending) }
            isCapturingPasteboard = false
        } else if reconnectFirst { await reconnectTransports(skipInitialCloudPull: true) }

        let beforeIDs = Set(items.map(\.id)), beforeUpdated = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.updatedAt) })
        let activeCoord = coordinator, activeCloud = cloudKitTransport, creds = try? crypto.sessionCredentials()
        let relayClient = syncPreferences.relayClient(roomAuthToken: creds?.roomAuthToken)
        let (doLAN, myID, limit) = (syncPreferences.lanEnabled, deviceID, Self.pullBatchLimit)

        async let lanPull: Int = doLAN ? await activeCoord.pullFromLANPeers(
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
        let relayF = filterRemoteEnvelopes(relayBatch), cloudF = filterRemoteEnvelopes(cloudResult.envelopes)
        if !relayF.valid.isEmpty { _ = await activeCoord.handleIncomingBatch(relayF.valid, via: .relay, source: .backfill) }
        if !cloudF.valid.isEmpty { _ = await activeCoord.handleIncomingBatch(cloudF.valid, via: .cloudKit, source: .backfill) }
        await reload(); await refreshRuntimeStatus()

        let elapsed = ContinuousClock.now - startedAt
        if elapsed < .milliseconds(260) { try? await Task.sleep(for: .milliseconds(260) - elapsed) }

        let newlyImported = items.filter { item in
            item.originDeviceID != deviceID && (!beforeIDs.contains(item.id) || (beforeUpdated[item.id].map { item.updatedAt > $0 } ?? false))
        }
        let importedCount = max(lanImported, newlyImported.count)
        let newestImported = newlyImported.max(by: { $0.createdAt < $1.createdAt })
        let latestRemote = items.filter { $0.originDeviceID != deviceID }.max(by: { $0.createdAt < $1.createdAt })

        if importedCount > 0 {
            let name = newestImported?.originDeviceName ?? latestRemote?.originDeviceName
            let suffix = (name?.isEmpty == false) ? "（来自 \(name!)）" : ""
            var copied = false
            if let cand = newestImported ?? latestRemote, cand.kind != .video,
               shouldAutoWriteRemoteItemToPasteboard(cand, source: .backfill, isManualPull: userInitiated) {
                copied = await writeRemoteItemToLocalPasteboard(cand)
            }
            successFeedbackCount += 1
            showToast(copied ? "已拉取 \(importedCount) 条\(suffix) · 最新 1 条已复制" : "已同步 \(importedCount) 条历史\(suffix)（保留本机剪贴板）",
                      systemImage: "arrow.down", tone: copied ? .success : .info)
        } else if relayF.otherRoomCount + cloudF.otherRoomCount > 0 {
            warningFeedbackCount += 1; showToast("发现新记录，但房间指纹不一致（本机 \(roomFingerprint)）", systemImage: "exclamationmark.triangle", tone: .warning)
        } else if let latestRemote {
            if latestRemote.kind != .video, currentLocalPasteboardHash != latestRemote.contentHash,
               shouldAutoWriteRemoteItemToPasteboard(latestRemote, source: .backfill, isManualPull: userInitiated),
               await writeRemoteItemToLocalPasteboard(latestRemote) {
                successFeedbackCount += 1; showToast("已是最新 · 最新 1 条已复制", systemImage: "checkmark", tone: .success)
            } else { selectionFeedbackCount += 1; showToast("已是最新", systemImage: "checkmark", tone: .info) }
        } else if syncPreferences.lanEnabled && !syncPreferences.relayEnabled && !syncPreferences.cloudKitEnabled && !runtimeStatus.lanConnected {
            warningFeedbackCount += 1; showToast("局域网暂未发现同房间设备，请确认对方已打开剪存", systemImage: "wifi.exclamationmark", tone: .warning)
        } else if cloudResult.error != nil && !syncPreferences.relayEnabled {
            warningFeedbackCount += 1; showToast("iCloud 拉取失败，可在 Debug 中查看详情", systemImage: "exclamationmark.triangle", tone: .warning)
        } else {
            selectionFeedbackCount += 1; showToast("暂未收到其他设备的新记录", systemImage: "tray", tone: .info)
        }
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
                    let report = try? await coordinator.captureLocalImage(encoded.jpeg, thumbnailData: encoded.thumbnail, fileName: "photo.jpg", mimeType: "image/jpeg", forceBroadcast: true)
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
        _ = localOnly; guard item.canUseContent() else { return }
        if item.kind == .image {
            Task {
                if let url = await coordinator.ensureLocalMediaURL(for: item), let image = await Self.loadUIImage(at: url), item.canUseContent() {
                    await commitItemToLocalPasteboard(item, image: image)
                    if !silent {
                        lastLocalUserCopyAt = Date(); successFeedbackCount += 1
                        markRecentlyCopied(item.id, title: "已复制图片", subtitle: item.formattedMediaSize ?? "已复制到本机剪贴板")
                        if showBannerToast { showToast("已复制到本机剪贴板", systemImage: "doc.on.doc", tone: .success) }
                    }
                } else if !silent { showToast("图片正在加载中…", systemImage: "arrow.down", tone: .info) }
            }
            return
        }
        guard var text = item.text else { return }
        if cleanURL && item.kind == .url { text = ContentClassifier.cleanTrackingParameters(from: text) }
        guard item.canUseContent(), !ClipItem.isExcludedSecretText(text) else { return }
        let finalText = text
        Task {
            if cleanURL && finalText != item.text {
                await coordinator.suppressLocalEcho(contentHash: ClipItem.computeHash(kind: item.kind, text: finalText, payloadData: nil), normalizedText: finalText)
            }
            guard item.canUseContent() else { return }
            await commitItemToLocalPasteboard(item, text: finalText)
            if !silent {
                lastLocalUserCopyAt = Date(); successFeedbackCount += 1
                let sub: String? = cleanURL ? "已移除追踪参数"
                    : (item.kind == .url ? ClipFormatting.extractedHost(from: finalText) : (item.kind == .color ? finalText.uppercased() : "已复制到本机剪贴板"))
                markRecentlyCopied(item.id, title: cleanURL ? "已复制净化链接" : "已复制", subtitle: sub)
                if showBannerToast { showToast(cleanURL ? "已复制净化链接" : "已复制到本机剪贴板", systemImage: "doc.on.doc", tone: .success) }
            }
        }
    }

    func copyText(_ text: String, toastMessage: String = "已复制到本机剪贴板") {
        guard !text.isEmpty, !ClipItem.isExcludedSecretText(text) else { return }
        let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        Task {
            await coordinator.suppressLocalEcho(contentHash: hash, normalizedText: text)
            writeStringToLocalPasteboard(text); currentLocalPasteboardHash = nil; lastLocalUserCopyAt = Date(); successFeedbackCount += 1
            showToast(toastMessage, systemImage: "doc.on.doc", tone: .success)
        }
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
        var opts = extraOptions; opts[.localOnly] = true
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: opts)
        markPasteboardHandled()
    }

    private func commitItemToLocalPasteboard(_ item: ClipItem, text: String? = nil, image: UIImage? = nil) async {
        await coordinator.suppressLocalEcho(for: item)
        if let image { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true]); markPasteboardHandled() }
        else if let text { writeStringToLocalPasteboard(text) }
        currentLocalPasteboardHash = item.contentHash
    }

    @discardableResult
    private func writeRemoteItemToLocalPasteboard(_ item: ClipItem) async -> Bool {
        guard item.canUseContent() else { return false }
        if item.kind == .image {
            guard let url = await coordinator.ensureLocalMediaURL(for: item), let img = await Self.loadUIImage(at: url), item.canUseContent() else { return false }
            await commitItemToLocalPasteboard(item, image: img); return true
        }
        guard let text = item.text, !ClipItem.isExcludedSecretText(text) else { return false }
        await commitItemToLocalPasteboard(item, text: text); return true
    }

    private func hasUnhandledLocalPasteboardChange() -> Bool {
        let current = UIPasteboard.general.changeCount
        if let persisted = ClipNestIntentHelper.lastHandledPasteboardChangeCount() {
            if persisted > current { markPasteboardHandled(current); return false }
            if persisted > lastHandledPasteboardChangeCount { lastHandledPasteboardChangeCount = persisted }
        }
        if current < lastHandledPasteboardChangeCount { markPasteboardHandled(current) }
        return current > 0 && current != lastHandledPasteboardChangeCount
    }

    private func markPasteboardHandled(_ count: Int = UIPasteboard.general.changeCount) {
        lastHandledPasteboardChangeCount = count; ClipNestIntentHelper.markPasteboardChangeCountHandled(count)
    }

    private func shouldAutoWriteRemoteItemToPasteboard(_ item: ClipItem, source: SyncReceiveSource, isManualPull: Bool = false) -> Bool {
        guard syncPreferences.autoWriteRemoteToPasteboard, UIApplication.shared.applicationState == .active,
              !isCapturingPasteboard, !isUploadingMedia, !isReconnecting, !hasUnhandledLocalPasteboardChange() else { return false }
        if let localAt = lastLocalUserCopyAt, item.createdAt < localAt { return false }
        let newest = items.max(by: { $0.createdAt < $1.createdAt })
        if source == .backfill && !isManualPull {
            guard Date().timeIntervalSince(item.createdAt) <= Self.maxBackfillAutoWriteAge else { return false }
            if let newest, newest.id != item.id, item.createdAt <= newest.createdAt { return false }
        } else if let newest, newest.id != item.id, item.createdAt < newest.createdAt { return false }
        return true
    }

    private func snapshotLocalPasteboardIfChanged() async -> PendingLocalPasteboard? {
        guard syncPreferences.autoCapture, hasUnhandledLocalPasteboardChange() else { return nil }
        let pb = UIPasteboard.general, count = pb.changeCount
        if pb.contains(pasteboardTypes: Self.confidentialPasteboardTypes) { markPasteboardHandled(count); lastLocalUserCopyAt = Date(); return nil }
        if pb.hasStrings || pb.hasURLs, let text = Self.readText(from: pb), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            markPasteboardHandled(count); lastLocalUserCopyAt = Date()
            return ClipItem.isExcludedSecretText(text) ? nil : .text(text, count)
        }
        if pb.hasImages, let image = pb.image {
            markPasteboardHandled(count); lastLocalUserCopyAt = Date()
            return (await Self.encodeForSync(image, maxBytes: effectiveMaxImageBytes)).map { .image($0.jpeg, $0.thumbnail, count) }
        }
        return nil
    }

    private func publishPendingLocalPasteboard(_ pending: PendingLocalPasteboard) async {
        switch pending {
        case .text(let text, _):
            let report = try? await coordinator.captureLocalText(text)
            await finishLocalCapture(report, syncedPrefix: "已同步", localOnly: nil, cloudUnavailable: "已保存到本地（iCloud 同步暂不可用）")
        case .image(let data, let thumb, _):
            let report = try? await coordinator.captureLocalImage(data, thumbnailData: thumb, fileName: "clipboard.jpg")
            await finishLocalCapture(report, syncedPrefix: "图片已同步", localOnly: nil, cloudUnavailable: "图片已保存到本地（iCloud 同步暂不可用）")
        }
    }

    func pushCurrentPasteboard() {
        guard !isUploadingMedia else { return }
        Task {
            animate(ClipMotion.tactile) { isUploadingMedia = true }
            defer { animate(ClipMotion.tactile) { isUploadingMedia = false } }
            let pb = UIPasteboard.general, count = pb.changeCount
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
            if pb.hasImages, let image = pb.image {
                markPasteboardHandled(count); lastLocalUserCopyAt = Date()
                showToast("正在加密推送图片…", systemImage: "lock", tone: .info)
                guard let encoded = await Self.encodeForSync(image, maxBytes: effectiveMaxImageBytes) else {
                    announceFailure("无法读取剪贴板中的图片"); return
                }
                let report = try? await coordinator.captureLocalImage(encoded.jpeg, thumbnailData: encoded.thumbnail, fileName: "clipboard.jpg", forceBroadcast: true)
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
        guard let b64 = try? crypto.exportMasterKeyBase64(), let keyData = Data(base64Encoded: b64) else { return "" }
        return (try? QRPairingCodec.encode(QRPairingPayload(masterKey: keyData, relayURL: syncPreferences.normalizedRelayURL?.absoluteString, deviceName: deviceName))) ?? ""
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
        await activeCoord.setOnRemoteItemReceivedWithSource { [weak self] in await self?.handleRemoteItem($0, via: $1, source: $2) }
        await activeCoord.setOnDiagnosticEvent { [weak self] in await self?.handleDiagnosticEvent($0) }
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
            guard let item = items.first(where: { $0.id == itemID }), item.canUseContent(), item.localMediaFileName == localFileName else { return }
            if items.max(by: { $0.createdAt < $1.createdAt })?.id == itemID,
               shouldAutoWriteRemoteItemToPasteboard(item, source: .backfill),
               let image = await Self.loadUIImage(fileName: localFileName, from: mediaStore), item.canUseContent() {
                await commitItemToLocalPasteboard(item, image: image)
            }
            guard item.canUseContent() else { return }
            successFeedbackCount += 1; showToast("远程媒体已就绪", systemImage: "checkmark", tone: .success)
        case .mediaTransferFailed(_, let reason):
            warningFeedbackCount += 1; showToast("媒体同步失败：\(reason)", systemImage: "exclamationmark.triangle", tone: .warning)
        case .ocrCompleted: await reload()
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind, source: SyncReceiveSource) async {
        if item.isDeleted { if !isUnifiedPullInProgress { await reload(); await refreshRuntimeStatus() }; return }
        guard item.canUseContent() else { return }
        if keyMismatchWarning { animate(ClipMotion.fluid) { keyMismatchWarning = false } }
        if isUnifiedPullInProgress && source == .backfill { return }

        let ch = channel.displayName, canAutoWrite = shouldAutoWriteRemoteItemToPasteboard(item, source: source)
        if item.kind == .video {
            successFeedbackCount += 1; showToast("收到 \(item.originDeviceName) 的视频（\(ch)）", systemImage: "video", tone: .success)
        } else if item.kind == .image {
            if let name = item.localMediaFileName, let image = await Self.loadUIImage(fileName: name, from: mediaStore), item.canUseContent() {
                if canAutoWrite {
                    await commitItemToLocalPasteboard(item, image: image); successFeedbackCount += 1
                    showToast("已接收图片并写入剪贴板（\(ch)）", systemImage: "photo", tone: .success)
                } else { showToast("收到 \(item.originDeviceName) 的图片（已保留本机剪贴板）", systemImage: "photo", tone: .info) }
            } else {
                guard item.canUseContent() else { return }
                showToast("收到 \(item.originDeviceName) 的图片，加载中…", systemImage: "photo", tone: .info)
            }
        } else if let text = item.text {
            if canAutoWrite {
                await commitItemToLocalPasteboard(item, text: text); successFeedbackCount += 1
                showToast("已同步来自 \(item.originDeviceName)（\(ch)）", systemImage: "arrow.down", tone: .success)
            } else {
                let msg = syncPreferences.autoWriteRemoteToPasteboard ? "收到来自 \(item.originDeviceName)（已保留本机剪贴板）" : "收到来自 \(item.originDeviceName)（\(ch)）"
                showToast(msg, systemImage: "arrow.down", tone: .info)
            }
        } else { showToast("收到来自 \(item.originDeviceName)（\(ch)）", systemImage: "arrow.down", tone: .info) }
        await reload(); await refreshRuntimeStatus()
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

    private nonisolated static func encodeForSync(_ image: UIImage, maxBytes: Int) async -> (jpeg: Data, thumbnail: Data?)? {
        await Task.detached(priority: .userInitiated) {
            ClipImageEncoding.jpegData(from: image, maxBytes: maxBytes).map { ($0, ClipImageEncoding.thumbnailJPEGData(from: image)) }
        }.value
    }
    private nonisolated static func encodeForSync(data: Data, maxBytes: Int) async -> (jpeg: Data, thumbnail: Data?)? {
        await Task.detached(priority: .userInitiated) {
            guard let img = UIImage(data: data), let jpeg = ClipImageEncoding.jpegData(from: img, maxBytes: maxBytes) else { return nil }
            return (jpeg, ClipImageEncoding.thumbnailJPEGData(from: img))
        }.value
    }
    private nonisolated static func readFile(at url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
    }
    private nonisolated static func loadUIImage(at url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { (try? Data(contentsOf: url)).flatMap(UIImage.init(data:)) }.value
    }
    private nonisolated static func loadUIImage(fileName: String, from store: MediaFileStore) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { store.loadData(fileName: fileName).flatMap(UIImage.init(data:)) }.value
    }
    private static func readText(from pasteboard: UIPasteboard) -> String? {
        if pasteboard.hasStrings { return pasteboard.string }
        guard pasteboard.hasURLs, let url = pasteboard.url, !url.isFileURL else { return nil }
        return url.absoluteString
    }
}
