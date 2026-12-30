import Darwin
import Foundation

public enum UpsertOutcome: Equatable, Sendable {
    case inserted(ClipItem), updated(ClipItem), ignoredDuplicate(ClipItem)
    public var item: ClipItem {
        switch self { case .inserted(let i), .updated(let i), .ignoredDuplicate(let i): return i }
    }
    public var changed: Bool { if case .ignoredDuplicate = self { return false }; return true }
}

public enum ClipStoreDefaults {
    public static let tombstoneRetention: TimeInterval = 7 * 24 * 60 * 60
}

enum ClipConflictResolver {
    static let crossDeviceDedupWindow: TimeInterval = 30.0

    static func isNewer(_ candidate: ClipItem, than existing: ClipItem) -> Bool {
        if let l = candidate.hlcTimestamp, let r = existing.hlcTimestamp {
            let order = HybridLogicalClock.compare(l, r)
            if order != .orderedSame { return order == .orderedDescending }
        } else if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        if candidate.isDeleted != existing.isDeleted { return candidate.isDeleted }
        if (candidate.hlcTimestamp == nil) != (existing.hlcTimestamp == nil) { return candidate.hlcTimestamp != nil }
        return candidate.isPinned && !existing.isPinned
    }

    static func makeTombstone(from existing: ClipItem, now: Date, clock: inout HybridLogicalClock) -> ClipItem {
        if let hlc = existing.hlcTimestamp { _ = clock.receive(hlc, now: now) }
        var t = existing
        t.text = nil; t.payloadData = nil; t.thumbnailData = nil; t.localMediaFileName = nil
        t.remoteBlobID = nil; t.isPinned = false; t.tags = []; t.expiresAt = nil
        t.deletedAt = now; t.updatedAt = max(now, existing.updatedAt.addingTimeInterval(0.001))
        t.hlcTimestamp = clock.tick(now: now)
        return t
    }

    /// A late pin and a fresh copy can refer to the same row. Merge the two clocks separately.
    static func mergedUpdate(_ incoming: ClipItem, existing: ClipItem) -> ClipItem? {
        if isNewer(incoming, than: existing) {
            return preserveOrigin(from: existing, into: incoming)
        }
        guard !existing.isDeleted, !incoming.isDeleted, incoming.kind == existing.kind,
              contentHashesEqual(existing.contentHash, incoming.contentHash),
              let stamp = incoming.copyTimestamp, stamp > (existing.copyTimestamp ?? "") else { return nil }
        var result = existing
        result.copyTimestamp = stamp
        return result
    }

    static func preserveOrigin(from existing: ClipItem, into incoming: ClipItem) -> ClipItem {
        guard !existing.isDeleted else { return incoming }
        var m = incoming
        if !existing.originDeviceID.isEmpty { m.originDeviceID = existing.originDeviceID }
        if !existing.originDeviceName.isEmpty { m.originDeviceName = existing.originDeviceName }
        if !m.isDeleted && contentHashesEqual(existing.contentHash, m.contentHash) {
            if let stamp = existing.copyTimestamp, stamp > (m.copyTimestamp ?? "") { m.copyTimestamp = stamp }
            m.localMediaFileName = m.localMediaFileName ?? existing.localMediaFileName
            m.mediaByteSize = m.mediaByteSize ?? existing.mediaByteSize
            m.remoteBlobID = m.remoteBlobID ?? existing.remoteBlobID
            if (m.thumbnailData?.isEmpty ?? true), let thumb = existing.thumbnailData, !thumb.isEmpty { m.thumbnailData = thumb }
            if m.kind == .image, (m.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
               let ocr = existing.text, !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { m.text = ocr }
        }
        return m
    }

    static func isSuppressedByTombstone(_ active: ClipItem, tombstone: ClipItem) -> Bool {
        guard !active.isDeleted, let deletedAt = tombstone.deletedAt, !tombstone.contentHash.isEmpty,
              contentHashesEqual(active.contentHash, tombstone.contentHash),
              abs(active.createdAt.timeIntervalSince(tombstone.createdAt)) < crossDeviceDedupWindow else { return false }
        return active.createdAt <= deletedAt
    }

    static func isEarlierCanonical(_ candidate: ClipItem, than existing: ClipItem) -> Bool {
        if candidate.createdAt != existing.createdAt { return candidate.createdAt < existing.createdAt }
        let co = candidate.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let eo = existing.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if co != eo { return !co.isEmpty && (eo.isEmpty || co < eo) }
        return candidate.id.uuidString.lowercased() < existing.id.uuidString.lowercased()
    }

    static func mergeCrossDeviceWinner(_ winner: ClipItem, replacing loser: ClipItem) -> ClipItem {
        var m = winner
        if let stamp = loser.copyTimestamp, stamp > (m.copyTimestamp ?? "") { m.copyTimestamp = stamp }
        if m.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !loser.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { m.originDeviceID = loser.originDeviceID }
        if m.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !loser.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { m.originDeviceName = loser.originDeviceName }
        if loser.isPinned { m.isPinned = true }
        m.localMediaFileName = m.localMediaFileName ?? loser.localMediaFileName
        m.remoteBlobID = m.remoteBlobID ?? loser.remoteBlobID
        m.mediaByteSize = m.mediaByteSize ?? loser.mediaByteSize
        if (m.thumbnailData?.isEmpty ?? true), let t = loser.thumbnailData, !t.isEmpty { m.thumbnailData = t }
        if m.tags.isEmpty && !loser.tags.isEmpty { m.tags = loser.tags }
        return m
    }

    static func resolveCrossDeviceDuplicate(incoming: ClipItem, existing: ClipItem) -> (merged: ClipItem, changed: Bool) {
        let incomingWins = isEarlierCanonical(incoming, than: existing)
        let merged = mergeCrossDeviceWinner(incomingWins ? incoming : existing, replacing: incomingWins ? existing : incoming)
        return (merged, incomingWins || merged != existing)
    }

    static func contentHashesEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    static func isTombstoneExpired(_ item: ClipItem, now: Date, retention: TimeInterval) -> Bool {
        item.deletedAt.map { now.timeIntervalSince($0) >= retention } ?? false
    }
}

public protocol ClipStore: Sendable {
    func upsert(_ item: ClipItem) async throws -> UpsertOutcome
    func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome]
    func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem?
    func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem?
    func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem?
    func list(limit: Int?, query: String?, pinnedOnly: Bool, originDeviceID: String?) async throws -> [ClipItem]
    func listDevices() async throws -> [ClipDeviceSummary]
    func referencedMediaFiles() async throws -> Set<String>
    func newestItems(limit: Int) async throws -> [ClipItem]
    func togglePin(id: UUID) async throws -> ClipItem?
    func delete(id: UUID) async throws
    func pruneExpired(now: Date, maxUnpinnedItems: Int) async throws
    func item(id: UUID, includeDeleted: Bool) async throws -> ClipItem?
    func item(copyOrder: String) async throws -> ClipItem?
}

public extension ClipStore {
    func list(limit: Int?, query: String?, pinnedOnly: Bool) async throws -> [ClipItem] {
        try await list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: nil)
    }

    func newestItems(limit: Int) async throws -> [ClipItem] {
        guard limit > 0 else { return [] }
        let active = try await list(limit: nil, query: nil, pinnedOnly: false)
        if limit == 1 { return active.max(by: ClipItem.copiedEarlier).map { [$0] } ?? [] }
        return Array(active.sorted { ClipItem.copiedEarlier($1, $0) }.prefix(limit))
    }

    func referencedMediaFiles() async throws -> Set<String> {
        Set((try await list(limit: nil, query: nil, pinnedOnly: false)).compactMap(\.localMediaFileName))
    }

    func listDevices() async throws -> [ClipDeviceSummary] {
        ClipDeviceSummary.summarize(from: try await list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil))
    }

    func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        try await list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil).first { $0.id == id }
    }

    func item(copyOrder: String) async throws -> ClipItem? {
        try await list(limit: nil, query: nil, pinnedOnly: false).first { $0.copyOrder == copyOrder }
    }

    func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        var outcomes: [UpsertOutcome] = []; outcomes.reserveCapacity(items.count)
        for item in items { outcomes.append(try await upsert(item)) }
        return outcomes
    }
}

public actor InMemoryClipStore: ClipStore {
    private var history: ClipHistory
    public init(initialItems: [ClipItem] = []) { history = ClipHistory(items: initialItems, keepNewestVersion: false) }
    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome { history.upsert(item, now: Date()) }
    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] { let now = Date(); return items.map { history.upsert($0, now: now) } }
    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? { history.updateLocalMedia(id: id, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date()) }
    public func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? { history.attachLocalMedia(matching: expected, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date()) }
    public func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem? { history.attachLocalOCRText(id: id, expectedContentHash: expectedContentHash, recognizedText: recognizedText, now: Date()) }
    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false, originDeviceID: String? = nil) async throws -> [ClipItem] { history.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID) }
    public func listDevices() async throws -> [ClipDeviceSummary] { history.listDevices(now: Date()) }
    public func togglePin(id: UUID) async throws -> ClipItem? { history.togglePin(id: id, now: Date()) }
    public func delete(id: UUID) async throws { history.delete(id: id, now: Date()) }
    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws { history.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems) }
    public func item(id: UUID, includeDeleted: Bool = false) async -> ClipItem? { history.item(id: id, includeDeleted: includeDeleted, now: Date()) }
}

public actor FileClipStore: ClipStore {
    private let fileURL: URL, filePath: String, lockURL: URL, maxUnpinnedItems: Int
    private let encoder: JSONEncoder, decoder: JSONDecoder
    private var cachedVersion: FileVersion?, history = ClipHistory()
    private static let sharedSnapshotLock = NSLock()
    private nonisolated(unsafe) static var sharedSnapshots: [String: (version: FileVersion, history: ClipHistory)] = [:]

    public init(fileURL: URL = AppGroupConfig.sharedStoreURL(), maxUnpinnedItems: Int = 200) {
        self.fileURL = fileURL; self.filePath = fileURL.path
        self.lockURL = fileURL.appendingPathExtension("lock"); self.maxUnpinnedItems = maxUnpinnedItems
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; self.encoder = enc
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601; self.decoder = dec
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome { try await upsertBatch([item])[0] }

    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        guard !items.isEmpty else { return [] }
        return try withWriteTransaction { pending in
            let now = Date(), outcomes = items.map { pending.upsert($0, now: now) }, changed = outcomes.contains(where: \.changed)
            if changed { pending.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems) }
            return (outcomes, changed)
        }
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try withWriteTransaction { p in let u = p.updateLocalMedia(id: id, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date()); return (u, u != nil) }
    }

    public func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try withWriteTransaction { p in let u = p.attachLocalMedia(matching: expected, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date()); return (u, u != nil) }
    }

    public func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem? {
        try withWriteTransaction { p in let u = p.attachLocalOCRText(id: id, expectedContentHash: expectedContentHash, recognizedText: recognizedText, now: Date()); return (u, u != nil) }
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false, originDeviceID: String? = nil) async throws -> [ClipItem] {
        try refreshForRead()
        return history.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID)
    }

    public func listDevices() async throws -> [ClipDeviceSummary] { try refreshForRead(); return history.listDevices(now: Date()) }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        try withWriteTransaction { p in
            let now = Date(), u = p.togglePin(id: id, now: now)
            if u?.isPinned == false { p.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems) }
            return (u, u != nil)
        }
    }

    public func delete(id: UUID) async throws { try withWriteTransaction { ((), $0.delete(id: id, now: Date())) } }
    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        try withWriteTransaction { $0.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems); return ((), true) }
    }

    public func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        try refreshForRead(); return history.item(id: id, includeDeleted: includeDeleted, now: Date())
    }

    private func refreshForRead() throws {
        if try fileVersion() != cachedVersion { try withFileLock(operation: LOCK_SH) { try reloadIfNeededLocked() } }
    }

    private func reloadIfNeededLocked() throws {
        let version = try fileVersion()
        guard cachedVersion != version else { return }
        cachedVersion = nil
        if version != .missing, let shared = Self.sharedSnapshotLock.withLock({ Self.sharedSnapshots[filePath] }), shared.version == version {
            history = shared.history; cachedVersion = version; return
        }
        var items: [ClipItem] = []
        if version != .missing {
            let data = try Data(contentsOf: fileURL)
            if !data.isEmpty { items = try decoder.decode([ClipItem].self, from: data) }
        }
        history = ClipHistory(items: items)
        if try fileVersion() == version { cacheHistory(version: version) }
    }

    private func cacheHistory(version: FileVersion?) {
        cachedVersion = version; let snap = history
        Self.sharedSnapshotLock.withLock {
            if let version, version != .missing {
                if Self.sharedSnapshots.count >= 32 { Self.sharedSnapshots.removeAll(keepingCapacity: true) }
                Self.sharedSnapshots[filePath] = (version, snap)
            } else { Self.sharedSnapshots.removeValue(forKey: filePath) }
        }
    }

    private func withWriteTransaction<R>(_ mutate: (inout ClipHistory) -> (result: R, changed: Bool)) throws -> R {
        try withFileLock(operation: LOCK_EX) {
            try reloadIfNeededLocked()
            var pending = history
            let (result, changed) = mutate(&pending)
            if changed {
                try encoder.encode(pending.items).write(to: fileURL, options: .atomic)
                pending.normalizePersistedDates()
                history = pending; cacheHistory(version: try? fileVersion())
            }
            return result
        }
    }

    private func withFileLock<R>(operation: Int32, _ body: () throws -> R) throws -> R {
        func openLock() -> Int32 {
            var fd: Int32
            repeat { fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR) } while fd < 0 && errno == EINTR
            return fd
        }
        var fd = openLock()
        if fd < 0 && errno == ENOENT {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = openLock()
        }
        guard fd >= 0 else { throw Self.posixError(errno) }
        defer { close(fd) }
        while flock(fd, operation) != 0 { guard errno == EINTR else { throw Self.posixError(errno) } }
        return try body()
    }

    private func fileVersion() throws -> FileVersion { try Self.fileVersion(of: filePath) }

    static func fileVersion(of filePath: String) throws -> FileVersion {
        var info = stat()
        while stat(filePath, &info) != 0 {
            if errno == ENOENT { return .missing }
            guard errno == EINTR else { throw Self.posixError(errno) }
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Self.posixError(EINVAL) }
        return .file(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                     changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec,
                     birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }

    private static func posixError(_ code: Int32) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

    enum FileVersion: Equatable, Sendable {
        case missing
        case file(device: dev_t, inode: ino_t, size: off_t, modifiedSeconds: Int, modifiedNanoseconds: Int,
                  changedSeconds: Int, changedNanoseconds: Int, birthSeconds: Int, birthNanoseconds: Int)
    }
}

private struct ClipHistory {
    private(set) var items: [ClipItem] { didSet { refreshListMetadata() } }
    private var pinnedCount = 0, firstExpiration: Date?, hasTombstones = false
    private var searchFields: [SearchFields]?, recentPrefix: [ClipItem]?
    private var clock = HybridLogicalClock(deviceID: "local-store")

    init(items: [ClipItem] = [], keepNewestVersion: Bool = true) {
        var unique: [ClipItem] = [], idxByID: [UUID: Int] = [:]
        for item in items {
            if let i = idxByID[item.id] {
                if !keepNewestVersion || ClipConflictResolver.isNewer(item, than: unique[i]) { unique[i] = item }
            } else { idxByID[item.id] = unique.count; unique.append(item) }
        }
        unique.removeAll { $0.text.map(ClipItem.isExcludedSecretText) ?? false }
        self.items = unique.sorted(by: Self.isOrderedBefore)
        refreshListMetadata()
    }

    mutating func upsert(_ item: ClipItem, now: Date) -> UpsertOutcome {
        guard item.isDeleted || item.canUseContent(at: now) else { return .ignoredDuplicate(item) }
        if let hlc = item.hlcTimestamp { _ = clock.receive(hlc, now: now) }
        let existingIdx = items.firstIndex { $0.id == item.id }
        if let existingIdx {
            let existing = items[existingIdx]
            if existing.isDeleted || !Self.isExpired(existing, at: now) {
                guard let merged = ClipConflictResolver.mergedUpdate(item, existing: existing) else { return .ignoredDuplicate(existing) }
                insert(merged, replacing: existingIdx)
                if merged.isDeleted { purgeEchoesCoveredByTombstone(merged) }
                return .updated(merged)
            }
        }
        if item.isDeleted { insert(item, replacing: existingIdx); purgeEchoesCoveredByTombstone(item); return .inserted(item) }
        if hasTombstones, let tomb = items.first(where: { ClipConflictResolver.isSuppressedByTombstone(item, tombstone: $0) }) { return .ignoredDuplicate(tomb) }
        var recent: Int?, latest: ClipItem?
        for (idx, c) in items.enumerated() where !c.isDeleted && !Self.isExpired(c, at: now) {
            if let b = latest {
                if ClipItem.copiedEarlier(b, c) { latest = c }
            } else { latest = c }
            guard abs(c.createdAt.timeIntervalSince(item.createdAt)) < ClipConflictResolver.crossDeviceDedupWindow,
                  ClipConflictResolver.contentHashesEqual(c.contentHash, item.contentHash) else { continue }
            if let r = recent, !ClipConflictResolver.isEarlierCanonical(c, than: items[r]) { continue }
            recent = idx
        }
        if let r = recent {
            let res = ClipConflictResolver.resolveCrossDeviceDuplicate(incoming: item, existing: items[r])
            guard res.changed else { return .ignoredDuplicate(items[r]) }
            insert(res.merged, replacing: r); return .updated(res.merged)
        }
        if let latest, !latest.originDeviceID.isEmpty, latest.originDeviceID == item.originDeviceID,
           item.createdAt >= latest.createdAt, ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
            if let stamp = item.copyTimestamp, stamp > (latest.copyTimestamp ?? "") {
                var copied = latest
                copied.copyTimestamp = stamp
                insert(copied, replacing: items.firstIndex { $0.id == latest.id })
                return .updated(copied)
            }
            return .ignoredDuplicate(latest)
        }
        insert(item, replacing: existingIdx); return .inserted(item)
    }

    private mutating func purgeEchoesCoveredByTombstone(_ tombstone: ClipItem) {
        guard tombstone.isDeleted, !tombstone.contentHash.isEmpty else { return }
        items.removeAll { $0.id != tombstone.id && ClipConflictResolver.isSuppressedByTombstone($0, tombstone: tombstone) }
    }

    mutating func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem? {
        visibleIndex(for: id, now: now).map { updateLocalMedia(at: $0, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: now) }
    }

    mutating func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem? {
        guard let i = items.firstIndex(where: { $0.id == expected.id }) else { return nil }
        let cur = items[i]
        guard !cur.isDeleted, cur.kind == expected.kind, cur.contentHash == expected.contentHash,
              cur.localMediaFileName == nil, cur.canUseContent(at: now) else { return nil }
        return updateLocalMedia(at: i, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: now)
    }

    mutating func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String, now: Date) -> ClipItem? {
        guard !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !ClipItem.isExcludedSecretText(recognizedText),
              let i = items.firstIndex(where: { $0.id == id }) else { return nil }
        let cur = items[i]
        guard !cur.isDeleted, !Self.isExpired(cur, at: now), cur.kind == .image, cur.contentHash == expectedContentHash,
              cur.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true else { return nil }
        var updated = cur; updated.text = recognizedText; items[i] = updated; return updated
    }

    private mutating func updateLocalMedia(at index: Int, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem {
        var item = items[index]; item.localMediaFileName = localMediaFileName; item.mediaByteSize = mediaByteSize; item.updatedAt = now
        items[index] = item; return item
    }

    func item(id: UUID, includeDeleted: Bool, now: Date) -> ClipItem? {
        guard let found = items.first(where: { $0.id == id }) else { return nil }
        return (!includeDeleted && (found.isDeleted || Self.isExpired(found, at: now))) ? nil : found
    }

    mutating func list(limit: Int?, query: String?, pinnedOnly: Bool, originDeviceID: String? = nil) -> [ClipItem] {
        let end = pinnedOnly ? pinnedCount : items.endIndex
        let maxResults = limit.flatMap { $0 > 0 ? min($0, end) : nil } ?? end
        let now = Date(), needsExp = firstExpiration.map { $0 <= now } ?? false
        let needle = query.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.lowercased() }
        let device = originDeviceID.flatMap { $0.isEmpty ? nil : $0 }
        if needle == nil && device == nil && !needsExp && !hasTombstones {
            if maxResults == items.count { return items }
            if let recentPrefix, recentPrefix.count == maxResults { return recentPrefix }
            let prefix = Array(items.prefix(maxResults)); recentPrefix = prefix; return prefix
        }
        guard maxResults > 0 else { return [] }
        if needle != nil && searchFields == nil { searchFields = items.map(SearchFields.init) }
        var result: [ClipItem] = []
        for i in 0..<end {
            let item = items[i]
            if item.isDeleted || Self.isExpired(item, at: now) { continue }
            if let device, item.originDeviceID != device { continue }
            if let needle, searchFields?[i].contains(needle) != true { continue }
            result.append(item)
            if result.count == maxResults { break }
        }
        return result
    }

    func listDevices(now: Date) -> [ClipDeviceSummary] { ClipDeviceSummary.summarize(from: items, now: now) }

    mutating func togglePin(id: UUID, now: Date) -> ClipItem? {
        guard let i = visibleIndex(for: id, now: now) else { return nil }
        var item = items[i]
        if let hlc = item.hlcTimestamp { _ = clock.receive(hlc, now: now) }
        item.isPinned.toggle(); item.updatedAt = max(now, item.updatedAt.addingTimeInterval(0.001)); item.hlcTimestamp = clock.tick(now: now)
        insert(item, replacing: i); return item
    }

    @discardableResult
    mutating func delete(id: UUID, now: Date) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), !items[i].isDeleted else { return false }
        insert(ClipConflictResolver.makeTombstone(from: items[i], now: now, clock: &clock), replacing: i); return true
    }

    mutating func pruneExpired(now: Date, maxUnpinnedItems: Int, tombstoneRetention: TimeInterval = ClipStoreDefaults.tombstoneRetention) {
        let cap = max(0, maxUnpinnedItems)
        let hasExp = firstExpiration.map { $0 <= now } ?? false
        let hasExpTomb = hasTombstones && items.contains { ClipConflictResolver.isTombstoneExpired($0, now: now, retention: tombstoneRetention) }
        let activeUnpinned = items.dropFirst(pinnedCount).reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
        guard hasExp || hasExpTomb || activeUnpinned > cap else { return }
        var unpinned = 0
        items.removeAll { item in
            if item.isDeleted { return ClipConflictResolver.isTombstoneExpired(item, now: now, retention: tombstoneRetention) }
            if Self.isExpired(item, at: now) { return true }
            if item.isPinned { return false }
            unpinned += 1; return unpinned > cap
        }
    }

    mutating func normalizePersistedDates() {
        items = items.map {
            var n = $0
            n.createdAt = Self.wholeSecond($0.createdAt); n.updatedAt = Self.wholeSecond($0.updatedAt)
            n.expiresAt = $0.expiresAt.map(Self.wholeSecond); n.deletedAt = $0.deletedAt.map(Self.wholeSecond)
            return n
        }
    }

    private mutating func insert(_ item: ClipItem, replacing index: Int?) {
        var next = items
        if let index { next.remove(at: index) }
        next.insert(item, at: next.firstIndex { Self.isOrderedBefore(item, $0) } ?? next.endIndex)
        items = next
    }

    private func visibleIndex(for id: UUID, now: Date) -> Int? { items.firstIndex { $0.id == id && !$0.isDeleted && !Self.isExpired($0, at: now) } }

    private mutating func refreshListMetadata() {
        pinnedCount = items.firstIndex { !$0.isPinned } ?? items.endIndex
        firstExpiration = items.lazy.compactMap(\.expiresAt).min()
        hasTombstones = items.contains { $0.isDeleted }
        searchFields = nil; recentPrefix = nil
    }

    private static func isOrderedBefore(_ lhs: ClipItem, _ rhs: ClipItem) -> Bool {
        lhs.isPinned != rhs.isPinned ? lhs.isPinned : ClipItem.copiedEarlier(rhs, lhs)
    }

    private static func isExpired(_ item: ClipItem, at date: Date) -> Bool { item.expiresAt.map { $0 <= date } ?? false }
    private static func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }

    private struct SearchFields {
        let text: String?, tags: [String], deviceName: String, fileName: String?
        init(_ item: ClipItem) {
            text = item.text?.lowercased(); tags = item.tags.map { $0.lowercased() }
            deviceName = item.originDeviceName.lowercased(); fileName = item.mediaFileName?.lowercased()
        }
        func contains(_ needle: String) -> Bool {
            text?.contains(needle) == true || fileName?.contains(needle) == true || deviceName.contains(needle) || tags.contains { $0.contains(needle) }
        }
    }
}
