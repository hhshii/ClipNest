import Darwin
import Foundation

public enum UpsertOutcome: Equatable, Sendable {
    case inserted(ClipItem)
    case updated(ClipItem)
    case ignoredDuplicate(ClipItem)
}

public enum ClipStoreDefaults {
    /// Retention window for tombstones before physical pruning (7 days).
    public static let tombstoneRetention: TimeInterval = 7 * 24 * 60 * 60
}

enum ClipConflictResolver {
    /// Returns `true` when `candidate` is strictly newer than `existing` according to HLC order
    /// (when both carry `hlcTimestamp`), falling back to `updatedAt` with deterministic
    /// tombstone-wins and pinned-wins tie-breaking.
    static func isNewer(_ candidate: ClipItem, than existing: ClipItem) -> Bool {
        if let candidateHLC = candidate.hlcTimestamp,
           let existingHLC = existing.hlcTimestamp {
            switch HybridLogicalClock.compare(candidateHLC, existingHLC) {
            case .orderedDescending:
                return true
            case .orderedAscending:
                return false
            case .orderedSame:
                if candidate.isDeleted != existing.isDeleted {
                    return candidate.isDeleted
                }
                if candidate.isPinned != existing.isPinned {
                    return candidate.isPinned
                }
                return false
            }
        }
        if candidate.updatedAt > existing.updatedAt {
            return true
        }
        if candidate.updatedAt < existing.updatedAt {
            return false
        }
        if candidate.isDeleted != existing.isDeleted {
            return candidate.isDeleted
        }
        if candidate.hlcTimestamp != nil && existing.hlcTimestamp == nil {
            return true
        }
        if candidate.hlcTimestamp == nil && existing.hlcTimestamp != nil {
            return false
        }
        if candidate.isPinned != existing.isPinned {
            return candidate.isPinned
        }
        return false
    }

    /// Creates a tombstone copy of `existing` with a strictly newer timestamp and HLC.
    static func makeTombstone(from existing: ClipItem, now: Date, clock: inout HybridLogicalClock) -> ClipItem {
        if let existingHLC = existing.hlcTimestamp {
            _ = clock.receive(existingHLC, now: now)
        }
        let freshHLC = clock.tick(now: now)
        var tombstone = existing
        tombstone.text = nil
        tombstone.payloadData = nil
        tombstone.thumbnailData = nil
        tombstone.localMediaFileName = nil
        tombstone.remoteBlobID = nil
        tombstone.isPinned = false
        tombstone.tags = []
        tombstone.expiresAt = nil
        tombstone.deletedAt = now
        tombstone.updatedAt = max(now, existing.updatedAt.addingTimeInterval(0.001))
        tombstone.hlcTimestamp = freshHLC
        return tombstone
    }

    static let crossDeviceDedupWindow: TimeInterval = 30.0

    /// Preserves the original creator's non-empty device provenance and local-only media/OCR fields
    /// when applying a same-UUID non-deleted metadata update (such as `togglePinAndSync`).
    static func preserveOrigin(from existing: ClipItem, into incoming: ClipItem) -> ClipItem {
        guard !existing.isDeleted else { return incoming }
        var merged = incoming
        if !existing.originDeviceID.isEmpty {
            merged.originDeviceID = existing.originDeviceID
        }
        if !existing.originDeviceName.isEmpty {
            merged.originDeviceName = existing.originDeviceName
        }
        if !merged.isDeleted && contentHashesEqual(existing.contentHash, merged.contentHash) {
            if merged.localMediaFileName == nil, let localMedia = existing.localMediaFileName {
                merged.localMediaFileName = localMedia
            }
            if merged.mediaByteSize == nil, let byteSize = existing.mediaByteSize {
                merged.mediaByteSize = byteSize
            }
            if merged.remoteBlobID == nil, let blobID = existing.remoteBlobID {
                merged.remoteBlobID = blobID
            }
            if (merged.thumbnailData?.isEmpty ?? true),
               let thumb = existing.thumbnailData, !thumb.isEmpty {
                merged.thumbnailData = thumb
            }
            if merged.kind == .image,
               (merged.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
               let existingOCR = existing.text,
               !existingOCR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.text = existingOCR
            }
        }
        return merged
    }

    /// Returns `true` when `activeItem` is a pre-deletion cross-device echo covered by `tombstone`:
    /// same non-empty `contentHash`, within the 30s dedup window of `tombstone.createdAt`,
    /// and created at or before `tombstone.deletedAt`. Fresh re-copies (`createdAt > deletedAt`) are NOT suppressed.
    static func isSuppressedByTombstone(_ activeItem: ClipItem, tombstone: ClipItem) -> Bool {
        guard !activeItem.isDeleted,
              let deletedAt = tombstone.deletedAt,
              !tombstone.contentHash.isEmpty,
              contentHashesEqual(activeItem.contentHash, tombstone.contentHash) else {
            return false
        }
        guard abs(activeItem.createdAt.timeIntervalSince(tombstone.createdAt)) < crossDeviceDedupWindow else {
            return false
        }
        return activeItem.createdAt <= deletedAt
    }

    /// Strict total-order canonical creator predicate for content-hash duplicates.
    /// Earlier `createdAt` wins; ties break by non-empty & smaller `originDeviceID`,
    /// then by smaller lowercased UUID so merges are commutative regardless of arrival order.
    static func isEarlierCanonical(_ candidate: ClipItem, than existing: ClipItem) -> Bool {
        if candidate.createdAt < existing.createdAt {
            return true
        }
        if candidate.createdAt > existing.createdAt {
            return false
        }
        let candOrigin = candidate.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let existOrigin = existing.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if candOrigin != existOrigin {
            if candOrigin.isEmpty { return false }
            if existOrigin.isEmpty { return true }
            return candOrigin < existOrigin
        }
        return candidate.id.uuidString.lowercased() < existing.id.uuidString.lowercased()
    }

    /// Canonical winner predicate for content-hash duplicates.
    static func incomingWinsCrossDeviceDedup(_ incoming: ClipItem, over existing: ClipItem) -> Bool {
        isEarlierCanonical(incoming, than: existing)
    }

    /// Deterministically merges metadata from a displaced content-hash duplicate (`loser`) into the
    /// canonical earlier `winner`. Because `(winner, loser)` is chosen by a strict total order,
    /// `resolveCrossDeviceDuplicate(incoming: A, existing: B)` and `(incoming: B, existing: A)`
    /// always produce the exact same record.
    static func mergeCrossDeviceWinner(_ winner: ClipItem, replacing loser: ClipItem) -> ClipItem {
        var merged = winner
        if merged.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !loser.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.originDeviceID = loser.originDeviceID
        }
        if merged.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !loser.originDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.originDeviceName = loser.originDeviceName
        }
        if loser.isPinned {
            merged.isPinned = true
        }
        if merged.localMediaFileName == nil, let otherLocal = loser.localMediaFileName {
            merged.localMediaFileName = otherLocal
        }
        if merged.remoteBlobID == nil, let otherBlob = loser.remoteBlobID {
            merged.remoteBlobID = otherBlob
        }
        if merged.mediaByteSize == nil, let otherSize = loser.mediaByteSize {
            merged.mediaByteSize = otherSize
        }
        if (merged.thumbnailData?.isEmpty ?? true), let otherThumb = loser.thumbnailData, !otherThumb.isEmpty {
            merged.thumbnailData = otherThumb
        }
        if merged.tags.isEmpty && !loser.tags.isEmpty {
            merged.tags = loser.tags
        }
        return merged
    }

    /// Commutatively resolves a content-hash duplicate pair `(incoming, existing)` and reports
    /// whether the stored record changed relative to `existing`.
    static func resolveCrossDeviceDuplicate(incoming: ClipItem, existing: ClipItem) -> (merged: ClipItem, changed: Bool) {
        let incomingWins = isEarlierCanonical(incoming, than: existing)
        let winner = incomingWins ? incoming : existing
        let loser = incomingWins ? existing : incoming
        let merged = mergeCrossDeviceWinner(winner, replacing: loser)
        return (merged, incomingWins || merged != existing)
    }

    static func contentHashesEqual(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    static func isTombstoneExpired(_ item: ClipItem, now: Date, retention: TimeInterval) -> Bool {
        guard let deletedAt = item.deletedAt else { return false }
        return now.timeIntervalSince(deletedAt) >= retention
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
    func togglePin(id: UUID) async throws -> ClipItem?
    func delete(id: UUID) async throws
    func pruneExpired(now: Date, maxUnpinnedItems: Int) async throws
    func item(id: UUID, includeDeleted: Bool) async throws -> ClipItem?
}

public extension ClipStore {
    func list(limit: Int?, query: String?, pinnedOnly: Bool) async throws -> [ClipItem] {
        try await list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: nil)
    }

    func listDevices() async throws -> [ClipDeviceSummary] {
        let items = try await list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil)
        return ClipDeviceSummary.summarize(from: items)
    }

    func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        let items = try await list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil)
        return items.first { $0.id == id }
    }

    func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        var outcomes: [UpsertOutcome] = []
        outcomes.reserveCapacity(items.count)
        for item in items {
            outcomes.append(try await upsert(item))
        }
        return outcomes
    }
}

public actor InMemoryClipStore: ClipStore {
    private var history: ClipHistory

    public init(initialItems: [ClipItem] = []) {
        history = ClipHistory(items: initialItems, keepNewestVersion: false)
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        history.upsert(item, now: Date())
    }

    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        let now = Date()
        return items.map { history.upsert($0, now: now) }
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        history.updateLocalMedia(id: id, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date())
    }

    public func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        history.attachLocalMedia(matching: expected, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: Date())
    }

    public func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem? {
        history.attachLocalOCRText(
            id: id,
            expectedContentHash: expectedContentHash,
            recognizedText: recognizedText,
            now: Date()
        )
    }

    public func list(
        limit: Int? = nil,
        query: String? = nil,
        pinnedOnly: Bool = false,
        originDeviceID: String? = nil
    ) async throws -> [ClipItem] {
        history.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID)
    }

    public func listDevices() async throws -> [ClipDeviceSummary] {
        history.listDevices(now: Date())
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        history.togglePin(id: id, now: Date())
    }

    public func delete(id: UUID) async throws {
        history.delete(id: id, now: Date())
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        history.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
    }

    public func item(id: UUID, includeDeleted: Bool = false) async -> ClipItem? {
        history.item(id: id, includeDeleted: includeDeleted, now: Date())
    }
}

/// File-backed JSON store designed for App Group shared containers across the host app and extensions.
/// Uses POSIX advisory file locking (`flock`) around reload-mutate-persist transactions so concurrent
/// processes (Host App, Widgets, Share Extension, Custom Keyboard) never lose writes or resurrect deletions.
public actor FileClipStore: ClipStore {
    private let fileURL: URL
    private let filePath: String
    private let lockURL: URL
    private let maxUnpinnedItems: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var cachedVersion: FileVersion?
    private var history = ClipHistory()

    public init(fileURL: URL = AppGroupConfig.sharedStoreURL(), maxUnpinnedItems: Int = 200) {
        self.fileURL = fileURL
        self.filePath = fileURL.path
        self.lockURL = fileURL.appendingPathExtension("lock")
        self.maxUnpinnedItems = maxUnpinnedItems
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        try withWriteTransaction { pending in
            let now = Date()
            let outcome = pending.upsert(item, now: now)
            if case .ignoredDuplicate = outcome {
                return (outcome, false)
            }
            pending.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
            return (outcome, true)
        }
    }

    /// Persists multiple items inside a single `flock` + single atomic JSON write,
    /// avoiding N× full-file serialization during multi-channel pull bursts.
    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        guard !items.isEmpty else { return [] }
        return try withWriteTransaction { pending in
            let now = Date()
            var outcomes: [UpsertOutcome] = []
            outcomes.reserveCapacity(items.count)
            var changed = false
            for item in items {
                let outcome = pending.upsert(item, now: now)
                if case .ignoredDuplicate = outcome {
                    // unchanged
                } else {
                    changed = true
                }
                outcomes.append(outcome)
            }
            if changed {
                pending.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
            }
            return (outcomes, changed)
        }
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try withWriteTransaction { pending in
            let updated = pending.updateLocalMedia(
                id: id,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: Date()
            )
            return (updated, updated != nil)
        }
    }

    public func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try withWriteTransaction { pending in
            let updated = pending.attachLocalMedia(
                matching: expected,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: Date()
            )
            return (updated, updated != nil)
        }
    }

    public func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem? {
        try withWriteTransaction { pending in
            let updated = pending.attachLocalOCRText(
                id: id,
                expectedContentHash: expectedContentHash,
                recognizedText: recognizedText,
                now: Date()
            )
            return (updated, updated != nil)
        }
    }

    public func list(
        limit: Int? = nil,
        query: String? = nil,
        pinnedOnly: Bool = false,
        originDeviceID: String? = nil
    ) async throws -> [ClipItem] {
        if try fileVersion() != cachedVersion {
            try withFileLock(operation: LOCK_SH) {
                try reloadIfNeededLocked()
            }
        }
        return history.list(limit: limit, query: query, pinnedOnly: pinnedOnly, originDeviceID: originDeviceID)
    }

    public func listDevices() async throws -> [ClipDeviceSummary] {
        if try fileVersion() != cachedVersion {
            try withFileLock(operation: LOCK_SH) {
                try reloadIfNeededLocked()
            }
        }
        return history.listDevices(now: Date())
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        try withWriteTransaction { pending in
            let updated = pending.togglePin(id: id, now: Date())
            return (updated, updated != nil)
        }
    }

    public func delete(id: UUID) async throws {
        try withWriteTransaction { pending in
            let changed = pending.delete(id: id, now: Date())
            return ((), changed)
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        try withWriteTransaction { pending in
            pending.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
            return ((), true)
        }
    }

    public func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        if try fileVersion() != cachedVersion {
            try withFileLock(operation: LOCK_SH) {
                try reloadIfNeededLocked()
            }
        }
        return history.item(id: id, includeDeleted: includeDeleted, now: Date())
    }

    private static let sharedSnapshotLock = NSLock()
    private nonisolated(unsafe) static var sharedSnapshots: [String: (version: FileVersion, history: ClipHistory)] = [:]

    private func reloadIfNeededLocked() throws {
        let version = try fileVersion()
        guard cachedVersion != version else { return }
        cachedVersion = nil

        if version != .missing,
           let shared = Self.sharedSnapshotLock.withLock({ Self.sharedSnapshots[filePath] }),
           shared.version == version {
            history = shared.history
            cachedVersion = version
            return
        }

        var items: [ClipItem] = []
        if version != .missing {
            let data = try Data(contentsOf: fileURL)
            if !data.isEmpty {
                items = try decoder.decode([ClipItem].self, from: data)
            }
        }
        history = ClipHistory(items: items)
        if try fileVersion() == version {
            cachedVersion = version
            if version != .missing {
                let snapshot = history
                Self.sharedSnapshotLock.withLock {
                    if Self.sharedSnapshots.count > 32 {
                        Self.sharedSnapshots.removeAll(keepingCapacity: true)
                    }
                    Self.sharedSnapshots[filePath] = (version, snapshot)
                }
            } else {
                _ = Self.sharedSnapshotLock.withLock {
                    Self.sharedSnapshots.removeValue(forKey: filePath)
                }
            }
        }
    }

    private func withWriteTransaction<Result>(
        _ mutate: (inout ClipHistory) -> (result: Result, changed: Bool)
    ) throws -> Result {
        try withFileLock(operation: LOCK_EX) {
            try reloadIfNeededLocked()
            var pending = history
            let (result, changed) = mutate(&pending)
            if changed {
                let data = try encoder.encode(pending.items)
                try data.write(to: fileURL, options: .atomic)
                pending.normalizePersistedDates()
                let version = try? fileVersion()
                if let version, version != .missing {
                    cachedVersion = version
                    Self.sharedSnapshotLock.withLock {
                        Self.sharedSnapshots[filePath] = (version, pending)
                    }
                } else {
                    cachedVersion = nil
                    _ = Self.sharedSnapshotLock.withLock {
                        Self.sharedSnapshots.removeValue(forKey: filePath)
                    }
                }
                history = pending
            }
            return result
        }
    }

    private func withFileLock<Result>(operation: Int32, _ body: () throws -> Result) throws -> Result {
        var descriptor: Int32
        repeat {
            descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        } while descriptor < 0 && errno == EINTR
        if descriptor < 0 && errno == ENOENT {
            let dir = lockURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            repeat {
                descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
            } while descriptor < 0 && errno == EINTR
        }
        guard descriptor >= 0 else { throw Self.posixError(errno) }
        defer { close(descriptor) }

        while flock(descriptor, operation) != 0 {
            let code = errno
            guard code == EINTR else { throw Self.posixError(code) }
        }
        return try body()
    }

    private func fileVersion() throws -> FileVersion {
        var info = stat()
        while stat(filePath, &info) != 0 {
            let code = errno
            if code == ENOENT { return .missing }
            guard code == EINTR else { throw Self.posixError(code) }
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Self.posixError(EINVAL) }
        return .file(
            device: info.st_dev,
            inode: info.st_ino,
            size: info.st_size,
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec,
            changedSeconds: info.st_ctimespec.tv_sec,
            changedNanoseconds: info.st_ctimespec.tv_nsec,
            birthSeconds: info.st_birthtimespec.tv_sec,
            birthNanoseconds: info.st_birthtimespec.tv_nsec
        )
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private enum FileVersion: Equatable {
        case missing
        case file(
            device: dev_t,
            inode: ino_t,
            size: off_t,
            modifiedSeconds: Int,
            modifiedNanoseconds: Int,
            changedSeconds: Int,
            changedNanoseconds: Int,
            birthSeconds: Int,
            birthNanoseconds: Int
        )
    }
}

private struct ClipHistory {
    private(set) var items: [ClipItem] {
        didSet { refreshListMetadata() }
    }
    private var pinnedCount = 0
    private var firstExpiration: Date?
    private var hasTombstones = false
    private var searchFields: [SearchFields]?
    private var recentPrefix: [ClipItem]?
    private var clock = HybridLogicalClock(deviceID: "local-store")

    init(items: [ClipItem] = [], keepNewestVersion: Bool = true) {
        var uniqueItems: [ClipItem] = []
        var indexesByID: [UUID: Int] = [:]
        for item in items {
            if let index = indexesByID[item.id] {
                if !keepNewestVersion || ClipConflictResolver.isNewer(item, than: uniqueItems[index]) {
                    uniqueItems[index] = item
                }
            } else {
                indexesByID[item.id] = uniqueItems.count
                uniqueItems.append(item)
            }
        }
        uniqueItems.removeAll(where: Self.isExcluded)
        self.items = uniqueItems.sorted(by: Self.isOrderedBefore)
        refreshListMetadata()
    }

    mutating func upsert(_ item: ClipItem, now: Date) -> UpsertOutcome {
        guard item.isDeleted || item.canUseContent(at: now) else {
            return .ignoredDuplicate(item)
        }

        if let remoteHLC = item.hlcTimestamp {
            _ = clock.receive(remoteHLC, now: now)
        }

        let existingIndex = items.firstIndex { $0.id == item.id }
        if let existingIndex {
            let existing = items[existingIndex]
            if existing.isDeleted || !Self.isExpired(existing, at: now) {
                guard ClipConflictResolver.isNewer(item, than: existing) else {
                    return .ignoredDuplicate(existing)
                }
                let merged = ClipConflictResolver.preserveOrigin(from: existing, into: item)
                insert(merged, replacing: existingIndex)
                if merged.isDeleted {
                    purgeEchoesCoveredByTombstone(merged)
                }
                return .updated(merged)
            }
        }

        // Always persist tombstones for unknown IDs so out-of-order older items cannot resurrect them,
        // and purge any pre-deletion cross-device echoes already stored within the 30s window.
        if item.isDeleted {
            insert(item, replacing: existingIndex)
            purgeEchoesCoveredByTombstone(item)
            return .inserted(item)
        }

        // Reject late-arriving pre-deletion echoes covered by an already-persisted tombstone.
        if let coveringTombstone = items.first(where: { ClipConflictResolver.isSuppressedByTombstone(item, tombstone: $0) }) {
            return .ignoredDuplicate(coveringTombstone)
        }

        // Cross-device & same-device recent content-hash dedup (30s window).
        var recentMatchIndex: Int?
        for (idx, candidate) in items.enumerated() {
            guard !candidate.isDeleted,
                  !Self.isExpired(candidate, at: now),
                  ClipConflictResolver.contentHashesEqual(candidate.contentHash, item.contentHash),
                  abs(candidate.createdAt.timeIntervalSince(item.createdAt)) < ClipConflictResolver.crossDeviceDedupWindow else {
                continue
            }
            if let bestIdx = recentMatchIndex {
                let best = items[bestIdx]
                if ClipConflictResolver.isEarlierCanonical(candidate, than: best) {
                    recentMatchIndex = idx
                }
            } else {
                recentMatchIndex = idx
            }
        }
        if let recentMatchIndex {
            let recentSame = items[recentMatchIndex]
            let resolved = ClipConflictResolver.resolveCrossDeviceDuplicate(incoming: item, existing: recentSame)
            if resolved.changed {
                insert(resolved.merged, replacing: recentMatchIndex)
                return .updated(resolved.merged)
            }
            return .ignoredDuplicate(recentSame)
        }

        // Same-origin consecutive top-of-history dedup (e.g. host app + extension cold re-capture > 30s later).
        // Restricted to identical originDeviceID with incoming.createdAt >= latest.createdAt so cross-device
        // out-of-order sync beyond 30s remains strictly associative across all permutations.
        var latestIndex: Int?
        for (idx, candidate) in items.enumerated() {
            guard !candidate.isDeleted, !Self.isExpired(candidate, at: now) else { continue }
            if let bestIdx = latestIndex {
                let best = items[bestIdx]
                if candidate.createdAt > best.createdAt
                    || (candidate.createdAt == best.createdAt && ClipConflictResolver.isEarlierCanonical(candidate, than: best)) {
                    latestIndex = idx
                }
            } else {
                latestIndex = idx
            }
        }
        if let latestIndex {
            let latest = items[latestIndex]
            if !latest.originDeviceID.isEmpty,
               latest.originDeviceID == item.originDeviceID,
               item.createdAt >= latest.createdAt,
               ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
                return .ignoredDuplicate(latest)
            }
        }

        insert(item, replacing: existingIndex)
        return .inserted(item)
    }

    private mutating func purgeEchoesCoveredByTombstone(_ tombstone: ClipItem) {
        guard tombstone.isDeleted, !tombstone.contentHash.isEmpty else { return }
        items.removeAll { candidate in
            candidate.id != tombstone.id && ClipConflictResolver.isSuppressedByTombstone(candidate, tombstone: tombstone)
        }
    }

    mutating func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem? {
        guard let index = visibleIndex(for: id, now: now) else { return nil }
        return updateLocalMedia(at: index, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: now)
    }

    mutating func attachLocalMedia(
        matching expected: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int,
        now: Date
    ) -> ClipItem? {
        guard let index = items.firstIndex(where: { $0.id == expected.id }) else { return nil }
        let current = items[index]
        guard !current.isDeleted, current.kind == expected.kind, current.contentHash == expected.contentHash,
              current.localMediaFileName == nil, current.canUseContent(at: now) else { return nil }
        return updateLocalMedia(at: index, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: now)
    }

    mutating func attachLocalOCRText(
        id: UUID,
        expectedContentHash: String,
        recognizedText: String,
        now: Date
    ) -> ClipItem? {
        guard !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !ClipItem.isExcludedSecretText(recognizedText) else {
            return nil
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let current = items[index]
        guard !current.isDeleted,
              !Self.isExpired(current, at: now),
              current.kind == .image,
              current.contentHash == expectedContentHash,
              (current.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
            return nil
        }
        var updated = current
        updated.text = recognizedText
        items[index] = updated
        return updated
    }

    private mutating func updateLocalMedia(at index: Int, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem {
        var item = items[index]
        item.localMediaFileName = localMediaFileName
        item.mediaByteSize = mediaByteSize
        item.updatedAt = now
        items[index] = item
        return item
    }

    func item(id: UUID, includeDeleted: Bool, now: Date) -> ClipItem? {
        guard let found = items.first(where: { $0.id == id }) else { return nil }
        if !includeDeleted && (found.isDeleted || Self.isExpired(found, at: now)) {
            return nil
        }
        return found
    }

    mutating func list(
        limit: Int?,
        query: String?,
        pinnedOnly: Bool,
        originDeviceID: String? = nil
    ) -> [ClipItem] {
        let end = pinnedOnly ? pinnedCount : items.endIndex
        let maxResults = limit.flatMap { $0 > 0 ? min($0, end) : nil } ?? end
        let now = Date()
        let needsExpirationCheck = firstExpiration.map { $0 <= now } ?? false
        let needle = query.flatMap { query in
            query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : query.lowercased()
        }
        let deviceFilter = originDeviceID.flatMap { $0.isEmpty ? nil : $0 }

        if needle == nil && deviceFilter == nil && !needsExpirationCheck && !hasTombstones {
            if maxResults == items.count { return items }
            if let recentPrefix, recentPrefix.count == maxResults { return recentPrefix }
            let prefix = Array(items.prefix(maxResults))
            recentPrefix = prefix
            return prefix
        }
        guard maxResults > 0 else { return [] }

        if needle != nil && searchFields == nil {
            searchFields = items.map(SearchFields.init)
        }
        var result: [ClipItem] = []
        for index in 0..<end {
            let item = items[index]
            if item.isDeleted || Self.isExpired(item, at: now) { continue }
            if let deviceFilter, item.originDeviceID != deviceFilter { continue }
            if let needle, searchFields?[index].contains(needle) != true { continue }
            result.append(item)
            if result.count == maxResults { break }
        }
        return result
    }

    func listDevices(now: Date) -> [ClipDeviceSummary] {
        ClipDeviceSummary.summarize(from: items, now: now)
    }

    mutating func togglePin(id: UUID, now: Date) -> ClipItem? {
        guard let index = visibleIndex(for: id, now: now) else { return nil }
        var item = items[index]
        if let existingHLC = item.hlcTimestamp {
            _ = clock.receive(existingHLC, now: now)
        }
        item.isPinned.toggle()
        item.updatedAt = max(now, item.updatedAt.addingTimeInterval(0.001))
        item.hlcTimestamp = clock.tick(now: now)
        insert(item, replacing: index)
        return item
    }

    @discardableResult
    mutating func delete(id: UUID, now: Date) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let existing = items[index]
        guard !existing.isDeleted else { return false }
        let tombstone = ClipConflictResolver.makeTombstone(from: existing, now: now, clock: &clock)
        insert(tombstone, replacing: index)
        return true
    }

    mutating func pruneExpired(
        now: Date,
        maxUnpinnedItems: Int,
        tombstoneRetention: TimeInterval = ClipStoreDefaults.tombstoneRetention
    ) {
        let maxUnpinnedItems = max(0, maxUnpinnedItems)
        let containsExpired = firstExpiration.map { $0 <= now } ?? false
        let containsExpiredTombstone = hasTombstones && items.contains {
            ClipConflictResolver.isTombstoneExpired($0, now: now, retention: tombstoneRetention)
        }
        let activeUnpinnedCount = items.dropFirst(pinnedCount).reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
        guard containsExpired || containsExpiredTombstone || activeUnpinnedCount > maxUnpinnedItems else { return }
        var unpinnedCount = 0
        items.removeAll { item in
            if item.isDeleted {
                return ClipConflictResolver.isTombstoneExpired(item, now: now, retention: tombstoneRetention)
            }
            if Self.isExpired(item, at: now) { return true }
            if item.isPinned { return false }
            unpinnedCount += 1
            return unpinnedCount > maxUnpinnedItems
        }
    }

    mutating func normalizePersistedDates() {
        items = items.map { item in
            var normalized = item
            normalized.createdAt = Self.wholeSecond(item.createdAt)
            normalized.updatedAt = Self.wholeSecond(item.updatedAt)
            normalized.expiresAt = item.expiresAt.map(Self.wholeSecond)
            normalized.deletedAt = item.deletedAt.map(Self.wholeSecond)
            return normalized
        }
    }

    private mutating func insert(_ item: ClipItem, replacing index: Int?) {
        var next = items
        if let index { next.remove(at: index) }
        let insertionIndex = next.firstIndex { Self.isOrderedBefore(item, $0) } ?? next.endIndex
        next.insert(item, at: insertionIndex)
        items = next
    }

    private func visibleIndex(for id: UUID, now: Date) -> Int? {
        items.firstIndex { $0.id == id && !$0.isDeleted && !Self.isExpired($0, at: now) }
    }

    private mutating func refreshListMetadata() {
        pinnedCount = items.firstIndex { !$0.isPinned } ?? items.endIndex
        firstExpiration = items.lazy.compactMap(\.expiresAt).min()
        hasTombstones = items.contains { $0.isDeleted }
        searchFields = nil
        recentPrefix = nil
    }

    private static func isOrderedBefore(_ lhs: ClipItem, _ rhs: ClipItem) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.createdAt > rhs.createdAt
    }

    private static func isExpired(_ item: ClipItem, at date: Date) -> Bool {
        item.expiresAt.map { $0 <= date } ?? false
    }

    private static func isExcluded(_ item: ClipItem) -> Bool {
        item.text.map(ClipItem.isExcludedSecretText) ?? false
    }

    private static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    private struct SearchFields {
        let text: String?
        let tags: [String]
        let deviceName: String

        init(_ item: ClipItem) {
            text = item.text?.lowercased()
            tags = item.tags.map { $0.lowercased() }
            deviceName = item.originDeviceName.lowercased()
        }

        func contains(_ needle: String) -> Bool {
            text?.contains(needle) == true || tags.contains { $0.contains(needle) } || deviceName.contains(needle)
        }
    }
}
