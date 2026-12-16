import AVFoundation
import ClipNestCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

@MainActor
@Observable
final class IOSClipViewModel {
    private static let maxVideoBytes = 50 * 1024 * 1024
    private static let maxImageBytes = 25 * 1024 * 1024

    var items: [ClipItem] = []
    var searchText = ""
    var selectedCategory: ClipFilterCategory = .all
    var toast: ToastBanner?
    var syncPreferences: IOSSyncPreferences
    var roomFingerprint: String
    var runtimeStatus = SyncRuntimeStatus(lanConnected: false, relayConnected: false, cloudKitAvailable: false)
    var iCloudDiagnostics = ICloudDiagnostics()
    var keyMismatchWarning = false
    var previewTarget: MediaPreviewTarget?
    var isUploadingMedia = false
    var isPulling = false

    // Sensory feedback counters (consumed by SwiftUI .sensoryFeedback)
    var successFeedbackCount = 0
    var selectionFeedbackCount = 0
    var warningFeedbackCount = 0

    private let deviceID: String
    private let deviceName: String
    private let store = FileClipStore()
    private let mediaStore = MediaFileStore()
    private let crypto: E2EECrypto

    private var coordinator: SyncCoordinator
    private var cloudKitTransport: CloudKitTransport?
    private var toastTask: Task<Void, Never>?
    private var statusPollTask: Task<Void, Never>?
    private var intentObserver: NSObjectProtocol?
    private var lastHandledPasteboardChangeCount: Int
    private var lastLocalUserCopyAt: Date?
    private var isCapturingPasteboard = false
    private var isReconnecting = false
    private var hasStartedOnce = false
    private var didEnterBackground = false

    private enum PendingLocalPasteboard {
        case text(String, Int)
        case image(Data, Data?, Int)
    }

    var filteredItems: [ClipItem] {
        items.filter { selectedCategory.matches($0) }
    }

    var nextExpiration: Date? {
        let itemExpiration = items.lazy.compactMap(\.expiresAt).min()
        guard let previewExpiration = previewTarget?.item.expiresAt else { return itemExpiration }
        return itemExpiration.map { min($0, previewExpiration) } ?? previewExpiration
    }

    func discardExpiredContent() {
        let now = Date()
        if let expiration = nextExpiration, expiration <= now {
            items.removeAll { !$0.canUseContent(at: now) }
        }
        if let previewTarget, !previewTarget.item.canUseContent(at: now) {
            self.previewTarget = nil
        }
    }

    var isAnyRealtimeChannelConnected: Bool {
        runtimeStatus.lanConnected || runtimeStatus.relayConnected
    }

    var liveStatusTitle: String {
        switch (runtimeStatus.lanConnected, runtimeStatus.relayConnected) {
        case (true, true):
            return "LAN · Relay"
        case (true, false):
            return "LAN 直连"
        case (false, true):
            return "Relay 在线"
        case (false, false):
            return runtimeStatus.cloudKitAvailable ? "iCloud" : "重连中"
        }
    }

    init() {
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
    }

    func startIfNeeded() async {
        guard !hasStartedOnce else { return }
        hasStartedOnce = true
        await runForegroundSyncSequence(shouldReconnect: false, startInitialCoordinator: true)
        startStatusPolling()
    }

    func handleScenePhaseChange(to newPhase: ScenePhase) {
        if newPhase == .background {
            didEnterBackground = true
            return
        }
        guard newPhase == .active, hasStartedOnce else { return }
        discardExpiredContent()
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
        isCapturingPasteboard = true
        defer { isCapturingPasteboard = false }

        let pendingLocal = snapshotLocalPasteboardIfChanged()

        if startInitialCoordinator {
            await startCurrentCoordinator()
        } else if shouldReconnect {
            await reconnectTransports()
        }

        if let pendingLocal {
            await publishPendingLocalPasteboard(pendingLocal)
        }

        await reload()
        await refreshRuntimeStatus()
    }

    func selectCategory(_ category: ClipFilterCategory) {
        guard selectedCategory != category else { return }
        selectedCategory = category
        selectionFeedbackCount += 1
    }

    func thumbnailImage(for item: ClipItem) -> UIImage? {
        if let thumb = item.thumbnailData, let img = UIImage(data: thumb) {
            return img
        }
        if item.kind == .image {
            if let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let img = UIImage(data: data) {
                return img
            }
            if let payload = item.payloadData, let img = UIImage(data: payload) {
                return img
            }
        }
        return nil
    }

    func pullLatestFromDevices() {
        guard !isPulling else { return }
        Task {
            isPulling = true
            defer { isPulling = false }

            let beforeIDs = Set(items.map(\.id))
            let expectedRoom = (try? crypto.deriveRoomID())?.lowercased()
            var otherRoomCount = 0
            var cloudReport: ICloudPullReport?
            var cloudPullError: String?

            if syncPreferences.relayEnabled,
               let relayURL = syncPreferences.normalizedRelayURL,
               let roomAuth = try? crypto.deriveRoomAuthToken(),
               let blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: roomAuth),
               let roomID = try? crypto.deriveRoomID() {
                if let envelopes = try? await blobClient.fetchRecentEnvelopes(
                    roomID: roomID,
                    deviceID: deviceID,
                    roomAuthToken: roomAuth
                ) {
                    for envelope in envelopes where envelope.senderDeviceID != deviceID {
                        if let expectedRoom, envelope.roomID.lowercased() != expectedRoom {
                            otherRoomCount += 1
                            continue
                        }
                        await coordinator.handleIncoming(envelope: envelope, via: .relay)
                    }
                }
            }

            if let activeCloudKit = cloudKitTransport {
                do {
                    let report = try await activeCloudKit.pullRecentWithReport(limit: 20)
                    cloudReport = report
                    cloudPullError = report.cloudKitError
                    for envelope in report.envelopes where envelope.senderDeviceID != deviceID {
                        if let expectedRoom, envelope.roomID.lowercased() != expectedRoom {
                            otherRoomCount += 1
                            continue
                        }
                        await coordinator.handleIncoming(envelope: envelope, via: .cloudKit)
                    }
                } catch {
                    cloudPullError = error.localizedDescription
                }
            }

            await reload()
            await refreshRuntimeStatus()
            let importedCount = items.filter { !beforeIDs.contains($0.id) }.count

            if importedCount > 0 {
                successFeedbackCount += 1
                showToast("已拉取 \(importedCount) 条新内容", systemImage: "arrow.down", tone: .success)
            } else if otherRoomCount > 0 {
                warningFeedbackCount += 1
                showToast("云端有 \(otherRoomCount) 条但房间指纹不一致（本机 \(roomFingerprint)）", systemImage: "exclamationmark.triangle", tone: .warning)
            } else if syncPreferences.cloudKitEnabled, let report = cloudReport {
                let ckPart = report.cloudKitError.map { " · \($0)" } ?? " · CK \(report.cloudKitCount)条"
                if let latestRemote = items.first(where: { $0.originDeviceID != deviceID }),
                   syncPreferences.autoWriteRemoteToPasteboard,
                   latestRemote.kind != .video,
                   !hasUnhandledLocalPasteboardChange() {
                    copy(latestRemote, silent: true)
                    successFeedbackCount += 1
                    showToast("已是最新（KVS \(report.kvsCount)条\(ckPart)）", systemImage: "checkmark", tone: .success)
                } else {
                    selectionFeedbackCount += 1
                    showToast("无新内容：KVS \(report.kvsCount)条\(ckPart)", systemImage: "icloud", tone: report.cloudKitError != nil && report.kvsCount == 0 ? .warning : .info)
                }
            } else if let cloudPullError, syncPreferences.cloudKitEnabled {
                warningFeedbackCount += 1
                showToast("iCloud 拉取失败：\(cloudPullError)", systemImage: "exclamationmark.triangle", tone: .warning)
            } else if let latestRemote = items.first(where: { $0.originDeviceID != deviceID }) {
                if syncPreferences.autoWriteRemoteToPasteboard, latestRemote.kind != .video {
                    copy(latestRemote, silent: true)
                    successFeedbackCount += 1
                    showToast("已是最新 · 已写入本机剪贴板", systemImage: "checkmark", tone: .success)
                } else {
                    selectionFeedbackCount += 1
                    showToast("已是最新记录", systemImage: "checkmark", tone: .info)
                }
            } else {
                selectionFeedbackCount += 1
                showToast("暂未收到其他设备的新记录", systemImage: "tray", tone: .info)
            }
        }
    }

    func handlePickedPhotoItems(_ pickerItems: [PhotosPickerItem]) {
        guard !pickerItems.isEmpty else { return }
        Task {
            isUploadingMedia = true
            defer { isUploadingMedia = false }

            for pickerItem in pickerItems {
                let isVideo = pickerItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                if isVideo, let picked = try? await pickerItem.loadTransferable(type: PickedMovieTransferable.self) {
                    defer { try? FileManager.default.removeItem(at: picked.url) }
                    guard let data = try? Data(contentsOf: picked.url),
                          !data.isEmpty,
                          data.count <= Self.maxVideoBytes else {
                        warningFeedbackCount += 1
                        showToast("视频超过 50 MB 上限", systemImage: "exclamationmark.triangle", tone: .warning)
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
                    if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                        let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        successFeedbackCount += 1
                        showToast("视频已同步（\(label)）", systemImage: "checkmark", tone: .success)
                    } else {
                        showToast("视频已保存到本地", systemImage: "tray.and.arrow.down", tone: .info)
                    }
                } else if let rawData = try? await pickerItem.loadTransferable(type: Data.self),
                          let image = UIImage(data: rawData),
                          let jpeg = Self.compressedJPEGData(
                              from: image,
                              maxBytes: (!syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled)
                                  ? 260 * 1024
                                  : Self.maxImageBytes
                          ) {
                    showToast("正在加密同步图片…", systemImage: "lock", tone: .info)
                    let thumb = Self.thumbnailJPEGData(from: image, maxDimension: 240)
                    let report = try? await coordinator.captureLocalImage(
                        jpeg,
                        thumbnailData: thumb,
                        fileName: "photo.jpg",
                        mimeType: "image/jpeg"
                    )
                    await refreshRuntimeStatus()
                    if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                        let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                        successFeedbackCount += 1
                        showToast("图片已同步（\(label)）", systemImage: "checkmark", tone: .success)
                    } else if report?.archivedToCloudKit == true {
                        successFeedbackCount += 1
                        showToast("图片已上传 iCloud", systemImage: "icloud.and.arrow.up", tone: .success)
                    } else if let cloudErr = report?.cloudError {
                        warningFeedbackCount += 1
                        showToast("图片 iCloud 失败：\(cloudErr)", systemImage: "exclamationmark.triangle", tone: .warning)
                    } else {
                        showToast("图片已保存到本地", systemImage: "tray.and.arrow.down", tone: .info)
                    }
                }
            }
            await reload()
            await refreshRuntimeStatus()
        }
    }

    func openMediaPreview(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        Task {
            showToast("正在准备\(item.kind == .video ? "视频" : "图片")…", systemImage: "arrow.down", tone: .info)
            guard let url = await coordinator.ensureLocalMediaURL(for: item), item.canUseContent() else {
                warningFeedbackCount += 1
                showToast("媒体暂不可用或已过期", systemImage: "exclamationmark.triangle", tone: .warning)
                return
            }
            toast = nil
            previewTarget = MediaPreviewTarget(item: item, fileURL: url)
            await reload()
        }
    }

    private func syncPersistedPasteboardChangeCount() {
        if let persisted = ClipNestIntentHelper.lastHandledPasteboardChangeCount(),
           persisted > lastHandledPasteboardChangeCount {
            lastHandledPasteboardChangeCount = persisted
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
    private func shouldAutoWriteRemoteItemToPasteboard(_ item: ClipItem) -> Bool {
        guard syncPreferences.autoWriteRemoteToPasteboard else { return false }
        guard UIApplication.shared.applicationState == .active else { return false }
        guard !isCapturingPasteboard, !isUploadingMedia, !isReconnecting else { return false }
        guard !hasUnhandledLocalPasteboardChange() else { return false }
        if let localCopyAt = lastLocalUserCopyAt, item.createdAt < localCopyAt {
            return false
        }
        if let newestExisting = items.max(by: { $0.createdAt < $1.createdAt }),
           newestExisting.id != item.id,
           item.createdAt < newestExisting.createdAt {
            return false
        }
        return true
    }

    private func snapshotLocalPasteboardIfChanged() -> PendingLocalPasteboard? {
        guard syncPreferences.autoCaptureOnForeground else { return nil }
        guard hasUnhandledLocalPasteboardChange() else { return nil }

        let pasteboard = UIPasteboard.general
        let currentCount = pasteboard.changeCount

        if pasteboard.hasStrings || pasteboard.hasURLs {
            if let text = pasteboard.string {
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
                ? 260 * 1024
                : Self.maxImageBytes
            if let image = pasteboard.image,
               let data = Self.compressedJPEGData(from: image, maxBytes: maxBytes) {
                markPasteboardHandled(currentCount)
                lastLocalUserCopyAt = Date()
                let thumb = Self.thumbnailJPEGData(from: image, maxDimension: 240)
                return .image(data, thumb, currentCount)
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
            await refreshRuntimeStatus()
            if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                successFeedbackCount += 1
                showToast("已收录并经 \(label) 同步", systemImage: "arrow.up", tone: .success)
            } else if report?.archivedToCloudKit == true {
                successFeedbackCount += 1
                showToast("iCloud 上传：\(iCloudDiagnostics.lastUploadResult)", systemImage: "icloud.and.arrow.up", tone: .success)
            } else if let cloudErr = report?.cloudError {
                warningFeedbackCount += 1
                showToast("iCloud 上传失败：\(cloudErr)", systemImage: "exclamationmark.triangle", tone: .warning)
            }
        case .image(let data, let thumb, _):
            let report = try? await coordinator.captureLocalImage(data, thumbnailData: thumb, fileName: "clipboard.jpg")
            await refreshRuntimeStatus()
            if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                successFeedbackCount += 1
                showToast("图片已经 \(label) 同步", systemImage: "arrow.up", tone: .success)
            } else if report?.archivedToCloudKit == true {
                successFeedbackCount += 1
                showToast("图片已上传 iCloud", systemImage: "icloud.and.arrow.up", tone: .success)
            } else if let cloudErr = report?.cloudError {
                warningFeedbackCount += 1
                showToast("图片 iCloud 失败：\(cloudErr)", systemImage: "exclamationmark.triangle", tone: .warning)
            }
        }
    }

    func captureSystemPasteboardIfChanged() async {
        guard !isCapturingPasteboard else { return }
        isCapturingPasteboard = true
        defer { isCapturingPasteboard = false }
        guard let pending = snapshotLocalPasteboardIfChanged() else { return }
        await publishPendingLocalPasteboard(pending)
        await reload()
    }

    func applySyncPreferences(_ updated: IOSSyncPreferences) {
        var sanitized = updated
        sanitized.relayURL = updated.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.save()
        syncPreferences = sanitized

        let invalidRelay = sanitized.relayEnabled && sanitized.normalizedRelayURL == nil
        let message = invalidRelay
            ? "Relay 地址须使用 wss:// 或 https://"
            : "同步已更新：\(sanitized.activeChannelsSummary)"
        restartCoordinator(
            with: sanitized,
            toast: message,
            systemImage: invalidRelay ? "exclamationmark.triangle" : "checkmark",
            tone: invalidRelay ? .warning : .success
        )
    }

    func copySyncKeyToPasteboard() {
        guard let keyBase64 = try? crypto.exportMasterKeyBase64() else {
            warningFeedbackCount += 1
            showToast("导出同步密钥失败", systemImage: "exclamationmark.triangle", tone: .warning)
            return
        }
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: ClipItem.syncKeyPrefix + keyBase64]],
            options: [.expirationDate: Date().addingTimeInterval(ClipItem.syncKeyPasteboardLifetime)]
        )
        markPasteboardHandled()
        successFeedbackCount += 1
        showToast("已复制同步密钥，请在 2 分钟内到其他设备导入", systemImage: "key", tone: .success)
    }

    func copyRoomFingerprint() {
        UIPasteboard.general.string = roomFingerprint
        markPasteboardHandled()
        successFeedbackCount += 1
        showToast("已复制房间指纹 \(roomFingerprint)", systemImage: "doc.on.doc", tone: .success)
    }

    func importSyncKey(from text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = ClipItem.isExcludedSecretText(trimmed)
            ? String(trimmed.dropFirst(ClipItem.syncKeyPrefix.count))
            : trimmed
        do {
            try crypto.importMasterKeyBase64(payload)
            roomFingerprint = crypto.roomFingerprint()
            keyMismatchWarning = false
            successFeedbackCount += 1
            restartCoordinator(
                with: syncPreferences,
                toast: "已导入密钥 · 房间 \(roomFingerprint)",
                systemImage: "key",
                tone: .success
            )
        } catch {
            warningFeedbackCount += 1
            showToast("同步密钥格式无效", systemImage: "exclamationmark.triangle", tone: .warning)
        }
    }

    func applyPassphrase(_ passphrase: String) {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count >= E2EECrypto.minimumPassphraseLength else {
            warningFeedbackCount += 1
            showToast(
                "同步口令至少需要 \(E2EECrypto.minimumPassphraseLength) 位字符",
                systemImage: "exclamationmark.triangle",
                tone: .warning
            )
            return
        }
        let activeCrypto = crypto
        showToast("正在安全派生密钥…", systemImage: "lock", tone: .info)
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try activeCrypto.applyPassphrase(trimmed)
                }.value
                roomFingerprint = crypto.roomFingerprint()
                keyMismatchWarning = false
                successFeedbackCount += 1
                restartCoordinator(
                    with: syncPreferences,
                    toast: "口令已生效 · 房间 \(roomFingerprint)",
                    systemImage: "lock",
                    tone: .success
                )
            } catch E2EEError.passphraseTooShort(let minLen) {
                warningFeedbackCount += 1
                showToast("同步口令至少需要 \(minLen) 位字符", systemImage: "exclamationmark.triangle", tone: .warning)
            } catch {
                warningFeedbackCount += 1
                showToast("设置同步口令失败", systemImage: "exclamationmark.triangle", tone: .warning)
            }
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func reload(forSearch query: String? = nil) async {
        let requestedQuery = query ?? searchText
        guard !Task.isCancelled, requestedQuery == searchText else { return }
        let refreshedItems = (try? await coordinator.recentItems(
            limit: 120,
            query: requestedQuery.isEmpty ? nil : requestedQuery,
            pinnedOnly: false
        )) ?? []
        guard !Task.isCancelled else { return }
        if requestedQuery == searchText {
            let now = Date()
            items = refreshedItems.filter { $0.canUseContent(at: now) }
        }
        if query == nil {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    func refresh() async {
        isCapturingPasteboard = true
        defer { isCapturingPasteboard = false }

        let pendingLocal = snapshotLocalPasteboardIfChanged()
        await reconnectTransports()
        if let pendingLocal {
            await publishPendingLocalPasteboard(pendingLocal)
        }
        if syncPreferences.relayEnabled,
           let relayURL = syncPreferences.normalizedRelayURL,
           let roomAuth = try? crypto.deriveRoomAuthToken(),
           let blobClient = RelayBlobClient(relayBaseURL: relayURL, roomAuthToken: roomAuth),
           let roomID = try? crypto.deriveRoomID(),
           let envelopes = try? await blobClient.fetchRecentEnvelopes(
               roomID: roomID,
               deviceID: deviceID,
               roomAuthToken: roomAuth
           ) {
            for envelope in envelopes where envelope.senderDeviceID != deviceID {
                await coordinator.handleIncoming(envelope: envelope, via: .relay)
            }
        }
        if let activeCloudKit = cloudKitTransport {
            let cloudEnvelopes = (try? await activeCloudKit.pullRecent(limit: 20)) ?? []
            for envelope in cloudEnvelopes where envelope.senderDeviceID != deviceID {
                await coordinator.handleIncoming(envelope: envelope, via: .cloudKit)
            }
        }
        await reload()
        await refreshRuntimeStatus()
    }

    func refreshRuntimeStatus() async {
        runtimeStatus = await coordinator.runtimeStatus()
        roomFingerprint = crypto.roomFingerprint()
        if let activeCloudKit = cloudKitTransport {
            iCloudDiagnostics = await activeCloudKit.diagnostics()
        } else {
            iCloudDiagnostics = ICloudDiagnostics(accountStatus: "已关闭")
        }
    }

    func copyICloudDiagnostics() {
        let text = """
        [ClipNest iOS iCloud 诊断]
        房间指纹: \(roomFingerprint)
        通道: \(syncPreferences.activeChannelsSummary)
        账户: \(iCloudDiagnostics.accountStatus)
        KVS 键数: \(iCloudDiagnostics.kvsKeyCount)
        最近上传: \(iCloudDiagnostics.lastUploadResult)
        最近拉取: \(iCloudDiagnostics.lastPullResult)
        """
        UIPasteboard.general.string = text
        markPasteboardHandled()
        lastLocalUserCopyAt = Date()
        successFeedbackCount += 1
        showToast("已复制 iCloud 诊断信息", systemImage: "doc.on.doc", tone: .success)
    }

    func savePastedStrings(_ strings: [String]) {
        Task {
            for text in strings {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !ClipItem.isExcludedSecretText(trimmed) else { continue }
                let report = try? await coordinator.captureLocalText(text)
                await refreshRuntimeStatus()
                if let channels = report?.realtimeChannelsUsed, !channels.isEmpty {
                    let label = channels.map { $0.rawValue.uppercased() }.sorted().joined(separator: "+")
                    successFeedbackCount += 1
                    showToast("已保存并经 \(label) 同步", systemImage: "arrow.up", tone: .success)
                } else if report?.archivedToCloudKit == true {
                    successFeedbackCount += 1
                    showToast("iCloud 上传：\(iCloudDiagnostics.lastUploadResult)", systemImage: "icloud.and.arrow.up", tone: .success)
                } else if let cloudErr = report?.cloudError {
                    warningFeedbackCount += 1
                    showToast("iCloud 上传失败：\(cloudErr)", systemImage: "exclamationmark.triangle", tone: .warning)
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
            copy(item)
        }
    }

    func copy(_ item: ClipItem, cleanURL: Bool = false, localOnly: Bool = false, silent: Bool = false) {
        guard item.canUseContent() else { return }
        if item.kind == .image {
            Task {
                if let url = await coordinator.ensureLocalMediaURL(for: item),
                   let data = try? Data(contentsOf: url),
                   let image = UIImage(data: data),
                   item.canUseContent() {
                    UIPasteboard.general.image = image
                    markPasteboardHandled()
                    if !silent {
                        lastLocalUserCopyAt = Date()
                        successFeedbackCount += 1
                        showToast("已复制图片", systemImage: "doc.on.doc", tone: .success)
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
        var options: [UIPasteboard.OptionsKey: Any] = [:]
        if localOnly {
            options[.localOnly] = true
        }
        if options.isEmpty {
            UIPasteboard.general.string = text
        } else {
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: options)
        }
        markPasteboardHandled()
        if !silent {
            lastLocalUserCopyAt = Date()
            successFeedbackCount += 1
            showToast(cleanURL ? "已复制净化链接" : "已复制到剪贴板", systemImage: "doc.on.doc", tone: .success)
        }
    }

    func togglePin(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1
        Task {
            _ = try? await store.togglePin(id: item.id)
            await reload()
        }
    }

    func delete(_ item: ClipItem) {
        guard item.canUseContent() else { return }
        selectionFeedbackCount += 1
        Task {
            await coordinator.cancelMediaDownload(for: item.id)
            guard item.canUseContent() else { return }
            if let localName = item.localMediaFileName {
                mediaStore.delete(fileName: localName)
            }
            try? await store.delete(id: item.id)
            await reload()
        }
    }

    // MARK: - Private Coordinator & Helpers

    private func reconnectTransports() async {
        // When running in iCloud-only mode, keep the existing CloudKitTransport alive so we preserve
        // KVS notifications and upload/pull diagnostics instead of tearing it down on every foreground resume.
        if !syncPreferences.lanEnabled && !syncPreferences.relayEnabled && syncPreferences.cloudKitEnabled,
           let activeCloudKit = cloudKitTransport,
           await activeCloudKit.isAvailable() {
            _ = try? await activeCloudKit.pullRecentWithReport(limit: 20)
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
        await startCurrentCoordinator()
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

    private func startCurrentCoordinator() async {
        let activeCoordinator = coordinator
        let activeCloudKit = cloudKitTransport
        await activeCoordinator.setOnRemoteItemReceived { [weak self] item, channel in
            await self?.handleRemoteItem(item, via: channel)
        }
        await activeCoordinator.setOnDiagnosticEvent { [weak self] event in
            await self?.handleDiagnosticEvent(event)
        }
        await activeCoordinator.start()
        if let activeCloudKit {
            Task {
                _ = try? await activeCloudKit.pullRecent(limit: 20)
            }
        }
    }

    private func handleDiagnosticEvent(_ event: SyncDiagnosticEvent) async {
        switch event {
        case .decryptionFailed:
            keyMismatchWarning = true
            warningFeedbackCount += 1
            showToast("设备密钥不一致，请在设置中统一口令", systemImage: "exclamationmark.triangle", tone: .warning)
        case .mediaReady(let itemID, let localFileName):
            await reload()
            guard let item = items.first(where: { $0.id == itemID }), item.canUseContent(),
                  item.localMediaFileName == localFileName else { return }
            // Only overwrite the system pasteboard if this downloaded media is still the latest item
            // and the user does not have a newer manual local copy on the pasteboard.
            if shouldAutoWriteRemoteItemToPasteboard(item),
               items.first?.id == itemID,
               let data = mediaStore.loadData(fileName: localFileName),
               let image = UIImage(data: data),
               item.canUseContent() {
                UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true])
                markPasteboardHandled()
            }
            guard item.canUseContent() else { return }
            successFeedbackCount += 1
            showToast("远程媒体已就绪", systemImage: "checkmark", tone: .success)
        case .mediaTransferFailed(_, let reason):
            warningFeedbackCount += 1
            showToast("媒体同步失败：\(reason)", systemImage: "exclamationmark.triangle", tone: .warning)
        }
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind) async {
        guard item.canUseContent() else { return }
        keyMismatchWarning = false
        let ch = channel.rawValue.uppercased()
        let canAutoWrite = shouldAutoWriteRemoteItemToPasteboard(item)

        if item.kind == .video {
            successFeedbackCount += 1
            showToast("收到 \(item.originDeviceName) 的视频（\(ch)）", systemImage: "video", tone: .success)
        } else if item.kind == .image {
            if let localName = item.localMediaFileName,
               let data = mediaStore.loadData(fileName: localName),
               let image = UIImage(data: data),
               item.canUseContent() {
                if canAutoWrite {
                    UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true])
                    markPasteboardHandled()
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
                UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
                markPasteboardHandled()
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

    private func showToast(_ message: String, systemImage: String, tone: ToastBanner.Tone) {
        toastTask?.cancel()
        let next = ToastBanner(message: message, systemImage: systemImage, tone: tone)
        toast = next
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            if toast?.id == next.id {
                toast = nil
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

    private static func compressedJPEGData(from image: UIImage, maxBytes: Int) -> Data? {
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = image.jpegData(compressionQuality: quality),
               data.count <= maxBytes {
                return data
            }
        }
        // Downscale progressively when targeting compact channels (e.g. iCloud KVS <= 260 KiB).
        for maxDim in [1440.0, 1080.0, 800.0] {
            let size = image.size
            let longest = max(size.width, size.height)
            guard longest > 0 else { return nil }
            let scale = min(1.0, maxDim / longest)
            let target = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
            let renderer = UIGraphicsImageRenderer(size: target)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            for quality in [0.72, 0.55, 0.4] {
                if let data = resized.jpegData(compressionQuality: quality),
                   data.count <= maxBytes {
                    return data
                }
            }
        }
        return nil
    }

    private static func thumbnailJPEGData(from image: UIImage, maxDimension: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(size.width, size.height))
        let target = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.65)
    }

    private static func makeCoordinator(
        preferences: IOSSyncPreferences,
        deviceID: String,
        deviceName: String,
        store: FileClipStore,
        mediaStore: MediaFileStore,
        crypto: E2EECrypto
    ) -> (SyncCoordinator, CloudKitTransport?) {
        let credentials = try? crypto.transportCredentials()

        let lan: LANTransport? = if preferences.lanEnabled, let credentials {
            LANTransport(deviceID: deviceID, credentials: credentials.lan)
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
            ? CloudKitTransport()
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
