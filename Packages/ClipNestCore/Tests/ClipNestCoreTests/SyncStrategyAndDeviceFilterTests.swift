import CryptoKit
import Foundation
import Network
import SQLite3
import Testing
@testable import ClipNestCore

private actor CapturingTransport: SyncTransport {
    nonisolated let channel: SyncChannelKind
    private var available: Bool
    private(set) var sentEnvelopes: [SyncEnvelope] = []
    private let streamPair: (stream: AsyncStream<SyncEnvelope>, continuation: AsyncStream<SyncEnvelope>.Continuation)

    init(channel: SyncChannelKind, available: Bool = true) {
        self.channel = channel
        self.available = available
        self.streamPair = AsyncStream.makeStream(of: SyncEnvelope.self)
    }

    func isAvailable() async -> Bool { available }
    func start() async throws {}
    func stop() async { streamPair.continuation.finish() }
    func send(_ envelope: SyncEnvelope) async throws {
        sentEnvelopes.append(envelope)
    }
    func incomingStream() async -> AsyncStream<SyncEnvelope> {
        streamPair.stream
    }
    func resetSent() {
        sentEnvelopes.removeAll()
    }
}

private actor SourceEventRecorder {
    struct Entry: Sendable {
        let item: ClipItem
        let channel: SyncChannelKind
        let source: SyncReceiveSource
    }

    private(set) var entries: [Entry] = []

    func record(_ item: ClipItem, channel: SyncChannelKind, source: SyncReceiveSource) {
        entries.append(Entry(item: item, channel: channel, source: source))
    }

    func count() -> Int { entries.count }
}

private actor LegacyEventRecorder {
    private(set) var entries: [(ClipItem, SyncChannelKind)] = []

    func record(_ item: ClipItem, channel: SyncChannelKind) {
        entries.append((item, channel))
    }
}

@Suite("Sync Strategy, Dedup, Echo Suppression & Device Filtering Tests")
struct SyncStrategyAndDeviceFilterTests {
    @Test("A B A is three gestures, two rows. A delayed pin and replay cannot become a new copy")
    func copyOrderAcrossStores() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let network = CapturingTransport(channel: .lan)
        let db = root.appendingPathComponent("source.sqlite")
        let source = SQLiteClipStore(databaseURL: db)
        let mac = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: source, crypto: crypto, lanTransport: network)
        let first = try await mac.captureLocalText("A")
        let second = try await mac.captureLocalText("B")
        let third = try await mac.captureLocalText("A")
        #expect(first.item.id == third.item.id)
        #expect(ClipItem.copiedEarlier(second.item, third.item))
        _ = try await mac.togglePinAndSync(id: second.item.id)
        let sent = await network.sentEnvelopes
        try #require(sent.count == 4)
        await source.close()
        #expect(try await SQLiteClipStore(databaseURL: db).newestItems(limit: 1).first?.id == first.item.id)
        let stores: [any ClipStore] = [
            InMemoryClipStore(), FileClipStore(fileURL: root.appendingPathComponent("history.json")),
            SQLiteClipStore(databaseURL: root.appendingPathComponent("shared.sqlite"))
        ]
        for store in stores {
            let phone = SyncCoordinator(deviceID: "phone", deviceName: "iPhone", store: store, crypto: crypto)
            let recorded = SourceEventRecorder()
            await phone.setOnRemoteItemReceivedWithSource { await recorded.record($0, channel: $1, source: $2) }
            for n in [0, 1, 2, 3, 1, 0] { _ = await phone.handleIncoming(envelope: sent[n], via: .lan) }
            let all = try await store.list(limit: nil, query: nil, pinnedOnly: false)
            #expect(all.count == 2)
            #expect(all.first?.id == second.item.id)
            #expect(all.first?.isPinned == true)
            #expect(try await store.newestItems(limit: 1).first?.id == first.item.id)
            #expect(await recorded.entries.filter { $0.source == .realtime }.map(\.item.text) == ["A", "B", "A"])
        }
    }


    // MARK: - 1. Device Listing & Filtering across InMemory, File, SQLite (incl. v2->v4 migration & warm snapshot)

    @Test("listDevices and originDeviceID filtering work identically across InMemory, File, and SQLite stores")
    func deviceListingAndFilteringAcrossAllStores() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stores: [(name: String, store: any ClipStore)] = [
            ("InMemory", InMemoryClipStore()),
            ("File", FileClipStore(fileURL: tempDir.appendingPathComponent("file/clips-v1.json"))),
            ("SQLite", SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("sqlite/clips-v3.sqlite"))),
        ]

        let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

        for (_, store) in stores {
            let macOld = ClipItem(
                kind: .text,
                text: "Mac pinned note alpha",
                originDeviceID: "mac-1",
                originDeviceName: "Old MacBook",
                isPinned: true,
                tags: ["work"],
                createdAt: base.addingTimeInterval(-300),
                updatedAt: base.addingTimeInterval(-300)
            )
            let macNew = ClipItem(
                kind: .text,
                text: "Mac renamed latest clip",
                originDeviceID: "mac-1",
                originDeviceName: "Fawen MacBook Pro",
                createdAt: base.addingTimeInterval(-10),
                updatedAt: base.addingTimeInterval(-10)
            )
            let iphone1 = ClipItem(
                kind: .text,
                text: "iPhone 中文测试卡片",
                originDeviceID: "iphone-1",
                originDeviceName: "Fawen iPhone",
                createdAt: base.addingTimeInterval(-60),
                updatedAt: base.addingTimeInterval(-60)
            )
            let iphoneDeleted = ClipItem(
                kind: .text,
                text: "iPhone deleted clip",
                originDeviceID: "iphone-1",
                originDeviceName: "Fawen iPhone",
                createdAt: base.addingTimeInterval(-5),
                updatedAt: base.addingTimeInterval(-5)
            )
            let ipadExpired = ClipItem(
                kind: .text,
                text: "iPad expired clip",
                originDeviceID: "ipad-1",
                originDeviceName: "iPad Air",
                createdAt: base.addingTimeInterval(-2),
                updatedAt: base.addingTimeInterval(-2),
                expiresAt: base.addingTimeInterval(-1)
            )

            _ = try await store.upsertBatch([macOld, macNew, iphone1, iphoneDeleted, ipadExpired])
            try await store.delete(id: iphoneDeleted.id)

            // Warm snapshot population (for SQLite & File)
            let all = try await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil)
            #expect(all.map(\.id) == [macOld.id, macNew.id, iphone1.id])

            // listDevices() excludes deleted & expired items, picks latest deviceName, sorts by lastSeenAt DESC
            let devices = try await store.listDevices()
            #expect(devices.count == 2)
            #expect(devices[0].deviceID == "mac-1")
            #expect(devices[0].id == "mac-1")
            #expect(devices[0].deviceName == "Fawen MacBook Pro")
            #expect(devices[0].itemCount == 2)
            #expect(abs(devices[0].lastSeenAt.timeIntervalSince(macNew.createdAt)) < 1.0)

            #expect(devices[1].deviceID == "iphone-1")
            #expect(devices[1].deviceName == "Fawen iPhone")
            #expect(devices[1].itemCount == 1)
            #expect(abs(devices[1].lastSeenAt.timeIntervalSince(iphone1.createdAt)) < 1.0)

            // Device filtering combined with pinnedOnly, limit, ASCII FTS, and CJK LIKE
            let macItems = try await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: "mac-1")
            #expect(macItems.map(\.id) == [macOld.id, macNew.id])

            let macLimited = try await store.list(limit: 1, query: nil, pinnedOnly: false, originDeviceID: "mac-1")
            #expect(macLimited.map(\.id) == [macOld.id])

            let macPinned = try await store.list(limit: nil, query: nil, pinnedOnly: true, originDeviceID: "mac-1")
            #expect(macPinned.map(\.id) == [macOld.id])

            let iphonePinned = try await store.list(limit: nil, query: nil, pinnedOnly: true, originDeviceID: "iphone-1")
            #expect(iphonePinned.isEmpty)

            let macSearch = try await store.list(limit: nil, query: "alpha", pinnedOnly: false, originDeviceID: "mac-1")
            #expect(macSearch.map(\.id) == [macOld.id])

            let iphoneAlphaSearch = try await store.list(limit: nil, query: "alpha", pinnedOnly: false, originDeviceID: "iphone-1")
            #expect(iphoneAlphaSearch.isEmpty)

            let iphoneCJKSearch = try await store.list(limit: nil, query: "中文测试", pinnedOnly: false, originDeviceID: "iphone-1")
            #expect(iphoneCJKSearch.map(\.id) == [iphone1.id])

            let macCJKSearch = try await store.list(limit: nil, query: "中文测试", pinnedOnly: false, originDeviceID: "mac-1")
            #expect(macCJKSearch.isEmpty)

            // Legacy 3-arg list(limit:query:pinnedOnly:) remains source-compatible
            let legacyAll = try await store.list(limit: nil, query: nil, pinnedOnly: false)
            #expect(legacyAll.map(\.id) == [macOld.id, macNew.id, iphone1.id])
        }
    }

    @Test("SQLiteClipStore upgrades v2 database to v4, creates idx_clips_device_list_order, and supports cold shared snapshot reads")
    func sqliteV2ToV3MigrationAndWarmSnapshot() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("legacy-v2.sqlite")

        // Create a real v2 SQLite schema without idx_clips_device_list_order
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let handle = try #require(rawDB)
        let createV2SQL = """
            CREATE TABLE clips (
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
            CREATE TABLE clipnest_meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
            CREATE VIRTUAL TABLE clips_fts USING fts5(clip_id UNINDEXED, text, tags, origin_device_name, media_file_name, tokenize = 'unicode61');
            INSERT INTO clipnest_meta (key, value) VALUES ('legacy_json_migrated', 'none');
            INSERT INTO clips (id, kind, text, content_hash, origin_device_id, origin_device_name, is_pinned, tags_json, tags_text, created_at, updated_at)
            VALUES ('11111111-1111-1111-1111-111111111111', 'text', 'Migrated v2 clip', 'hash-v2', 'dev-v2', 'V2 Mac', 0, '[]', '', 1750000000.0, 1750000000.0);
            INSERT INTO clips_fts (clip_id, text, tags, origin_device_name, media_file_name)
            VALUES ('11111111-1111-1111-1111-111111111111', 'Migrated v2 clip', '', 'V2 Mac', '');
            PRAGMA user_version = 2;
            """
        #expect(sqlite3_exec(handle, createV2SQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)

        let store = SQLiteClipStore(databaseURL: dbURL)
        let devices = try await store.listDevices()
        #expect(devices.count == 1)
        #expect(devices[0].deviceID == "dev-v2")
        #expect(devices[0].deviceName == "V2 Mac")
        #expect(devices[0].itemCount == 1)

        // Verify warm snapshot and shared snapshot work for device filtering
        let allItems = try await store.list(limit: nil)
        #expect(allItems.count == 1)
        let filteredWarm = try await store.list(originDeviceID: "dev-v2")
        #expect(filteredWarm.count == 1)

        let secondStore = SQLiteClipStore(databaseURL: dbURL)
        let filteredShared = try await secondStore.list(originDeviceID: "dev-v2")
        #expect(filteredShared.count == 1)
        let devicesShared = try await secondStore.listDevices()
        #expect(devicesShared.count == 1)

        await store.close()
        await secondStore.close()

        // Inspect the migrated version and index directly in SQLite.
        var inspectDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &inspectDB) == SQLITE_OK)
        let inspect = try #require(inspectDB)
        defer { sqlite3_close(inspect) }

        var versionStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(inspect, "PRAGMA user_version;", -1, &versionStmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(versionStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(versionStmt, 0) == 4)
        sqlite3_finalize(versionStmt)

        var idxStmt: OpaquePointer?
        #expect(
            sqlite3_prepare_v2(
                inspect,
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_clips_device_list_order';",
                -1,
                &idxStmt,
                nil
            ) == SQLITE_OK
        )
        #expect(sqlite3_step(idxStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(idxStmt, 0) == 1)
        sqlite3_finalize(idxStmt)
    }

    @Test("SyncCoordinator exposes recentItems(originDeviceID:) and knownDevices()")
    func coordinatorRecentItemsAndKnownDevices() async throws {
        let store = InMemoryClipStore()
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let coordinator = SyncCoordinator(
            deviceID: "mac-local",
            deviceName: "Local Mac",
            store: store,
            crypto: crypto
        )

        _ = try await coordinator.captureLocalText("Local clip")
        let remoteItem = ClipItem(
            kind: .text,
            text: "Remote clip from iPhone",
            originDeviceID: "iphone-remote",
            originDeviceName: "iPhone 16 Pro",
            createdAt: Date().addingTimeInterval(-5)
        )
        let envelope = try crypto.seal(item: remoteItem, senderDeviceID: "iphone-remote")
        await coordinator.handleIncoming(envelope: envelope, via: .lan)

        let devices = try await coordinator.knownDevices()
        #expect(devices.map(\.deviceID) == ["mac-local", "iphone-remote"])

        let onlyRemote = try await coordinator.recentItems(originDeviceID: "iphone-remote")
        #expect(onlyRemote.count == 1)
        #expect(onlyRemote[0].text == "Remote clip from iPhone")
    }

    // MARK: - 2. Origin Immutability & Cross-Device 30s Dedup

    @Test("Same-UUID updates preserve original creator provenance and cross-device 30s dedup keeps earliest creator")
    func originImmutabilityAndCrossDeviceDedupAcrossAllStores() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stores: [any ClipStore] = [
            InMemoryClipStore(),
            FileClipStore(fileURL: tempDir.appendingPathComponent("dedup.json")),
            SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("dedup.sqlite")),
        ]

        let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

        for store in stores {
            // 1) Origin immutability on same-UUID update (e.g., Peer B toggles pin / adds tags)
            let original = ClipItem(
                kind: .text,
                text: "Original authored on Mac",
                originDeviceID: "mac-author",
                originDeviceName: "Author Mac",
                isPinned: false,
                tags: ["draft"],
                createdAt: base.addingTimeInterval(-200),
                updatedAt: base.addingTimeInterval(-200)
            )
            #expect(try await store.upsert(original) == .inserted(original))

            var peerUpdate = original
            peerUpdate.originDeviceID = "iphone-peer"
            peerUpdate.originDeviceName = "Peer iPhone"
            peerUpdate.isPinned = true
            peerUpdate.tags = ["draft", "pinned-by-peer"]
            peerUpdate.updatedAt = base.addingTimeInterval(-190)

            let updateOutcome = try await store.upsert(peerUpdate)
            if case .updated(let merged) = updateOutcome {
                #expect(merged.originDeviceID == "mac-author")
                #expect(merged.originDeviceName == "Author Mac")
                #expect(merged.isPinned == true)
                #expect(merged.tags == ["draft", "pinned-by-peer"])
            } else {
                Issue.record("Expected .updated for newer same-UUID metadata change, got \(updateOutcome)")
            }

            // 2) Cross-device 30s dedup: Device B's Universal Clipboard echo arrives FIRST (t+2s),
            //    then Device A's true earlier original arrives (t+0s) -> Device A wins!
            let echoFromB = ClipItem(
                kind: .text,
                text: "Universal Clipboard race text",
                originDeviceID: "device-b",
                originDeviceName: "Device B",
                isPinned: true,
                createdAt: base.addingTimeInterval(-98),
                updatedAt: base.addingTimeInterval(-98)
            )
            #expect(try await store.upsert(echoFromB) == .inserted(echoFromB))

            let trueOriginFromA = ClipItem(
                kind: .text,
                text: "Universal Clipboard race text",
                originDeviceID: "device-a",
                originDeviceName: "Device A",
                isPinned: false,
                createdAt: base.addingTimeInterval(-100),
                updatedAt: base.addingTimeInterval(-100)
            )
            let raceOutcome = try await store.upsert(trueOriginFromA)
            if case .updated(let winner) = raceOutcome {
                #expect(winner.id == trueOriginFromA.id)
                #expect(winner.originDeviceID == "device-a")
                #expect(winner.originDeviceName == "Device A")
                #expect(winner.isPinned == true) // preserved local pin from displaced echo
            } else {
                Issue.record("Expected earlier cross-device creator to win, got \(raceOutcome)")
            }

            // Re-arriving later duplicate from Device B (20s later, still within 30s) is ignored!
            let lateDupFromB = ClipItem(
                kind: .text,
                text: "Universal Clipboard race text",
                originDeviceID: "device-b",
                originDeviceName: "Device B",
                createdAt: base.addingTimeInterval(-80),
                updatedAt: base.addingTimeInterval(-80)
            )
            let lateOutcome = try await store.upsert(lateDupFromB)
            if case .ignoredDuplicate(let existing) = lateOutcome {
                #expect(existing.id == trueOriginFromA.id)
                #expect(existing.originDeviceID == "device-a")
            } else {
                Issue.record("Expected late cross-device duplicate within 30s to be ignored, got \(lateOutcome)")
            }

            // 3) Equal timestamp tie-break: smaller originDeviceID wins deterministically
            let tieZ = ClipItem(
                kind: .text,
                text: "Tie break payload",
                originDeviceID: "device-z",
                originDeviceName: "Device Z",
                createdAt: base.addingTimeInterval(-50),
                updatedAt: base.addingTimeInterval(-50)
            )
            let tieA = ClipItem(
                kind: .text,
                text: "Tie break payload",
                originDeviceID: "device-a",
                originDeviceName: "Device A",
                createdAt: base.addingTimeInterval(-50),
                updatedAt: base.addingTimeInterval(-50)
            )
            _ = try await store.upsert(tieZ)
            let tieOutcome = try await store.upsert(tieA)
            if case .updated(let winner) = tieOutcome {
                #expect(winner.originDeviceID == "device-a")
            } else {
                Issue.record("Expected smaller originDeviceID to win tie-break, got \(tieOutcome)")
            }

            // 4) Beyond 30s window with another item in between -> allowed as a new copy
            let spacer = ClipItem(
                kind: .text,
                text: "Unrelated clip in between",
                originDeviceID: "device-a",
                originDeviceName: "Device A",
                createdAt: base.addingTimeInterval(-20),
                updatedAt: base.addingTimeInterval(-20)
            )
            _ = try await store.upsert(spacer)

            let afterWindow = ClipItem(
                kind: .text,
                text: "Tie break payload",
                originDeviceID: "device-z",
                originDeviceName: "Device Z",
                createdAt: base.addingTimeInterval(-10), // 40s after tieA (> 30s)
                updatedAt: base.addingTimeInterval(-10)
            )
            let afterWindowOutcome = try await store.upsert(afterWindow)
            if case .inserted = afterWindowOutcome {} else {
                Issue.record("Expected copy beyond 30s window (not top-of-history) to insert, got \(afterWindowOutcome)")
            }
        }
    }

    @Test("Items an extension saved locally are broadcast on request, although a plain capture would skip them")
    func broadcastsItemsSavedByExtensions() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: SymmetricKey(size: .bits256)))
        let store = InMemoryClipStore()
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("Media"))
        let lan = CapturingTransport(channel: .lan, available: true)
        let coordinator = SyncCoordinator(
            deviceID: "iphone-local",
            deviceName: "iPhone",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            lanTransport: lan
        )

        let text = ClipItem(kind: .text, text: "saved by keyboard", originDeviceID: "iphone-local", originDeviceName: "iPhone")
        _ = try await store.upsert(text)
        #expect(try await coordinator.captureLocalText("saved by keyboard").realtimeChannelsUsed.isEmpty)

        let textReport = try #require(try await coordinator.broadcastStoredItem(id: text.id))
        #expect(textReport.realtimeChannelsUsed == [.lan])
        #expect(textReport.item.id == text.id)

        let imageBytes = Data("not really a jpeg".utf8)
        let imageID = UUID()
        let image = ClipItem(
            id: imageID,
            kind: .image,
            mediaMimeType: "image/jpeg",
            localMediaFileName: try mediaStore.save(data: imageBytes, id: imageID, fileExtension: "jpg"),
            contentHash: ClipItem.computeHash(kind: .image, text: nil, payloadData: imageBytes),
            originDeviceID: "iphone-local",
            originDeviceName: "iPhone"
        )
        _ = try await store.upsert(image)
        let imageReport = try #require(try await coordinator.broadcastStoredItem(id: imageID))
        #expect(imageReport.realtimeChannelsUsed == [.lan])

        let sent = await lan.sentEnvelopes
        #expect(sent.count == 2)
        #expect(try crypto.open(envelope: try #require(sent.last)).payloadData == imageBytes)
        #expect(try await store.list().count == 2)
        #expect(try await coordinator.broadcastStoredItem(id: UUID()) == nil)
    }

    // MARK: - 3. Coordinator Echo Suppression (Text, Normalized Text, OCR-Differing Image, Explicit Hooks)

    @Test("SyncCoordinator suppresses local echo for remote text, normalized text, OCR-differing images, and explicit hooks")
    func coordinatorEchoSuppression() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sharedKey = SymmetricKey(size: .bits256)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let store = InMemoryClipStore()
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("Media"))
        let lan = CapturingTransport(channel: .lan, available: true)

        let coordinator = SyncCoordinator(
            deviceID: "mac-local",
            deviceName: "Mac",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            lanTransport: lan
        )

        // 1) Remote text arrives -> echo cache auto-populated
        let remoteText = ClipItem(
            kind: .text,
            text: "Hello\nWorld",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        let textEnv = try crypto.seal(item: remoteText, senderDeviceID: "iphone-1")
        _ = await coordinator.handleIncoming(envelope: textEnv, via: .lan)

        // Local pasteboard echoes back with extra whitespace and CRLF -> MUST be suppressed!
        let normalizedEcho = try await coordinator.captureLocalText("  Hello\r\nWorld  \n")
        #expect(normalizedEcho.realtimeChannelsUsed.isEmpty)
        #expect(normalizedEcho.item.id == remoteText.id)
        #expect(await lan.sentEnvelopes.isEmpty)
        #expect(try await store.list().count == 1)

        // 2) Remote image arrives with OCR text "Remote OCR"; local re-capture has raw bytes (no OCR match -> different contentHash!)
        let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
        let remoteImage = ClipItem(
            kind: .image,
            text: "Remote OCR text from iPhone",
            payloadData: imageBytes,
            mediaFileName: "shot.png",
            mediaMimeType: "image/png",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone"
        )
        let imageEnv = try crypto.seal(item: remoteImage, senderDeviceID: "iphone-1")
        let acceptedImage = try #require(await coordinator.handleIncoming(envelope: imageEnv, via: .lan))
        let mediaFilesBefore = (try? FileManager.default.contentsOfDirectory(atPath: mediaStore.baseDirectory.path)) ?? []
        #expect(mediaFilesBefore.count == 1)

        // Local capture of identical image bytes (different OCR -> different contentHash) -> suppressed by raw payload SHA-256!
        let imageEcho = try await coordinator.captureLocalImage(imageBytes, fileName: "pasteboard.png", mimeType: "image/png")
        #expect(imageEcho.realtimeChannelsUsed.isEmpty)
        #expect(imageEcho.item.id == acceptedImage.id)
        #expect(await lan.sentEnvelopes.isEmpty)
        #expect(try await store.list().count == 2)
        // Must NOT leak an extra media file on disk!
        let mediaFilesAfter = (try? FileManager.default.contentsOfDirectory(atPath: mediaStore.baseDirectory.path)) ?? []
        #expect(mediaFilesAfter == mediaFilesBefore)

        // 3) Explicit suppressLocalEcho(for: item) with short TTL expires cleanly
        let manualItem = ClipItem(
            kind: .text,
            text: "Manual copy-back item",
            originDeviceID: "ipad-1",
            originDeviceName: "iPad"
        )
        await coordinator.suppressLocalEcho(for: manualItem, ttl: 0.15)
        let blockedReport = try await coordinator.captureLocalText("Manual copy-back item")
        #expect(blockedReport.realtimeChannelsUsed.isEmpty)
        #expect(await lan.sentEnvelopes.isEmpty)

        try await Task.sleep(for: .milliseconds(200))
        let allowedAfterTTL = try await coordinator.captureLocalText("Manual copy-back item")
        #expect(allowedAfterTTL.realtimeChannelsUsed == [.lan])
        #expect(await lan.sentEnvelopes.count == 1)

        // 4) Explicit suppressLocalEcho(contentHash:normalizedText:rawPayloadHash:ttl:) works for captureLocalItem
        await lan.resetSent()
        let explicitBytes = Data("raw-binary-echo-test".utf8)
        let explicitRawHex = ClipItem.hexString(from: SHA256.hash(data: explicitBytes))
        await coordinator.suppressLocalEcho(
            contentHash: "custom-hash-123",
            normalizedText: "  Suppressed Explicitly  ",
            rawPayloadHash: explicitRawHex,
            ttl: 30
        )
        let suppressedDirectItem = ClipItem(
            kind: .text,
            text: "Suppressed Explicitly",
            originDeviceID: "mac-local",
            originDeviceName: "Mac"
        )
        let directReport = try await coordinator.captureLocalItem(suppressedDirectItem)
        #expect(directReport.realtimeChannelsUsed.isEmpty)
        #expect(await lan.sentEnvelopes.isEmpty)

        let suppressedRawMedia = try await coordinator.captureLocalMedia(
            kind: .file,
            data: explicitBytes,
            fileName: "doc.bin",
            mimeType: "application/octet-stream"
        )
        #expect(suppressedRawMedia.realtimeChannelsUsed.isEmpty)
        #expect(await lan.sentEnvelopes.isEmpty)
    }

    // MARK: - 4. Clock-Skew Guard on Remote Ingest

    @Test("prepareIncoming clamps remote createdAt to now + 5s so fast peer clocks cannot pin clips above local copies")
    func clockSkewClampingOnRemoteIngest() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()
        let coordinator = SyncCoordinator(
            deviceID: "mac-local",
            deviceName: "Mac",
            store: store,
            crypto: crypto
        )

        let farFuture = Date().addingTimeInterval(3600) // 1 hour ahead
        let futureItem = ClipItem(
            kind: .text,
            text: "Clip from fast clock peer",
            originDeviceID: "fast-peer",
            originDeviceName: "Fast Peer",
            createdAt: farFuture,
            updatedAt: farFuture
        )
        let env = try crypto.seal(item: futureItem, senderDeviceID: "fast-peer")
        let beforeReceive = Date()
        let saved = try #require(await coordinator.handleIncoming(envelope: env, via: .relay))
        let afterReceive = Date()

        #expect(saved.createdAt <= afterReceive.addingTimeInterval(5.1))
        #expect(saved.createdAt >= beforeReceive.addingTimeInterval(4.5))
        #expect(saved.createdAt < farFuture)
    }

    // MARK: - 5. Backfill vs Realtime Semantics, LAN Pull Anti-Starvation, Relay URLs & CloudKit

    @Test("SyncEnvelope isBackfill is backwards-compatible on wire and drives SyncReceiveSource callbacks")
    func backfillSemanticsAndBatchSingleNotification() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()
        let sourceRecorder = SourceEventRecorder()
        let legacyRecorder = LegacyEventRecorder()

        let coordinator = SyncCoordinator(
            deviceID: "mac-receiver",
            deviceName: "Mac",
            store: store,
            crypto: crypto,
            onRemoteItemReceived: { item, channel in
                await legacyRecorder.record(item, channel: channel)
            }
        )
        await coordinator.setOnRemoteItemReceivedWithSource { item, channel, source in
            await sourceRecorder.record(item, channel: channel, source: source)
        }

        // Wire compatibility: nil/false omits isBackfill; true emits "isBackfill":true
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        let rtItem = ClipItem(kind: .text, text: "Realtime clip", originDeviceID: "iphone-1", originDeviceName: "iPhone")
        let rtEnv = try crypto.seal(item: rtItem, senderDeviceID: "iphone-1")
        let rtJSON = String(data: try enc.encode(rtEnv), encoding: .utf8)!
        #expect(!rtJSON.contains("isBackfill"))
        #expect(try dec.decode(SyncEnvelope.self, from: Data(rtJSON.utf8)).isBackfill == nil)

        let bfItem = ClipItem(kind: .text, text: "Single backfill clip", originDeviceID: "iphone-1", originDeviceName: "iPhone")
        let bfEnv = try crypto.seal(item: bfItem, senderDeviceID: "iphone-1", isBackfill: true)
        let bfJSON = String(data: try enc.encode(bfEnv), encoding: .utf8)!
        #expect(bfJSON.contains("\"isBackfill\":true"))
        #expect(try dec.decode(SyncEnvelope.self, from: Data(bfJSON.utf8)).isBackfill == true)

        // Realtime single arrival -> .realtime
        _ = await coordinator.handleIncoming(envelope: rtEnv, via: .lan)
        // Backfill single arrival -> .backfill
        _ = await coordinator.handleIncoming(envelope: bfEnv, via: .lan)

        // Batch of 5 items -> persists all 5, notifies AT MOST ONCE for the single newest non-deleted item with .backfill!
        let base = Date().addingTimeInterval(-100)
        var batchEnvelopes: [SyncEnvelope] = []
        var expectedNewestID: UUID?
        for idx in 0..<4 {
            let item = ClipItem(
                kind: .text,
                text: "Batch active #\(idx)",
                originDeviceID: "iphone-1",
                originDeviceName: "iPhone",
                createdAt: base.addingTimeInterval(Double(idx * 10)),
                updatedAt: base.addingTimeInterval(Double(idx * 10))
            )
            if idx == 3 { expectedNewestID = item.id }
            batchEnvelopes.append(try crypto.seal(item: item, senderDeviceID: "iphone-1", isBackfill: true))
        }
        // Include a newer tombstone in the same batch; newest active item should still be preferred for notification.
        let deletedInBatch = ClipItem(
            kind: .text,
            text: nil,
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone",
            createdAt: base.addingTimeInterval(90),
            updatedAt: base.addingTimeInterval(90),
            deletedAt: base.addingTimeInterval(90)
        )
        batchEnvelopes.append(try crypto.seal(item: deletedInBatch, senderDeviceID: "iphone-1", isBackfill: true))

        let imported = await coordinator.handleIncomingBatch(batchEnvelopes, via: .relay)
        #expect(imported.count == 5)

        let events = await sourceRecorder.entries
        #expect(events.count == 3)
        #expect(events[0].item.id == rtItem.id && events[0].source == .realtime)
        #expect(events[1].item.id == bfItem.id && events[1].source == .backfill)
        #expect(events[2].item.id == expectedNewestID && events[2].source == .backfill && events[2].channel == .relay)
        // Legacy callback stays invoked in parallel
        #expect(await legacyRecorder.entries.count == 3)
    }

    @Test("LAN pull reply avoids pinned-item starvation, caps to 5 newest items, tags isBackfill, and sends oldest-first")
    func lanPullReplyAntiStarvationCapAndOrdering() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let store = InMemoryClipStore()
        let lan = CapturingTransport(channel: .lan, available: true)

        let coordinator = SyncCoordinator(
            deviceID: "mac-sender",
            deviceName: "Mac",
            store: store,
            crypto: crypto,
            lanTransport: lan
        )

        let now = Date()
        // Insert 15 OLD pinned items (previously would starve limit: 12 completely!)
        for idx in 0..<15 {
            let pinned = ClipItem(
                kind: .text,
                text: "Old pinned #\(idx)",
                originDeviceID: "mac-sender",
                originDeviceName: "Mac",
                isPinned: true,
                createdAt: now.addingTimeInterval(-3600 - Double(idx * 60)),
                updatedAt: now.addingTimeInterval(-3600 - Double(idx * 60))
            )
            _ = try await store.upsert(pinned)
        }
        // Insert 8 RECENT unpinned items
        var recentUnpinned: [ClipItem] = []
        for idx in 0..<8 {
            let item = ClipItem(
                kind: .text,
                text: "Recent unpinned #\(idx)",
                originDeviceID: "mac-sender",
                originDeviceName: "Mac",
                isPinned: false,
                createdAt: now.addingTimeInterval(-Double((8 - idx) * 10)),
                updatedAt: now.addingTimeInterval(-Double((8 - idx) * 10))
            )
            recentUnpinned.append(item)
            _ = try await store.upsert(item)
        }

        let roomID = try crypto.deriveRoomID()
        let pullReq = SyncEnvelope.lanPullRequest(roomID: roomID, senderDeviceID: "iphone-requester")
        await coordinator.handleIncoming(envelope: pullReq, via: .lan)

        let sent = await lan.sentEnvelopes
        #expect(sent.count == 5)
        #expect(sent.allSatisfy { $0.isBackfill == true })

        let decodedTexts = try sent.map { try crypto.open(envelope: $0).text ?? "" }
        // Must be the 5 newest unpinned items (#3, #4, #5, #6, #7), sent oldest-first!
        #expect(decodedTexts == [
            "Recent unpinned #3",
            "Recent unpinned #4",
            "Recent unpinned #5",
            "Recent unpinned #6",
            "Recent unpinned #7",
        ])
    }

    @Test("Relay URL builders encode since (ms) and limit / replay_limit accurately")
    func relaySinceAndLimitQueryParameters() throws {
        let baseURL = try #require(URL(string: "https://relay.example.com"))
        let sinceDate = Date(timeIntervalSince1970: 1_760_000_123.456)

        // RelayTransport WS URL with since + replay_limit
        let wsURL = try RelayTransport.makeWebSocketURL(
            baseURL: baseURL,
            roomID: "room-abc",
            deviceID: "mac-1",
            since: sinceDate,
            replayLimit: 5
        )
        let wsComponents = try #require(URLComponents(url: wsURL, resolvingAgainstBaseURL: false))
        let wsQuery = Dictionary(uniqueKeysWithValues: (wsComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(wsQuery["room"] == "room-abc")
        #expect(wsQuery["device"] == "mac-1")
        #expect(wsQuery["since"] == "1760000123456")
        #expect(wsQuery["replay_limit"] == "5")

        // RelayBlobClient /recent URL defaults to limit=8 and supports explicit since & limit
        let client = try #require(RelayBlobClient(relayBaseURL: baseURL))
        let defaultRecent = try client.makeRecentEnvelopesURL(roomID: "room-abc", deviceID: "mac-1")
        let defaultComps = try #require(URLComponents(url: defaultRecent, resolvingAgainstBaseURL: false))
        let defaultQuery = Dictionary(uniqueKeysWithValues: (defaultComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(defaultQuery["limit"] == "8")
        #expect(defaultQuery["since"] == nil)

        let customRecent = try client.makeRecentEnvelopesURL(roomID: "room-abc", deviceID: "mac-1", since: sinceDate, limit: 4)
        let customComps = try #require(URLComponents(url: customRecent, resolvingAgainstBaseURL: false))
        let customQuery = Dictionary(uniqueKeysWithValues: (customComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(customQuery["since"] == "1760000123456")
        #expect(customQuery["limit"] == "4")
    }

    @Test("CloudKit KVS pull orders oldest-first, tags isBackfill, caps default limit to 8, and avoids stream double-processing")
    func cloudKitKVSOrderingBackfillAndNoDoubleProcessing() async throws {
        let suite1 = "com.clipnest.tests.cloudkit.backfill1.\(UUID().uuidString)"
        let suite2 = "com.clipnest.tests.cloudkit.backfill2.\(UUID().uuidString)"
        let defaults1 = try #require(UserDefaults(suiteName: suite1))
        let defaults2 = try #require(UserDefaults(suiteName: suite2))
        defer {
            UserDefaults(suiteName: suite1)?.removePersistentDomain(forName: suite1)
            UserDefaults(suiteName: suite2)?.removePersistentDomain(forName: suite2)
        }

        let base = Date(timeIntervalSince1970: 1_760_300_000)
        // 10 envelopes in reverse order
        let allTen: [SyncEnvelope] = (0..<10).reversed().map { idx in
            SyncEnvelope(
                roomID: "room-ck",
                senderDeviceID: "mac-1",
                sentAt: base.addingTimeInterval(Double(idx * 10)),
                ciphertext: Data("env-\(idx)".utf8)
            )
        }

        // Case 1: Without incomingStream consumer -> pullRecentWithReport() defaults to limit=8, oldest-first, isBackfill=true
        let standaloneTransport = CloudKitTransport(
            containerIdentifier: "iCloud.app.fawen.clipnest.unit",
            cleanupPolicy: .disabled,
            changeTokenDefaults: defaults1,
            kvsEnvelopeReader: { _ in allTen },
            kvsSynchronizer: { true },
            accountStatusProvider: { .noAccount },
            testSyncEngineConfigurator: { _ in },
            skipSettingsReconcileForTesting: true
        )
        try await standaloneTransport.start()
        defer { Task { await standaloneTransport.stop() } }

        let standaloneReport = try await standaloneTransport.pullRecentWithReport()
        #expect(standaloneReport.envelopes.count == 8)
        #expect(standaloneReport.envelopes.allSatisfy { $0.isBackfill == true })
        // Must be the newest 8 (#2..#9) ordered oldest-first!
        let standalonePayloads = standaloneReport.envelopes.map { String(data: $0.ciphertext, encoding: .utf8) ?? "" }
        #expect(standalonePayloads == (2..<10).map { "env-\($0)" })

        // Case 2: With incomingStream consumer -> envelopes are yielded once via stream (oldest-first, isBackfill=true)
        //         and excluded from report.envelopes so callers don't double-process them!
        let streamingTransport = CloudKitTransport(
            containerIdentifier: "iCloud.app.fawen.clipnest.unit",
            cleanupPolicy: .disabled,
            changeTokenDefaults: defaults2,
            kvsEnvelopeReader: { _ in allTen },
            kvsSynchronizer: { true },
            accountStatusProvider: { .noAccount },
            testSyncEngineConfigurator: { _ in },
            skipSettingsReconcileForTesting: true
        )
        let stream = await streamingTransport.incomingStream()
        try await streamingTransport.start()
        defer { Task { await streamingTransport.stop() } }

        actor StreamCollector {
            var list: [SyncEnvelope] = []
            func append(_ env: SyncEnvelope) { list.append(env) }
        }
        let collector = StreamCollector()
        let readerTask = Task {
            for await env in stream {
                await collector.append(env)
            }
        }

        let streamReport = try await streamingTransport.pullRecentWithReport()
        #expect(streamReport.envelopes.isEmpty) // Already yielded to incomingStream -> zero double-processing!

        let deadline = ContinuousClock.now + .seconds(2)
        while await collector.list.count < 10, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await streamingTransport.stop()
        await readerTask.value

        let streamed = await collector.list
        #expect(streamed.count == 10)
        #expect(streamed.allSatisfy { $0.isBackfill == true })
        let streamedPayloads = streamed.map { String(data: $0.ciphertext, encoding: .utf8) ?? "" }
        #expect(streamedPayloads == (0..<10).map { "env-\($0)" })
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-strategy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
