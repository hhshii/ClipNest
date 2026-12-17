import Foundation
import SQLite3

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
    private var clock = HybridLogicalClock(deviceID: "sqlite-store")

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
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public func upsert(_ item: ClipItem) async throws -> UpsertOutcome {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let now = Date()
            let outcome = try upsertLocked(item, now: now, db: db)
            if case .ignoredDuplicate = outcome {
                return outcome
            }
            try pruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: db)
            return outcome
        }
    }

    public func upsertBatch(_ items: [ClipItem]) async throws -> [UpsertOutcome] {
        guard !items.isEmpty else { return [] }
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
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
                try pruneExpiredLocked(now: now, maxUnpinnedItems: maxUnpinnedItems, db: db)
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
            return try updateLocalMediaLocked(
                existing: existing,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: now,
                db: db
            )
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
            return try updateLocalMediaLocked(
                existing: current,
                localMediaFileName: localMediaFileName,
                mediaByteSize: mediaByteSize,
                now: now,
                db: db
            )
        }
    }

    public func list(limit: Int? = nil, query: String? = nil, pinnedOnly: Bool = false) async throws -> [ClipItem] {
        let db = try ensureOpen()
        let now = Date().timeIntervalSince1970
        let effectiveLimit = limit.flatMap { $0 > 0 ? $0 : nil }

        guard let rawQuery = query,
              !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return try listUnfilteredLocked(now: now, limit: effectiveLimit, pinnedOnly: pinnedOnly, db: db)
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
            db: db
        )
    }

    public func togglePin(id: UUID) async throws -> ClipItem? {
        let db = try ensureOpen()
        return try withWriteTransaction(db) {
            let now = Date()
            guard var item = try fetchItemLocked(id: id, db: db),
                  !item.isDeleted,
                  !Self.isExpired(item, at: now) else {
                return nil
            }
            item.isPinned.toggle()
            item.updatedAt = now
            if item.hlcTimestamp != nil {
                item.hlcTimestamp = clock.tick(now: now)
            }
            try writeRowLocked(item, db: db)
            return item
        }
    }

    public func delete(id: UUID) async throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            let now = Date()
            guard let existing = try fetchItemLocked(id: id, db: db),
                  !existing.isDeleted else {
                return
            }
            let tombstone = ClipConflictResolver.makeTombstone(from: existing, now: now, clock: &clock)
            try writeRowLocked(tombstone, db: db)
            try deleteFTSRowLocked(id: id, db: db)
        }
    }

    public func pruneExpired(now: Date = Date(), maxUnpinnedItems: Int = 200) async throws {
        let db = try ensureOpen()
        try withWriteTransaction(db) {
            try pruneExpiredLocked(now: now, maxUnpinnedItems: max(0, maxUnpinnedItems), db: db)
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

    private func ensureOpen() throws -> OpaquePointer {
        if let db { return db }

        let parentDir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close_v2(handle) }
            throw SQLiteClipStoreError.openFailed(code: rc, message: msg)
        }

        do {
            try execWithRetry(opened, sql: "PRAGMA busy_timeout=5000;")
            try execWithRetry(opened, sql: "PRAGMA journal_mode=WAL;")
            try execWithRetry(opened, sql: "PRAGMA synchronous=NORMAL;")
            try execWithRetry(opened, sql: "PRAGMA foreign_keys=ON;")

            try createSchemaAndMigrateIfNeeded(opened)
        } catch {
            sqlite3_close_v2(opened)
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
        }
    }

    private func migrateLegacyJSONIfNeededLocked(_ db: OpaquePointer) throws {
        let migratedKey = "legacy_json_migrated"
        if try getMetaLocked(key: migratedKey, db: db) != nil {
            return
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
            throw SQLiteClipStoreError.migrationFailed("Failed reading legacy JSON: \(error.localizedDescription)")
        }

        if data.isEmpty {
            try setMetaLocked(key: migratedKey, value: "empty", db: db)
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedItems: [ClipItem]
        do {
            decodedItems = try decoder.decode([ClipItem].self, from: data)
        } catch {
            throw SQLiteClipStoreError.migrationFailed("Failed decoding legacy JSON: \(error.localizedDescription)")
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

    private func upsertLocked(_ item: ClipItem, now: Date, db: OpaquePointer) throws -> UpsertOutcome {
        guard item.canUseContent(at: now) else {
            return .ignoredDuplicate(item)
        }

        if let remoteHLC = item.hlcTimestamp {
            _ = clock.receive(remoteHLC, now: now)
        }

        if let existing = try fetchItemLocked(id: item.id, db: db) {
            if existing.isDeleted || !Self.isExpired(existing, at: now) {
                guard ClipConflictResolver.isNewer(item, than: existing) else {
                    return .ignoredDuplicate(existing)
                }
                try writeRowLocked(item, db: db)
                if item.isDeleted {
                    try deleteFTSRowLocked(id: item.id, db: db)
                } else {
                    try upsertFTSRowLocked(item, db: db)
                }
                return .updated(item)
            }
        }

        if item.isDeleted {
            try writeRowLocked(item, db: db)
            try deleteFTSRowLocked(id: item.id, db: db)
            return .inserted(item)
        }

        let nowSec = now.timeIntervalSince1970

        if let latest = try fetchLatestActiveLocked(now: nowSec, db: db),
           latest.contentHash == item.contentHash {
            return .ignoredDuplicate(latest)
        }

        if let recentSame = try fetchRecentSameLocked(
            originDeviceID: item.originDeviceID,
            contentHash: item.contentHash,
            createdAt: item.createdAt.timeIntervalSince1970,
            now: nowSec,
            db: db
        ) {
            return .ignoredDuplicate(recentSame)
        }

        try writeRowLocked(item, db: db)
        try upsertFTSRowLocked(item, db: db)
        return .inserted(item)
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

    private func pruneExpiredLocked(now: Date, maxUnpinnedItems: Int, db: OpaquePointer) throws {
        let nowSec = now.timeIntervalSince1970

        // 1. Prune expired non-deleted items.
        try withStatement(db, sql: """
            DELETE FROM clips_fts
            WHERE clip_id IN (
                SELECT id FROM clips
                WHERE deleted_at IS NULL AND expires_at IS NOT NULL AND expires_at <= ?
            );
            """) { stmt in
            sqlite3_bind_double(stmt, 1, nowSec)
            try stepDone(stmt, db: db)
        }
        try withStatement(db, sql: """
            DELETE FROM clips
            WHERE deleted_at IS NULL AND expires_at IS NOT NULL AND expires_at <= ?;
            """) { stmt in
            sqlite3_bind_double(stmt, 1, nowSec)
            try stepDone(stmt, db: db)
        }

        // 2. Prune tombstones past retention window.
        let tombstoneCutoff = nowSec - tombstoneRetention
        try withStatement(db, sql: """
            DELETE FROM clips
            WHERE deleted_at IS NOT NULL AND deleted_at <= ?;
            """) { stmt in
            sqlite3_bind_double(stmt, 1, tombstoneCutoff)
            try stepDone(stmt, db: db)
        }

        // 3. Enforce maxUnpinnedItems on active (non-deleted, unpinned) items.
        var overflowIDs: [String] = []
        try withStatement(db, sql: """
            SELECT id FROM clips
            WHERE deleted_at IS NULL AND is_pinned = 0
            ORDER BY created_at DESC
            LIMIT -1 OFFSET ?;
            """) { stmt in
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
            try withStatement(db, sql: "DELETE FROM clips_fts WHERE clip_id = ?;") { ftsStmt in
                try withStatement(db, sql: "DELETE FROM clips WHERE id = ?;") { clipStmt in
                    for idStr in overflowIDs {
                        sqlite3_reset(ftsStmt)
                        bindText(ftsStmt, index: 1, value: idStr)
                        try stepDone(ftsStmt, db: db)

                        sqlite3_reset(clipStmt)
                        bindText(clipStmt, index: 1, value: idStr)
                        try stepDone(clipStmt, db: db)
                    }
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

    private func fetchItemLocked(id: UUID, db: OpaquePointer) throws -> ClipItem? {
        try withStatement(db, sql: "SELECT \(Self.selectColumns) FROM clips WHERE id = ? LIMIT 1;") { stmt in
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
        let sql = """
            SELECT \(Self.selectColumns) FROM clips
            WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
            ORDER BY created_at DESC
            LIMIT 1;
            """
        return try withStatement(db, sql: sql) { stmt in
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
        originDeviceID: String,
        contentHash: String,
        createdAt: Double,
        now: Double,
        db: OpaquePointer
    ) throws -> ClipItem? {
        let sql = """
            SELECT \(Self.selectColumns) FROM clips
            WHERE deleted_at IS NULL
              AND (expires_at IS NULL OR expires_at > ?)
              AND origin_device_id = ?
              AND content_hash = ?
              AND ABS(created_at - ?) < 5.0
            LIMIT 1;
            """
        return try withStatement(db, sql: sql) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, index: 2, value: originDeviceID)
            bindText(stmt, index: 3, value: contentHash)
            sqlite3_bind_double(stmt, 4, createdAt)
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

    private func listUnfilteredLocked(
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        var sql = """
            SELECT \(Self.selectColumns) FROM clips
            WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
            """
        if pinnedOnly {
            sql += " AND is_pinned = 1"
        }
        sql += " ORDER BY is_pinned DESC, created_at DESC"
        if limit != nil {
            sql += " LIMIT ?"
        }
        sql += ";"

        return try withStatement(db, sql: sql) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            if let limit {
                sqlite3_bind_int64(stmt, 2, Int64(limit))
            }
            return try readAllRows(stmt, db: db)
        }
    }

    private func listFTSLocked(
        ftsQuery: String,
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        var sql = """
            SELECT \(Self.selectPrefixedColumns)
            FROM clips c
            INNER JOIN clips_fts f ON f.clip_id = c.id
            WHERE clips_fts MATCH ?
              AND c.deleted_at IS NULL
              AND (c.expires_at IS NULL OR c.expires_at > ?)
            """
        if pinnedOnly {
            sql += " AND c.is_pinned = 1"
        }
        sql += " ORDER BY c.is_pinned DESC, c.created_at DESC"
        if limit != nil {
            sql += " LIMIT ?"
        }
        sql += ";"

        return try withStatement(db, sql: sql) { stmt in
            bindText(stmt, index: 1, value: ftsQuery)
            sqlite3_bind_double(stmt, 2, now)
            if let limit {
                sqlite3_bind_int64(stmt, 3, Int64(limit))
            }
            return try readAllRows(stmt, db: db)
        }
    }

    private func listLIKELocked(
        query: String,
        now: Double,
        limit: Int?,
        pinnedOnly: Bool,
        db: OpaquePointer
    ) throws -> [ClipItem] {
        let escaped = Self.escapeLIKEPattern(query.lowercased())
        let pattern = "%\(escaped)%"

        var sql = """
            SELECT \(Self.selectColumns) FROM clips
            WHERE deleted_at IS NULL
              AND (expires_at IS NULL OR expires_at > ?)
            """
        if pinnedOnly {
            sql += " AND is_pinned = 1"
        }
        sql += """
              AND (
                LOWER(COALESCE(text, '')) LIKE ? ESCAPE '\\'
                OR LOWER(tags_text) LIKE ? ESCAPE '\\'
                OR LOWER(origin_device_name) LIKE ? ESCAPE '\\'
                OR LOWER(COALESCE(media_file_name, '')) LIKE ? ESCAPE '\\'
              )
            ORDER BY is_pinned DESC, created_at DESC
            """
        if limit != nil {
            sql += " LIMIT ?"
        }
        sql += ";"

        return try withStatement(db, sql: sql) { stmt in
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, index: 2, value: pattern)
            bindText(stmt, index: 3, value: pattern)
            bindText(stmt, index: 4, value: pattern)
            bindText(stmt, index: 5, value: pattern)
            if let limit {
                sqlite3_bind_int64(stmt, 6, Int64(limit))
            }
            return try readAllRows(stmt, db: db)
        }
    }

    // MARK: - Row Persistence & FTS5 Sync

    private func writeRowLocked(_ item: ClipItem, db: OpaquePointer) throws {
        let tagsJSON: String
        if let data = try? JSONEncoder().encode(item.tags),
           let str = String(data: data, encoding: .utf8) {
            tagsJSON = str
        } else {
            tagsJSON = "[]"
        }
        let tagsText = item.tags.joined(separator: " ")

        let sql = """
            INSERT OR REPLACE INTO clips (
                id, kind, text, payload_data, thumbnail_data,
                media_file_name, media_mime_type, media_byte_size,
                remote_blob_id, local_media_file_name, content_hash,
                origin_device_id, origin_device_name, is_pinned,
                tags_json, tags_text, created_at, updated_at,
                expires_at, deleted_at, hlc_timestamp
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """

        try withStatement(db, sql: sql) { stmt in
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

    private func upsertFTSRowLocked(_ item: ClipItem, db: OpaquePointer) throws {
        try deleteFTSRowLocked(id: item.id, db: db)
        let sql = """
            INSERT INTO clips_fts (clip_id, text, tags, origin_device_name, media_file_name)
            VALUES (?, ?, ?, ?, ?);
            """
        try withStatement(db, sql: sql) { stmt in
            bindText(stmt, index: 1, value: item.id.uuidString)
            bindText(stmt, index: 2, value: item.text ?? "")
            bindText(stmt, index: 3, value: item.tags.joined(separator: " "))
            bindText(stmt, index: 4, value: item.originDeviceName)
            bindText(stmt, index: 5, value: item.mediaFileName ?? "")
            try stepDone(stmt, db: db)
        }
    }

    private func deleteFTSRowLocked(id: UUID, db: OpaquePointer) throws {
        try withStatement(db, sql: "DELETE FROM clips_fts WHERE clip_id = ?;") { stmt in
            bindText(stmt, index: 1, value: id.uuidString)
            try stepDone(stmt, db: db)
        }
    }

    // MARK: - Decoding Helpers

    private func readAllRows(_ stmt: OpaquePointer, db: OpaquePointer) throws -> [ClipItem] {
        var results: [ClipItem] = []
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
        if let tagsJSON = columnString(stmt, index: 14),
           let data = tagsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            tags = decoded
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

    private func withWriteTransaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execWithRetry(db, sql: "BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execWithRetry(db, sql: "COMMIT;")
            return result
        } catch {
            _ = try? exec(db, sql: "ROLLBACK;")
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

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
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
