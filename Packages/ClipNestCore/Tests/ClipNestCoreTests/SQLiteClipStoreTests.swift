import Foundation
import Testing
@testable import ClipNestCore

private actor RecordingMockTransport: SyncTransport {
    let channel: SyncChannelKind
    private var available: Bool
    private var sentEnvelopes: [SyncEnvelope] = []
    private let streamPair: (stream: AsyncStream<SyncEnvelope>, continuation: AsyncStream<SyncEnvelope>.Continuation)

    init(channel: SyncChannelKind, available: Bool = true) {
        self.channel = channel
        self.available = available
        self.streamPair = AsyncStream.makeStream(of: SyncEnvelope.self)
    }

    func start() async throws {}
    func stop() async {}
    func isAvailable() async -> Bool { available }

    func send(_ envelope: SyncEnvelope) async throws {
        sentEnvelopes.append(envelope)
    }

    func incomingStream() async -> AsyncStream<SyncEnvelope> {
        streamPair.stream
    }

    func deliver(_ envelope: SyncEnvelope) {
        streamPair.continuation.yield(envelope)
    }

    func allSent() -> [SyncEnvelope] {
        sentEnvelopes
    }
}

@Suite("SQLiteClipStore, HLC & Tombstone Sync Tests")
struct SQLiteClipStoreTests {
    @Test("ClipItem decodes legacy JSON payloads without deletedAt or hlcTimestamp")
    func legacyClipItemJSONDecoding() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "kind": "text",
          "text": "Legacy clipboard entry",
          "contentHash": "abc123",
          "originDeviceID": "mac-legacy",
          "originDeviceName": "Old Mac",
          "isPinned": false,
          "tags": ["note"],
          "createdAt": "2025-01-01T12:00:00Z",
          "updatedAt": "2025-01-01T12:00:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let item = try decoder.decode(ClipItem.self, from: Data(legacyJSON.utf8))
        #expect(item.text == "Legacy clipboard entry")
        #expect(item.deletedAt == nil)
        #expect(item.hlcTimestamp == nil)
        #expect(!item.isDeleted)
    }

    @Test("HybridLogicalClock produces deterministic, monotonic, lexicographically sortable timestamps")
    func hybridLogicalClockOrderingAndSkewHandling() throws {
        let baseDate = Date(timeIntervalSince1970: 1_740_000_000)
        var clockA = HybridLogicalClock(deviceID: "device-a-uuid-1")
        var clockB = HybridLogicalClock(deviceID: "device-b-uuid-2")

        let t1 = clockA.tick(now: baseDate)
        let t2 = clockA.tick(now: baseDate)
        let t3 = clockA.tick(now: baseDate.addingTimeInterval(-10)) // wall clock moves backward

        #expect(t1 < t2)
        #expect(t2 < t3)
        #expect(HybridLogicalClock.compare(t1, t2) == .orderedAscending)
        #expect(HybridLogicalClock.compare(t2, t3) == .orderedAscending)

        let parsedT2 = try #require(HLCTimestamp(rawValue: t2))
        #expect(parsedT2.counter == 1)
        #expect(parsedT2.deviceID == "device-a-uuid-1")

        // Remote clock B is 60 seconds ahead of A's wall clock.
        let futureB = clockB.tick(now: baseDate.addingTimeInterval(60))
        let afterReceive = clockA.receive(futureB, now: baseDate)
        #expect(futureB < afterReceive)
        #expect(HybridLogicalClock.compare(futureB, afterReceive) == .orderedAscending)

        // Device ID tie-breaker at identical physicalMs and counter.
        let sameTimeA = HybridLogicalClock.makeTimestamp(date: baseDate, counter: 5, deviceID: "alpha")
        let sameTimeB = HybridLogicalClock.makeTimestamp(date: baseDate, counter: 5, deviceID: "beta")
        #expect(sameTimeA < sameTimeB)
        #expect(HybridLogicalClock.compare(sameTimeA, sameTimeB) == .orderedAscending)
    }

    @Test(.timeLimit(.minutes(1)))
    func walConcurrentReadersAndWritersPreserveAllEntries() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("clips-v2.sqlite")

        let storeA = SQLiteClipStore(databaseURL: dbURL)
        let storeB = SQLiteClipStore(databaseURL: dbURL)

        #expect(try await storeA.journalMode().lowercased() == "wal")

        let base = Date()
        let clips = (0..<60).map { idx in
            ClipItem(
                kind: .text,
                text: "WAL concurrent item \(idx)",
                originDeviceID: "dev-\(idx % 3)",
                originDeviceName: "Device \(idx % 3)",
                createdAt: base.addingTimeInterval(Double(idx))
            )
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, clip) in clips.enumerated() {
                let writer = index.isMultiple(of: 2) ? storeA : storeB
                let reader = index.isMultiple(of: 2) ? storeB : storeA
                group.addTask {
                    let outcome = try await writer.upsert(clip)
                    #expect(outcome == .inserted(clip))
                }
                group.addTask {
                    let list = try await reader.list(limit: 25)
                    #expect(Set(list.map(\.id)).count == list.count)
                }
            }
            try await group.waitForAll()
        }

        let listA = try await storeA.list(limit: nil)
        let listB = try await storeB.list(limit: nil)
        #expect(listA.count == clips.count)
        #expect(Set(listA.map(\.id)) == Set(clips.map(\.id)))
        #expect(listA.map(\.id) == listB.map(\.id))
    }

    @Test("SQLiteClipStore concurrent attachLocalMedia allows strictly one winner")
    func sqliteConcurrentAttachLocalMedia() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("clips-v2.sqlite")

        let storeA = SQLiteClipStore(databaseURL: dbURL)
        let storeB = SQLiteClipStore(databaseURL: dbURL)
        let clip = ClipItem(kind: .image, contentHash: "img-hash-1", originDeviceID: "dev-1", originDeviceName: "iPhone")
        _ = try await storeA.upsert(clip)

        async let first = storeA.attachLocalMedia(matching: clip, localMediaFileName: "a.jpg", mediaByteSize: 128)
        async let second = storeB.attachLocalMedia(matching: clip, localMediaFileName: "b.jpg", mediaByteSize: 256)
        let winners = try await [first, second].compactMap { $0 }
        #expect(winners.count == 1)
        let winner = try #require(winners.first)
        #expect(try await storeA.list().first?.localMediaFileName == winner.localMediaFileName)
        #expect(try await storeB.list().first?.mediaByteSize == winner.mediaByteSize)
    }

    @Test("FTS5 search matches text, tags, device name, media filename, CJK substrings, and sanitizes operators")
    func fts5AndCJKSearch() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteClipStore(databaseURL: dir.appendingPathComponent("clips-v2.sqlite"))

        let now = Date()
        let swiftNote = ClipItem(
            kind: .text,
            text: "Swift concurrency actor isolation guide",
            originDeviceID: "mac-1",
            originDeviceName: "MacBook Pro",
            isPinned: true,
            tags: ["programming", "swift6"],
            createdAt: now.addingTimeInterval(-30)
        )
        let cjkNote = ClipItem(
            kind: .text,
            text: "跨设备剪贴板同步工具 ClipNest 测试笔记",
            originDeviceID: "iphone-1",
            originDeviceName: "法文的 iPhone",
            tags: ["中文标签", "clipboard"],
            createdAt: now.addingTimeInterval(-20)
        )
        let mediaNote = ClipItem(
            kind: .image,
            text: nil,
            mediaFileName: "architecture-diagram-v2.png",
            mediaMimeType: "image/png",
            mediaByteSize: 2048,
            contentHash: "diagram-hash",
            originDeviceID: "ipad-1",
            originDeviceName: "iPad Air",
            tags: ["design"],
            createdAt: now.addingTimeInterval(-10)
        )
        let specialChars = ClipItem(
            kind: .text,
            text: "query with 100%_literal AND OR NOT \"quotes\" (parens)",
            originDeviceID: "mac-1",
            originDeviceName: "MacBook Pro",
            createdAt: now
        )

        _ = try await store.upsertBatch([swiftNote, cjkNote, mediaNote, specialChars])

        // FTS5 prefix & multi-token matches
        #expect(try await store.list(query: "Swift actor").map(\.id) == [swiftNote.id])
        #expect(try await store.list(query: "swift6").map(\.id) == [swiftNote.id])
        #expect(try await store.list(query: "iPad").map(\.id) == [mediaNote.id])
        #expect(try await store.list(query: "architecture").map(\.id) == [mediaNote.id])

        // CJK substring fallback via LIKE
        #expect(try await store.list(query: "剪贴板").map(\.id) == [cjkNote.id])
        #expect(try await store.list(query: "测试笔记").map(\.id) == [cjkNote.id])
        #expect(try await store.list(query: "中文标签").map(\.id) == [cjkNote.id])
        #expect(try await store.list(query: "法文").map(\.id) == [cjkNote.id])

        // Special FTS5 operators & LIKE wildcards must not throw or over-match
        #expect(try await store.list(query: "AND OR NOT \"quotes\" (parens)").map(\.id) == [specialChars.id])
        #expect(try await store.list(query: "100%_literal").map(\.id) == [specialChars.id])
        #expect(try await store.list(query: ":::^^^***()\"").isEmpty)

        // Pinned-only filtering + limit
        #expect(try await store.list(pinnedOnly: true).map(\.id) == [swiftNote.id])
        #expect(try await store.list(limit: 2).count == 2)

        // Deleted item disappears from FTS5 search immediately
        try await store.delete(id: swiftNote.id)
        #expect(try await store.list(query: "Swift").isEmpty)
        #expect(try await store.list(pinnedOnly: true).isEmpty)
    }

    @Test("Automatic one-time migration from legacy clips-v1.json preserves history and skips secrets")
    func legacyJSONMigration() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent(AppGroupConfig.storeFileName)
        let dbURL = dir.appendingPathComponent(AppGroupConfig.sqliteStoreFileName)

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let item1 = ClipItem(
            kind: .text,
            text: "Migrated note from v1",
            originDeviceID: "mac-1",
            originDeviceName: "Mac Studio",
            isPinned: true,
            tags: ["legacy"],
            createdAt: now.addingTimeInterval(-60)
        )
        let item2 = ClipItem(
            kind: .text,
            text: "旧版中文记录",
            originDeviceID: "iphone-1",
            originDeviceName: "iPhone",
            createdAt: now.addingTimeInterval(-30)
        )
        let secret = ClipItem(
            kind: .text,
            text: "clipnest-key:must-not-migrate",
            originDeviceID: "mac-1",
            originDeviceName: "Mac Studio",
            createdAt: now
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([item1, item2, secret]).write(to: legacyURL, options: .atomic)

        let store = SQLiteClipStore(databaseURL: dbURL)
        let migrated = try await store.list()
        #expect(migrated.map(\.id) == [item1.id, item2.id])
        #expect(try await store.list(query: "Migrated").map(\.id) == [item1.id])
        #expect(try await store.list(query: "旧版中文").map(\.id) == [item2.id])

        // Deleting all items and reopening must NOT re-migrate clips-v1.json.
        try await store.delete(id: item1.id)
        try await store.delete(id: item2.id)
        #expect(try await store.list().isEmpty)

        let reopened = SQLiteClipStore(databaseURL: dbURL)
        #expect(try await reopened.list().isEmpty)
    }

    @Test("HLC conflict resolution and tombstone anti-resurrection work across SQLiteClipStore and InMemoryClipStore")
    func tombstoneAntiResurrectionAndRetentionPruning() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let stores: [any ClipStore] = [
            InMemoryClipStore(),
            SQLiteClipStore(databaseURL: dir.appendingPathComponent("tombstone.sqlite"), tombstoneRetention: 7 * 24 * 60 * 60),
        ]

        for store in stores {
            let base = Date()
            var clockA = HybridLogicalClock(deviceID: "dev-a")
            let hlc1 = clockA.tick(now: base)

            let original = ClipItem(
                kind: .text,
                text: "Sensitive draft",
                originDeviceID: "dev-a",
                originDeviceName: "Mac",
                createdAt: base,
                updatedAt: base,
                hlcTimestamp: hlc1
            )
            #expect(try await store.upsert(original) == .inserted(original))

            // Delete creates a tombstone and hides item from list().
            try await store.delete(id: original.id)
            #expect(try await store.list(limit: nil, query: nil, pinnedOnly: false).isEmpty)
            let tombstone = try #require(try await store.item(id: original.id, includeDeleted: true))
            #expect(tombstone.isDeleted)
            #expect(tombstone.text == nil)

            // Stale copy with older HLC must NOT resurrect the deleted item.
            let staleOutcome = try await store.upsert(original)
            if case .ignoredDuplicate(let existing) = staleOutcome {
                #expect(existing.isDeleted)
            } else {
                Issue.record("Expected stale upsert to be ignored by tombstone, got \(staleOutcome)")
            }
            #expect(try await store.list(limit: nil, query: nil, pinnedOnly: false).isEmpty)

            // Re-copying the exact same text with a fresh UUID MUST be accepted.
            let recopied = ClipItem(
                kind: .text,
                text: "Sensitive draft",
                originDeviceID: "dev-a",
                originDeviceName: "Mac",
                createdAt: base.addingTimeInterval(2),
                updatedAt: base.addingTimeInterval(2),
                hlcTimestamp: clockA.tick(now: base.addingTimeInterval(2))
            )
            #expect(try await store.upsert(recopied) == .inserted(recopied))
            #expect(try await store.list(limit: nil, query: nil, pinnedOnly: false).map(\.id) == [recopied.id])

            // Tombstone stays retained before 7 days and is pruned after 7 days.
            try await store.pruneExpired(now: base.addingTimeInterval(6 * 24 * 60 * 60), maxUnpinnedItems: 1)
            #expect(try await store.item(id: original.id, includeDeleted: true)?.isDeleted == true)
            #expect(try await store.list(limit: nil, query: nil, pinnedOnly: false).map(\.id) == [recopied.id])

            try await store.pruneExpired(now: base.addingTimeInterval(8 * 24 * 60 * 60), maxUnpinnedItems: 1)
            #expect(try await store.item(id: original.id, includeDeleted: true) == nil)
        }
    }

    @Test("SyncCoordinator.deleteAndSync broadcasts tombstone, deletes remote media, and prevents resurrection")
    func syncCoordinatorDeleteAndSyncEndToEnd() async throws {
        let dirA = try makeTempDirectory()
        let dirB = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let sharedKey = InMemoryKeyProvider()
        let cryptoA = E2EECrypto(keyProvider: sharedKey)
        let cryptoB = E2EECrypto(keyProvider: sharedKey)

        let storeA = SQLiteClipStore(databaseURL: dirA.appendingPathComponent("a.sqlite"))
        let storeB = SQLiteClipStore(databaseURL: dirB.appendingPathComponent("b.sqlite"))
        let mediaA = MediaFileStore(baseDirectory: dirA.appendingPathComponent("Media"))
        let mediaB = MediaFileStore(baseDirectory: dirB.appendingPathComponent("Media"))

        let lanA = RecordingMockTransport(channel: .lan)
        let relayA = RecordingMockTransport(channel: .relay)
        let cloudA = RecordingMockTransport(channel: .cloudKit)

        let lanB = RecordingMockTransport(channel: .lan)
        let relayB = RecordingMockTransport(channel: .relay)
        let cloudB = RecordingMockTransport(channel: .cloudKit)

        actor EventRecorder {
            var events: [(ClipItem, SyncChannelKind)] = []
            func record(_ item: ClipItem, _ channel: SyncChannelKind) {
                events.append((item, channel))
            }
        }
        let eventsA = EventRecorder()

        let coordA = SyncCoordinator(
            deviceID: "device-a",
            deviceName: "Mac A",
            store: storeA,
            mediaStore: mediaA,
            crypto: cryptoA,
            lanTransport: lanA,
            relayTransport: relayA,
            cloudKitTransport: cloudA,
            onRemoteItemReceived: { item, channel in
                await eventsA.record(item, channel)
            }
        )

        let coordB = SyncCoordinator(
            deviceID: "device-b",
            deviceName: "iPhone B",
            store: storeB,
            mediaStore: mediaB,
            crypto: cryptoB,
            lanTransport: lanB,
            relayTransport: relayB,
            cloudKitTransport: cloudB
        )

        // 1. Device A captures an image and sends it to Device B.
        let imageBytes = Data("fake-jpeg-bytes-for-tombstone-test".utf8)
        let captureReport = try await coordA.captureLocalImage(imageBytes, fileName: "photo.jpg")
        let itemID = captureReport.item.id
        let localMediaA = try #require(captureReport.item.localMediaFileName)
        #expect(mediaA.exists(fileName: localMediaA))

        let originalEnvelope = try #require(await lanA.allSent().first)
        let receivedOnB = await coordB.handleIncoming(envelope: originalEnvelope, via: .lan)
        #expect(receivedOnB?.id == itemID)
        let localMediaB = try #require(receivedOnB?.localMediaFileName)
        #expect(mediaB.exists(fileName: localMediaB))

        // 2. Device B deletes the item originally created by Device A via deleteAndSync.
        try await coordB.deleteAndSync(id: itemID)

        // Device B hid the item locally, cleaned up its media file, and broadcast tombstone on all 3 channels.
        #expect(try await coordB.recentItems().isEmpty)
        #expect(!mediaB.exists(fileName: localMediaB))
        let lanSentB = await lanB.allSent()
        let relaySentB = await relayB.allSent()
        let cloudSentB = await cloudB.allSent()
        #expect(lanSentB.count == 1)
        #expect(relaySentB.count == 1)
        #expect(cloudSentB.count == 1)

        // 3. Device A receives the tombstone from Device B.
        let tombstoneEnvelope = try #require(lanSentB.first)
        let processedOnA = await coordA.handleIncoming(envelope: tombstoneEnvelope, via: .lan)
        #expect(processedOnA?.id == itemID)
        #expect(processedOnA?.isDeleted == true)
        #expect(processedOnA?.text == nil)
        #expect(processedOnA?.payloadData == nil)

        // Device A removed the item from list(), deleted its local media file, and notified onRemoteItemReceived.
        #expect(try await coordA.recentItems().isEmpty)
        #expect(!mediaA.exists(fileName: localMediaA))
        let recordedA = await eventsA.events
        #expect(recordedA.count == 1)
        #expect(recordedA.first?.0.id == itemID)
        #expect(recordedA.first?.0.isDeleted == true)

        // 4. Replaying the stale original envelope from CloudKit on Device B must NOT resurrect the deleted item.
        let replay = await coordB.handleIncoming(envelope: originalEnvelope, via: .cloudKit)
        #expect(replay == nil)
        #expect(try await coordB.recentItems().isEmpty)
    }

    @Test("Warm snapshot cache detects external writes via data_version, local writes, expiry, and close/reopen")
    func warmSnapshotInvalidationAndLazyPrune() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("snapshot-cache.sqlite")

        let storeA = SQLiteClipStore(databaseURL: dbURL, maxUnpinnedItems: 3)
        let storeB = SQLiteClipStore(databaseURL: dbURL, maxUnpinnedItems: 3)

        let base = Date()
        let item1 = ClipItem(kind: .text, text: "alpha", originDeviceID: "a", originDeviceName: "Mac A", isPinned: true, createdAt: base)
        let item2 = ClipItem(kind: .text, text: "beta", originDeviceID: "a", originDeviceName: "Mac A", createdAt: base.addingTimeInterval(1))
        let expiring = ClipItem(
            kind: .text,
            text: "ephemeral",
            originDeviceID: "a",
            originDeviceName: "Mac A",
            createdAt: base.addingTimeInterval(2),
            expiresAt: Date().addingTimeInterval(0.35)
        )
        _ = try await storeA.upsertBatch([item1, item2, expiring])

        // Populate warm snapshot on storeA & storeB.
        let initialA = try await storeA.list(limit: 10)
        #expect(initialA.map(\.id) == [item1.id, expiring.id, item2.id])
        #expect(try await storeA.list(limit: 2).map(\.id) == [item1.id, expiring.id])
        #expect(try await storeA.list(pinnedOnly: true).map(\.id) == [item1.id])
        #expect(try await storeB.list(limit: 10).map(\.id) == [item1.id, expiring.id, item2.id])

        // External write from storeB must invalidate storeA's warm snapshot via PRAGMA data_version.
        let item3 = ClipItem(kind: .text, text: "gamma", originDeviceID: "b", originDeviceName: "Mac B", createdAt: base.addingTimeInterval(3))
        _ = try await storeB.upsert(item3)
        let afterExternal = try await storeA.list(limit: 10)
        #expect(afterExternal.map(\.id) == [item1.id, item3.id, expiring.id, item2.id])

        // Waiting past expiring.expiresAt must invalidate warm snapshot without any DB write.
        try await Task.sleep(nanoseconds: 450_000_000)
        let afterExpiry = try await storeA.list(limit: 10)
        #expect(!afterExpiry.contains(where: { $0.id == expiring.id }))

        // Lazy prune must still enforce maxUnpinnedItems (3) once unpinned count exceeds 3.
        let item4 = ClipItem(kind: .text, text: "delta", originDeviceID: "a", originDeviceName: "Mac A", createdAt: base.addingTimeInterval(4))
        let item5 = ClipItem(kind: .text, text: "epsilon", originDeviceID: "a", originDeviceName: "Mac A", createdAt: base.addingTimeInterval(5))
        _ = try await storeA.upsert(item4)
        _ = try await storeA.upsert(item5)
        let afterPrune = try await storeA.list(limit: 10)
        // Pinned item1 + newest 3 unpinned items (item5, item4, item3); oldest unpinned item2 pruned.
        #expect(afterPrune.map(\.id) == [item1.id, item5.id, item4.id, item3.id])

        // Explicit close() finalizes statements cleanly and subsequent call reopens seamlessly.
        await storeA.close()
        let reopened = try await storeA.list(limit: 10)
        #expect(reopened.map(\.id) == [item1.id, item5.id, item4.id, item3.id])
    }

    @Test("Retries legacy clips-v1.json migration when an existing v2 SQLite store is empty")
    func retriesLegacyJSONMigrationWhenExistingV2DatabaseIsEmpty() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("clips-v2.sqlite")
        let legacyURL = dir.appendingPathComponent("clips-v1.json")

        // 1. Initialize an empty v2 DB before clips-v1.json exists (sets user_version=2, legacy_json_migrated="none").
        let firstStore = SQLiteClipStore(databaseURL: dbURL, legacyJSONURL: legacyURL)
        let initial = try await firstStore.list(limit: 50)
        #expect(initial.isEmpty)
        await firstStore.close()

        // 2. Write legacy clips-v1.json (simulating upgrade after an earlier empty SQLite init).
        let legacyStore = FileClipStore(fileURL: legacyURL)
        let item = ClipItem(kind: .text, text: "migrated-after-retry", originDeviceID: "mac", originDeviceName: "Mac")
        _ = try await legacyStore.upsert(item)

        // 3. Reopen SQLiteClipStore: it must detect the empty clips table and migrate legacy clips-v1.json.
        let secondStore = SQLiteClipStore(databaseURL: dbURL, legacyJSONURL: legacyURL)
        let migrated = try await secondStore.list(limit: 50)
        #expect(migrated.count == 1)
        #expect(migrated.first?.id == item.id)
        #expect(migrated.first?.text == "migrated-after-retry")
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-sqlite-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
