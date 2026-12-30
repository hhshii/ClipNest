import Foundation

/// Legacy extension entries. New handoffs store their event and pairing alongside the SQLite row.
public struct PendingBroadcastQueue {
    public static let maxEntries = 20
    public static let lifetime: TimeInterval = 24 * 60 * 60
    private static let key = "clipnest.sync.pending_broadcast"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard) {
        self.defaults = defaults
    }

    public func enqueue(_ id: UUID, now: Date = Date()) {
        var entries = liveEntries(now: now)
        entries[id.uuidString] = now.timeIntervalSince1970
        while entries.count > Self.maxEntries, let oldest = entries.min(by: { $0.value < $1.value }) {
            entries.removeValue(forKey: oldest.key)
        }
        defaults.set(entries, forKey: Self.key)
    }

    /// Unexpired item IDs, oldest first.
    public func pendingIDs(now: Date = Date()) -> [UUID] {
        liveEntries(now: now)
            .sorted { $0.value < $1.value }
            .compactMap { UUID(uuidString: $0.key) }
    }

    public func remove(_ id: UUID) {
        guard var entries = defaults.dictionary(forKey: Self.key) else { return }
        entries.removeValue(forKey: id.uuidString)
        defaults.set(entries, forKey: Self.key)
    }

    private func liveEntries(now: Date) -> [String: Double] {
        let stored = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        return stored.filter { now.timeIntervalSince1970 - $0.value < Self.lifetime }
    }
}
