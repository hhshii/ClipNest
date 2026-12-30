import Foundation
import SQLite3
import ClipNestSQLite
#if canImport(OSLog)
import OSLog
private let sqliteStoreLogger = Logger(subsystem: "app.fawen.clipnest", category: "sqlite-store")
#endif

public enum SQLiteClipStoreError: Error, Equatable, Sendable {
    case openFailed(code: Int32, message: String)
    case statementFailed(code: Int32, message: String)
    case migrationFailed(String)
}

/// Zero-dependency SQLite-backed `ClipStore` using system `SQLite3` with WAL concurrency,
/// rowid-aligned FTS5 search, HLC/tombstone conflict resolution, and legacy JSON migration.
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
    private var tagCache: [String: [String]] = [:]

    private struct ListRequest: Hashable, Sendable {
        let limit: Int?, query: String?, pinnedOnly: Bool, device: String?
        var isHistory: Bool { query == nil && !pinnedOnly && device == nil }
    }

    private struct Snapshot: Sendable {
        let request: ListRequest, items: [ClipItem], expiresAt: Date?
        init(_ request: ListRequest, items: [ClipItem]) {
            self.request = request; self.items = items; expiresAt = items.lazy.compactMap(\.expiresAt).min()
        }
        var isComplete: Bool { request.isHistory && request.limit != items.count }

        func newestPrefix(limit: Int, now: Date) -> [ClipItem]? {
            // Pinned items and tied timestamps have different sort rules in the newest query.
            guard items.first?.isPinned != true, isComplete || items.count > limit else { return nil }
            if let expiresAt, expiresAt <= now { return nil }
            if limit == 1, items.count > 1, items[0].createdAt == items[1].createdAt { return nil }
            return Array(items.prefix(limit))
        }

        func results(for filter: ListRequest, now: Date) -> [ClipItem]? {
            if let expiresAt, expiresAt <= now { return nil }
            if filter == request { return items }
            guard request.isHistory, filter.query == nil else { return nil }
            let limit = filter.limit ?? .max
            if !isComplete && (filter.device != nil || limit > items.count) { return nil }
            if filter.isHistory { return limit >= items.count ? items : Array(items.prefix(limit)) }
            return Array(items.lazy.filter {
                (!filter.pinnedOnly || $0.isPinned) && (filter.device == nil || filter.device == $0.originDeviceID)
            }.prefix(limit))
        }
    }

    private struct DBFileVersion: Equatable, Sendable {
        let database: FileClipStore.FileVersion, wal: FileClipStore.FileVersion
    }

    private static let sharedSnapshotLock = NSLock()
    private nonisolated(unsafe) static var sharedSnapshots: [String: (version: DBFileVersion, snapshot: Snapshot)] = [:]
    private nonisolated(unsafe) static var commitCount: UInt64 = 0

    // Local commits update `history` in place when warm; PRAGMA data_version catches writes by other connections.
    private var history: (version: Int64, snapshot: Snapshot)?
    private var lastRead: (version: Int64, snapshot: Snapshot)?
    private var queryCache: (version: Int64, entries: [ListRequest: Snapshot]) = (-1, [:])

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let currentSchemaVersion: Int32 = 4

    public init(databaseURL: URL = AppGroupConfig.sharedSQLiteStoreURL(), legacyJSONURL: URL? = nil,
                maxUnpinnedItems: Int = 200, tombstoneRetention: TimeInterval = ClipStoreDefaults.tombstoneRetention) {
        self.databaseURL = databaseURL
        self.legacyJSONURL = legacyJSONURL ?? databaseURL.deletingLastPathComponent().appendingPathComponent(AppGroupConfig.storeFileName)
        self.maxUnpinnedItems = max(0, maxUnpinnedItems)
        self.tombstoneRetention = max(0, tombstoneRetention)
    }

    deinit {
        Self.closeConnection(db, statements: stmtCache)
    }

    public func close() {
        Self.closeConnection(db, statements: stmtCache)
        db = nil
        stmtCache.removeAll()
        history = nil; lastRead = nil; queryCache = (-1, [:]); tagCache.removeAll()
    }

    private static func closeConnection(_ db: OpaquePointer?, statements: [StatementKey: OpaquePointer]) {
        guard let db else { return }
        for stmt in statements.values { sqlite3_finalize(stmt) }
        clipnest_prepare_close(db)
        sqlite3_close_v2(db)
    }

    /// Prepare hot statements and warm the history snapshot during sync startup.
    func prepareForSync() throws {
        let handle = try ensureOpen()
        let keys: [StatementKey] = [
            .dataVersion, .beginImmediate, .commit, .rollback, .fetchByID,
            .fetchNewest, .fetchRecentSame,
            .fetchCoveringTombstone, .writeRow, .insertFTS, .deleteFTS, .pruneExpiredClips, .pruneOverflow,
        ]
        for key in keys { _ = try prepareCachedStatement(key, db: handle) }
        if history == nil {
            let version = try queryDataVersionLocked(handle)
            let prefix = ListRequest(limit: 256, query: nil, pinnedOnly: false, device: nil)
            history = (version, Snapshot(prefix, items: try listLocked(prefix, now: Date().timeIntervalSince1970, db: handle)))
        }
    }

    /// Serialize gestures from the app, Share and App Intents even when they start in the same millisecond.
    func reserveCopyTimestamp(deviceID: String, now: Date = Date()) throws -> String {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let key = "last_copy"
            let previous = try getMetaLocked(key: key, db: db)
            let newest = try fetchNewestLocked(limit: 1, now: now.timeIntervalSince1970, db: db).first?.copyOrder
            var clock = HybridLogicalClock(deviceID: deviceID)
            let stamp: String
            if let last = [previous, newest].compactMap({ $0 }).max(),
               let parsed = HLCTimestamp(rawValue: last),
               Double(parsed.physicalMs) / 1000 <= now.timeIntervalSince1970 + 5 {
                stamp = clock.receive(last, now: now)
            } else {
                stamp = clock.tick(now: now)
            }
            try setMetaLocked(key: key, value: stamp, db: db)
            return stamp
        }
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome { try await upsertBatch([item])[0] }

    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        guard !items.isEmpty else { return [] }
        let handle = try ensureOpen()
        if items.count == 1 {
            let item = items[0]
            if !item.isDeleted && !item.canUseContent() { return [.ignoredDuplicate(item)] }
            // A stale replay can finish after a single read. New captures still resolve conflicts under the writer lock.
            if let existing = try fetchItemLocked(id: item.id, db: handle),
               existing.isDeleted || !Self.isExpired(existing, at: Date()), ClipConflictResolver.mergedUpdate(item, existing: existing) == nil {
                return [.ignoredDuplicate(existing)]
            }
        }
        let previous = items.count == 1 ? history : nil
        var evicted: [UUID] = []
        let outcomes = try withWriteTransaction(handle) {
            let now = Date()
            let results = try items.map { try upsertLocked($0, now: now, db: handle) }
            if results.contains(where: \.changed) {
                evicted = try pruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: handle)
            }
            return results
        }
        // Only a single insert has an unambiguous delta. Other transactions may replace an ID,
        // remove several echoes or modify the same row twice. Read their final state from SQLite.
        if let previous, previous.snapshot.isComplete, case .inserted(let item) = outcomes[0], !item.isDeleted {
            cacheInsertion(item, evicted: evicted, previous: previous)
        }
        return outcomes
    }

    public func updateLocalMedia(id: UUID, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try saveLocalMedia(id: id, expected: nil, name: localMediaFileName, size: mediaByteSize)
    }

    public func attachLocalMedia(matching expected: ClipItem, localMediaFileName: String, mediaByteSize: Int) async throws -> ClipItem? {
        try saveLocalMedia(id: expected.id, expected: expected, name: localMediaFileName, size: mediaByteSize)
    }

    private func saveLocalMedia(id: UUID, expected: ClipItem?, name: String, size: Int) throws -> ClipItem? {
        let handle = try ensureOpen()
        return try withWriteTransaction(handle) {
            guard var item = try fetchItemLocked(id: id, db: handle), !item.isDeleted, item.canUseContent() else { return nil }
            if let expected {
                guard item.kind == expected.kind, item.contentHash == expected.contentHash, item.localMediaFileName == nil else { return nil }
            }
            item.localMediaFileName = name; item.mediaByteSize = size; item.updatedAt = Date()
            _ = try writeRowLocked(item, db: handle)
            return item
        }
    }

    public func attachLocalOCRText(id: UUID, expectedContentHash: String, recognizedText: String) async throws -> ClipItem? {
        guard !Self.isBlank(recognizedText), !ClipItem.isExcludedSecretText(recognizedText) else { return nil }
        let handle = try ensureOpen()
        return try withWriteTransaction(handle) {
            let now = Date()
            guard var cur = try fetchItemLocked(id: id, db: handle), !cur.isDeleted, !Self.isExpired(cur, at: now),
                  cur.kind == .image, cur.contentHash == expectedContentHash, cur.text.map(Self.isBlank) ?? true else { return nil }
            cur.text = recognizedText
            let rowid = try writeRowLocked(cur, db: handle)
            try upsertFTSRowLocked(cur, rowid: rowid, isUpdate: true, db: handle)
            return cur
        }
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false, originDeviceID: String? = nil) async throws -> [ClipItem] {
        let request = ListRequest(limit: limit.flatMap { $0 > 0 ? $0 : nil }, query: Self.normalizeQuery(query),
                                  pinnedOnly: pinnedOnly, device: originDeviceID.flatMap { $0.isEmpty ? nil : $0 })
        if db == nil, request.query == nil, let result = sharedSnapshot()?.results(for: request, now: Date()) { return result }

        let handle = try ensureOpen(), version = try queryDataVersionLocked(handle), now = Date()
        if let lastRead, lastRead.version == version, lastRead.snapshot.request == request, lastRead.snapshot.expiresAt.map({ $0 > now }) ?? true {
            return lastRead.snapshot.items
        }
        if queryCache.version != version { queryCache = (version, [:]) }
        if let cached = queryCache.entries[request], cached.expiresAt.map({ $0 > now }) ?? true {
            lastRead = (version, cached); return cached.items
        }
        if let history, history.version == version, let result = history.snapshot.results(for: request, now: now) {
            let snap = Snapshot(request, items: result)
            lastRead = (version, snap); cacheQuery(request, snapshot: snap, version: version)
            return result
        }

        let epoch = request.isHistory ? Self.sharedSnapshotLock.withLock { Self.commitCount } : nil
        let files = request.isHistory ? currentDBFileVersion() : nil
        let rows = try listLocked(request, now: now.timeIntervalSince1970, db: handle)
        let snapshot = Snapshot(request, items: rows)
        lastRead = (version, snapshot); cacheQuery(request, snapshot: snapshot, version: version)
        if request.isHistory {
            history = (version, snapshot)
            // An empty database must be reopened to retry a legacy JSON import that appeared later.
            if let files, !rows.isEmpty {
                storeSharedSnapshot(files: files, snapshot: snapshot, expectedEpoch: epoch)
            }
        }
        return rows
    }

    public func newestItems(limit: Int) async throws -> [ClipItem] {
        guard limit > 0 else { return [] }
        let handle = try ensureOpen()
        let now = Date()
        if let history, history.version == (try queryDataVersionLocked(handle)),
           let prefix = history.snapshot.newestPrefix(limit: limit, now: now) { return prefix }
        return try fetchNewestLocked(limit: limit, now: now.timeIntervalSince1970, db: handle)
    }

    public func referencedMediaFiles() async throws -> Set<String> {
        let handle = try ensureOpen()
        return try withCachedStatement(.referencedMedia, db: handle) { stmt in
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            var names: Set<String> = []
            while try nextRow(stmt, db: handle) { if let name = columnString(stmt, index: 0) { names.insert(name) } }
            return names
        }
    }

    public func listDevices() async throws -> [ClipDeviceSummary] {
        let nowDate = Date()
        if db == nil, let snapshot = sharedSnapshot(), snapshot.isComplete { return ClipDeviceSummary.summarize(from: snapshot.items, now: nowDate) }
        let handle = try ensureOpen()
        if let history, history.snapshot.isComplete, history.version == (try queryDataVersionLocked(handle)) {
            return ClipDeviceSummary.summarize(from: history.snapshot.items, now: nowDate)
        }
        let now = nowDate.timeIntervalSince1970
        return try withCachedStatement(.listDevices, db: handle) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            var summaries: [ClipDeviceSummary] = []
            while try nextRow(stmt, db: handle) {
                guard let deviceID = columnString(stmt, index: 0), !deviceID.isEmpty else { continue }
                summaries.append(ClipDeviceSummary(
                    deviceID: deviceID, deviceName: columnString(stmt, index: 1) ?? "",
                    itemCount: Int(sqlite3_column_int64(stmt, 2)), lastSeenAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                ))
            }
            return summaries
        }
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        let handle = try ensureOpen()
        return try withWriteTransaction(handle) {
            let now = Date()
            guard var item = try fetchItemLocked(id: id, db: handle), !item.isDeleted, !Self.isExpired(item, at: now) else { return nil }
            if let existingHLC = item.hlcTimestamp { _ = clock.receive(existingHLC, now: now) }
            item.isPinned.toggle()
            item.updatedAt = max(now, item.updatedAt.addingTimeInterval(0.001))
            item.hlcTimestamp = clock.tick(now: now)
            _ = try writeRowLocked(item, db: handle)
            if !item.isPinned { _ = try pruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: handle) }
            return item
        }
    }

    public func delete(id: UUID) async throws {
        let handle = try ensureOpen()
        try withWriteTransaction(handle) {
            guard let existing = try fetchItemLocked(id: id, db: handle), !existing.isDeleted else { return }
            let tombstone = ClipConflictResolver.makeTombstone(from: existing, now: Date(), clock: &clock)
            try saveIndexedItem(tombstone, replacing: existing, db: handle)
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        let handle = try ensureOpen()
        try withWriteTransaction(handle) { _ = try pruneExpiredLocked(now: now, maxUnpinnedItems: max(0, maxUnpinnedItems), db: handle) }
    }

    public func item(id: UUID, includeDeleted: Bool = false) async throws -> ClipItem? {
        let handle = try ensureOpen()
        guard let found = try fetchItemLocked(id: id, db: handle) else { return nil }
        return (!includeDeleted && (found.isDeleted || Self.isExpired(found, at: Date()))) ? nil : found
    }

    public func item(copyOrder: String) async throws -> ClipItem? {
        let db = try ensureOpen()
        return try withCachedStatement(.fetchByCopy, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            try bindText(stmt, index: 2, value: copyOrder)
            return try nextRow(stmt, db: db) ? decodeRow(stmt) : nil
        }
    }

    public func journalMode() async throws -> String { try querySingleString(try ensureOpen(), sql: "PRAGMA journal_mode;") ?? "" }

    // MARK: - Open, Schema & Migration

    private func ensureOpen() throws -> OpaquePointer {
        if let db { return db }
        var handle: OpaquePointer?
        // This actor is the sole owner of the connection. SQLite still locks the database across connections.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        var rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        if rc == SQLITE_CANTOPEN {
            if let existing = handle { sqlite3_close_v2(existing) }; handle = nil
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        }
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close_v2(handle) }
            throw SQLiteClipStoreError.openFailed(code: rc, message: msg)
        }
        do {
            try exec(opened, sql: "PRAGMA busy_timeout=5000; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY; PRAGMA cache_size=-8000;", maxAttempts: 8)
            _ = try? exec(opened, sql: "PRAGMA mmap_size=0;", maxAttempts: 8)

            let schemaVersion = try querySingleInt64(opened, sql: "PRAGMA user_version;") ?? 0
            if schemaVersion < Int64(Self.currentSchemaVersion) {
                _ = try? exec(opened, sql: "PRAGMA journal_mode=WAL;", maxAttempts: 8)
                try createOrUpgradeSchema(opened, from: schemaVersion)
            } else {
                if (try? getMetaLocked(key: "fts_rowid_v1", db: opened)) != "1" { try upgradeV3IndexesAndFTS(opened) }
                if FileManager.default.fileExists(atPath: legacyJSONURL.path),
                   ((try? querySingleInt64(opened, sql: "SELECT EXISTS(SELECT 1 FROM clips LIMIT 1);")) ?? 1) == 0 {
                    try? withWriteTransaction(opened) { try migrateLegacyJSONIfNeededLocked(opened, allowRetryIfEmpty: true) }
                }
            }
        } catch {
            for stmt in stmtCache.values { sqlite3_finalize(stmt) }; stmtCache.removeAll(); sqlite3_close_v2(opened)
            #if canImport(OSLog)
            sqliteStoreLogger.error("SQLiteClipStore open/init failed at \(self.databaseURL.path, privacy: .private): \(String(describing: error), privacy: .public)")
            #endif
            throw error
        }
        self.db = opened
        return opened
    }

    private func createOrUpgradeSchema(_ db: OpaquePointer, from oldVersion: Int64) throws {
        try withWriteTransaction(db) {
            try exec(db, sql: """
                CREATE TABLE IF NOT EXISTS clips (
                    id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, text TEXT, payload_data BLOB, thumbnail_data BLOB,
                    media_file_name TEXT, media_mime_type TEXT, media_byte_size INTEGER, remote_blob_id TEXT,
                    local_media_file_name TEXT, content_hash TEXT NOT NULL, origin_device_id TEXT NOT NULL,
                    origin_device_name TEXT NOT NULL, is_pinned INTEGER NOT NULL DEFAULT 0,
                    tags_json TEXT NOT NULL DEFAULT '[]', tags_text TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL, updated_at REAL NOT NULL, expires_at REAL, deleted_at REAL, hlc_timestamp TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_clips_list_order ON clips (deleted_at, is_pinned DESC, created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_device_list_order ON clips (deleted_at, origin_device_id, is_pinned DESC, created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_created_at ON clips (deleted_at, created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_content_hash_nocase ON clips (content_hash COLLATE NOCASE, created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_expires_at ON clips (expires_at) WHERE expires_at IS NOT NULL;
                CREATE INDEX IF NOT EXISTS idx_clips_deleted_at ON clips (deleted_at) WHERE deleted_at IS NOT NULL;
                CREATE TABLE IF NOT EXISTS clipnest_meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
                CREATE VIRTUAL TABLE IF NOT EXISTS clips_fts USING fts5(clip_id UNINDEXED, text, tags, origin_device_name, media_file_name, tokenize = 'unicode61');
                """)
            // A second process may already have upgraded the shared DB while we waited for the lock.
            if try querySingleInt64(db, sql: "SELECT COUNT(*) FROM pragma_table_info('clips') WHERE name = 'copy_timestamp';") == 0 {
                try exec(db, sql: "ALTER TABLE clips ADD COLUMN copy_timestamp TEXT;")
            }
            try exec(db, sql: """
                CREATE INDEX IF NOT EXISTS idx_clips_copy_order ON clips (deleted_at, \(Self.copyOrder) DESC, id DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_pinned_copy ON clips (deleted_at, is_pinned DESC, \(Self.copyOrder) DESC, id DESC);
                """)
            if oldVersion > 0, try getMetaLocked(key: "fts_rowid_v1", db: db) != "1" { try alignFTSRowidsLocked(db) }
            try setMetaLocked(key: "fts_rowid_v1", value: "1", db: db)
            try migrateLegacyJSONIfNeededLocked(db)
            try exec(db, sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
        }
    }

    private func upgradeV3IndexesAndFTS(_ db: OpaquePointer) throws {
        try withWriteTransaction(db) {
            try exec(db, sql: "CREATE INDEX IF NOT EXISTS idx_clips_content_hash_nocase ON clips (content_hash COLLATE NOCASE, created_at DESC);")
            try alignFTSRowidsLocked(db)
            try setMetaLocked(key: "fts_rowid_v1", value: "1", db: db)
        }
    }

    private func alignFTSRowidsLocked(_ db: OpaquePointer) throws {
        try exec(db, sql: """
            DELETE FROM clips_fts;
            INSERT INTO clips_fts (rowid, clip_id, text, tags, origin_device_name, media_file_name)
            SELECT rowid, id, COALESCE(text, ''), tags_text, origin_device_name, COALESCE(media_file_name, '') FROM clips WHERE deleted_at IS NULL;
            """)
    }

    private func migrateLegacyJSONIfNeededLocked(_ db: OpaquePointer, allowRetryIfEmpty: Bool = false) throws {
        let key = "legacy_json_migrated"
        if let status = try getMetaLocked(key: key, db: db) {
            guard allowRetryIfEmpty, !status.hasPrefix("migrated:") || status == "migrated:0" else { return }
        }
        if (try querySingleInt64(db, sql: "SELECT COUNT(*) FROM clips;") ?? 0) > 0 { try setMetaLocked(key: key, value: "skipped_nonempty", db: db); return }
        guard FileManager.default.fileExists(atPath: legacyJSONURL.path) else { try setMetaLocked(key: key, value: "none", db: db); return }
        guard let data = try? Data(contentsOf: legacyJSONURL) else { try setMetaLocked(key: key, value: "read_error", db: db); return }
        if data.isEmpty { try setMetaLocked(key: key, value: "empty", db: db); return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decodedItems: [ClipItem]
        if let batch = try? decoder.decode([ClipItem].self, from: data) {
            decodedItems = batch
        } else if let rawArray = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            decodedItems = rawArray.compactMap { el in
                guard JSONSerialization.isValidJSONObject(el), let raw = try? JSONSerialization.data(withJSONObject: el) else { return nil }
                return try? decoder.decode(ClipItem.self, from: raw)
            }
        } else { try setMetaLocked(key: key, value: "decode_error", db: db); return }

        var deduped: [UUID: ClipItem] = [:]
        for item in decodedItems where item.text.map(ClipItem.isExcludedSecretText) != true {
            if let old = deduped[item.id], !ClipConflictResolver.isNewer(item, than: old) { continue }
            deduped[item.id] = item
        }
        for item in deduped.values {
            let rowid = try writeRowLocked(item, db: db)
            if !item.isDeleted { try upsertFTSRowLocked(item, rowid: rowid, isUpdate: false, db: db) }
        }
        try setMetaLocked(key: key, value: "migrated:\(deduped.count)", db: db)
    }

    // MARK: - Core Operations & Snapshots

    private func cacheQuery(_ request: ListRequest, snapshot: Snapshot, version: Int64) {
        if queryCache.version != version { queryCache = (version, [:]) }
        if queryCache.entries.count >= 8 { queryCache.entries.removeAll(keepingCapacity: true) }
        queryCache.entries[request] = snapshot
    }

    private func cacheInsertion(_ item: ClipItem, evicted: [UUID], previous: (version: Int64, snapshot: Snapshot)) {
        let now = Date()
        guard previous.snapshot.expiresAt.map({ $0 > now }) ?? true, !Self.isExpired(item, at: now) else { return }
        var items = previous.snapshot.items
        if let only = evicted.first, evicted.count == 1 {
            items.removeAll { $0.id == only }
        } else if !evicted.isEmpty {
            let removed = Set(evicted)
            items.removeAll { removed.contains($0.id) }
        }
        if !evicted.contains(item.id) {
            let index = items.firstIndex { item.isPinned != $0.isPinned ? item.isPinned : ClipItem.copiedEarlier($0, item) }
            items.insert(item, at: index ?? items.endIndex)
        }
        let all = ListRequest(limit: nil, query: nil, pinnedOnly: false, device: nil)
        // Keep the original data_version. Any intervening external commit will invalidate this snapshot.
        history = (previous.version, Snapshot(all, items: items))
    }

    private func storeSharedSnapshot(files: DBFileVersion, snapshot: Snapshot, expectedEpoch: UInt64?) {
        let path = databaseURL.path
        Self.sharedSnapshotLock.withLock {
            if let expectedEpoch, Self.commitCount != expectedEpoch { return }
            if Self.sharedSnapshots.count >= 32 { Self.sharedSnapshots.removeAll(keepingCapacity: true) }
            Self.sharedSnapshots[path] = (files, snapshot)
        }
    }

    private func sharedSnapshot() -> Snapshot? {
        let path = databaseURL.path
        guard let entry = Self.sharedSnapshotLock.withLock({ Self.sharedSnapshots[path] }), entry.version == currentDBFileVersion() else { return nil }
        return entry.snapshot
    }

    private func currentDBFileVersion() -> DBFileVersion? {
        let path = databaseURL.path
        guard let database = try? FileClipStore.fileVersion(of: path), database != .missing,
              let wal = try? FileClipStore.fileVersion(of: path + "-wal") else { return nil }
        return DBFileVersion(database: database, wal: wal)
    }

    private func upsertLocked(_ item: ClipItem, now: Date, db: OpaquePointer) throws -> UpsertOutcome {
        guard item.isDeleted || item.canUseContent(at: now) else { return .ignoredDuplicate(item) }
        if let remoteHLC = item.hlcTimestamp { _ = clock.receive(remoteHLC, now: now) }

        let existing = try fetchItemLocked(id: item.id, db: db)
        if let existing, existing.isDeleted || !Self.isExpired(existing, at: now) {
            guard let merged = ClipConflictResolver.mergedUpdate(item, existing: existing) else { return .ignoredDuplicate(existing) }
            try saveIndexedItem(merged, replacing: existing, db: db)
            return .updated(merged)
        }
        if !item.isDeleted {
            let nowSec = now.timeIntervalSince1970
            if let tombstone = try fetchCoveringTombstoneLocked(for: item, db: db) { return .ignoredDuplicate(tombstone) }
            if let recent = try fetchRecentSameLocked(for: item, now: nowSec, db: db) {
                let result = ClipConflictResolver.resolveCrossDeviceDuplicate(incoming: item, existing: recent)
                guard result.changed else { return .ignoredDuplicate(recent) }
                let replaced = result.merged.id != recent.id
                if replaced { try deleteClipByIDLocked(recent.id, db: db) }
                try saveIndexedItem(result.merged, replacing: replaced ? existing : recent, db: db)
                return .updated(result.merged)
            }
            if let latest = try fetchNewestLocked(limit: 1, now: nowSec, db: db).first,
               !latest.originDeviceID.isEmpty, latest.originDeviceID == item.originDeviceID, item.createdAt >= latest.createdAt,
               ClipConflictResolver.contentHashesEqual(latest.contentHash, item.contentHash) {
                if let stamp = item.copyTimestamp, stamp > (latest.copyTimestamp ?? "") {
                    var copied = latest
                    copied.copyTimestamp = stamp
                    try saveIndexedItem(copied, replacing: latest, db: db)
                    return .updated(copied)
                }
                return .ignoredDuplicate(latest)
            }
        }
        try saveIndexedItem(item, replacing: existing, db: db)
        return .inserted(item)
    }

    private func saveIndexedItem(_ item: ClipItem, replacing old: ClipItem?, db: OpaquePointer) throws {
        let rowid = try writeRowLocked(item, db: db)
        if item.isDeleted {
            try deleteFTSRowLocked(rowid: rowid, db: db)
            try purgeEchoesCoveredByTombstoneLocked(item, db: db)
            return
        }
        if old?.isDeleted != false || old?.text != item.text || old?.tags != item.tags ||
           old?.originDeviceName != item.originDeviceName || old?.mediaFileName != item.mediaFileName {
            try upsertFTSRowLocked(item, rowid: rowid, isUpdate: old != nil, db: db)
        }
    }

    private func pruneExpiredLocked(now: Date, maxUnpinnedItems: Int, db: OpaquePointer) throws -> [UUID] {
        var removedIDs: [UUID] = [], removedRowids: [Int64] = []
        func collect(_ key: StatementKey, _ bind: (OpaquePointer) -> Void) throws {
            try withCachedStatement(key, db: db) { stmt in
                bind(stmt)
                while try nextRow(stmt, db: db) {
                    removedRowids.append(sqlite3_column_int64(stmt, 0))
                    if let s = columnString(stmt, index: 1), let uuid = UUID(uuidString: s) { removedIDs.append(uuid) }
                }
            }
        }
        try collect(.pruneExpiredClips) {
            sqlite3_bind_double($0, 1, now.timeIntervalSince1970)
            sqlite3_bind_double($0, 2, now.timeIntervalSince1970 - tombstoneRetention)
        }
        try collect(.pruneOverflow) { sqlite3_bind_int64($0, 1, Int64(maxUnpinnedItems)) }
        for rowid in removedRowids { try deleteFTSRowLocked(rowid: rowid, db: db) }
        return removedIDs
    }

    // MARK: - Queries

    // Column order matches the bindings in writeRowLocked and the offsets in decodeRow.
    private static let columns = [
        "id", "kind", "text", "payload_data", "thumbnail_data", "media_file_name", "media_mime_type", "media_byte_size",
        "remote_blob_id", "local_media_file_name", "content_hash", "origin_device_id", "origin_device_name",
        "is_pinned", "tags_json", "tags_text", "created_at", "updated_at", "expires_at", "deleted_at", "hlc_timestamp", "copy_timestamp",
    ]
    private static let copyOrder = "COALESCE(copy_timestamp, printf('%013d-0000-%s', CAST(created_at * 1000 AS INTEGER), origin_device_id))"
    private static let selectColumns = columns.filter { $0 != "tags_text" }.joined(separator: ", ")
    private static let upsertSQL: String = {
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        let updates = columns.dropFirst().map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        return """
            INSERT INTO clips (\(columns.joined(separator: ", "))) VALUES (\(placeholders))
            ON CONFLICT(id) DO UPDATE SET \(updates)
            RETURNING rowid;
            """
    }()

    private enum StatementKey: Hashable {
        case dataVersion, beginImmediate, commit, rollback
        case fetchByID, fetchByCopy, fetchNewest, fetchRecentSame, fetchCoveringTombstone
        case purgeEchoes, writeRow, insertFTS, deleteFTS, deleteClipByID
        case list(pinned: Bool, device: Bool, search: Bool, fts: Bool)
        case listDevices, referencedMedia, pruneExpiredClips, pruneOverflow

        var sql: String {
            let cols = SQLiteClipStore.selectColumns
            let active = "deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?1)"
            switch self {
            case .dataVersion: return "PRAGMA data_version;"
            case .beginImmediate: return "BEGIN IMMEDIATE;"
            case .commit: return "COMMIT;"
            case .rollback: return "ROLLBACK;"
            case .fetchByID: return "SELECT \(cols) FROM clips WHERE id = ? LIMIT 1;"
            case .fetchByCopy:
                return "SELECT \(cols) FROM clips WHERE \(active) AND \(SQLiteClipStore.copyOrder) = ?2 LIMIT 1;"
            case .fetchNewest:
                return "SELECT \(cols) FROM clips WHERE \(active) ORDER BY \(SQLiteClipStore.copyOrder) DESC, id DESC LIMIT ?2;"
            case .fetchRecentSame:
                return """
                    SELECT \(cols) FROM clips WHERE \(active) AND content_hash = ?2 COLLATE NOCASE
                      AND created_at > ?3 - 30.0 AND created_at < ?3 + 30.0
                    ORDER BY +created_at, TRIM(origin_device_id) = '', origin_device_id, LOWER(id) LIMIT 1;
                    """
            case .fetchCoveringTombstone:
                return """
                    SELECT \(cols) FROM clips WHERE deleted_at IS NOT NULL AND content_hash != ''
                      AND content_hash = ? COLLATE NOCASE AND created_at > ?2 - 30.0
                      AND created_at < ?2 + 30.0 AND ?2 <= deleted_at
                    ORDER BY deleted_at DESC LIMIT 1;
                    """
            case .purgeEchoes:
                return """
                    DELETE FROM clips WHERE deleted_at IS NULL AND id != ? AND content_hash = ? COLLATE NOCASE
                      AND created_at > ?3 - 30.0 AND created_at < ?3 + 30.0 AND created_at <= ?
                    RETURNING rowid;
                    """
            case .writeRow: return SQLiteClipStore.upsertSQL
            case .insertFTS: return "INSERT INTO clips_fts (rowid, clip_id, text, tags, origin_device_name, media_file_name) VALUES (?, ?, ?, ?, ?, ?);"
            case .deleteFTS: return "DELETE FROM clips_fts WHERE rowid = ?;"
            case .deleteClipByID: return "DELETE FROM clips WHERE id = ? RETURNING rowid;"
            case let .list(pinned, device, search, fts):
                var sql = "SELECT \(cols) FROM clips WHERE \(active)"
                if pinned { sql += " AND is_pinned = 1" }
                if device { sql += " AND origin_device_id = ?3" }
                if search {
                    sql += " AND (instr(lower(text), ?4) OR instr(lower(tags_text), ?4) OR instr(lower(origin_device_name), ?4) OR instr(lower(media_file_name), ?4)"
                    if fts { sql += " OR rowid IN (SELECT rowid FROM clips_fts WHERE clips_fts MATCH ?5)" }
                    sql += ")"
                }
                return sql + " ORDER BY is_pinned DESC, \(SQLiteClipStore.copyOrder) DESC, id DESC LIMIT ?2;"
            case .referencedMedia:
                return "SELECT local_media_file_name FROM clips WHERE local_media_file_name IS NOT NULL AND deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?);"
            case .listDevices:
                return """
                    SELECT origin_device_id,
                        (SELECT c2.origin_device_name FROM clips c2
                         WHERE c2.deleted_at IS NULL AND (c2.expires_at IS NULL OR c2.expires_at > ?1)
                           AND c2.origin_device_id = clips.origin_device_id
                         ORDER BY c2.created_at DESC, c2.updated_at DESC LIMIT 1),
                        COUNT(*), MAX(created_at) AS last_seen_at
                    FROM clips WHERE \(active) AND origin_device_id != ''
                    GROUP BY origin_device_id ORDER BY last_seen_at DESC, origin_device_id;
                    """
            case .pruneExpiredClips:
                return "DELETE FROM clips WHERE rowid IN (SELECT rowid FROM clips WHERE expires_at <= ?1 OR deleted_at <= ?2) AND (deleted_at IS NULL OR deleted_at <= ?2) RETURNING rowid, id;"
            case .pruneOverflow:
                return "DELETE FROM clips WHERE rowid IN (SELECT rowid FROM clips WHERE deleted_at IS NULL AND is_pinned = 0 ORDER BY \(SQLiteClipStore.copyOrder) DESC, id DESC LIMIT -1 OFFSET ?) RETURNING rowid, id;"
            }
        }
    }

    private func queryDataVersionLocked(_ db: OpaquePointer) throws -> Int64 {
        let stmt = try prepareCachedStatement(.dataVersion, db: db); defer { sqlite3_reset(stmt) }
        return try nextRow(stmt, db: db) ? sqlite3_column_int64(stmt, 0) : 0
    }

    private func listLocked(_ request: ListRequest, now: Double, db: OpaquePointer) throws -> [ClipItem] {
        let fts = request.query.flatMap(Self.sanitizeFTSQuery)
        let key = StatementKey.list(pinned: request.pinnedOnly, device: request.device != nil, search: request.query != nil, fts: fts != nil)
        return try withCachedStatement(key, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now); sqlite3_bind_int64(stmt, 2, Int64(request.limit ?? -1))
            if let device = request.device { try bindText(stmt, index: 3, value: device) }
            if let query = request.query { try bindText(stmt, index: 4, value: query.lowercased()) }
            if let fts { try bindText(stmt, index: 5, value: fts) }
            return try readAllRows(stmt, db: db, capacityHint: request.limit)
        }
    }

    private func fetchItemLocked(id: UUID, db: OpaquePointer) throws -> ClipItem? {
        try withCachedStatement(.fetchByID, db: db) { stmt in
            try bindText(stmt, index: 1, value: id.uuidString)
            return try nextRow(stmt, db: db) ? decodeRow(stmt) : nil
        }
    }

    private func fetchNewestLocked(limit: Int, now: Double, db: OpaquePointer) throws -> [ClipItem] {
        try withCachedStatement(.fetchNewest, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now); sqlite3_bind_int64(stmt, 2, Int64(limit))
            return try readAllRows(stmt, db: db, capacityHint: limit)
        }
    }

    private func fetchRecentSameLocked(for item: ClipItem, now: Double, db: OpaquePointer) throws -> ClipItem? {
        try withCachedStatement(.fetchRecentSame, db: db) { stmt in
            sqlite3_bind_double(stmt, 1, now); try bindText(stmt, index: 2, value: item.contentHash)
            sqlite3_bind_double(stmt, 3, item.createdAt.timeIntervalSince1970)
            return try nextRow(stmt, db: db) ? decodeRow(stmt) : nil
        }
    }

    private func fetchCoveringTombstoneLocked(for item: ClipItem, db: OpaquePointer) throws -> ClipItem? {
        guard !item.contentHash.isEmpty else { return nil }
        return try withCachedStatement(.fetchCoveringTombstone, db: db) { stmt in
            try bindText(stmt, index: 1, value: item.contentHash); sqlite3_bind_double(stmt, 2, item.createdAt.timeIntervalSince1970)
            return try nextRow(stmt, db: db) ? decodeRow(stmt) : nil
        }
    }

    private func deleteClipByIDLocked(_ id: UUID, db: OpaquePointer) throws {
        var rowid: Int64?
        try withCachedStatement(.deleteClipByID, db: db) { stmt in
            try bindText(stmt, index: 1, value: id.uuidString)
            if try nextRow(stmt, db: db) {
                rowid = sqlite3_column_int64(stmt, 0)
                try stepDone(stmt, db: db)
            }
        }
        if let rowid { try deleteFTSRowLocked(rowid: rowid, db: db) }
    }

    private func purgeEchoesCoveredByTombstoneLocked(_ tombstone: ClipItem, db: OpaquePointer) throws {
        guard let deletedAt = tombstone.deletedAt?.timeIntervalSince1970, !tombstone.contentHash.isEmpty else { return }
        var rowids: [Int64] = []
        try withCachedStatement(.purgeEchoes, db: db) { stmt in
            try bindText(stmt, index: 1, value: tombstone.id.uuidString); try bindText(stmt, index: 2, value: tombstone.contentHash)
            sqlite3_bind_double(stmt, 3, tombstone.createdAt.timeIntervalSince1970); sqlite3_bind_double(stmt, 4, deletedAt)
            while try nextRow(stmt, db: db) { rowids.append(sqlite3_column_int64(stmt, 0)) }
        }
        for rowid in rowids { try deleteFTSRowLocked(rowid: rowid, db: db) }
    }

    // MARK: - Row Persistence & FTS5 Sync

    private func writeRowLocked(_ item: ClipItem, db: OpaquePointer) throws -> Int64 {
        let tagsJSON = item.tags.isEmpty ? "[]" : String(decoding: try tagsEncoder.encode(item.tags), as: UTF8.self)
        let tagsText = item.tags.isEmpty ? "" : item.tags.joined(separator: " ")
        return try withCachedStatement(.writeRow, db: db) { stmt in
            try bindText(stmt, index: 1, value: item.id.uuidString); try bindText(stmt, index: 2, value: item.kind.rawValue)
            try bindText(stmt, index: 3, value: item.text); try bindOptionalBlob(stmt, index: 4, value: item.payloadData)
            try bindOptionalBlob(stmt, index: 5, value: item.thumbnailData); try bindText(stmt, index: 6, value: item.mediaFileName)
            try bindText(stmt, index: 7, value: item.mediaMimeType)
            if let size = item.mediaByteSize { sqlite3_bind_int64(stmt, 8, Int64(size)) }
            try bindText(stmt, index: 9, value: item.remoteBlobID); try bindText(stmt, index: 10, value: item.localMediaFileName)
            try bindText(stmt, index: 11, value: item.contentHash); try bindText(stmt, index: 12, value: item.originDeviceID)
            try bindText(stmt, index: 13, value: item.originDeviceName); sqlite3_bind_int(stmt, 14, item.isPinned ? 1 : 0)
            try bindText(stmt, index: 15, value: tagsJSON); try bindText(stmt, index: 16, value: tagsText)
            sqlite3_bind_double(stmt, 17, item.createdAt.timeIntervalSince1970); sqlite3_bind_double(stmt, 18, item.updatedAt.timeIntervalSince1970)
            if let exp = item.expiresAt { sqlite3_bind_double(stmt, 19, exp.timeIntervalSince1970) }
            if let del = item.deletedAt { sqlite3_bind_double(stmt, 20, del.timeIntervalSince1970) }
            try bindText(stmt, index: 21, value: item.hlcTimestamp)
            try bindText(stmt, index: 22, value: item.copyTimestamp)
            guard try nextRow(stmt, db: db) else { throw statementError(db, code: SQLITE_ERROR) }
            let rowid = sqlite3_column_int64(stmt, 0)
            try stepDone(stmt, db: db)
            return rowid
        }
    }

    private func upsertFTSRowLocked(_ item: ClipItem, rowid: Int64, isUpdate: Bool, db: OpaquePointer) throws {
        if isUpdate { try deleteFTSRowLocked(rowid: rowid, db: db) }
        try withCachedStatement(.insertFTS, db: db) { stmt in
            sqlite3_bind_int64(stmt, 1, rowid); try bindText(stmt, index: 2, value: item.id.uuidString)
            try bindText(stmt, index: 3, value: item.text ?? "")
            try bindText(stmt, index: 4, value: item.tags.isEmpty ? "" : item.tags.joined(separator: " "))
            try bindText(stmt, index: 5, value: item.originDeviceName); try bindText(stmt, index: 6, value: item.mediaFileName ?? "")
            try stepDone(stmt, db: db)
        }
    }

    private func deleteFTSRowLocked(rowid: Int64, db: OpaquePointer) throws {
        try withCachedStatement(.deleteFTS, db: db) { stmt in sqlite3_bind_int64(stmt, 1, rowid); try stepDone(stmt, db: db) }
    }

    // MARK: - Decoding & Low-Level SQLite Utilities

    private func readAllRows(_ stmt: OpaquePointer, db: OpaquePointer, capacityHint: Int? = nil) throws -> [ClipItem] {
        var results: [ClipItem] = []
        if let hint = capacityHint, hint > 0 { results.reserveCapacity(min(hint, 256)) }
        while try nextRow(stmt, db: db) { if let item = decodeRow(stmt) { results.append(item) } }
        return results
    }

    private func decodeRow(_ stmt: OpaquePointer) -> ClipItem? {
        guard let idStr = columnString(stmt, index: 0), let id = UUID(uuidString: idStr),
              let kind = columnString(stmt, index: 1).flatMap(ClipContentKind.init(rawValue:)),
              let hash = columnString(stmt, index: 10), let devID = columnString(stmt, index: 11), let devName = columnString(stmt, index: 12) else { return nil }
        let optDate = { (col: Int32) -> Date? in sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, col)) }
        return ClipItem(
            id: id, kind: kind, text: columnString(stmt, index: 2), payloadData: columnBlob(stmt, index: 3), thumbnailData: columnBlob(stmt, index: 4),
            mediaFileName: columnString(stmt, index: 5), mediaMimeType: columnString(stmt, index: 6),
            mediaByteSize: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 7)),
            remoteBlobID: columnString(stmt, index: 8), localMediaFileName: columnString(stmt, index: 9),
            contentHash: hash, originDeviceID: devID, originDeviceName: devName, isPinned: sqlite3_column_int(stmt, 13) != 0,
            tags: decodeTags(columnString(stmt, index: 14) ?? "[]"),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15)), updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16)),
            expiresAt: optDate(17), deletedAt: optDate(18), hlcTimestamp: columnString(stmt, index: 19),
            copyTimestamp: columnString(stmt, index: 20)
        )
    }

    // MARK: - Cross-process handoff

    private struct PairingScope: Codable {
        let roomID: String
        let excludeThrough: String?
    }

    /// Keep existing history visible after re-pairing. Only fresh gestures may enter the new room.
    func activateRoom(_ roomID: String) throws -> String? {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let key = "pairing.scope"
            let existing: PairingScope? = try readState(key, default: nil, db: db)
            if let existing, existing.roomID == roomID { return existing.excludeThrough }
            let threshold = existing == nil ? nil : try fetchNewestLocked(limit: 1, now: Date().timeIntervalSince1970, db: db).first?.copyOrder
            try writeState(PairingScope(roomID: roomID, excludeThrough: threshold), key: key, db: db)
            return threshold
        }
    }

    private struct HandoffState: Codable {
        var checkpoint = HandoffCheckpoint()
        var owner: UUID?
        var acquiredAt: Date?
    }

    private func readState<T: Decodable>(_ key: String, default value: T, db: OpaquePointer) throws -> T {
        guard let json = try getMetaLocked(key: key, db: db) else { return value }
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func writeState<T: Encodable>(_ value: T, key: String, db: OpaquePointer) throws {
        let json = try JSONEncoder().encode(value)
        try setMetaLocked(key: key, value: String(decoding: json, as: UTF8.self), db: db)
    }

    /// A bounded lease prevents two automations from choosing opposite directions concurrently.
    /// No SQLite lock is held while waiting for the network or for a choice.
    func beginHandoff(roomID: String, owner: UUID, now: Date = Date()) throws -> HandoffCheckpoint {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let key = "handoff.\(roomID)"
            var state = try readState(key, default: HandoffState(), db: db)
            if state.owner != nil, let start = state.acquiredAt, (0..<45).contains(now.timeIntervalSince(start)) {
                throw HandoffError.busy
            }
            state.owner = owner
            state.acquiredAt = now
            try writeState(state, key: key, db: db)
            return state.checkpoint
        }
    }

    func finishHandoff(roomID: String, owner: UUID, checkpoint: HandoffCheckpoint?) throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            let key = "handoff.\(roomID)"
            var state = try readState(key, default: HandoffState(), db: db)
            guard state.owner == owner else { throw HandoffError.stale }
            if let checkpoint { state.checkpoint = checkpoint }
            state.owner = nil
            state.acquiredAt = nil
            try writeState(state, key: key, db: db)
        }
    }

    private func pendingHandoffsLocked(db: OpaquePointer, now: Date) throws -> [PendingHandoff] {
        let all = try readState("handoff.outbox", default: [PendingHandoff](), db: db)
        return all.filter { now.timeIntervalSince($0.queuedAt) < PendingBroadcastQueue.lifetime }
    }

    /// The clip and its retry record must survive the extension being suspended at any point.
    func saveForHandoff(_ item: ClipItem, roomID: String, owner: UUID?) throws -> UpsertOutcome {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            if let owner {
                let state = try readState("handoff.\(roomID)", default: HandoffState(), db: db)
                guard state.owner == owner else { throw HandoffError.stale }
            }
            let now = Date()
            let result = try upsertLocked(item, now: now, db: db)
            guard result.changed else { return result }
            _ = try pruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: db)
            let saved = result.item
            guard !saved.isDeleted, saved.canUseContent(), saved.copyOrder == item.copyOrder else { return result }
            var pending = try pendingHandoffsLocked(db: db, now: now)
            pending.removeAll { $0.id == saved.id }
            pending.append(PendingHandoff(id: saved.id, order: saved.copyOrder, roomID: roomID, queuedAt: now))
            try writeState(Array(pending.suffix(PendingBroadcastQueue.maxEntries)), key: "handoff.outbox", db: db)
            return result
        }
    }

    func pendingHandoffs(roomID: String, now: Date = Date()) throws -> [PendingHandoff] {
        try pendingHandoffsLocked(db: ensureOpen(), now: now).filter { $0.roomID == roomID }
    }

    func removePendingHandoff(id: UUID, order: String, roomID: String) throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            var pending = try pendingHandoffsLocked(db: db, now: Date())
            pending.removeAll { $0.id == id && $0.roomID == roomID && $0.order == order }
            try writeState(pending, key: "handoff.outbox", db: db)
        }
    }

    private func getMetaLocked(key: String, db: OpaquePointer) throws -> String? {
        try withStatement(db, sql: "SELECT value FROM clipnest_meta WHERE key = ? LIMIT 1;") { stmt in
            try bindText(stmt, index: 1, value: key); return try nextRow(stmt, db: db) ? columnString(stmt, index: 0) : nil
        }
    }

    private func setMetaLocked(key: String, value: String, db: OpaquePointer) throws {
        try withStatement(db, sql: "INSERT OR REPLACE INTO clipnest_meta (key, value) VALUES (?, ?);") { stmt in
            try bindText(stmt, index: 1, value: key); try bindText(stmt, index: 2, value: value); try stepDone(stmt, db: db)
        }
    }

    private func prepareCachedStatement(_ key: StatementKey, db: OpaquePointer) throws -> OpaquePointer {
        if let cached = stmtCache[key] { return cached }
        var prepared: OpaquePointer?
        let rc = sqlite3_prepare_v3(db, key.sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &prepared, nil)
        guard rc == SQLITE_OK, let valid = prepared else { throw statementError(db, code: rc) }
        stmtCache[key] = valid; return valid
    }

    private func withCachedStatement<T>(_ key: StatementKey, db: OpaquePointer, _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt = try prepareCachedStatement(key, db: db); defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        return try body(stmt)
    }

    private func stepCachedWithRetry(_ key: StatementKey, db: OpaquePointer, maxAttempts: Int = 8) throws {
        let stmt = try prepareCachedStatement(key, db: db); defer { sqlite3_reset(stmt) }
        for attempt in 0..<maxAttempts {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            sqlite3_reset(stmt)
            if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && attempt + 1 < maxAttempts { usleep(useconds_t(5_000 * (attempt + 1))); continue }
            throw statementError(db, code: rc)
        }
    }

    private func withWriteTransaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try stepCachedWithRetry(.beginImmediate, db: db)
        let initialChanges = sqlite3_total_changes64(db)
        do {
            let result = try body()
            try stepCachedWithRetry(.commit, db: db)
            if sqlite3_total_changes64(db) != initialChanges {
                history = nil
                lastRead = nil; queryCache = (-1, [:])
                let path = databaseURL.path
                Self.sharedSnapshotLock.withLock { Self.commitCount &+= 1; Self.sharedSnapshots.removeValue(forKey: path) }
            }
            return result
        } catch { try? stepCachedWithRetry(.rollback, db: db); throw error }
    }

    private func withStatement<T>(_ db: OpaquePointer, sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else { throw statementError(db, code: rc) }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    private func exec(_ db: OpaquePointer, sql: String, maxAttempts: Int = 1) throws {
        for attempt in 0..<maxAttempts {
            let rc = sqlite3_exec(db, sql, nil, nil, nil)
            if rc == SQLITE_OK { return }
            if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && attempt + 1 < maxAttempts { usleep(useconds_t(5_000 * (attempt + 1))); continue }
            throw statementError(db, code: rc)
        }
    }

    private func nextRow(_ stmt: OpaquePointer, db: OpaquePointer) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let code: throw statementError(db, code: code)
        }
    }

    private func stepDone(_ stmt: OpaquePointer, db: OpaquePointer) throws {
        let rc = sqlite3_step(stmt); guard rc == SQLITE_DONE else { throw statementError(db, code: rc) }
    }

    private func querySingleInt64(_ db: OpaquePointer, sql: String) throws -> Int64? {
        try withStatement(db, sql: sql) { stmt in try nextRow(stmt, db: db) ? sqlite3_column_int64(stmt, 0) : nil }
    }

    private func querySingleString(_ db: OpaquePointer, sql: String) throws -> String? {
        try withStatement(db, sql: sql) { stmt in try nextRow(stmt, db: db) ? columnString(stmt, index: 0) : nil }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String?) throws {
        guard let value else { return }
        let rc = value.withCString { sqlite3_bind_text64(stmt, index, $0, UInt64(value.utf8.count), Self.sqliteTransient, UInt8(SQLITE_UTF8)) }
        guard rc == SQLITE_OK else { throw statementError(sqlite3_db_handle(stmt), code: rc) }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, index: Int32, value: Data?) throws {
        guard let value else { return }
        let rc = value.withUnsafeBytes {
            $0.isEmpty ? sqlite3_bind_zeroblob(stmt, index, 0) : sqlite3_bind_blob64(stmt, index, $0.baseAddress, UInt64($0.count), Self.sqliteTransient)
        }
        guard rc == SQLITE_OK else { throw statementError(sqlite3_db_handle(stmt), code: rc) }
    }

    private func decodeTags(_ json: String) -> [String] {
        if json.isEmpty || json == "[]" { return [] }
        if let tags = tagCache[json] { return tags }
        let tags = (try? tagsDecoder.decode([String].self, from: Data(json.utf8))) ?? []
        if tagCache.count < 32 && json.utf8.count <= 256 { tagCache[json] = tags }
        return tags
    }

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: cStr, count: Int(sqlite3_column_bytes(stmt, index))), as: UTF8.self)
    }

    private func columnBlob(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, index) else { return count == 0 ? Data() : nil }
        return Data(bytes: ptr, count: count)
    }

    private func statementError(_ db: OpaquePointer, code: Int32) -> SQLiteClipStoreError {
        .statementFailed(code: code, message: String(cString: sqlite3_errmsg(db)))
    }

    private static func isExpired(_ item: ClipItem, at date: Date) -> Bool { item.expiresAt.map { $0 <= date } ?? false }

    private static func isBlank(_ s: String) -> Bool {
        guard !s.isEmpty else { return true }
        for b in s.utf8 {
            if b >= 0x80 { return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { return false }
        }
        return true
    }

    private static func normalizeQuery(_ raw: String?) -> String? {
        guard let raw, !isBlank(raw) else { return nil }; return raw
    }

    static func sanitizeFTSQuery(_ query: String) -> String? {
        guard query.utf8.count <= 1024, query == query.trimmingCharacters(in: .whitespacesAndNewlines),
              query.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0.isWhitespace) }) else { return nil }
        let words = query.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.map { "\"\($0)\"*" }.joined(separator: " ")
    }
}
