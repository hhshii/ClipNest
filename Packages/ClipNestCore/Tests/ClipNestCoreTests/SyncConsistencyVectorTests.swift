import Foundation
import Testing
@testable import ClipNestCore

private struct SyncConsistencyVectors: Decodable {
    struct HashVector: Decodable {
        let name: String
        let kind: String
        let text: String?
        let payloadBase64: String?
        let expectedContentHash: String
    }

    struct MediaHashMatchVector: Decodable {
        let name: String
        let kind: String
        let text: String?
        let contentHash: String
        let payloadBase64: String
        let expectedMatch: Bool
    }

    struct SecretExclusionVectors: Decodable {
        let excluded: [String]
        let allowed: [String]
    }

    struct HLCOrderVector: Decodable {
        let name: String
        let lhs: String
        let rhs: String
        let expectedSign: Int
    }

    struct EventSpec: Decodable {
        let id: String
        let kind: String
        let text: String?
        let contentHash: String
        let originDeviceID: String
        let originDeviceName: String
        let isPinned: Bool
        let tags: [String]
        let remoteBlobID: String?
        let createdOffsetSec: Double
        let updatedOffsetSec: Double
        let deletedOffsetSec: Double?
        let hlcTimestamp: String?
    }

    struct ExpectedItemSpec: Decodable {
        let id: String
        let originDeviceID: String
        let originDeviceName: String
        let isPinned: Bool
        let tags: [String]
        let remoteBlobID: String?
        let createdOffsetSec: Double
    }

    struct ConvergenceScenario: Decodable {
        let name: String
        let description: String
        let events: [String: EventSpec]
        let permutations: [[String]]
        let expectedActive: [ExpectedItemSpec]
        let expectedDeletedIDs: [String]?
    }

    let version: Int
    let hashVectors: [HashVector]
    let mediaHashMatchVectors: [MediaHashMatchVector]
    let secretExclusionVectors: SecretExclusionVectors
    let hlcOrderVectors: [HLCOrderVector]
    let convergenceScenarios: [ConvergenceScenario]
}

@Suite("Cross-Platform Sync Consistency Vectors")
struct SyncConsistencyVectorTests {
    private static func loadVectors() throws -> SyncConsistencyVectors {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repoRoot.appendingPathComponent("docs/sync-consistency-vectors.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SyncConsistencyVectors.self, from: data)
    }

    @Test("contentHash, OCR media hash fallback, secret exclusions, and HLC order match shared vectors")
    func hashMediaSecretAndHLCVectors() throws {
        let vectors = try Self.loadVectors()
        #expect(vectors.version == 1)

        for hv in vectors.hashVectors {
            let kind = try #require(ClipContentKind(rawValue: hv.kind))
            let payload = hv.payloadBase64.flatMap { Data(base64Encoded: $0) }
            let actual = ClipItem.computeHash(kind: kind, text: hv.text, payloadData: payload)
            #expect(actual == hv.expectedContentHash, "hashVector \(hv.name)")
        }

        for mv in vectors.mediaHashMatchVectors {
            let kind = try #require(ClipContentKind(rawValue: mv.kind))
            let payload = try #require(Data(base64Encoded: mv.payloadBase64))
            let item = ClipItem(
                kind: kind,
                text: mv.text,
                contentHash: mv.contentHash,
                originDeviceID: "dev-a",
                originDeviceName: "Mac"
            )
            #expect(item.matchesMediaHash(payload) == mv.expectedMatch, "mediaHashMatch \(mv.name)")
        }

        for text in vectors.secretExclusionVectors.excluded {
            #expect(ClipItem.isExcludedSecretText(text), "expected excluded: \(text)")
        }
        for text in vectors.secretExclusionVectors.allowed {
            #expect(!ClipItem.isExcludedSecretText(text), "expected allowed: \(text)")
        }

        for hv in vectors.hlcOrderVectors {
            let cmp = HybridLogicalClock.compare(hv.lhs, hv.rhs)
            let actualSign = switch cmp {
            case .orderedAscending: -1
            case .orderedDescending: 1
            case .orderedSame: 0
            }
            #expect(actualSign == hv.expectedSign, "hlcOrder \(hv.name)")
        }
    }

    @Test("All convergence scenarios converge identically across InMemory, File, and SQLite stores under every permutation")
    func convergenceScenariosAcrossAllSwiftStores() async throws {
        let vectors = try Self.loadVectors()
        let baseSec = (Date().timeIntervalSince1970 - 600).rounded(.down)
        let baseDate = Date(timeIntervalSince1970: baseSec)

        for scenario in vectors.convergenceScenarios {
            for permutation in scenario.permutations {
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("clipnest-vec-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tempDir) }

                let stores: [(String, any ClipStore)] = [
                    ("InMemory", InMemoryClipStore()),
                    ("File", FileClipStore(fileURL: tempDir.appendingPathComponent("file/clips-v1.json"))),
                    ("SQLite", SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("sqlite/clips-v3.sqlite"))),
                ]

                for (storeName, store) in stores {
                    for eventKey in permutation {
                        let spec = try #require(scenario.events[eventKey])
                        let item = try makeClipItem(from: spec, baseDate: baseDate)
                        _ = try await store.upsert(item)
                    }

                    let actual = try await store.list(limit: nil, query: nil, pinnedOnly: false, originDeviceID: nil)
                    let ctx = "\(scenario.name) [\(permutation.joined(separator: ","))] on \(storeName)"
                    #expect(actual.count == scenario.expectedActive.count, "active count mismatch in \(ctx)")

                    for (got, exp) in zip(actual, scenario.expectedActive) {
                        #expect(got.id.uuidString.lowercased() == exp.id.lowercased(), "id mismatch in \(ctx)")
                        #expect(got.originDeviceID == exp.originDeviceID, "originDeviceID mismatch in \(ctx)")
                        #expect(got.originDeviceName == exp.originDeviceName, "originDeviceName mismatch in \(ctx)")
                        #expect(got.isPinned == exp.isPinned, "isPinned mismatch in \(ctx)")
                        #expect(got.tags == exp.tags, "tags mismatch in \(ctx)")
                        #expect(got.remoteBlobID == exp.remoteBlobID, "remoteBlobID mismatch in \(ctx)")
                        let expectedCreated = baseDate.addingTimeInterval(exp.createdOffsetSec)
                        #expect(abs(got.createdAt.timeIntervalSince(expectedCreated)) < 0.001, "createdAt mismatch in \(ctx)")
                    }

                    if let expectedDeleted = scenario.expectedDeletedIDs {
                        for deletedIDStr in expectedDeleted {
                            let uuid = try #require(UUID(uuidString: deletedIDStr))
                            #expect(try await store.item(id: uuid, includeDeleted: false) == nil, "active item should be nil in \(ctx)")
                            let tomb = try await store.item(id: uuid, includeDeleted: true)
                            #expect(tomb?.isDeleted == true, "tombstone should be persisted in \(ctx)")
                        }
                    }
                }
            }
        }
    }

    @Test("togglePinAndSync synchronizes pin/unpin back to origin device while preserving local media and silent backfill source")
    func togglePinAndSyncEndToEnd() async throws {
        actor CaptureTransport: SyncTransport {
            nonisolated let channel: SyncChannelKind
            private(set) var sent: [SyncEnvelope] = []
            private let pair = AsyncStream.makeStream(of: SyncEnvelope.self)
            init(channel: SyncChannelKind) { self.channel = channel }
            func start() async throws {}
            func stop() async { pair.continuation.finish() }
            func isAvailable() async -> Bool { true }
            func send(_ envelope: SyncEnvelope) async throws { sent.append(envelope) }
            func incomingStream() async -> AsyncStream<SyncEnvelope> { pair.stream }
        }
        actor SourceLog {
            var sources: [(UUID, Bool, SyncReceiveSource)] = []
            func append(_ id: UUID, _ pinned: Bool, _ src: SyncReceiveSource) {
                sources.append((id, pinned, src))
            }
        }

        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-pin-a-\(UUID().uuidString)")
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-pin-b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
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
        let lanA = CaptureTransport(channel: .lan)
        let lanB = CaptureTransport(channel: .lan)
        let logA = SourceLog()

        let coordA = SyncCoordinator(
            deviceID: "mac-a",
            deviceName: "Mac A",
            store: storeA,
            mediaStore: mediaA,
            crypto: cryptoA,
            lanTransport: lanA
        )
        await coordA.setOnRemoteItemReceivedWithSource { item, _, src in
            await logA.append(item.id, item.isPinned, src)
        }
        let coordB = SyncCoordinator(
            deviceID: "iphone-b",
            deviceName: "iPhone B",
            store: storeB,
            mediaStore: mediaB,
            crypto: cryptoB,
            lanTransport: lanB
        )

        // 1. Device A captures an image and sends to Device B
        let imgBytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4, 5, 6])
        let cap = try await coordA.captureLocalImage(imgBytes, fileName: "chart.png", mimeType: "image/png")
        let localFileA = try #require(cap.item.localMediaFileName)
        let origEnv = try #require(await lanA.sent.first)
        _ = await coordB.handleIncoming(envelope: origEnv, via: .lan)

        // 2. Device B pins Device A's image via togglePinAndSync
        let pinnedOnB = try #require(try await coordB.togglePinAndSync(id: cap.item.id))
        #expect(pinnedOnB.isPinned == true)
        let pinEnv = try #require(await lanB.sent.last)
        #expect(pinEnv.isBackfill == true)

        // 3. Device A receives the pin update for its own item -> converges isPinned=true, keeps local media & origin!
        let appliedPinA = try #require(await coordA.handleIncoming(envelope: pinEnv, via: .lan))
        #expect(appliedPinA.isPinned == true)
        #expect(appliedPinA.originDeviceID == "mac-a")
        #expect(appliedPinA.localMediaFileName == localFileA)
        let fetchedA = try #require(try await storeA.item(id: cap.item.id, includeDeleted: false))
        #expect(fetchedA.isPinned == true)
        #expect(fetchedA.localMediaFileName == localFileA)

        // 4. Device B unpins in the same second -> HLC strictly newer -> Device A converges isPinned=false!
        let unpinnedOnB = try #require(try await coordB.togglePinAndSync(id: cap.item.id))
        #expect(unpinnedOnB.isPinned == false)
        let unpinEnv = try #require(await lanB.sent.last)
        let appliedUnpinA = try #require(await coordA.handleIncoming(envelope: unpinEnv, via: .lan))
        #expect(appliedUnpinA.isPinned == false)
        #expect(appliedUnpinA.localMediaFileName == localFileA)

        let eventsA = await logA.sources
        #expect(eventsA.count == 2)
        #expect(eventsA[0].1 == true && eventsA[0].2 == .backfill)
        #expect(eventsA[1].1 == false && eventsA[1].2 == .backfill)
    }

    private func makeClipItem(from spec: SyncConsistencyVectors.EventSpec, baseDate: Date) throws -> ClipItem {
        let uuid = try #require(UUID(uuidString: spec.id))
        let kind = try #require(ClipContentKind(rawValue: spec.kind))
        return ClipItem(
            id: uuid,
            kind: kind,
            text: spec.text,
            remoteBlobID: spec.remoteBlobID,
            contentHash: spec.contentHash,
            originDeviceID: spec.originDeviceID,
            originDeviceName: spec.originDeviceName,
            isPinned: spec.isPinned,
            tags: spec.tags,
            createdAt: baseDate.addingTimeInterval(spec.createdOffsetSec),
            updatedAt: baseDate.addingTimeInterval(spec.updatedOffsetSec),
            deletedAt: spec.deletedOffsetSec.map { baseDate.addingTimeInterval($0) },
            hlcTimestamp: spec.hlcTimestamp
        )
    }
}
