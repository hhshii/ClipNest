import Foundation
import SQLite3
#if canImport(OSLog)
import OSLog
private let sqliteStoreLogger = Logger(subsystem: "app.fawen.clipnest", category: "sqlite-store")
#endif

public enum SQLiteClipStoreError: Error, Equatable, Sendable {
    case openFailed(code: Int32, message: String)
    case statementFailed(code: Int32, message: String)
    case migrationFailed(String)
}

/// Zero-dependency SQLite-backed `ClipStore` using system `SQLite3` with:
/// - `PRAGMA journal_mode=WAL`, `synchronous=NORMAL`, `busy_timeout=5000` for safe App Group multi-process concurrency
/// - `FTS5` virtual table (`clips_fts`) for fast full-text search with safe sanitization and `LIKE` fallback for CJK/substrings
/// - HLC + tombstone conflict resolution & anti-resurrection
/// - Automatic one-time migration from legacy `clips-v1.json` when present alongside an empty DB
public actor SQLiteClipStore: ClipStore {
    public let databaseURL: URL
    private let legacyJSONURL: URL
    private let maxUnpinnedItems: Int
    private let tombstoneRetention: TimeInterval

    private nonisolated(unsafe) var db: OpaquePointer?
    private nonisolated(unsafe) var stmtCache: [StatementKey: OpaquePointer] = [:]
    private var clock = HybridLogicalClock(deviceID: "sqlite-store")
    private let tagsEncoder = JSONEncoder()
    private let tagsDecoder = JSONDecoder()

    // Warm snapshot cache invalidated by SQLite PRAGMA data_version (external writes)
    // and localWriteGeneration (same-connection writes).
    private struct WarmSnapshot {
        let dataVersion: Int64
        let localGeneration: UInt64
        let fetchedLimit: Int?
        let items: [ClipItem]
        let pinnedItems: [ClipItem]?
        let earliestExpiresAt: Double?
        var cachedPrefixLimit: Int?
        var cachedPrefixPinnedOnly: Bool
        var cachedPrefixItems: [ClipItem]?
    }

    private enum TrackedMinTimestamp {
        case unknown
        case none
        case at(Double)
    }

    private struct FileStamp: Equatable, Sendable {
        let exists: Bool
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int

        static let missing = FileStamp(exists: false, device: 0, inode: 0, size: 0, mtimeSec: 0, mtimeNsec: 0)

        static func current(forPath path: String) -> FileStamp {
            var st = stat()
            guard stat(path, &st) == 0 else { return .missing }
            return FileStamp(
                exists: true,
                device: UInt64(st.st_dev),
                inode: UInt64(st.st_ino),
                size: Int64(st.st_size),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private struct DBFileVersion: Equatable, Sendable {
        let dbStamp: FileStamp
        let walStamp: FileStamp
        let processEpoch: UInt64
    }

    private struct SharedSnapshotEntry: Sendable {
        let version: DBFileVersion
        let fetchedLimit: Int?
        let items: [ClipItem]
        let pinnedItems: [ClipItem]?
        let earliestExpiresAt: Double?
    }

    private static let sharedSnapshotLock = NSLock()
    private nonisolated(unsafe) static var sharedSnapshots: [String: SharedSnapshotEntry] = [:]
    private nonisolated(unsafe) static var sharedEpochs: [String: UInt64] = [:]

    private var localWriteGeneration: UInt64 = 0
    private var warmSnapshot: WarmSnapshot?

    // Lazy prune tracking synchronized with PRAGMA data_version.
    private var pruneTrackDataVersion: Int64?
    private var trackedUnpinnedCount: Int?
    private var trackedEarliestExpiresAt: TrackedMinTimestamp = .unknown
    private var trackedOldestTombstoneAt: TrackedMinTimestamp = .unknown

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(
        databaseURL: URL = AppGroupConfig.sharedSQLiteStoreURL(),
        legacyJSONURL: URL? = nil,
        maxUnpinnedItems: Int = 200,
        tombstoneRetention: TimeInterval = ClipStoreDefaults.tombstoneRetention
    ) {
        self.databaseURL = databaseURL
        self.legacyJSONURL = legacyJSONURL ?? databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent(AppGroupConfig.storeFileName)
        self.maxUnpinnedItems = max(0, maxUnpinnedItems)
        self.tombstoneRetention = max(0, tombstoneRetention)
    }

    deinit {
        for stmt in stmtCache.values {
            sqlite3_finalize(stmt)
        }
        stmtCache.removeAll()
        if let db {
            sqlite3_close_v2(db)
        }
    }

    /// Explicitly finalizes all cached prepared statements and closes the underlying SQLite connection.
    public func close() {
        for stmt in stmtCache.values {
            sqlite3_finalize(stmt)
        }
        stmtCache.removeAll()
        warmSnapshot = nil
        resetPruneTracking()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            try syncPruneTrackingLocked(db: db)
            let now = Date()
            let outcome = try upsertLocked(item, now: now, db: db)
            if case .ignoredDuplicate = outcome {
                return outcome
            }
            try maybePruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: db)
            markLocalWrite()
            return outcome
        }
    }

    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        guard !items.isEmpty else { return [] }
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            try syncPruneTrackingLocked(db: db)
            let now = Date()
            var outcomes: [UpsertOutcome] = []
            outcomes.reserveCapacity(items.count)
            var changed = false
            for item in items {
                let outcome = try upsertLocked(item, now: now, db: db)
                if case .ignoredDuplicate = outcome {
                    // unchanged
                } else {
                    changed = true
                }
                outcomes.append(outcome)
            }
            if changed {
                try maybePruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: db)
                markLocalWrite()
            }
            return outcomes
        }
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let now = Date()
            guard let existing = try fetchItemLocked(id: id, db: db),
                  !existing.isDeleted,
                  !Self.isExpired(existing, at: now) else {
                return nil
            }
            let updated = try updateLocalMediaLocked(
                existing: existing,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: now,
                db: db
            )
            markLocalWrite()
            return updated
        }
    }

    public func attachLocalMedia(
        matching expected: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int
    ) async throws -> ClipItem? {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let now = Date()
            guard let current = try fetchItemLocked(id: expected.id, db: db),
                  !current.isDeleted,
                  current.kind == expected.kind,
                  current.contentHash == expected.contentHash,
                  current.localMediaFileName == nil,
                  current.canUseContent(at: now) else {
                return nil
            }
            let updated = try updateLocalMediaLocked(
                existing: current,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: now,
                db: db
            )
            markLocalWrite()
            return updated
        }
    }

    public func attachLocalOCRText(
        id: UUID,
        expectedContentHash: String,
        recognizedText: String
    ) async throws -> ClipItem? {
        guard !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !ClipItem.isExcludedSecretText(recognizedText) else {
            return nil
        }
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let now = Date()
            guard var current = try fetchItemLocked(id: id, db: db),
                  !current.isDeleted,
                  !Self.isExpired(current, at: now),
                  current.kind == .image,
                  current.contentHash == expectedContentHash,
                  (current.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
                return nil
            }
            current.text = recognizedText
            try writeRowLocked(current, db: db)
            try upsertFTSRowLocked(current, isUpdate: true, db: db)
            markLocalWrite()
            return current
        }
    }

    public func list(
        limit: Int? = nil,
        query: String? = nil,
        pinnedOnly: Bool = false,
        originDeviceID: String? = nil
    ) async throws -> [ClipItem] {
        let now = Date().timeIntervalSince1970
        let effectiveLimit = limit.flatMap { $0 > 0 ? $0 : nil }
        let deviceFilter = originDeviceID.flatMap { $0.isEmpty ? nil : $0 }

        let isUnfiltered = query.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
        if isUnfiltered && self.db == nil {
            if let cached = trySharedSnapshotRead(
                now: now,
                limit: effectiveLimit,
                pinnedOnly: pinnedOnly,
                originDeviceID: deviceFilter
            ) {
                return cached
            }
        }

        let db = try ensureOpen()

        guard let rawQuery = query,
              !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return try listUnfilteredWithCacheLocked(
                now: now,
                limit: effectiveLimit,
                pinnedOnly: pinnedOnly,
                originDeviceID: deviceFilter,
                db: db
            )
        }

        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNonASCII = rawQuery.unicodeScalars.contains { !$0.isASCII }
        let hasEdgeWhitespace = rawQuery != trimmed

        if !hasNonASCII && !hasEdgeWhitespace, let ftsQuery = Self.sanitizeFTSQuery(trimmed) {
            let ftsResults = try listFTSLocked(
                ftsQuery: ftsQuery,
                now: now,
                limit: effectiveLimit,
                pinnedOnly: pinnedOnly,
                originDeviceID: deviceFilter,
                db: db
            )
            if !ftsResults.isEmpty {
                return ftsResults
            }
        }

        return try listLIKELocked(
            query: rawQuery,
            now: now,
            limit: effectiveLimit,
            pinnedOnly: pinnedOnly,
            originDeviceID: deviceFilter,
            db: db
        )
    }

    public func listDevices() async throws -> [ClipDeviceSummary] {
        let nowDate = Date()
        let now = nowDate.timeIntervalSince1970

        if self.db == nil {
            let path = databaseURL.path
            if let entry = Self.sharedSnapshotLock.withLock({ Self.sharedSnapshots[path] }),
               entry.fetchedLimit == nil,
               (entry.earliestExpiresAt == nil || now < entry.earliestExpiresAt!) {
                let current = currentDBFileVersion()
                if current.dbStamp.exists, entry.version == current {
                    return ClipDeviceSummary.summarize(from: entry.items, now: nowDate)
                }
            }
        }

        let db = try ensureOpen()
        let currentVersion = try queryDataVersionLocked(db)
        if let snapshot = warmSnapshot,
           snapshot.dataVersion == currentVersion,
           snapshot.localGeneration == localWriteGeneration,
           snapshot.fetchedLimit == nil,
           (snapshot.earliestExpiresAt == nil || now < snapshot.earliestExpiresAt!) {
            return ClipDeviceSummary.summarize(from: snapshot.items, now: nowDate)
        }

        return try withCachedStatement(.listDevices, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            sqlite3_bind_double(stmt, 2, now)
            var summaries: [ClipDeviceSummary] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    guard let deviceID = columnString(stmt, index: 0), !deviceID.isEmpty else {
                        continue
                    }
                    let deviceName = columnString(stmt, index: 1) ?? ""
                    let itemCount = Int(sqlite3_column_int64(stmt, 2))
                    let lastSeenAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                    summaries.append(
                        ClipDeviceSummary(
                            deviceID: deviceID,
                            deviceName: deviceName,
                            itemCount: itemCount,
                            lastSeenAt: lastSeenAt
                        )
                    )
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    throw statementError(db, code: rc)
                }
            }
            return summaries
        }
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            try syncPruneTrackingLocked(db: db)
            let now = Date()
            guard var item = try fetchItemLocked(id: id, db: db),
                  !item.isDeleted,
                  !Self.isExpired(item, at: now) else {
                return nil
            }
            let wasPinned = item.isPinned
            if let existingHLC = item.hlcTimestamp {
                _ = clock.receive(existingHLC, now: now)
            }
            item.isPinned.toggle()
            item.updatedAt = max(now, item.updatedAt.addingTimeInterval(0.001))
            item.hlcTimestamp = clock.tick(now: now)
            try writeRowLocked(item, db: db)
            if let count = trackedUnpinnedCount {
                trackedUnpinnedCount = max(0, count + (wasPinned ? 1 : -1))
            }
            markLocalWrite()
            return item
        }
    }

    public func delete(id: UUID) async throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            try syncPruneTrackingLocked(db: db)
            let now = Date()
            guard let existing = try fetchItemLocked(id: id, db: db),
                  !existing.isDeleted else {
                return
            }
            let tombstone = ClipConflictResolver.makeTombstone(from: existing, now: now, clock: &clock)
            try writeRowLocked(tombstone, db: db)
            try deleteFTSRowLocked(id: id, db: db)
            if !existing.isPinned, let count = trackedUnpinnedCount {
                trackedUnpinnedCount = max(0, count - 1)
            }
            if let del = tombstone.deletedAt?.timeIntervalSince1970 {
                recordTombstoneTimestamp(del)
            }
            markLocalWrite()
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            try pruneExpiredLocked(now: now, maxUnpinnedItems: max(0, maxUnpinnedItems), db: db)
            resetPruneTracking()
            markLocalWrite()
        }
    }

    public func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        let db = try ensureOpen()
        guard let found = try fetchItemLocked(id: id, db: db) else { return nil }
        let now = Date()
        if !includeDeleted && (found.isDeleted || Self.isExpired(found, at: now)) {
            return nil
        }
        return found
    }

    /// Returns the active SQLite journal mode (e.g. `"wal"`).
    public func journalMode() async throws -> String {
        let db = try ensureOpen()
        return try querySingleString(db, sql: "PRAGMA journal_mode;") ?? ""
    }

    // MARK: - Open, Schema & Migration

    private static let currentSchemaVersion: Int32 = 3

    private func ensureOpen() throws -> OpaquePointer {
        if let db { return db }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        var rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        if rc == SQLITE_CANTOPEN {
            if let existing = handle { sqlite3_close_v2(existing) }
            handle = nil
            let parentDir = databaseURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        }
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close_v2(handle) }
            throw SQLiteClipStoreError.openFailed(code: rc, message: msg)
        }

        do {
            try execWithRetry(opened, sql: """
                PRAGMA busy_timeout=5000;
                PRAGMA synchronous=NORMAL;
                PRAGMA temp_store=MEMORY;
                PRAGMA cache_size=-8000;
                """)
            // Disable mmap for App Group sandbox safety (8 MB page cache keeps the entire history in RAM).
            _ = try? execWithRetry(opened, sql: "PRAGMA mmap_size=0;")

            let schemaVersion = try querySingleInt64(opened, sql: "PRAGMA user_version;") ?? 0
            if schemaVersion < Int64(Self.currentSchemaVersion) {
                // Best-effort WAL mode: fall back cleanly if a restricted container rejects -shm creation.
                _ = try? execWithRetry(opened, sql: "PRAGMA journal_mode=WAL;")
                try createSchemaAndMigrateIfNeeded(opened)
            } else {
                // Upgrade recovery: if an earlier build initialized an empty clips-v2.sqlite before
                // clips-v1.json was migrated (or after a transient read/decode failure), retry migration.
                let hasAnyRow = (try? querySingleInt64(opened, sql: "SELECT EXISTS(SELECT 1 FROM clips LIMIT 1);")) ?? 1
                if hasAnyRow == 0, FileManager.default.fileExists(atPath: legacyJSONURL.path) {
                    try? withWriteTransaction(opened) {
                        try migrateLegacyJSONIfNeededLocked(opened, allowRetryIfEmpty: true)
                    }
                }
            }
        } catch {
            for stmt in stmtCache.values {
                sqlite3_finalize(stmt)
            }
            stmtCache.removeAll()
            sqlite3_close_v2(opened)
            #if canImport(OSLog)
            sqliteStoreLogger.error("SQLiteClipStore open/init failed at \(self.databaseURL.path, privacy: .private): \(String(describing: error), privacy: .public)")
            #endif
            throw error
        }

        self.db = opened
        return opened
    }

    private func createSchemaAndMigrateIfNeeded(_ db: OpaquePointer) throws {
        try withWriteTransaction(db) {
            try exec(db, sql: """
                CREATE TABLE IF NOT EXISTS clips (
                    id TEXT PRIMARY KEY NOT NULL,
                    kind TEXT NOT NULL,
                    text TEXT,
                    payload_data BLOB,
                    thumbnail_data BLOB,
                    media_file_name TEXT,
                    media_mime_type TEXT,
                    media_byte_size INTEGER,
                    remote_blob_id TEXT,
                    local_media_file_name TEXT,
                    content_hash TEXT NOT NULL,
                    origin_device_id TEXT NOT NULL,
                    origin_device_name TEXT NOT NULL,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    tags_json TEXT NOT NULL DEFAULT '[]',
                    tags_text TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    expires_at REAL,
                    deleted_at REAL,
                    hlc_timestamp TEXT
                );
                """)

            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_list_order
                    ON clips (deleted_at, is_pinned DESC, created_at DESC);
                """)
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_device_list_order
                    ON clips (deleted_at, origin_device_id, is_pinned DESC, created_at DESC);
                """)
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_created_at
                    ON clips (deleted_at, created_at DESC);
                """)
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_content_hash
                    ON clips (content_hash, created_at DESC);
                """)
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_expires_at
                    ON clips (expires_at) WHERE expires_at IS NOT NULL;
                """)
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_deleted_at
                    ON clips (deleted_at) WHERE deleted_at IS NOT NULL;
                """)

            try exec(db, sql: """
                CREATE TABLE IF NOT EXISTS clipnest_meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                );
                """)

            try exec(db, sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS clips_fts USING fts5(
                    clip_id UNINDEXED,
                    text,
                    tags,
                    origin_device_name,
                    media_file_name,
                    tokenize = 'unicode61'
                );
                """)

            try migrateLegacyJSONIfNeededLocked(db)
            try exec(db, sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
        }
    }

    private func migrateLegacyJSONIfNeededLocked(_ db: OpaquePointer, allowRetryIfEmpty: Bool = false) throws {
        let migratedKey = "legacy_json_migrated"
        if let previousStatus = try getMetaLocked(key: migratedKey, db: db) {
            let shouldRetry = allowRetryIfEmpty && !previousStatus.hasPrefix("migrated:")
            if !shouldRetry && !(allowRetryIfEmpty && previousStatus == "migrated:0") {
                return
            }
        }

        let existingCount = try querySingleInt64(db, sql: "SELECT COUNT(*) FROM clips;") ?? 0
        if existingCount > 0 {
            try setMetaLocked(key: migratedKey, value: "skipped_nonempty", db: db)
            return
        }

        guard FileManager.default.fileExists(atPath: legacyJSONURL.path) else {
            try setMetaLocked(key: migratedKey, value: "none", db: db)
            return
        }

        let data: Data
        do {
            data = try Data(contentsOf: legacyJSONURL)
        } catch {
            try setMetaLocked(key: migratedKey, value: "read_error", db: db)
            return
        }

        if data.isEmpty {
            try setMetaLocked(key: migratedKey, value: "empty", db: db)
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedItems: [ClipItem]
        if let batch = try? decoder.decode([ClipItem].self, from: data) {
            decodedItems = batch
        } else if let rawArray = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            var rescued: [ClipItem] = []
            rescued.reserveCapacity(rawArray.count)
            for element in rawArray {
                guard JSONSerialization.isValidJSONObject(element),
                      let itemData = try? JSONSerialization.data(withJSONObject: element),
                      let item = try? decoder.decode(ClipItem.self, from: itemData) else {
                    continue
                }
                rescued.append(item)
            }
            decodedItems = rescued
        } else {
            try setMetaLocked(key: migratedKey, value: "decode_error", db: db)
            return
        }

        // Deduplicate by UUID keeping the newest version, and skip excluded secrets.
        var deduped: [UUID: ClipItem] = [:]
        deduped.reserveCapacity(decodedItems.count)
        for item in decodedItems {
            if let text = item.text, ClipItem.isExcludedSecretText(text) {
                continue
            }
            if let existing = deduped[item.id] {
                if ClipConflictResolver.isNewer(item, than: existing) {
                    deduped[item.id] = item
                }
            } else {
                deduped[item.id] = item
            }
        }

        for item in deduped.values {
            try writeRowLocked(item, db: db)
            if item.isDeleted {
                try deleteFTSRowLocked(id: item.id, db: db)
            } else {
                try upsertFTSRowLocked(item, db: db)
            }
        }

        try setMetaLocked(key: migratedKey, value: "migrated:\(deduped.count)", db: db)
    }

    // MARK: - Core Operations

    private func markLocalWrite() {
        localWriteGeneration &+= 1
        warmSnapshot = nil
        let path = databaseURL.path
        Self.sharedSnapshotLock.withLock {
            Self.sharedEpochs[path, default: 0] &+= 1
            Self.sharedSnapshots.removeValue(forKey: path)
        }
    }

    private func currentDBFileVersion() -> DBFileVersion {
        let path = databaseURL.path
        let epoch = Self.sharedSnapshotLock.withLock { Self.sharedEpochs[path, default: 0] }
        return DBFileVersion(
            dbStamp: FileStamp.current(forPath: path),
            walStamp: FileStamp.current(forPath: path + "-wal"),
            processEpoch: epoch
        )
    }

    private func trySharedSnapshotRead(
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        originDeviceID: String?
    ) -> [ClipItem]? {
        let path = databaseURL.path
        guard let entry = Self.sharedSnapshotLock.withLock({ Self.sharedSnapshots[path] }) else {
            return nil
        }
        let current = currentDBFileVersion()
        guard current.dbStamp.exists,
              entry.version == current,
              (entry.earliestExpiresAt == nil || now < entry.earliestExpiresAt!) else {
            return nil
        }
        if let originDeviceID {
            // Only satisfy device-filtered queries from a complete snapshot so older items from this device aren't missed.
            guard entry.fetchedLimit == nil else { return nil }
            let source = pinnedOnly ? (entry.pinnedItems ?? entry.items.filter(\.isPinned)) : entry.items
            return Self.filterByDevice(source, originDeviceID: originDeviceID, limit: limit)
        }
        if !pinnedOnly {
            let coversRequest: Bool
            if let fetched = entry.fetchedLimit {
                coversRequest = (limit != nil && limit! <= fetched) || entry.items.count < fetched
            } else {
                coversRequest = true
            }
            guard coversRequest else { return nil }
            guard let limit, limit < entry.items.count else {
                return entry.items
            }
            return Array(entry.items.prefix(limit))
        } else if let pinned = entry.pinnedItems {
            guard let limit, limit < pinned.count else {
                return pinned
            }
            return Array(pinned.prefix(limit))
        }
        return nil
    }

    private static func filterByDevice(_ items: [ClipItem], originDeviceID: String, limit: Int?) -> [ClipItem] {
        var result: [ClipItem] = []
        if let limit {
            result.reserveCapacity(min(limit, items.count))
        }
        for item in items where item.originDeviceID == originDeviceID {
            result.append(item)
            if let limit, result.count >= limit {
                break
            }
        }
        return result
    }

    private func resetPruneTracking() {
        pruneTrackDataVersion = nil
        trackedUnpinnedCount = nil
        trackedEarliestExpiresAt = .unknown
        trackedOldestTombstoneAt = .unknown
    }

    private func recordExpiryTimestamp(_ ts: Double) {
        switch trackedEarliestExpiresAt {
        case .unknown:
            break
        case .none:
            trackedEarliestExpiresAt = .at(ts)
        case .at(let existing):
            if ts < existing {
                trackedEarliestExpiresAt = .at(ts)
            }
        }
    }

    private func recordTombstoneTimestamp(_ ts: Double) {
        switch trackedOldestTombstoneAt {
        case .unknown:
            break
        case .none:
            trackedOldestTombstoneAt = .at(ts)
        case .at(let existing):
            if ts < existing {
                trackedOldestTombstoneAt = .at(ts)
            }
        }
    }

    private func syncPruneTrackingLocked(db: OpaquePointer) throws {
        let ver = try queryDataVersionLocked(db)
        if pruneTrackDataVersion != ver {
            trackedUnpinnedCount = nil
            trackedEarliestExpiresAt = .unknown
            trackedOldestTombstoneAt = .unknown
            pruneTrackDataVersion = ver
        }
    }

    private func ensurePruneTrackingPopulatedLocked(db: OpaquePointer) throws {
        let needsStats: Bool
        if trackedUnpinnedCount == nil {
            needsStats = true
        } else if case .unknown = trackedEarliestExpiresAt {
            needsStats = true
        } else if case .unknown = trackedOldestTombstoneAt {
            needsStats = true
        } else {
            needsStats = false
        }
        guard needsStats else { return }

        try withCachedStatement(.pruneStats, db: db) { stmt in
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else {
                throw statementError(db, code: rc)
            }
            trackedUnpinnedCount = Int(sqlite3_column_int64(stmt, 0))
            if sqlite3_column_type(stmt, 1) == SQLITE_NULL {
                trackedEarliestExpiresAt = .none
            } else {
                trackedEarliestExpiresAt = .at(sqlite3_column_double(stmt, 1))
            }
            if sqlite3_column_type(stmt, 2) == SQLITE_NULL {
                trackedOldestTombstoneAt = .none
            } else {
                trackedOldestTombstoneAt = .at(sqlite3_column_double(stmt, 2))
            }
        }
    }

    private func upsertLocked(_ item: ClipItem, now: Date, db: OpaquePointer) throws -> UpsertOutcome {
        guard item.isDeleted || item.canUseContent(at: now) else {
            return .ignoredDuplicate(item)
        }

        if let remoteHLC = item.hlcTimestamp {
            _ = clock.receive(remoteHLC, now: now)
        }

        var replacingExpiredSameID = false
        if let existing = try fetchItemLocked(id: item.id, db: db) {
            if existing.isDeleted || !Self.isExpired(existing, at: now) {
                guard ClipConflictResolver.isNewer(item, than: existing) else {
                    return .ignoredDuplicate(existing)
                }
                let merged = ClipConflictResolver.preserveOrigin(from: existing, into: item)
                try writeRowLocked(merged, db: db)
                if merged.isDeleted {
                    try deleteFTSRowLocked(id: merged.id, db: db)
                    try purgeEchoesCoveredByTombstoneLocked(merged, db: db)
                } else {
                    try upsertFTSRowLocked(merged, isUpdate: true, db: db)
                }
                if let count = trackedUnpinnedCount {
                    let wasActiveUnpinned = !existing.isDeleted && !existing.isPinned
                    let isActiveUnpinned = !merged.isDeleted && !merged.isPinned
                    trackedUnpinnedCount = max(0, count + (isActiveUnpinned ? 1 : 0) - (wasActiveUnpinned ? 1 : 0))
                }
                if !merged.isDeleted, let exp = merged.expiresAt?.timeIntervalSince1970 {
                    recordExpiryTimestamp(exp)
                } else if merged.isDeleted, let del = merged.deletedAt?.timeIntervalSince1970 {
                    recordTombstoneTimestamp(del)
                }
                return .updated(merged)
            }
            replacingExpiredSameID = true
        }

        if item.isDeleted {
            try writeRowLocked(item, db: db)
            try deleteFTSRowLocked(id: item.id, db: db)
            try purgeEchoesCoveredByTombstoneLocked(item, db: db)
            if replacingExpiredSameID {
                trackedUnpinnedCount = nil
                trackedEarliestExpiresAt = .unknown
            }
            if let del = item.deletedAt?.timeIntervalSince1970 {
                recordTombstoneTimestamp(del)
            }
            return .inserted(item)
        }

        let nowSec = now.timeIntervalSince1970

        if let coveringTombstone = try fetchCoveringTombstoneLocked(
            contentHash: item.contentHash,
            createdAt: item.createdAt.timeIntervalSince1970,
            db: db
        ) {
            return .ignoredDuplicate(coveringTombstone)
        }

        if let recentSame = try fetchRecentSameLocked(
            contentHash: item.contentHash,
            createdAt: item.createdAt.timeIntervalSince1970,
            now: nowSec,
            db: db
        ) {
            return try applyCanonicalDuplicateLocked(incoming: item, existing: recentSame, db: db)
        }

        if let latest = try fetchLatestActiveLocked(now: nowSec, db: db),
           !latest.originDeviceID.isEmpty,
           latest.originDeviceID == item.originDeviceID,
           item.createdAt >= latest.createdAt,
           ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
            return .ignoredDuplicate(latest)
        }

        try writeRowLocked(item, db: db)
        try upsertFTSRowLocked(item, isUpdate: replacingExpiredSameID, db: db)
        if replacingExpiredSameID {
            trackedUnpinnedCount = nil
            trackedEarliestExpiresAt = .unknown
        } else if !item.isPinned, let count = trackedUnpinnedCount {
            trackedUnpinnedCount = count + 1
        }
        if let exp = item.expiresAt?.timeIntervalSince1970 {
            recordExpiryTimestamp(exp)
        }
        return .inserted(item)
    }

    private func applyCanonicalDuplicateLocked(
        incoming: ClipItem,
        existing: ClipItem,
        db: OpaquePointer
    ) throws -> UpsertOutcome {
        let resolved = ClipConflictResolver.resolveCrossDeviceDuplicate(incoming: incoming, existing: existing)
        guard resolved.changed else {
            return .ignoredDuplicate(existing)
        }
        let merged = resolved.merged
        if merged.id != existing.id {
            try deleteFTSRowLocked(id: existing.id, db: db)
            try withCachedStatement(.deleteClipByID, db: db) { stmt in
                bindText(stmt, index: 1, value: existing.id.uuidString)
                try stepDone(stmt, db: db)
            }
            try writeRowLocked(merged, db: db)
            try upsertFTSRowLocked(merged, isUpdate: false, db: db)
        } else {
            try writeRowLocked(merged, db: db)
            try upsertFTSRowLocked(merged, isUpdate: true, db: db)
        }
        if let count = trackedUnpinnedCount {
            let wasActiveUnpinned = !existing.isPinned
            let isActiveUnpinned = !merged.isPinned
            trackedUnpinnedCount = max(0, count + (isActiveUnpinned ? 1 : 0) - (wasActiveUnpinned ? 1 : 0))
        }
        if let exp = merged.expiresAt?.timeIntervalSince1970 {
            recordExpiryTimestamp(exp)
        }
        return .updated(merged)
    }

    private func updateLocalMediaLocked(
        existing: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int,
        now: Date,
        db: OpaquePointer
    ) throws -> ClipItem {
        var item = existing
        item.localMediaFileName = localMediaFileName
        item.mediaByteSize = mediaByteSize
        item.updatedAt = now
        try writeRowLocked(item, db: db)
        return item
    }

    private func maybePruneExpiredLocked(now: Date, maxUnpinnedItems: Int, db: OpaquePointer) throws {
        try ensurePruneTrackingPopulatedLocked(db: db)
        let nowSec = now.timeIntervalSince1970
        let tombstoneCutoff = nowSec - tombstoneRetention

        let needExpiry: Bool
        if case .at(let earliest) = trackedEarliestExpiresAt, earliest <= nowSec {
            needExpiry = true
        } else {
            needExpiry = false
        }

        let needTombstones: Bool
        if case .at(let oldest) = trackedOldestTombstoneAt, oldest <= tombstoneCutoff {
            needTombstones = true
        } else {
            needTombstones = false
        }

        let needOverflow = (trackedUnpinnedCount ?? 0) > maxUnpinnedItems

        guard needExpiry || needTombstones || needOverflow else {
            return
        }

        try pruneExpiredSelectiveLocked(
            nowSec: nowSec,
            maxUnpinnedItems: maxUnpinnedItems,
            pruneExpiring: needExpiry,
            pruneTombstones: needTombstones,
            pruneOverflow: needOverflow,
            db: db
        )
    }

    private func pruneExpiredLocked(now: Date, maxUnpinnedItems: Int, db: OpaquePointer) throws {
        try pruneExpiredSelectiveLocked(
            nowSec: now.timeIntervalSince1970,
            maxUnpinnedItems: maxUnpinnedItems,
            pruneExpiring: true,
            pruneTombstones: true,
            pruneOverflow: true,
            db: db
        )
    }

    private func pruneExpiredSelectiveLocked(
        nowSec: Double,
        maxUnpinnedItems: Int,
        pruneExpiring: Bool,
        pruneTombstones: Bool,
        pruneOverflow: Bool,
        db: OpaquePointer
    ) throws {
        // 1. Prune expired non-deleted items.
        if pruneExpiring {
            try withCachedStatement(.pruneExpiredFTS, db: db) { stmt in
                sqlite3_bind_double(stmt, 1, nowSec)
                try stepDone(stmt, db: db)
            }
            try withCachedStatement(.pruneExpiredClips, db: db) { stmt in
                sqlite3_bind_double(stmt, 1, nowSec)
                try stepDone(stmt, db: db)
            }
            trackedEarliestExpiresAt = .unknown
            trackedUnpinnedCount = nil
        }

        // 2. Prune tombstones past retention window.
        if pruneTombstones {
            let tombstoneCutoff = nowSec - tombstoneRetention
            try withCachedStatement(.pruneTombstones, db: db) { stmt in
                sqlite3_bind_double(stmt, 1, tombstoneCutoff)
                try stepDone(stmt, db: db)
            }
            trackedOldestTombstoneAt = .unknown
        }

        // 3. Enforce maxUnpinnedItems on active (non-deleted, unpinned) items.
        if pruneOverflow {
            var overflowIDs: [String] = []
            try withCachedStatement(.selectOverflowIDs, db: db) { stmt in
                sqlite3_bind_int64(stmt, 1, Int64(max(0, maxUnpinnedItems)))
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_ROW {
                        if let text = columnString(stmt, index: 0) {
                            overflowIDs.append(text)
                        }
                    } else if rc == SQLITE_DONE {
                        break
                    } else {
                        throw statementError(db, code: rc)
                    }
                }
            }

            if !overflowIDs.isEmpty {
                let ftsStmt = try prepareCachedStatement(.deleteFTS, db: db)
                let clipStmt = try prepareCachedStatement(.deleteClipByID, db: db)
                defer {
                    sqlite3_reset(ftsStmt)
                    sqlite3_clear_bindings(ftsStmt)
                    sqlite3_reset(clipStmt)
                    sqlite3_clear_bindings(clipStmt)
                }
                for idStr in overflowIDs {
                    sqlite3_reset(ftsStmt)
                    bindText(ftsStmt, index: 1, value: idStr)
                    try stepDone(ftsStmt, db: db)

                    sqlite3_reset(clipStmt)
                    bindText(clipStmt, index: 1, value: idStr)
                    try stepDone(clipStmt, db: db)
                }
                if let count = trackedUnpinnedCount {
                    trackedUnpinnedCount = max(0, count - overflowIDs.count)
                }
            }
        }
    }

    // MARK: - Queries

    private static let selectColumns = """
        id, kind, text, payload_data, thumbnail_data,
        media_file_name, media_mime_type, media_byte_size,
        remote_blob_id, local_media_file_name, content_hash,
        origin_device_id, origin_device_name, is_pinned,
        tags_json, created_at, updated_at, expires_at,
        deleted_at, hlc_timestamp
        """

    private static let selectPrefixedColumns = """
        c.id, c.kind, c.text, c.payload_data, c.thumbnail_data,
        c.media_file_name, c.media_mime_type, c.media_byte_size,
        c.remote_blob_id, c.local_media_file_name, c.content_hash,
        c.origin_device_id, c.origin_device_name, c.is_pinned,
        c.tags_json, c.created_at, c.updated_at, c.expires_at,
        c.deleted_at, c.hlc_timestamp
        """

    private enum StatementKey: Hashable {
        case dataVersion
        case beginImmediate
        case commit
        case rollback
        case fetchByID
        case fetchLatestActive
        case fetchRecentSame
        case fetchCoveringTombstone
        case selectEchoIDsCoveredByTombstone
        case writeRow
        case insertFTS
        case deleteFTS
        case deleteClipByID
        case listUnfilteredAll
        case listUnfilteredAllLimit
        case listUnfilteredPinned
        case listUnfilteredPinnedLimit
        case listUnfilteredDeviceAll
        case listUnfilteredDeviceAllLimit
        case listUnfilteredDevicePinned
        case listUnfilteredDevicePinnedLimit
        case listFTSAll
        case listFTSAllLimit
        case listFTSPinned
        case listFTSPinnedLimit
        case listFTSDeviceAll
        case listFTSDeviceAllLimit
        case listFTSDevicePinned
        case listFTSDevicePinnedLimit
        case listLIKEAll
        case listLIKEAllLimit
        case listLIKEPinned
        case listLIKEPinnedLimit
        case listLIKEDeviceAll
        case listLIKEDeviceAllLimit
        case listLIKEDevicePinned
        case listLIKEDevicePinnedLimit
        case listDevices
        case pruneExpiredFTS
        case pruneExpiredClips
        case pruneTombstones
        case selectOverflowIDs
        case pruneStats

        var sql: String {
            switch self {
            case .dataVersion:
                return "PRAGMA data_version;"
            case .beginImmediate:
                return "BEGIN IMMEDIATE;"
            case .commit:
                return "COMMIT;"
            case .rollback:
                return "ROLLBACK;"
            case .fetchByID:
                return "SELECT \(SQLiteClipStore.selectColumns) FROM clips WHERE id = ? LIMIT 1;"
            case .fetchLatestActive:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
                    ORDER BY created_at DESC,
                             CASE WHEN TRIM(origin_device_id) = '' THEN 1 ELSE 0 END ASC,
                             origin_device_id ASC,
                             LOWER(id) ASC
                    LIMIT 1;
                    """
            case .fetchRecentSame:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND LOWER(content_hash) = LOWER(?)
                      AND ABS(created_at - ?) < 30.0
                    ORDER BY created_at ASC,
                             CASE WHEN TRIM(origin_device_id) = '' THEN 1 ELSE 0 END ASC,
                             origin_device_id ASC,
                             LOWER(id) ASC
                    LIMIT 1;
                    """
            case .fetchCoveringTombstone:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NOT NULL
                      AND content_hash != ''
                      AND LOWER(content_hash) = LOWER(?)
                      AND ABS(created_at - ?) < 30.0
                      AND ? <= deleted_at
                    ORDER BY deleted_at DESC
                    LIMIT 1;
                    """
            case .selectEchoIDsCoveredByTombstone:
                return """
                    SELECT id, is_pinned FROM clips
                    WHERE deleted_at IS NULL
                      AND id != ?
                      AND LOWER(content_hash) = LOWER(?)
                      AND ABS(created_at - ?) < 30.0
                      AND created_at <= ?;
                    """
            case .writeRow:
                return """
                    INSERT OR REPLACE INTO clips (
                        id, kind, text, payload_data, thumbnail_data,
                        media_file_name, media_mime_type, media_byte_size,
                        remote_blob_id, local_media_file_name, content_hash,
                        origin_device_id, origin_device_name, is_pinned,
                        tags_json, tags_text, created_at, updated_at,
                        expires_at, deleted_at, hlc_timestamp
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
            case .insertFTS:
                return """
                    INSERT INTO clips_fts (clip_id, text, tags, origin_device_name, media_file_name)
                    VALUES (?, ?, ?, ?, ?);
                    """
            case .deleteFTS:
                return "DELETE FROM clips_fts WHERE clip_id = ?;"
            case .deleteClipByID:
                return "DELETE FROM clips WHERE id = ?;"
            case .listUnfilteredAll:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listUnfilteredAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listUnfilteredPinned:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listUnfilteredPinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listUnfilteredDeviceAll:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listUnfilteredDeviceAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listUnfilteredDevicePinned:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listUnfilteredDevicePinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listFTSAll:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                    ORDER BY c.is_pinned DESC, c.created_at DESC;
                    """
            case .listFTSAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                    ORDER BY c.is_pinned DESC, c.created_at DESC LIMIT ?;
                    """
            case .listFTSPinned:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                      AND c.is_pinned = 1
                    ORDER BY c.is_pinned DESC, c.created_at DESC;
                    """
            case .listFTSPinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                      AND c.is_pinned = 1
                    ORDER BY c.is_pinned DESC, c.created_at DESC LIMIT ?;
                    """
            case .listFTSDeviceAll:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND c.origin_device_id = ?
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                    ORDER BY c.is_pinned DESC, c.created_at DESC;
                    """
            case .listFTSDeviceAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND c.origin_device_id = ?
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                    ORDER BY c.is_pinned DESC, c.created_at DESC LIMIT ?;
                    """
            case .listFTSDevicePinned:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND c.origin_device_id = ?
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                      AND c.is_pinned = 1
                    ORDER BY c.is_pinned DESC, c.created_at DESC;
                    """
            case .listFTSDevicePinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectPrefixedColumns)
                    FROM clips c
                    INNER JOIN clips_fts f ON f.clip_id = c.id
                    WHERE clips_fts MATCH ?
                      AND c.deleted_at IS NULL
                      AND c.origin_device_id = ?
                      AND (c.expires_at IS NULL OR c.expires_at > ?)
                      AND c.is_pinned = 1
                    ORDER BY c.is_pinned DESC, c.created_at DESC LIMIT ?;
                    """
            case .listLIKEAll:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listLIKEAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listLIKEPinned:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listLIKEPinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listLIKEDeviceAll:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listLIKEDeviceAllLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listLIKEDevicePinned:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC;
                    """
            case .listLIKEDevicePinnedLimit:
                return """
                    SELECT \(SQLiteClipStore.selectColumns) FROM clips
                    WHERE deleted_at IS NULL
                      AND origin_device_id = ?
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND is_pinned = 1
                      AND (
                        LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                        OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                        OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                        OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
                      )
                    ORDER BY is_pinned DESC, created_at DESC LIMIT ?;
                    """
            case .listDevices:
                return """
                    SELECT
                        origin_device_id,
                        (SELECT c2.origin_device_name FROM clips c2
                         WHERE c2.deleted_at IS NULL
                           AND (c2.expires_at IS NULL OR c2.expires_at > ?)
                           AND c2.origin_device_id = clips.origin_device_id
                         ORDER BY c2.created_at DESC, c2.updated_at DESC
                         LIMIT 1) AS latest_device_name,
                        COUNT(*) AS item_count,
                        MAX(created_at) AS last_seen_at
                    FROM clips
                    WHERE deleted_at IS NULL
                      AND (expires_at IS NULL OR expires_at > ?)
                      AND origin_device_id != ''
                    GROUP BY origin_device_id
                    ORDER BY last_seen_at DESC, origin_device_id ASC;
                    """
            case .pruneExpiredFTS:
                return """
                    DELETE FROM clips_fts
                    WHERE clip_id IN (
                        SELECT id FROM clips
                        WHERE deleted_at IS NULL AND expires_at IS NOT NULL AND expires_at <= ?
                    );
                    """
            case .pruneExpiredClips:
                return """
                    DELETE FROM clips
                    WHERE deleted_at IS NULL AND expires_at IS NOT NULL AND expires_at <= ?;
                    """
            case .pruneTombstones:
                return """
                    DELETE FROM clips
                    WHERE deleted_at IS NOT NULL AND deleted_at <= ?;
                    """
            case .selectOverflowIDs:
                return """
                    SELECT id FROM clips
                    WHERE deleted_at IS NULL AND is_pinned = 0
                    ORDER BY created_at DESC
                    LIMIT -1 OFFSET ?;
                    """
            case .pruneStats:
                return """
                    SELECT
                        (SELECT COUNT(*) FROM clips WHERE deleted_at IS NULL AND is_pinned = 0),
                        (SELECT MIN(expires_at) FROM clips WHERE deleted_at IS NULL AND expires_at IS NOT NULL),
                        (SELECT MIN(deleted_at) FROM clips WHERE deleted_at IS NOT NULL);
                    """
            }
        }
    }

    private func queryDataVersionLocked(_ db: OpaquePointer) throws -> Int64 {
        let stmt = try prepareCachedStatement(.dataVersion, db: db)
        defer { sqlite3_reset(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        } else if rc == SQLITE_DONE {
            return 0
        } else {
            throw statementError(db, code: rc)
        }
    }

    private func listUnfilteredWithCacheLocked(
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        originDeviceID: String?,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        // Read data_version BEFORE SELECT so an external write concurrent with SELECT
        // always produces a newer data_version on the next call (never caches stale data).
        let currentVersion = try queryDataVersionLocked(db)

        if var snapshot = warmSnapshot,
           snapshot.dataVersion == currentVersion,
           snapshot.localGeneration == localWriteGeneration,
           (snapshot.earliestExpiresAt == nil || now < snapshot.earliestExpiresAt!) {
            if let originDeviceID {
                if snapshot.fetchedLimit == nil {
                    let source = pinnedOnly ? (snapshot.pinnedItems ?? snapshot.items.filter(\.isPinned)) : snapshot.items
                    return Self.filterByDevice(source, originDeviceID: originDeviceID, limit: limit)
                }
            } else if !pinnedOnly {
                let coversRequest: Bool
                if let fetched = snapshot.fetchedLimit {
                    coversRequest = (limit != nil && limit! <= fetched) || snapshot.items.count < fetched
                } else {
                    coversRequest = true
                }
                if coversRequest {
                    guard let limit, limit < snapshot.items.count else {
                        return snapshot.items
                    }
                    if snapshot.cachedPrefixLimit == limit,
                       !snapshot.cachedPrefixPinnedOnly,
                       let cached = snapshot.cachedPrefixItems {
                        return cached
                    }
                    let slice = Array(snapshot.items.prefix(limit))
                    snapshot.cachedPrefixLimit = limit
                    snapshot.cachedPrefixPinnedOnly = false
                    snapshot.cachedPrefixItems = slice
                    warmSnapshot = snapshot
                    return slice
                }
            } else if let pinned = snapshot.pinnedItems {
                guard let limit, limit < pinned.count else {
                    return pinned
                }
                if snapshot.cachedPrefixLimit == limit,
                   snapshot.cachedPrefixPinnedOnly,
                   let cached = snapshot.cachedPrefixItems {
                    return cached
                }
                let slice = Array(pinned.prefix(limit))
                snapshot.cachedPrefixLimit = limit
                snapshot.cachedPrefixPinnedOnly = true
                snapshot.cachedPrefixItems = slice
                warmSnapshot = snapshot
                return slice
            }
        }

        let preQueryFileVersion = currentDBFileVersion()
        let rows = try listUnfilteredLocked(
            now: now,
            limit: limit,
            pinnedOnly: pinnedOnly,
            originDeviceID: originDeviceID,
            db: db
        )

        if !pinnedOnly && originDeviceID == nil {
            let isComplete = (limit == nil) || (rows.count < limit!)
            var earliest: Double?
            for item in rows {
                if let exp = item.expiresAt?.timeIntervalSince1970 {
                    if let cur = earliest {
                        if exp < cur { earliest = exp }
                    } else {
                        earliest = exp
                    }
                }
            }
            let pinned: [ClipItem]? = isComplete ? rows.filter(\.isPinned) : nil
            let fetchedLimit = isComplete ? nil : limit
            warmSnapshot = WarmSnapshot(
                dataVersion: currentVersion,
                localGeneration: localWriteGeneration,
                fetchedLimit: fetchedLimit,
                items: rows,
                pinnedItems: pinned,
                earliestExpiresAt: earliest,
                cachedPrefixLimit: nil,
                cachedPrefixPinnedOnly: false,
                cachedPrefixItems: nil
            )
            if preQueryFileVersion.dbStamp.exists {
                let path = databaseURL.path
                let entry = SharedSnapshotEntry(
                    version: preQueryFileVersion,
                    fetchedLimit: fetchedLimit,
                    items: rows,
                    pinnedItems: pinned,
                    earliestExpiresAt: earliest
                )
                Self.sharedSnapshotLock.withLock {
                    if Self.sharedSnapshots.count > 32 {
                        Self.sharedSnapshots.removeAll(keepingCapacity: true)
                    }
                    Self.sharedSnapshots[path] = entry
                }
            }
        }
        return rows
    }

    private func fetchItemLocked(id: UUID, db: OpaquePointer) throws -> ClipItem? {
        try withCachedStatement(.fetchByID, db: db) { stmt in
            bindText(stmt, index: 1, value: id.uuidString)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return decodeRow(stmt)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func fetchLatestActiveLocked(now: Double, db: OpaquePointer) throws -> ClipItem? {
        try withCachedStatement(.fetchLatestActive, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return decodeRow(stmt)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func fetchRecentSameLocked(
        contentHash: String,
        createdAt: Double,
        now: Double,
        db: OpaquePointer
    ) throws -> ClipItem? {
        try withCachedStatement(.fetchRecentSame, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, index: 2, value: contentHash)
            sqlite3_bind_double(stmt, 3, createdAt)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return decodeRow(stmt)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func fetchCoveringTombstoneLocked(
        contentHash: String,
        createdAt: Double,
        db: OpaquePointer
    ) throws -> ClipItem? {
        guard !contentHash.isEmpty else { return nil }
        return try withCachedStatement(.fetchCoveringTombstone, db: db) { stmt in
            bindText(stmt, index: 1, value: contentHash)
            sqlite3_bind_double(stmt, 2, createdAt)
            sqlite3_bind_double(stmt, 3, createdAt)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return decodeRow(stmt)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func purgeEchoesCoveredByTombstoneLocked(_ tombstone: ClipItem, db: OpaquePointer) throws {
        guard let deletedAt = tombstone.deletedAt?.timeIntervalSince1970,
              !tombstone.contentHash.isEmpty else {
            return
        }
        var doomed: [(id: String, isPinned: Bool)] = []
        try withCachedStatement(.selectEchoIDsCoveredByTombstone, db: db) { stmt in
            bindText(stmt, index: 1, value: tombstone.id.uuidString)
            bindText(stmt, index: 2, value: tombstone.contentHash)
            sqlite3_bind_double(stmt, 3, tombstone.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 4, deletedAt)
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    if let idStr = columnString(stmt, index: 0) {
                        let pinned = sqlite3_column_int(stmt, 1) != 0
                        doomed.append((idStr, pinned))
                    }
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    throw statementError(db, code: rc)
                }
            }
        }
        guard !doomed.isEmpty else { return }
        let ftsStmt = try prepareCachedStatement(.deleteFTS, db: db)
        let clipStmt = try prepareCachedStatement(.deleteClipByID, db: db)
        defer {
            sqlite3_reset(ftsStmt)
            sqlite3_clear_bindings(ftsStmt)
            sqlite3_reset(clipStmt)
            sqlite3_clear_bindings(clipStmt)
        }
        var removedUnpinned = 0
        for entry in doomed {
            sqlite3_reset(ftsStmt)
            bindText(ftsStmt, index: 1, value: entry.id)
            try stepDone(ftsStmt, db: db)

            sqlite3_reset(clipStmt)
            bindText(clipStmt, index: 1, value: entry.id)
            try stepDone(clipStmt, db: db)

            if !entry.isPinned {
                removedUnpinned += 1
            }
        }
        if removedUnpinned > 0, let count = trackedUnpinnedCount {
            trackedUnpinnedCount = max(0, count - removedUnpinned)
        }
    }

    private func listUnfilteredLocked(
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        originDeviceID: String?,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        if let originDeviceID {
            let key: StatementKey = switch (pinnedOnly, limit != nil) {
            case (false, false): .listUnfilteredDeviceAll
            case (false, true): .listUnfilteredDeviceAllLimit
            case (true, false): .listUnfilteredDevicePinned
            case (true, true): .listUnfilteredDevicePinnedLimit
            }
            return try withCachedStatement(key, db: db) { stmt in
                bindText(stmt, index: 1, value: originDeviceID)
                sqlite3_bind_double(stmt, 2, now)
                if let limit {
                    sqlite3_bind_int64(stmt, 3, Int64(limit))
                }
                return try readAllRows(stmt, db: db, capacityHint: limit)
            }
        }

        let key: StatementKey = switch (pinnedOnly, limit != nil) {
        case (false, false): .listUnfilteredAll
        case (false, true): .listUnfilteredAllLimit
        case (true, false): .listUnfilteredPinned
        case (true, true): .listUnfilteredPinnedLimit
        }

        return try withCachedStatement(key, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            if let limit {
                sqlite3_bind_int64(stmt, 2, Int64(limit))
            }
            return try readAllRows(stmt, db: db, capacityHint: limit)
        }
    }

    private func listFTSLocked(
        ftsQuery: String,
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        originDeviceID: String?,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        if let originDeviceID {
            let key: StatementKey = switch (pinnedOnly, limit != nil) {
            case (false, false): .listFTSDeviceAll
            case (false, true): .listFTSDeviceAllLimit
            case (true, false): .listFTSDevicePinned
            case (true, true): .listFTSDevicePinnedLimit
            }
            return try withCachedStatement(key, db: db) { stmt in
                bindText(stmt, index: 1, value: ftsQuery)
                bindText(stmt, index: 2, value: originDeviceID)
                sqlite3_bind_double(stmt, 3, now)
                if let limit {
                    sqlite3_bind_int64(stmt, 4, Int64(limit))
                }
                return try readAllRows(stmt, db: db, capacityHint: limit)
            }
        }

        let key: StatementKey = switch (pinnedOnly, limit != nil) {
        case (false, false): .listFTSAll
        case (false, true): .listFTSAllLimit
        case (true, false): .listFTSPinned
        case (true, true): .listFTSPinnedLimit
        }

        return try withCachedStatement(key, db: db) { stmt in
            bindText(stmt, index: 1, value: ftsQuery)
            sqlite3_bind_double(stmt, 2, now)
            if let limit {
                sqlite3_bind_int64(stmt, 3, Int64(limit))
            }
            return try readAllRows(stmt, db: db, capacityHint: limit)
        }
    }

    private func listLIKELocked(
        query: String,
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        originDeviceID: String?,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        let escaped = Self.escapeLIKEPattern(query.lowercased())
        let pattern = "%\(escaped)%"

        if let originDeviceID {
            let key: StatementKey = switch (pinnedOnly, limit != nil) {
            case (false, false): .listLIKEDeviceAll
            case (false, true): .listLIKEDeviceAllLimit
            case (true, false): .listLIKEDevicePinned
            case (true, true): .listLIKEDevicePinnedLimit
            }
            return try withCachedStatement(key, db: db) { stmt in
                bindText(stmt, index: 1, value: originDeviceID)
                sqlite3_bind_double(stmt, 2, now)
                bindText(stmt, index: 3, value: pattern)
                bindText(stmt, index: 4, value: pattern)
                bindText(stmt, index: 5, value: pattern)
                bindText(stmt, index: 6, value: pattern)
                if let limit {
                    sqlite3_bind_int64(stmt, 7, Int64(limit))
                }
                return try readAllRows(stmt, db: db, capacityHint: limit)
            }
        }

        let key: StatementKey = switch (pinnedOnly, limit != nil) {
        case (false, false): .listLIKEAll
        case (false, true): .listLIKEAllLimit
        case (true, false): .listLIKEPinned
        case (true, true): .listLIKEPinnedLimit
        }

        return try withCachedStatement(key, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, index: 2, value: pattern)
            bindText(stmt, index: 3, value: pattern)
            bindText(stmt, index: 4, value: pattern)
            bindText(stmt, index: 5, value: pattern)
            if let limit {
                sqlite3_bind_int64(stmt, 6, Int64(limit))
            }
            return try readAllRows(stmt, db: db, capacityHint: limit)
        }
    }

    // MARK: - Row Persistence & FTS5 Sync

    private func writeRowLocked(_ item: ClipItem, db: OpaquePointer) throws {
        let tagsJSON: String
        let tagsText: String
        if item.tags.isEmpty {
            tagsJSON = "[]"
            tagsText = ""
        } else {
            if let data = try? tagsEncoder.encode(item.tags),
               let str = String(data: data, encoding: .utf8) {
                tagsJSON = str
            } else {
                tagsJSON = "[]"
            }
            tagsText = item.tags.joined(separator: " ")
        }

        try withCachedStatement(.writeRow, db: db) { stmt in
            bindText(stmt, index: 1, value: item.id.uuidString)
            bindText(stmt, index: 2, value: item.kind.rawValue)
            bindOptionalText(stmt, index: 3, value: item.text)
            bindOptionalBlob(stmt, index: 4, value: item.payloadData)
            bindOptionalBlob(stmt, index: 5, value: item.thumbnailData)
            bindOptionalText(stmt, index: 6, value: item.mediaFileName)
            bindOptionalText(stmt, index: 7, value: item.mediaMimeType)
            if let size = item.mediaByteSize {
                sqlite3_bind_int64(stmt, 8, Int64(size))
            } else {
                sqlite3_bind_null(stmt, 8)
            }
            bindOptionalText(stmt, index: 9, value: item.remoteBlobID)
            bindOptionalText(stmt, index: 10, value: item.localMediaFileName)
            bindText(stmt, index: 11, value: item.contentHash)
            bindText(stmt, index: 12, value: item.originDeviceID)
            bindText(stmt, index: 13, value: item.originDeviceName)
            sqlite3_bind_int(stmt, 14, item.isPinned ? 1 : 0)
            bindText(stmt, index: 15, value: tagsJSON)
            bindText(stmt, index: 16, value: tagsText)
            sqlite3_bind_double(stmt, 17, item.createdAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 18, item.updatedAt.timeIntervalSince1970)
            if let expiresAt = item.expiresAt {
                sqlite3_bind_double(stmt, 19, expiresAt.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 19)
            }
            if let deletedAt = item.deletedAt {
                sqlite3_bind_double(stmt, 20, deletedAt.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 20)
            }
            bindOptionalText(stmt, index: 21, value: item.hlcTimestamp)
            try stepDone(stmt, db: db)
        }
    }

    private func upsertFTSRowLocked(_ item: ClipItem, isUpdate: Bool = true, db: OpaquePointer) throws {
        if isUpdate {
            try deleteFTSRowLocked(id: item.id, db: db)
        }
        try withCachedStatement(.insertFTS, db: db) { stmt in
            bindText(stmt, index: 1, value: item.id.uuidString)
            bindText(stmt, index: 2, value: item.text ?? "")
            bindText(stmt, index: 3, value: item.tags.isEmpty ? "" : item.tags.joined(separator: " "))
            bindText(stmt, index: 4, value: item.originDeviceName)
            bindText(stmt, index: 5, value: item.mediaFileName ?? "")
            try stepDone(stmt, db: db)
        }
    }

    private func deleteFTSRowLocked(id: UUID, db: OpaquePointer) throws {
        try withCachedStatement(.deleteFTS, db: db) { stmt in
            bindText(stmt, index: 1, value: id.uuidString)
            try stepDone(stmt, db: db)
        }
    }

    // MARK: - Decoding Helpers

    private func readAllRows(_ stmt: OpaquePointer, db: OpaquePointer, capacityHint: Int? = nil) throws -> [ClipItem] {
        var results: [ClipItem] = []
        if let hint = capacityHint, hint > 0 {
            results.reserveCapacity(min(hint, 256))
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let item = decodeRow(stmt) {
                    results.append(item)
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw statementError(db, code: rc)
            }
        }
        return results
    }

    private func decodeRow(_ stmt: OpaquePointer) -> ClipItem? {
        guard let idStr = columnString(stmt, index: 0),
              let id = UUID(uuidString: idStr),
              let kindRaw = columnString(stmt, index: 1),
              let kind = ClipContentKind(rawValue: kindRaw),
              let contentHash = columnString(stmt, index: 10),
              let originDeviceID = columnString(stmt, index: 11),
              let originDeviceName = columnString(stmt, index: 12) else {
            return nil
        }

        let text = columnString(stmt, index: 2)
        let payloadData = columnBlob(stmt, index: 3)
        let thumbnailData = columnBlob(stmt, index: 4)
        let mediaFileName = columnString(stmt, index: 5)
        let mediaMimeType = columnString(stmt, index: 6)
        let mediaByteSize: Int? = sqlite3_column_type(stmt, 7) == SQLITE_NULL
            ? nil
            : Int(sqlite3_column_int64(stmt, 7))
        let remoteBlobID = columnString(stmt, index: 8)
        let localMediaFileName = columnString(stmt, index: 9)
        let isPinned = sqlite3_column_int(stmt, 13) != 0
        let tags: [String]
        if let tagsJSON = columnString(stmt, index: 14) {
            tags = decodeTags(tagsJSON)
        } else {
            tags = []
        }

        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16))
        let expiresAt: Date? = sqlite3_column_type(stmt, 17) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
        let deletedAt: Date? = sqlite3_column_type(stmt, 18) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 18))
        let hlcTimestamp = columnString(stmt, index: 19)

        return ClipItem(
            id: id,
            kind: kind,
            text: text,
            payloadData: payloadData,
            thumbnailData: thumbnailData,
            mediaFileName: mediaFileName,
            mediaMimeType: mediaMimeType,
            mediaByteSize: mediaByteSize,
            remoteBlobID: remoteBlobID,
            localMediaFileName: localMediaFileName,
            contentHash: contentHash,
            originDeviceID: originDeviceID,
            originDeviceName: originDeviceName,
            isPinned: isPinned,
            tags: tags,
            createdAt: createdAt,
            updatedAt: updatedAt,
            expiresAt: expiresAt,
            deletedAt: deletedAt,
            hlcTimestamp: hlcTimestamp
        )
    }

    // MARK: - Meta Table

    private func getMetaLocked(key: String, db: OpaquePointer) throws -> String? {
        try withStatement(db, sql: "SELECT value FROM clipnest_meta WHERE key = ? LIMIT 1;") { stmt in
            bindText(stmt, index: 1, value: key)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return columnString(stmt, index: 0)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func setMetaLocked(key: String, value: String, db: OpaquePointer) throws {
        try withStatement(db, sql: "INSERT OR REPLACE INTO clipnest_meta (key, value) VALUES (?, ?);") { stmt in
            bindText(stmt, index: 1, value: key)
            bindText(stmt, index: 2, value: value)
            try stepDone(stmt, db: db)
        }
    }

    // MARK: - Low-level SQLite Utilities

    private func prepareCachedStatement(_ key: StatementKey, db: OpaquePointer) throws -> OpaquePointer {
        if let cached = stmtCache[key] {
            return cached
        }
        var prepared: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, key.sql, -1, &prepared, nil)
        guard rc == SQLITE_OK, let valid = prepared else {
            throw statementError(db, code: rc)
        }
        stmtCache[key] = valid
        return valid
    }

    private func withCachedStatement<T>(
        _ key: StatementKey,
        db: OpaquePointer,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let stmt = try prepareCachedStatement(key, db: db)
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return try body(stmt)
    }

    private func stepCachedWithRetry(_ key: StatementKey, db: OpaquePointer, maxAttempts: Int = 8) throws {
        let stmt = try prepareCachedStatement(key, db: db)
        defer { sqlite3_reset(stmt) }
        for attempt in 0..<maxAttempts {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            sqlite3_reset(stmt)
            if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && attempt + 1 < maxAttempts {
                usleep(useconds_t(5_000 * (attempt + 1)))
                continue
            }
            throw statementError(db, code: rc)
        }
    }

    private func withWriteTransaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try stepCachedWithRetry(.beginImmediate, db: db)
        do {
            let result = try body()
            try stepCachedWithRetry(.commit, db: db)
            let path = databaseURL.path
            Self.sharedSnapshotLock.withLock {
                Self.sharedEpochs[path, default: 0] &+= 1
                Self.sharedSnapshots.removeValue(forKey: path)
            }
            return result
        } catch {
            _ = try? withCachedStatement(.rollback, db: db) { stmt in
                _ = sqlite3_step(stmt)
            }
            warmSnapshot = nil
            resetPruneTracking()
            throw error
        }
    }

    private func withStatement<T>(_ db: OpaquePointer, sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw statementError(db, code: rc)
        }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    private func exec(_ db: OpaquePointer, sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw statementError(db, code: rc)
        }
    }

    private func execWithRetry(_ db: OpaquePointer, sql: String, maxAttempts: Int = 8) throws {
        for attempt in 0..<maxAttempts {
            let rc = sqlite3_exec(db, sql, nil, nil, nil)
            if rc == SQLITE_OK { return }
            if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && attempt + 1 < maxAttempts {
                usleep(useconds_t(5_000 * (attempt + 1)))
                continue
            }
            throw statementError(db, code: rc)
        }
    }

    private func stepDone(_ stmt: OpaquePointer, db: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw statementError(db, code: rc)
        }
    }

    private func querySingleInt64(_ db: OpaquePointer, sql: String) throws -> Int64? {
        try withStatement(db, sql: sql) { stmt in
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return sqlite3_column_int64(stmt, 0)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func querySingleString(_ db: OpaquePointer, sql: String) throws -> String? {
        try withStatement(db, sql: sql) { stmt in
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return columnString(stmt, index: 0)
            } else if rc == SQLITE_DONE {
                return nil
            } else {
                throw statementError(db, code: rc)
            }
        }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, Self.sqliteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            bindText(stmt, index: index, value: value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, index: Int32, value: Data?) {
        guard let value else {
            sqlite3_bind_null(stmt, index)
            return
        }
        if value.isEmpty {
            sqlite3_bind_blob(stmt, index, nil, 0, Self.sqliteTransient)
            return
        }
        value.withUnsafeBytes { rawBuffer in
            _ = sqlite3_bind_blob(stmt, index, rawBuffer.baseAddress, Int32(rawBuffer.count), Self.sqliteTransient)
        }
    }

    private func decodeTags(_ json: String) -> [String] {
        if json.isEmpty || json == "[]" {
            return []
        }
        let utf8 = json.utf8
        // Fast path for unescaped JSON string arrays (e.g. ["url"], ["email","work"]).
        if utf8.first == UInt8(ascii: "["),
           utf8.last == UInt8(ascii: "]"),
           !utf8.contains(UInt8(ascii: "\\")) {
            var result: [String] = []
            var idx = utf8.index(after: utf8.startIndex)
            let end = utf8.index(before: utf8.endIndex)
            while idx < end {
                while idx < end && (utf8[idx] == UInt8(ascii: " ") || utf8[idx] == UInt8(ascii: ",")) {
                    idx = utf8.index(after: idx)
                }
                guard idx < end else { break }
                guard utf8[idx] == UInt8(ascii: "\"") else {
                    result.removeAll()
                    break
                }
                let startQuote = utf8.index(after: idx)
                var closeQuote = startQuote
                while closeQuote < end && utf8[closeQuote] != UInt8(ascii: "\"") {
                    closeQuote = utf8.index(after: closeQuote)
                }
                guard closeQuote < end else {
                    result.removeAll()
                    break
                }
                if let tag = String(json[startQuote..<closeQuote]) as String? {
                    result.append(tag)
                }
                idx = utf8.index(after: closeQuote)
            }
            if !result.isEmpty {
                return result
            }
        }
        if let data = json.data(using: .utf8),
           let decoded = try? tagsDecoder.decode([String].self, from: data) {
            return decoded
        }
        return []
    }

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        if byteCount == 0 {
            return ""
        }
        return String(decoding: UnsafeBufferPointer(start: cStr, count: byteCount), as: UTF8.self)
    }

    private func columnBlob(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, index) else {
            return byteCount == 0 ? Data() : nil
        }
        return Data(bytes: ptr, count: byteCount)
    }

    private func statementError(_ db: OpaquePointer, code: Int32) -> SQLiteClipStoreError {
        let msg = String(cString: sqlite3_errmsg(db))
        return .statementFailed(code: code, message: msg)
    }

    private static func isExpired(_ item: ClipItem, at date: Date) -> Bool {
        item.expiresAt.map { $0 <= date } ?? false
    }

    /// Sanitizes an arbitrary user search string into a safe FTS5 `MATCH` expression.
    /// Wraps each whitespace-separated token in double quotes with prefix matching (`"token"*`)
    /// so FTS5 operators (`AND`, `OR`, `NOT`, `NEAR`, `:`, `^`, `*`, parentheses) can never cause syntax errors.
    static func sanitizeFTSQuery(_ trimmed: String) -> String? {
        let tokens = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        let escapedTokens: [String] = tokens.compactMap { token in
            // FTS5 requires at least one searchable character inside quotes; pure punctuation tokens fall back to LIKE.
            guard token.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
                return nil
            }
            let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\"*"
        }
        guard escapedTokens.count == tokens.count, !escapedTokens.isEmpty else {
            return nil
        }
        return escapedTokens.joined(separator: " ")
    }

    private static func escapeLIKEPattern(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
