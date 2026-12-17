import CloudKit
import Foundation
import Testing
@testable import ClipNestCore

@Suite("ICloudCleanupPolicy Tests")
struct ICloudCleanupPolicyTests {
    @Test("Off mode never marks any records for deletion")
    func offModeDeletesNothing() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let records = (0..<20).map { idx in
            (id: "r-\(idx)", sentAt: now.addingTimeInterval(-Double(idx) * 86_400))
        }
        let policy = ICloudCleanupPolicy(mode: .off, maxCount: 2, maxDays: 1)
        #expect(policy.isEnabled == false)
        #expect(policy.cutoffDate(relativeTo: now) == nil)
        #expect(policy.recordIDsToDelete(from: records, now: now).isEmpty)
    }

    @Test("By-count mode retains newest N records regardless of input order")
    func byCountRetainsNewestRecords() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let records: [(id: String, sentAt: Date)] = [
            (id: "old-2", sentAt: now.addingTimeInterval(-400)),
            (id: "new-1", sentAt: now.addingTimeInterval(-10)),
            (id: "old-1", sentAt: now.addingTimeInterval(-300)),
            (id: "new-2", sentAt: now.addingTimeInterval(-20)),
            (id: "mid", sentAt: now.addingTimeInterval(-100)),
        ]
        let policy = ICloudCleanupPolicy(mode: .byCount, maxCount: 2)
        let toDelete = Set(policy.recordIDsToDelete(from: records, now: now))
        #expect(toDelete == Set(["mid", "old-1", "old-2"]))

        let largerLimit = ICloudCleanupPolicy(mode: .byCount, maxCount: 5)
        #expect(largerLimit.recordIDsToDelete(from: records, now: now).isEmpty)
    }

    @Test("By-days mode deletes only records strictly older than cutoff")
    func byDaysDeletesStrictlyOlderRecords() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let sevenDays: TimeInterval = 7 * 86_400
        let records: [(id: String, sentAt: Date)] = [
            (id: "fresh", sentAt: now.addingTimeInterval(-60)),
            (id: "exact-boundary", sentAt: now.addingTimeInterval(-sevenDays)),
            (id: "one-second-older", sentAt: now.addingTimeInterval(-sevenDays - 1)),
            (id: "month-old", sentAt: now.addingTimeInterval(-30 * 86_400)),
        ]
        let policy = ICloudCleanupPolicy(mode: .byDays, maxDays: 7)
        let toDelete = Set(policy.recordIDsToDelete(from: records, now: now))
        #expect(toDelete == Set(["one-second-older", "month-old"]))
    }

    @Test("KVS pruning honors both Apple hard limits and user cleanup policy")
    func kvsPruningCombinesHardBudgetAndPolicy() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. By-count policy smaller than hard KVS cap (14)
        let sixEntries = (0..<6).map { idx in
            (key: "k-\(idx)", sentAt: now.addingTimeInterval(-Double(idx) * 60), size: 1024)
        }
        let countPruned = Set(
            CloudKitTransport.keysToPruneFromKVS(
                entries: sixEntries,
                policy: ICloudCleanupPolicy(mode: .byCount, maxCount: 3),
                now: now
            )
        )
        #expect(countPruned == Set(["k-3", "k-4", "k-5"]))

        // 2. By-count policy larger than hard KVS cap (14) still respects KVS 14-item ceiling
        let twentyEntries = (0..<20).map { idx in
            (key: "k-\(idx)", sentAt: now.addingTimeInterval(-Double(idx) * 60), size: 1024)
        }
        let hardCapped = CloudKitTransport.keysToPruneFromKVS(
            entries: twentyEntries,
            policy: ICloudCleanupPolicy(mode: .byCount, maxCount: 100),
            now: now
        )
        #expect(hardCapped.count == 6)
        #expect(Set(hardCapped) == Set((14..<20).map { "k-\($0)" }))

        // 3. By-days policy removes expired KVS entries even when below 14 items
        let mixedAgeEntries: [(key: String, sentAt: Date, size: Int)] = [
            (key: "today", sentAt: now.addingTimeInterval(-3600), size: 1024),
            (key: "two-days", sentAt: now.addingTimeInterval(-2 * 86_400), size: 1024),
            (key: "ten-days", sentAt: now.addingTimeInterval(-10 * 86_400), size: 1024),
        ]
        let daysPruned = Set(
            CloudKitTransport.keysToPruneFromKVS(
                entries: mixedAgeEntries,
                policy: ICloudCleanupPolicy(mode: .byDays, maxDays: 3),
                now: now
            )
        )
        #expect(daysPruned == Set(["ten-days"]))
    }

    @Test("Clamps invalid values and round-trips through UserDefaults with fallback")
    func clampsAndUserDefaultsRoundTrip() throws {
        var policy = ICloudCleanupPolicy(mode: .byCount, maxCount: 0, maxDays: -5)
        #expect(policy.maxCount == 1)
        #expect(policy.maxDays == 1)

        policy.maxCount = -10
        policy.maxDays = 0
        #expect(policy.maxCount == 1)
        #expect(policy.maxDays == 1)

        let primaryName = "com.clipnest.tests.icloud.primary.\(UUID().uuidString)"
        let fallbackName = "com.clipnest.tests.icloud.fallback.\(UUID().uuidString)"
        let primary = try #require(UserDefaults(suiteName: primaryName))
        let fallback = try #require(UserDefaults(suiteName: fallbackName))
        defer {
            primary.removePersistentDomain(forName: primaryName)
            fallback.removePersistentDomain(forName: fallbackName)
        }

        let expected = ICloudCleanupPolicy(mode: .byDays, maxCount: 200, maxDays: 14)
        expected.save(to: [fallback])

        let loadedFromFallback = ICloudCleanupPolicy.load(from: primary, fallback: fallback)
        #expect(loadedFromFallback == expected)
        #expect(loadedFromFallback.summaryText == "保留最近 14 天")

        let override = ICloudCleanupPolicy(mode: .byCount, maxCount: 50, maxDays: 7)
        override.save(to: [primary])
        let loadedFromPrimary = ICloudCleanupPolicy.load(from: primary, fallback: fallback)
        #expect(loadedFromPrimary == override)
        #expect(loadedFromPrimary.summaryText == "保留最新 50 条")
    }

    @Test("Synced payload encodes and decodes with sub-second timestamp fidelity")
    func syncedPayloadRoundTrip() throws {
        let timestamp = Date(timeIntervalSince1970: 1_750_000_123.456)
        let policy = ICloudCleanupPolicy(mode: .byDays, maxCount: 200, maxDays: 14)
        let data = try #require(ICloudCleanupPolicy.encodeSyncedPayload(policy, updatedAt: timestamp))
        let decoded = try #require(ICloudCleanupPolicy.decodeSyncedPayload(from: data))
        #expect(decoded.version == 1)
        #expect(decoded.policy == policy)
        #expect(abs(decoded.updatedAt.timeIntervalSince1970 - timestamp.timeIntervalSince1970) < 0.0001)
    }

    @Test("Resolves local vs remote cleanup config sync with Last-Write-Wins")
    func resolvesSyncConflictsWithLastWriteWins() {
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)
        let t2 = Date(timeIntervalSince1970: 1_750_000_100)
        let countPolicy = ICloudCleanupPolicy(mode: .byCount, maxCount: 50, maxDays: 30)
        let daysPolicy = ICloudCleanupPolicy(mode: .byDays, maxCount: 100, maxDays: 7)
        let offPolicy = ICloudCleanupPolicy(mode: .off, maxCount: 50, maxDays: 7)

        // Fresh device + empty cloud -> unchanged
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: .disabled,
                localUpdatedAt: nil,
                remotePayload: nil
            ) == .unchanged
        )

        // Fresh device + cloud has config -> apply remote
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: .disabled,
                localUpdatedAt: nil,
                remotePayload: .init(policy: daysPolicy, updatedAt: t1)
            ) == .applyRemote(policy: daysPolicy, updatedAt: t1)
        )

        // Local edited + empty cloud -> push local
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: countPolicy,
                localUpdatedAt: t1,
                remotePayload: nil
            ) == .pushLocal(policy: countPolicy, updatedAt: t1)
        )

        // Remote newer (including turning cleanup OFF on another device) -> apply remote
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: countPolicy,
                localUpdatedAt: t1,
                remotePayload: .init(policy: offPolicy, updatedAt: t2)
            ) == .applyRemote(policy: offPolicy, updatedAt: t2)
        )

        // Local newer -> push local
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: daysPolicy,
                localUpdatedAt: t2,
                remotePayload: .init(policy: countPolicy, updatedAt: t1)
            ) == .pushLocal(policy: daysPolicy, updatedAt: t2)
        )

        // Equal timestamps -> unchanged
        #expect(
            ICloudCleanupPolicy.resolveSync(
                localPolicy: daysPolicy,
                localUpdatedAt: t2,
                remotePayload: .init(policy: daysPolicy, updatedAt: t2)
            ) == .unchanged
        )
    }

    @Test("Preserves cleanup updatedAt timestamp when saving unrelated preferences")
    func preservesUpdatedAtTimestamp() throws {
        let suiteName = "com.clipnest.tests.icloud.ts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(ICloudCleanupPolicy.loadUpdatedAt(from: defaults, fallback: nil) == nil)

        let t1 = Date(timeIntervalSince1970: 1_750_000_500.25)
        let policy = ICloudCleanupPolicy(mode: .byCount, maxCount: 200, maxDays: 30)
        policy.save(to: [defaults], updatedAt: t1)
        let stored1 = try #require(ICloudCleanupPolicy.loadUpdatedAt(from: defaults, fallback: nil))
        #expect(abs(stored1.timeIntervalSince1970 - t1.timeIntervalSince1970) < 0.0001)

        // Saving without updatedAt preserves existing timestamp
        policy.save(to: [defaults])
        let stored2 = try #require(ICloudCleanupPolicy.loadUpdatedAt(from: defaults, fallback: nil))
        #expect(abs(stored2.timeIntervalSince1970 - t1.timeIntervalSince1970) < 0.0001)
    }

    @Test("Relay URL sync encodes with sub-second fidelity and rejects invalid endpoints")
    func relayURLSyncValidationAndRoundTrip() throws {
        let timestamp = Date(timeIntervalSince1970: 1_750_000_987.654)
        let validURL = "  wss://relay.example.workers.dev  "
        let data = try #require(ICloudRelayURLSync.encodeSyncedPayload(validURL, updatedAt: timestamp))
        let decoded = try #require(ICloudRelayURLSync.decodeSyncedPayload(from: data))
        #expect(decoded.version == 1)
        #expect(decoded.relayURL == "wss://relay.example.workers.dev")
        #expect(abs(decoded.updatedAt.timeIntervalSince1970 - timestamp.timeIntervalSince1970) < 0.0001)

        // Unsafe or malformed URLs are rejected
        #expect(ICloudRelayURLSync.encodeSyncedPayload("ws://example.com", updatedAt: timestamp) == nil)
        #expect(ICloudRelayURLSync.encodeSyncedPayload("ftp://example.com", updatedAt: timestamp) == nil)
        #expect(ICloudRelayURLSync.encodeSyncedPayload("   ", updatedAt: timestamp) == nil)
    }

    @Test("Resolves local vs remote Relay URL sync with Last-Write-Wins")
    func resolvesRelayURLSyncConflicts() {
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)
        let t2 = Date(timeIntervalSince1970: 1_750_000_200)
        let urlA = "wss://relay-a.example.workers.dev"
        let urlB = "https://relay-b.example.workers.dev"

        // Fresh device + remote valid URL -> apply remote
        #expect(
            ICloudRelayURLSync.resolveSync(
                localURL: nil,
                localUpdatedAt: nil,
                remotePayload: .init(relayURL: urlA, updatedAt: t1)
            ) == .applyRemote(relayURL: urlA, updatedAt: t1)
        )

        // Local edited + empty remote -> push local
        #expect(
            ICloudRelayURLSync.resolveSync(
                localURL: urlA,
                localUpdatedAt: t1,
                remotePayload: nil
            ) == .pushLocal(relayURL: urlA, updatedAt: t1)
        )

        // Remote newer -> apply remote
        #expect(
            ICloudRelayURLSync.resolveSync(
                localURL: urlA,
                localUpdatedAt: t1,
                remotePayload: .init(relayURL: urlB, updatedAt: t2)
            ) == .applyRemote(relayURL: urlB, updatedAt: t2)
        )

        // Local newer -> push local
        #expect(
            ICloudRelayURLSync.resolveSync(
                localURL: urlB,
                localUpdatedAt: t2,
                remotePayload: .init(relayURL: urlA, updatedAt: t1)
            ) == .pushLocal(relayURL: urlB, updatedAt: t2)
        )

        // Invalid remote URL is ignored even if newer
        #expect(
            ICloudRelayURLSync.resolveSync(
                localURL: urlA,
                localUpdatedAt: t1,
                remotePayload: .init(relayURL: "http://unsafe.example.com", updatedAt: t2)
            ) == .pushLocal(relayURL: urlA, updatedAt: t1)
        )
    }

    @Test("Invalid local Relay URL save does not overwrite existing sync timestamp")
    func invalidRelayURLPreservesTimestamp() throws {
        let suiteName = "com.clipnest.tests.icloud.relay.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t1 = Date(timeIntervalSince1970: 1_750_001_000.5)
        ICloudRelayURLSync.saveLocal("wss://relay-a.example.workers.dev", to: [defaults], updatedAt: t1)
        #expect(ICloudRelayURLSync.loadLocalURL(from: defaults, fallback: nil) == "wss://relay-a.example.workers.dev")

        // Attempting to save & sync an invalid URL must return false and preserve t1
        let synced = ICloudRelayURLSync.saveAndSyncToICloud(
            "http://not-allowed.example.com",
            targets: [defaults],
            updatedAt: t1.addingTimeInterval(60)
        )
        #expect(synced == false)
        let storedTs = try #require(ICloudRelayURLSync.loadUpdatedAt(from: defaults, fallback: nil))
        #expect(abs(storedTs.timeIntervalSince1970 - t1.timeIntervalSince1970) < 0.0001)
    }

    @Test("CloudKit circuit breaker respects cooldown and allows manual forceRetry")
    func cloudKitCircuitBreakerCooldown() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        #expect(CloudKitTransport.isCircuitOpen(openedAt: nil, now: t0, cooldown: 300, forceRetry: false) == false)
        #expect(CloudKitTransport.isCircuitOpen(openedAt: t0, now: t0.addingTimeInterval(120), cooldown: 300, forceRetry: false) == true)
        #expect(CloudKitTransport.isCircuitOpen(openedAt: t0, now: t0.addingTimeInterval(300), cooldown: 300, forceRetry: false) == false)
        #expect(CloudKitTransport.isCircuitOpen(openedAt: t0, now: t0.addingTimeInterval(10), cooldown: 300, forceRetry: true) == false)
    }

    @Test("CloudKit cold-start bootstrap selects only the newest N record IDs")
    func cloudKitSelectLatestRecordIDs() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let zoneID = CKRecordZone.ID(zoneName: "ClipNestSyncZone", ownerName: CKCurrentUserDefaultName)
        let records: [(id: CKRecord.ID, sentAt: Date)] = [
            (CKRecord.ID(recordName: "r-old", zoneID: zoneID), now.addingTimeInterval(-300)),
            (CKRecord.ID(recordName: "r-newest", zoneID: zoneID), now.addingTimeInterval(-1)),
            (CKRecord.ID(recordName: "r-mid", zoneID: zoneID), now.addingTimeInterval(-60)),
            (CKRecord.ID(recordName: "r-second", zoneID: zoneID), now.addingTimeInterval(-10)),
        ]

        let selected = CloudKitTransport.selectLatestRecordIDs(from: records, limit: 2)
        #expect(selected.map(\.recordName) == ["r-newest", "r-second"])
        #expect(CloudKitTransport.selectLatestRecordIDs(from: records, limit: 0).isEmpty)
    }

    @Test("Clearing stored CloudKit change token removes persisted token data")
    func clearStoredCloudKitChangeToken() throws {
        let suiteName = "com.clipnest.tests.icloud.token.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let containerID = "iCloud.app.fawen.clipnest.test"
        let key = "clipnest.cloudkit.zone_token.v1.\(containerID).ClipNestSyncZone"
        defaults.set(Data([0x01, 0x02, 0x03]), forKey: key)
        #expect(defaults.data(forKey: key) != nil)

        CloudKitTransport.clearStoredChangeToken(containerIdentifier: containerID, defaults: defaults)
        #expect(defaults.data(forKey: key) == nil)
    }
}
