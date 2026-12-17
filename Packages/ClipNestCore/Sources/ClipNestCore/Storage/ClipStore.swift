import Darwin
import Foundation

public enum UpsertOutcome: Equatable, Sendable {
    case inserted(ClipItem)
    case updated(ClipItem)
    case ignoredDuplicate(ClipItem)
}

public protocol ClipStore: Sendable {
    func upsert(_ item: ClipItem) async throws -> UpsertOutcome
    func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome]
    func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem?
    func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem?
    func list(limit: Int?, query: String?, pinnedOnly: Bool) async throws -> [ClipItem]
    func togglePin(id: UUID) async throws -> ClipItem?
    func delete(id: UUID) async throws
    func pruneExpired(now: Date, maxUnpinnedItems: Int) async throws
}

public extension ClipStore {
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

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        history.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        history.togglePin(id: id, now: Date())
    }

    public func delete(id: UUID) async throws {
        history.delete(id: id)
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        history.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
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

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        if try fileVersion() != cachedVersion {
            try withFileLock(operation: LOCK_SH) {
                try reloadIfNeededLocked()
            }
        }
        return history.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        try withWriteTransaction { pending in
            let updated = pending.togglePin(id: id, now: Date())
            return (updated, updated != nil)
        }
    }

    public func delete(id: UUID) async throws {
        try withWriteTransaction { pending in
            pending.delete(id: id)
            return ((), true)
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        try withWriteTransaction { pending in
            pending.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
            return ((), true)
        }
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
    private var searchFields: [SearchFields]?
    private var recentPrefix: [ClipItem]?

    init(items: [ClipItem] = [], keepNewestVersion: Bool = true) {
        var uniqueItems: [ClipItem] = []
        var indexesByID: [UUID: Int] = [:]
        for item in items {
            if let index = indexesByID[item.id] {
                if !keepNewestVersion || item.updatedAt > uniqueItems[index].updatedAt {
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
        guard item.canUseContent(at: now) else {
            return .ignoredDuplicate(item)
        }

        let existingIndex = items.firstIndex { $0.id == item.id }
        if let existingIndex, !Self.isExpired(items[existingIndex], at: now) {
            let existing = items[existingIndex]
            guard item.updatedAt > existing.updatedAt else { return .ignoredDuplicate(existing) }
            insert(item, replacing: existingIndex)
            return .updated(item)
        }

        let newestPinned = items.prefix(pinnedCount).first { !Self.isExpired($0, at: now) }
        let newestUnpinned = items.dropFirst(pinnedCount).first { !Self.isExpired($0, at: now) }
        let latest = [newestPinned, newestUnpinned].compactMap { $0 }.max { $0.createdAt < $1.createdAt }
        if let latest, latest.contentHash == item.contentHash {
            return .ignoredDuplicate(latest)
        }

        if let recentSame = items.first(where: {
            $0.originDeviceID == item.originDeviceID &&
            $0.contentHash == item.contentHash &&
            abs($0.createdAt.timeIntervalSince(item.createdAt)) < 5.0 &&
            !Self.isExpired($0, at: now)
        }) {
            return .ignoredDuplicate(recentSame)
        }

        insert(item, replacing: existingIndex)
        return .inserted(item)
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
        guard current.kind == expected.kind, current.contentHash == expected.contentHash,
              current.localMediaFileName == nil, current.canUseContent(at: now) else { return nil }
        return updateLocalMedia(at: index, localMediaFileName: localMediaFileName, mediaByteSize: mediaByteSize, now: now)
    }

    private mutating func updateLocalMedia(at index: Int, localMediaFileName: String, mediaByteSize: Int, now: Date) -> ClipItem {
        var item = items[index]
        item.localMediaFileName = localMediaFileName
        item.mediaByteSize = mediaByteSize
        item.updatedAt = now
        items[index] = item
        return item
    }

    mutating func list(limit: Int?, query: String?, pinnedOnly: Bool) -> [ClipItem] {
        let end = pinnedOnly ? pinnedCount : items.endIndex
        let maxResults = limit.flatMap { $0 > 0 ? min($0, end) : nil } ?? end
        let now = Date()
        let needsExpirationCheck = firstExpiration.map { $0 <= now } ?? false
        let needle = query.flatMap { query in
            query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : query.lowercased()
        }

        if needle == nil && !needsExpirationCheck {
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
            if Self.isExpired(item, at: now) { continue }
            if let needle, searchFields?[index].contains(needle) != true { continue }
            result.append(item)
            if result.count == maxResults { break }
        }
        return result
    }

    mutating func togglePin(id: UUID, now: Date) -> ClipItem? {
        guard let index = visibleIndex(for: id, now: now) else { return nil }
        var item = items[index]
        item.isPinned.toggle()
        item.updatedAt = now
        insert(item, replacing: index)
        return item
    }

    mutating func delete(id: UUID) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            items.remove(at: index)
        }
    }

    mutating func pruneExpired(now: Date, maxUnpinnedItems: Int) {
        let maxUnpinnedItems = max(0, maxUnpinnedItems)
        let containsExpired = firstExpiration.map { $0 <= now } ?? false
        guard containsExpired || items.count - pinnedCount > maxUnpinnedItems else { return }
        var unpinnedCount = 0
        items.removeAll { item in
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
        items.firstIndex { $0.id == id && !Self.isExpired($0, at: now) }
    }

    private mutating func refreshListMetadata() {
        pinnedCount = items.firstIndex { !$0.isPinned } ?? items.endIndex
        firstExpiration = items.lazy.compactMap(\.expiresAt).min()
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
