import Darwin
import Foundation

public enum UpsertOutcome: Equatable, Sendable {
    case inserted(ClipItem)
    case updated(ClipItem)
    case ignoredDuplicate(ClipItem)
}

public protocol ClipStore: Sendable {
    func upsert(_ item: ClipItem) async throws -> UpsertOutcome
    func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem?
    func list(limit: Int?, query: String?, pinnedOnly: Bool) async throws -> [ClipItem]
    func togglePin(id: UUID) async throws -> ClipItem?
    func delete(id: UUID) async throws
    func pruneExpired(now: Date, maxUnpinnedItems: Int) async throws
}

public actor InMemoryClipStore: ClipStore {
    private var itemsByID: [UUID: ClipItem] = [:]

    public init(initialItems: [ClipItem] = []) {
        for item in initialItems {
            itemsByID[item.id] = item
        }
    }

    /// Replaces the entire in-memory snapshot directly by ID (used when loading authoritative disk snapshots).
    func replaceAll(with items: [ClipItem]) {
        var next: [UUID: ClipItem] = [:]
        next.reserveCapacity(items.count)
        for item in items {
            if let existing = next[item.id] {
                if item.updatedAt > existing.updatedAt {
                    next[item.id] = item
                }
            } else {
                next[item.id] = item
            }
        }
        itemsByID = next
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        if let existing = itemsByID[item.id] {
            if item.updatedAt > existing.updatedAt {
                itemsByID[item.id] = item
                return .updated(item)
            }
            return .ignoredDuplicate(existing)
        }

        // Collapse unchanged top-of-history duplicate content (e.g., cold relaunch re-reading
        // the same pasteboard image/text, or cross-device echo right after write-back).
        if let latest = itemsByID.values.max(by: { $0.createdAt < $1.createdAt }),
           latest.contentHash == item.contentHash {
            return .ignoredDuplicate(latest)
        }

        // Collapse immediate consecutive duplicate from the same device within 5 seconds.
        if let recentSame = itemsByID.values.first(where: {
            $0.originDeviceID == item.originDeviceID &&
            $0.contentHash == item.contentHash &&
            abs($0.createdAt.timeIntervalSince(item.createdAt)) < 5.0
        }) {
            return .ignoredDuplicate(recentSame)
        }

        itemsByID[item.id] = item
        return .inserted(item)
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        guard var existing = itemsByID[id] else {
            return nil
        }
        existing.localMediaFileName = localMediaFileName
        existing.mediaByteSize = mediaByteSize
        existing.updatedAt = Date()
        itemsByID[id] = existing
        return existing
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        var result = Array(itemsByID.values)
        if pinnedOnly {
            result = result.filter(\.isPinned)
        }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let needle = query.lowercased()
            result = result.filter { item in
                (item.text?.lowercased().contains(needle) ?? false) ||
                item.tags.contains(where: { $0.lowercased().contains(needle) }) ||
                item.originDeviceName.lowercased().contains(needle)
            }
        }
        result.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            return lhs.createdAt > rhs.createdAt
        }
        if let limit, limit > 0, result.count > limit {
            return Array(result.prefix(limit))
        }
        return result
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        guard var item = itemsByID[id] else { return nil }
        item.isPinned.toggle()
        item.updatedAt = Date()
        itemsByID[id] = item
        return item
    }

    public func delete(id: UUID) async throws {
        itemsByID.removeValue(forKey: id)
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        for (id, item) in itemsByID {
            if let expiresAt = item.expiresAt, expiresAt <= now {
                itemsByID.removeValue(forKey: id)
            }
        }
        let unpinned = itemsByID.values
            .filter { !$0.isPinned }
            .sorted { $0.createdAt > $1.createdAt }
        if unpinned.count > maxUnpinnedItems {
            for overflow in unpinned.dropFirst(maxUnpinnedItems) {
                itemsByID.removeValue(forKey: overflow.id)
            }
        }
    }
}

/// File-backed JSON store designed for App Group shared containers across the host app and extensions.
/// Uses POSIX advisory file locking (`flock`) around reload-mutate-persist transactions so concurrent
/// processes (Host App, Widgets, Share Extension, Custom Keyboard) never lose writes or resurrect deletions.
public actor FileClipStore: ClipStore {
    private let fileURL: URL
    private let lockURL: URL
    private let memory = InMemoryClipStore()
    private let maxUnpinnedItems: Int

    public init(fileURL: URL = AppGroupConfig.sharedStoreURL(), maxUnpinnedItems: Int = 200) {
        self.fileURL = fileURL
        self.lockURL = fileURL.appendingPathExtension("lock")
        self.maxUnpinnedItems = maxUnpinnedItems
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        try await withFileLock(exclusive: true) {
            try await reloadSnapshotLocked()
            let outcome = try await memory.upsert(item)
            if case .ignoredDuplicate = outcome {
                return outcome
            }
            try await memory.pruneExpired(now: Date(), maxUnpinnedItems: maxUnpinnedItems)
            try await persistLocked()
            return outcome
        }
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try await withFileLock(exclusive: true) {
            try await reloadSnapshotLocked()
            guard let updated = try await memory.updateLocalMedia(
                id: id,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize
            ) else {
                return nil
            }
            try await persistLocked()
            return updated
        }
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        try await withFileLock(exclusive: false) {
            try await reloadSnapshotLocked()
            return try await memory.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
        }
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        try await withFileLock(exclusive: true) {
            try await reloadSnapshotLocked()
            let updated = try await memory.togglePin(id: id)
            if updated != nil {
                try await persistLocked()
            }
            return updated
        }
    }

    public func delete(id: UUID) async throws {
        try await withFileLock(exclusive: true) {
            try await reloadSnapshotLocked()
            try await memory.delete(id: id)
            try await persistLocked()
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        try await withFileLock(exclusive: true) {
            try await reloadSnapshotLocked()
            try await memory.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
            try await persistLocked()
        }
    }

    private func reloadSnapshotLocked() async throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            await memory.replaceAll(with: [])
            return
        }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else {
            await memory.replaceAll(with: [])
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([ClipItem].self, from: data)
        await memory.replaceAll(with: decoded)
    }

    private func persistLocked() async throws {
        let items = try await memory.list(limit: nil, query: nil, pinnedOnly: false)
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }

    private func withFileLock<T: Sendable>(exclusive: Bool, body: () async throws -> T) async throws -> T {
        let dir = lockURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            return try await body()
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        flock(fd, exclusive ? LOCK_EX : LOCK_SH)
        return try await body()
    }
}
