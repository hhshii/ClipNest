import Foundation

/// The input comes from Shortcuts. An extension never needs to read another app's pasteboard.
public enum HandoffInput: Sendable {
    case text(String)
    case image(data: Data, thumbnail: Data?, name: String, mimeType: String)

    public func makeItem(deviceID: String, deviceName: String) throws -> ClipItem {
        switch self {
        case .text(let value):
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !ClipItem.isExcludedSecretText(value) else { throw HandoffError.unsupportedInput }
            let classification = ContentClassifier.classify(text: value)
            return ClipItem(kind: classification.kind, text: value, originDeviceID: deviceID,
                            originDeviceName: deviceName, tags: classification.tags)
        case .image(let data, let thumbnail, let name, let mimeType):
            guard !data.isEmpty else { throw HandoffError.unsupportedInput }
            guard data.count <= ClipImageEncoding.maxImageBytes else { throw HandoffError.inputTooLarge }
            return ClipItem(kind: .image, thumbnailData: thumbnail, mediaFileName: name, mediaMimeType: mimeType,
                            mediaByteSize: data.count, contentHash: ClipItem.computeHash(kind: .image, text: nil, payloadData: data),
                            originDeviceID: deviceID, originDeviceName: deviceName, tags: ["image"])
        }
    }

    var media: Data? {
        if case .image(let data, _, _, _) = self { return data }
        return nil
    }
}

public enum HandoffError: LocalizedError, Equatable {
    case unsupportedInput, protectedInput, pastePermission, inputTooLarge, unavailableMedia, noChannel, busy, roomChanged, stale

    public var errorDescription: String? {
        switch self {
        case .unsupportedInput: "请传入可接力的文字、链接或图片。"
        case .protectedInput: "当前剪贴板受保护，已跳过接力。"
        case .pastePermission: "请在「设置 → App → 剪存 → 从其他 App 粘贴」中选择「允许」，或使用「剪存接力」快捷指令。"
        case .inputTooLarge: "内容超过 25 MiB，请缩小图片或分段复制文字后再试。"
        case .unavailableMedia: "图片暂时无法下载，已保留本机剪贴板。"
        case .noChannel: "请先在剪存的同步设置中开启局域网或其他同步方式。"
        case .busy: "上一条接力还在进行，请稍后重试。"
        case .roomChanged: "配对信息已更新，请重新接力。"
        case .stale: "剪贴板已有更新，请重新接力。"
        }
    }
}

public enum HandoffMode: Sendable {
    case smart, send, pull, sendChanges, pullUpdates

    public var isAutomatic: Bool { self == .sendChanges || self == .pullUpdates }
}

public enum HandoffChoice: Sendable { case send, pull, keep }

public struct HandoffDelivery: Sendable {
    public let item: ClipItem
    public let channels: [SyncChannelKind]
    public let receipt: SyncCoordinator.PushReceipt
}

public enum HandoffResult: Sendable {
    case sent(HandoffDelivery)
    case received(ClipItem, media: Data?)
    case unchanged
    case preservedLocal
    case initialized
    case offline
    case empty
}

extension ClipItem {
    /// Text and URL representations of the same string are the same clipboard value.
    var handoffDigest: String {
        if !hasBinaryMedia, let text { return Self.computeHash(kind: .text, text: text, payloadData: nil) }
        return contentHash
    }
}

/// Per-pairing state. The system performs the final Copy to Clipboard after our action returns.
/// Only seeing that value on the next run proves it reached the pasteboard.
struct HandoffCheckpoint: Codable, Equatable, Sendable {
    struct Offer: Codable, Equatable, Sendable {
        let digest: String
        let order: String
    }

    var localDigest: String?
    var resolvedOrder: String?
    var offered: Offer?
    var hasAutomaticBaseline: Bool?

    enum Decision: Equatable {
        case send, pull, ask, unchanged, preserveLocal, initialize, empty
    }

    mutating func record(_ local: ClipItem?, through order: String? = nil) {
        localDigest = local?.handoffDigest ?? ""
        if let order { resolvedOrder = max(order, resolvedOrder ?? "") }
        offered = nil
    }

    func lookupOrder(for local: ClipItem?) -> String? {
        guard let offered, let digest = local?.handoffDigest else { return resolvedOrder }
        // If the user has already copied a third value, the old offer is no
        // longer a competing new copy. The untouched input still permits retry.
        guard digest == offered.digest || (localDigest != nil && digest != localDigest) else { return resolvedOrder }
        return max(resolvedOrder ?? "", offered.order)
    }

    mutating func decide(mode: HandoffMode, local: ClipItem?, remote: ClipItem?) -> Decision {
        if mode == .send { return local == nil ? .empty : .send }
        if mode == .pull { return remote == nil ? .empty : .pull }
        let digest = local?.handoffDigest ?? ""
        if let offered, digest == offered.digest {
            record(local, through: offered.order)
        }
        if (mode == .sendChanges || mode == .pullUpdates), hasAutomaticBaseline != true {
            hasAutomaticBaseline = true
            if localDigest != digest {
                record(local, through: remote?.copyOrder)
                return .initialize
            }
        }
        if let remote, remote.handoffDigest == digest {
            record(local, through: remote.copyOrder)
            return .unchanged
        }

        let newLocal = local != nil && digest != localDigest
        let newRemote = remote.map { $0.copyOrder > (lookupOrder(for: local) ?? "") } ?? false
        switch mode {
        case .smart:
            if newLocal && newRemote { return .ask }
            if newLocal { return .send }
            if newRemote { return .pull }
        case .sendChanges:
            if newLocal { return .send }
        case .pullUpdates:
            if newLocal { return .preserveLocal }
            if newRemote { return .pull }
        case .send, .pull: break
        }
        return .unchanged
    }
}

struct PendingHandoff: Codable, Equatable, Sendable {
    let id: UUID
    let order: String
    let roomID: String
    let queuedAt: Date

    func matches(_ item: ClipItem) -> Bool {
        id == item.id && order == item.copyOrder && !item.isDeleted && item.canUseContent()
    }
}

/// One invocation owns its sockets. Closing it also cancels any in-flight media download.
public struct ClipboardHandoff: Sendable {
    private let deviceID: String
    private let deviceName: String
    private let store: SQLiteClipStore
    private let crypto: E2EECrypto
    private let roomID: String
    private let coordinator: SyncCoordinator
    private let client: RelayBlobClient?
    private let useCloud: Bool
    private let useLAN: Bool
    public let publisher: ExtensionClipPublisher

    public init(deviceID: String, deviceName: String, preferences: AppleSyncPreferences,
                store: SQLiteClipStore = SQLiteClipStore(), mediaStore: MediaFileStore = MediaFileStore(),
                crypto: E2EECrypto, lanTransport: LANTransport? = nil) throws {
        let credentials = try crypto.transportCredentials()
        let lan: LANTransport? = preferences.lanEnabled
            ? (lanTransport ?? LANTransport(deviceID: deviceID, credentials: credentials.lan,
                                            preferPeerToPeer: preferences.lanPreferPeerToPeer, handoffClient: true))
            : nil
        let relay = preferences.relayClient(roomAuthToken: credentials.roomAuthToken, session: RelayBlobClient.handoffSession)
        let link = SyncCoordinator(deviceID: deviceID, deviceName: deviceName, store: store, mediaStore: mediaStore,
                                   crypto: crypto, lanTransport: lan, blobClient: relay, automaticHistorySync: false)
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.store = store
        self.crypto = crypto
        roomID = credentials.roomID
        client = relay
        coordinator = link
        useLAN = lan != nil
        useCloud = preferences.cloudKitEnabled
        publisher = ExtensionClipPublisher(store: store, mediaStore: mediaStore, crypto: crypto, client: relay,
                                           cloudPolicy: preferences.cloudKitEnabled ? preferences.iCloudCleanupPolicy : nil,
                                           lan: lan == nil ? nil : link)
    }

    public func start() async { await coordinator.start() }
    public func stop() async { await coordinator.stop() }

    public func perform(_ mode: HandoffMode, input: HandoffInput? = nil,
                        inputIsCurrent: @Sendable () async -> Bool = { true },
                        choose: @Sendable () async throws -> HandoffChoice = { .keep }) async throws -> HandoffResult {
        guard useLAN || client != nil || useCloud else { throw HandoffError.noChannel }
        let local = try input?.makeItem(deviceID: deviceID, deviceName: deviceName)
        if mode == .send && local == nil { throw HandoffError.unsupportedInput }
        let owner = UUID()
        var state = try await acquireCheckpoint(mode: mode, owner: owner)
        do {
            try Task.checkCancellation()
            guard await inputIsCurrent() else { throw HandoffError.stale }
            let result = try await exchange(mode, local: local, media: input?.media, owner: owner,
                                            checkpoint: &state, inputIsCurrent: inputIsCurrent, choose: choose)
            try Task.checkCancellation()
            guard try crypto.refreshedRoomID() == roomID else { throw HandoffError.roomChanged }
            try await store.finishHandoff(roomID: roomID, owner: owner, checkpoint: state)
            await stop()
            return result
        } catch {
            try? await store.finishHandoff(roomID: roomID, owner: owner, checkpoint: nil)
            await stop()
            throw error
        }
    }

    /// Switching between two selected apps may deliver both triggers at once.
    /// Give the previous automatic action time to publish its checkpoint.
    private func acquireCheckpoint(mode: HandoffMode, owner: UUID) async throws -> HandoffCheckpoint {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            do { return try await store.beginHandoff(roomID: roomID, owner: owner) }
            catch HandoffError.busy where mode.isAutomatic && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    private func exchange(_ mode: HandoffMode, local: ClipItem?, media: Data?, owner: UUID,
                          checkpoint: inout HandoffCheckpoint, inputIsCurrent: @Sendable () async -> Bool,
                          choose: @Sendable () async throws -> HandoffChoice) async throws -> HandoffResult {
        let pending = mode == .send || mode == .pull ? nil : try await pendingCopy(matching: local)
        if mode == .pullUpdates {
            if pending != nil { return .preservedLocal }
            if checkpoint.hasAutomaticBaseline == true,
               checkpoint.decide(mode: mode, local: local, remote: nil) == .preserveLocal {
                return .preservedLocal
            }
        }
        let previousOrder = mode == .pull && useLAN ? try await store.newestItems(limit: 1).first?.copyOrder : nil
        let lookup: SyncCoordinator.LatestLANResult
        if mode == .send || mode == .sendChanges { lookup = .empty }
        else {
            await start()
            lookup = await fetchLatest(allowOlderLiveCopy: mode == .pull, confirmedOrder: checkpoint.lookupOrder(for: local),
                                       previousOrder: previousOrder)
        }
        try Task.checkCancellation()
        let remote: ClipItem?
        if case .item(let item) = lookup { remote = item } else { remote = nil }

        var decision = checkpoint.decide(mode: mode, local: local, remote: remote)
        if mode == .smart, decision == .pull, pending != nil { decision = .ask }
        if decision == .ask {
            switch try await choose() {
            case .send: decision = .send
            case .pull: decision = .pull
            case .keep: return .preservedLocal
            }
        }
        try Task.checkCancellation()
        guard await inputIsCurrent() else { throw HandoffError.stale }
        switch decision {
        case .send:
            if mode != .smart { await start() }
            guard try crypto.refreshedRoomID() == roomID else { throw HandoffError.roomChanged }
            guard let local, let sent = try await publisher.publish(local, media: media, manual: true, owner: owner,
                                                                    expectedRoom: roomID, alreadyDiscovered: mode == .smart) else {
                throw HandoffError.stale
            }
            checkpoint.record(local, through: sent.item.copyOrder)
            return .sent(sent)
        case .pull:
            guard let remote else { return .empty }
            let data = try await loadMediaIfNeeded(remote)
            guard await coordinator.isCurrentCopy(remote, previousOrder: previousOrder) else { throw HandoffError.stale }
            if mode != .pull { checkpoint.record(local) }
            checkpoint.offered = .init(digest: remote.handoffDigest, order: remote.copyOrder)
            return .received(remote, media: data)
        case .initialize: return .initialized
        case .preserveLocal, .ask: return .preservedLocal
        case .unchanged:
            if let pending, await coordinator.isCurrentCopy(pending) {
                let delivery = try await retry(pending, alreadyDiscovered: mode == .smart)
                return .sent(delivery)
            }
            return lookup == .unavailable ? .offline : .unchanged
        case .empty: return lookup == .unavailable ? .offline : .empty
        }
    }

    private func pendingCopy(matching local: ClipItem?) async throws -> ClipItem? {
        guard let local, let pending = try await store.pendingHandoffs(roomID: roomID).last,
              let item = try await store.item(id: pending.id), pending.matches(item),
              item.handoffDigest == local.handoffDigest, item.copiedByDeviceID == deviceID else { return nil }
        return item
    }

    private func retry(_ item: ClipItem, alreadyDiscovered: Bool) async throws -> HandoffDelivery {
        if !alreadyDiscovered { await start() }
        guard try crypto.refreshedRoomID() == roomID else { throw HandoffError.roomChanged }
        let data = try await loadMediaIfNeeded(item)
        let delivery = try await publisher.send(item, senderID: deviceID, media: data, room: roomID, preferLAN: true,
                                                alreadyDiscovered: alreadyDiscovered)
        if !delivery.channels.isEmpty {
            try? await store.removePendingHandoff(id: item.id, order: item.copyOrder, roomID: roomID)
        }
        return delivery
    }

    private func loadMediaIfNeeded(_ item: ClipItem) async throws -> Data? {
        switch item.kind {
        case .text, .color, .url:
            guard let text = item.text, !text.isEmpty else { throw HandoffError.unsupportedInput }
            return nil
        case .image:
            guard let url = await coordinator.ensureLocalMediaURL(for: item),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= ClipImageEncoding.maxImageBytes,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  item.matchesMediaHash(data) else { throw HandoffError.unavailableMedia }
            return data
        case .video, .file: throw HandoffError.unsupportedInput
        }
    }

    private func fetchLatest(allowOlderLiveCopy: Bool, confirmedOrder: String?, previousOrder: String?) async -> SyncCoordinator.LatestLANResult {
        async let relay = fetchRelayIfNeeded()
        if useLAN {
            let discovery: Duration = client == nil && !useCloud ? .milliseconds(2000) : .milliseconds(650)
            // Let the peer skip reading and transmitting an already-pasted or stale photo.
            let recent = HybridLogicalClock.makeTimestamp(date: Date().addingTimeInterval(-120), deviceID: deviceID)
            let cutoff = allowOlderLiveCopy ? nil : max(confirmedOrder ?? "", recent)
            switch await coordinator.requestLatestFromLAN(discoveryWait: discovery, newerThanCopy: cutoff) {
            case .item(let item):
                guard item.canApplyRemoteCopy(deviceID: deviceID, lastLocalCopy: nil, lastApplied: nil, manual: allowOlderLiveCopy),
                      await coordinator.isCurrentCopy(item, previousOrder: previousOrder) else { return .empty }
                return .item(item)
            case .empty: return .empty
            case .unavailable: break
            }
        }
        guard !Task.isCancelled, client != nil || useCloud else { return .unavailable }
        let kvs = useCloud ? CloudKitTransport.readEnvelopesFromKVS() : []
        let fetched = await relay
        var batches = [(fetched ?? [], SyncChannelKind.relay), (kvs, SyncChannelKind.cloudKit)]
        if useCloud && !batches.flatMap(\.0).contains(where: {
            $0.senderDeviceID != deviceID && $0.roomID.lowercased() == roomID && Date().timeIntervalSince($0.sentAt) <= 120
        }) {
            let cloud = await CloudKitTransport.recentHandoffEnvelopes(roomID: roomID, deviceID: deviceID)
            batches.append((cloud, .cloudKit))
        }
        var candidates: [ClipItem] = []
        for (batch, channel) in batches {
            for envelope in batch where envelope.roomID.lowercased() == roomID && envelope.senderDeviceID != deviceID {
                guard !Task.isCancelled else { return .unavailable }
                if let item = await coordinator.handleIncoming(envelope: envelope, via: channel, downloadRemoteMedia: false, source: .backfill),
                   item.copiedByDeviceID == envelope.senderDeviceID,
                   item.canApplyRemoteCopy(deviceID: deviceID, lastLocalCopy: nil, lastApplied: nil) {
                    candidates.append(item)
                }
            }
        }
        if let latest = candidates.max(by: ClipItem.copiedEarlier), await coordinator.isCurrentCopy(latest) {
            return .item(latest)
        }
        return fetched == nil && kvs.isEmpty ? .unavailable : .empty
    }

    private func fetchRelayIfNeeded() async -> [SyncEnvelope]? {
        guard let client else { return nil }
        do {
            if useLAN { try await Task.sleep(for: .milliseconds(350)) }
            return try await client.fetchRecentEnvelopes(roomID: roomID, deviceID: deviceID)
        } catch { return nil }
    }
}
