import Foundation
import Testing
@testable import ClipNestCore

struct ClipStoreRegressionTests {
    @Test(.timeLimit(.minutes(1)))
    func concurrentReadersAndWritersKeepAllEntries() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let first = FileClipStore(fileURL: fileURL)
        let second = FileClipStore(fileURL: fileURL)
        let clips = (0..<48).map { makeClip("Concurrent \($0)") }
        #expect(try await first.list().isEmpty)
        #expect(try await second.list().isEmpty)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, clip) in clips.enumerated() {
                let store = index.isMultiple(of: 2) ? first : second
                group.addTask {
                    let outcome = try await store.upsert(clip)
                    #expect(outcome == .inserted(clip))
                }
                group.addTask {
                    let recent = try await store.list(limit: 30)
                    #expect(Set(recent.map(\.id)).count == recent.count)
                }
            }
            try await group.waitForAll()
        }

        #expect(Set(try await first.list().map(\.id)) == Set(clips.map(\.id)))
        #expect(try await first.list() == second.list())
    }

    @Test
    func detectsAtomicReplacementWithIdenticalSizeAndModificationTime() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let reader = FileClipStore(fileURL: fileURL)
        let writer = FileClipStore(fileURL: fileURL)
        let original = makeClip("Original")
        let modificationTime = Date(timeIntervalSince1970: 1_740_000_000)
        _ = try await writer.upsert(original)
        try setModificationTime(modificationTime, of: fileURL)
        let before = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        #expect(try await reader.list(query: "Original").map(\.id) == [original.id])

        var replacement = original
        replacement.text = "Replaced"
        replacement.contentHash = ClipItem.computeHash(kind: replacement.kind, text: replacement.text, payloadData: nil)
        replacement.updatedAt = original.updatedAt.addingTimeInterval(1)
        #expect(try await writer.upsert(replacement) == .updated(replacement))
        try setModificationTime(modificationTime, of: fileURL)
        let after = try FileManager.default.attributesOfItem(atPath: fileURL.path)

        #expect(before[.size] as? NSNumber == after[.size] as? NSNumber)
        #expect(before[.modificationDate] as? Date == after[.modificationDate] as? Date)
        #expect(before[.systemFileNumber] as? NSNumber != after[.systemFileNumber] as? NSNumber)
        #expect(try await reader.list(query: "Original").isEmpty)
        #expect(try await reader.list(limit: 50, query: "replaced").map(\.id) == [original.id])
    }

    @Test
    func detectsCorruptionDeletionAndRecoveryAfterWarmingCache() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let store = FileClipStore(fileURL: fileURL)
        let original = makeClip("Before corruption")
        _ = try await store.upsert(original)
        let modificationTime = Date(timeIntervalSince1970: 1_740_000_000)
        try setModificationTime(modificationTime, of: fileURL)
        #expect(try await store.list(limit: 120).map(\.id) == [original.id])

        let originalBytes = try Data(contentsOf: fileURL)
        let damaged = Data(repeating: 0x3F, count: originalBytes.count)
        try damaged.write(to: fileURL)
        try setModificationTime(modificationTime, of: fileURL)
        await #expect(throws: DecodingError.self) { try await store.list(limit: 30) }
        await #expect(throws: DecodingError.self) { try await store.upsert(makeClip("Must not overwrite corruption")) }
        #expect(try Data(contentsOf: fileURL) == damaged)

        try FileManager.default.removeItem(at: fileURL)
        #expect(try await store.list().isEmpty)
        let replacement = makeClip("After deletion")
        _ = try await FileClipStore(fileURL: fileURL).upsert(replacement)
        #expect(try await store.list().map(\.id) == [replacement.id])
    }

    @Test
    func lockOpenFailurePreventsColdReadsAndWarmWrites() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let store = FileClipStore(fileURL: fileURL)
        let existing = makeClip("Existing")
        _ = try await store.upsert(existing)
        let originalBytes = try Data(contentsOf: fileURL)
        let lockURL = fileURL.appendingPathExtension("lock")
        try FileManager.default.removeItem(at: lockURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: false)

        #expect(try await store.list().map(\.id) == [existing.id])
        await #expect(throws: POSIXError.self) { try await FileClipStore(fileURL: fileURL).list() }
        await #expect(throws: POSIXError.self) { try await store.upsert(makeClip("Lock failure")) }
        #expect(try Data(contentsOf: fileURL) == originalBytes)
    }

    @Test
    func failedAtomicWriteDoesNotPublishPendingChanges() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let store = FileClipStore(fileURL: fileURL)
        let existing = makeClip("Existing")
        _ = try await store.upsert(existing)
        let committed = try await store.list()
        let originalBytes = try Data(contentsOf: fileURL)

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let rejected = makeClip("Pending")
        await #expect(throws: (any Error).self) { try await store.upsert(rejected) }
        #expect(try Data(contentsOf: fileURL) == originalBytes)
        #expect(try await store.list() == committed)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(try await store.upsert(rejected) == .inserted(rejected))
    }

    @Test
    func legacyHiddenEntriesDoNotAffectListingDeduplicationOrPruning() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var expired = makeClip("Re-copied", createdAt: now, expiresAt: now.addingTimeInterval(-1))
        expired.isPinned = true
        var secret = makeClip(" \nCLIPNEST-KEY:example\t", createdAt: now.addingTimeInterval(1))
        secret.isPinned = true
        var older = makeClip("Old note", createdAt: now.addingTimeInterval(-20))
        older.tags = ["Reference"]
        older.originDeviceName = "Test Laptop"
        var pinned = makeClip("Pinned note", createdAt: now.addingTimeInterval(-30))
        pinned.isPinned = true
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([expired, secret, older, pinned]).write(to: fileURL, options: .atomic)

        let store = FileClipStore(fileURL: fileURL, maxUnpinnedItems: 1)
        #expect(try await store.list(limit: 1).map(\.id) == [pinned.id])
        #expect(try await store.list(query: "REFERENCE").map(\.id) == [older.id])
        #expect(try await store.list(query: "test LAPTOP").map(\.id) == [older.id])
        #expect(try await store.list(query: " note").map(\.id) == [pinned.id, older.id])
        #expect(try await store.list(pinnedOnly: true).map(\.id) == [pinned.id])
        #expect(try await store.upsert(secret) == .ignoredDuplicate(secret))
        #expect(try await store.togglePin(id: expired.id) == nil)

        let fresh = ClipItem(
            id: expired.id, kind: expired.kind, text: expired.text,
            originDeviceID: expired.originDeviceID, originDeviceName: expired.originDeviceName,
            createdAt: now.addingTimeInterval(0.75)
        )
        #expect(try await store.upsert(fresh) == .inserted(fresh))
        #expect(try await store.list(limit: 0).map(\.id) == [pinned.id, fresh.id])
        #expect(try await store.list() == FileClipStore(fileURL: fileURL).list())
        let persisted = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!persisted.lowercased().contains("clipnest-key:"))
    }

    @Test
    func itemExpiresInWarmCacheWithoutChangingFile() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let store = FileClipStore(fileURL: fileURL)
        let expiry = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 2)
        let stable = makeClip("Stable", createdAt: expiry.addingTimeInterval(-30))
        let expiring = makeClip("Expiring", expiresAt: expiry)
        _ = try await store.upsert(stable)
        _ = try await store.upsert(expiring)
        #expect(try await store.list(limit: 1).map(\.id) == [expiring.id])
        #expect(try await store.list(limit: 1).map(\.id) == [expiring.id])
        #expect(try await store.list(limit: 1, query: "expiring").map(\.id) == [expiring.id])
        let bytes = try Data(contentsOf: fileURL)

        try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.02))

        #expect(try await store.list(limit: 1).map(\.id) == [stable.id])
        #expect(try await store.list(query: "expiring").isEmpty)
        #expect(try await store.attachLocalMedia(matching: expiring, localMediaFileName: "expired", mediaByteSize: 4) == nil)
        #expect(try Data(contentsOf: fileURL) == bytes)
    }

    @Test
    func conditionalMediaAttachmentChecksCurrentContentAcrossBothStores() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let stores: [any ClipStore] = [InMemoryClipStore(), FileClipStore(fileURL: fileURL)]
        for store in stores {
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let original = ClipItem(kind: .image, contentHash: "original", originDeviceID: "source", originDeviceName: "Source", createdAt: now)
            #expect(try await store.attachLocalMedia(matching: original, localMediaFileName: "absent", mediaByteSize: 4) == nil)
            _ = try await store.upsert(original)
            var changed = original
            changed.contentHash = "changed"
            changed.updatedAt = now.addingTimeInterval(1)
            _ = try await store.upsert(changed)
            #expect(try await store.attachLocalMedia(matching: original, localMediaFileName: "stale", mediaByteSize: 4) == nil)
            var wrongKind = changed
            wrongKind.kind = .video
            #expect(try await store.attachLocalMedia(matching: wrongKind, localMediaFileName: "wrong-kind", mediaByteSize: 4) == nil)
            let attached = try await store.attachLocalMedia(matching: changed, localMediaFileName: "current", mediaByteSize: 4)
            #expect(attached?.localMediaFileName == "current")
            #expect(attached?.mediaByteSize == 4)
            #expect(try await store.attachLocalMedia(matching: changed, localMediaFileName: "second", mediaByteSize: 8) == nil)
            #expect(try await store.list(limit: nil, query: nil, pinnedOnly: false).first?.localMediaFileName == "current")
        }
    }

    @Test
    func onlyOneFileStoreCanAttachMediaConcurrently() async throws {
        let fileURL = try makeStoreURL()
        defer { removeStore(at: fileURL) }
        let first = FileClipStore(fileURL: fileURL)
        let second = FileClipStore(fileURL: fileURL)
        let clip = ClipItem(kind: .image, contentHash: "same-media", originDeviceID: "source", originDeviceName: "Source")
        _ = try await first.upsert(clip)
        #expect(try await second.list().map(\.id) == [clip.id])

        async let inline = first.attachLocalMedia(matching: clip, localMediaFileName: "inline", mediaByteSize: 4)
        async let download = second.attachLocalMedia(matching: clip, localMediaFileName: "download", mediaByteSize: 8)
        let attached = try await [inline, download].compactMap { $0 }
        #expect(attached.count == 1)
        let winner = try #require(attached.first)
        #expect(try await first.list().first?.localMediaFileName == winner.localMediaFileName)
        #expect(try await second.list().first?.mediaByteSize == winner.mediaByteSize)
    }

    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent("clips-v1.json")
    }

    private func removeStore(at fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    private func setModificationTime(_ date: Date, of fileURL: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
    }

    private func makeClip(_ text: String, createdAt: Date = Date(), expiresAt: Date? = nil) -> ClipItem {
        ClipItem(kind: .text, text: text, originDeviceID: "test", originDeviceName: "Test Device", createdAt: createdAt, expiresAt: expiresAt)
    }
}
