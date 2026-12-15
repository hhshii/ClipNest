import Foundation

public enum UpsertOutcome: Equatable, Sendable {
    case inserted(ClipItem)
    case updated(ClipItem)
    case ignoredDuplicate(ClipItem)
}

public protocol ClipStore: Sendable {
    func upsert(_ item: ClipItem) async throws -> UpsertOutcome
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

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        if let existing = itemsByID[item.id] {
            if item.updatedAt > existing.updatedAt {
                itemsByID[item.id] = item
                return .updated(item)
            }
            return .ignoredDuplicate(existing)
        }

        // Collapse immediate consecutive duplicate content from the same device within 5 seconds.
        if let recentSame = itemsByID.values.first(where: {
            $0.contentHash == item.contentHash &&
            abs($0.createdAt.timeIntervalSince(item.createdAt)) < 5.0
        }) {
            return .ignoredDuplicate(recentSame)
        }

        itemsByID[item.id] = item
        return .inserted(item)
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

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 500) async throws {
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
public actor FileClipStore: ClipStore {
    private let fileURL: URL
    private let memory = InMemoryClipStore()
    private var isLoaded = false

    public init(fileURL: URL = AppGroupConfig.sharedStoreURL()) {
        self.fileURL = fileURL
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        try await ensureLoaded()
        let outcome = try await memory.upsert(item)
        if case .ignoredDuplicate = outcome {
            return outcome
        }
        try await persist()
        return outcome
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        try await ensureLoaded()
        return try await memory.list(limit: limit, query: query, pinnedOnly: pinnedOnly)
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        try await ensureLoaded()
        let updated = try await memory.togglePin(id: id)
        if updated != nil {
            try await persist()
        }
        return updated
    }

    public func delete(id: UUID) async throws {
        try await ensureLoaded()
        try await memory.delete(id: id)
        try await persist()
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 500) async throws {
        try await ensureLoaded()
        try await memory.pruneExpired(now: now, maxUnpinnedItems: maxUnpinnedItems)
        try await persist()
    }

    private func ensureLoaded() async throws {
        guard !isLoaded else { return }
        isLoaded = true
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([ClipItem].self, from: data)
        for item in decoded {
            _ = try await memory.upsert(item)
        }
    }

    private func persist() async throws {
        let items = try await memory.list(limit: nil, query: nil, pinnedOnly: false)
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }
}
