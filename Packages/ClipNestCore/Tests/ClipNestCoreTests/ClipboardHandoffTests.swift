import Foundation
import Testing
@testable import ClipNestCore

private struct SlowLAN: SyncTransport {
    let channel: SyncChannelKind = .lan
    func isAvailable() async -> Bool { true }
    func start() async throws {}
    func stop() async {}
    func send(_ envelope: SyncEnvelope) async throws { try await Task.sleep(for: .seconds(3)) }
    func incomingStream() async -> AsyncStream<SyncEnvelope> { AsyncStream { $0.finish() } }
}

@Suite("Clipboard handoff")
struct ClipboardHandoffTests {
    private let preferences = AppleSyncPreferences(lanEnabled: true, lanPreferPeerToPeer: false,
                                                  relayEnabled: false, relayURL: "", cloudKitEnabled: false,
                                                  autoCapture: true, autoWriteRemoteToPasteboard: true,
                                                  iCloudCleanupPolicy: .disabled)

    private func clip(_ text: String, from device: String, time: Date = Date()) -> ClipItem {
        ClipItem(kind: .text, text: text, originDeviceID: device, originDeviceName: device, createdAt: time,
                 copyTimestamp: HybridLogicalClock.makeTimestamp(date: time, deviceID: device))
    }

    @Test("An automatic trigger establishes a baseline, respects unsent local edits and retries an interrupted copy")
    func automaticDirection() throws {
        let first = clip("existing phone value", from: "phone")
        let second = clip("new phone value", from: "phone")
        let remote = clip("remote", from: "mac")
        var state = HandoffCheckpoint()
        #expect(state.decide(mode: .sendChanges, local: first, remote: nil) == .initialize)
        #expect(state.decide(mode: .sendChanges, local: first, remote: nil) == .unchanged)
        #expect(state.decide(mode: .pullUpdates, local: second, remote: remote) == .preserveLocal)
        #expect(state.decide(mode: .smart, local: second, remote: remote) == .ask)
        #expect(state.decide(mode: .pullUpdates, local: first, remote: remote) == .pull)
        state.offered = .init(digest: remote.handoffDigest, order: remote.copyOrder)
        #expect(state.decide(mode: .smart, local: first, remote: remote) == .pull)
        #expect(state.decide(mode: .smart, local: second, remote: remote) == .send)
        let newer = clip("newer remote", from: "mac", time: Date().addingTimeInterval(1))
        #expect(state.decide(mode: .smart, local: second, remote: newer) == .ask)
        #expect(state.decide(mode: .sendChanges, local: remote, remote: nil) == .unchanged)
        #expect(state.decide(mode: .pullUpdates, local: remote, remote: remote) == .unchanged)
        #expect(state.decide(mode: .smart, local: second, remote: remote) == .send)
        #expect(state.decide(mode: .send, local: nil, remote: nil) == .empty)
        var manualHistory = HandoffCheckpoint()
        manualHistory.record(first)
        #expect(manualHistory.decide(mode: .sendChanges, local: second, remote: nil) == .initialize)
        #expect(manualHistory.decide(mode: .sendChanges, local: second, remote: nil) == .unchanged)
        #expect(manualHistory.decide(mode: .sendChanges, local: first, remote: nil) == .send)
        #expect(throws: HandoffError.unsupportedInput) {
            try HandoffInput.text(" clipnest-key:dummy").makeItem(deviceID: "phone", deviceName: "Phone")
        }
    }

    @Test("Metadata edits, local gestures and late media cannot replace the current clipboard")
    func writePolicy() {
        let now = Date()
        var item = clip("test", from: "mac", time: now.addingTimeInterval(-180))
        item.isPinned = true
        item.updatedAt = now
        #expect(!item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: nil, lastApplied: nil))
        #expect(item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: nil, lastApplied: nil, manual: true))
        item.copyTimestamp = HybridLogicalClock.makeTimestamp(date: now, deviceID: "mac")
        #expect(item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: nil, lastApplied: nil))
        #expect(!item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: now.addingTimeInterval(1), lastApplied: nil))
        #expect(!item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: nil, lastApplied: item.copyOrder))
        #expect(!item.canApplyRemoteCopy(deviceID: "mac", lastLocalCopy: nil, lastApplied: nil))
        item.deletedAt = now
        #expect(!item.canApplyRemoteCopy(deviceID: "phone", lastLocalCopy: nil, lastApplied: nil, manual: true))
    }

    @Test("Shared SQLite orders same-millisecond copies across connections and bounds abandoned actions")
    func sharedStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clips.sqlite")
        let a = SQLiteClipStore(databaseURL: url)
        let b = SQLiteClipStore(databaseURL: url)
        let now = Date()
        let stamps = try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<64 {
                let db = i.isMultiple(of: 2) ? a : b
                group.addTask { try await db.reserveCopyTimestamp(deviceID: "phone", now: now) }
            }
            var values = Set<String>()
            for try await stamp in group { values.insert(stamp) }
            return values
        }
        #expect(stamps.count == 64)
        await a.close()
        let later = try await a.reserveCopyTimestamp(deviceID: "phone", now: now)
        #expect(later > (stamps.max() ?? ""))
        let owner = UUID(), other = UUID()
        var state = try await a.beginHandoff(roomID: "A", owner: owner, now: now)
        try await #require(throws: HandoffError.busy) {
            try await b.beginHandoff(roomID: "A", owner: other, now: now)
        }
        state.record(clip("new", from: "phone"))
        try await a.finishHandoff(roomID: "A", owner: owner, checkpoint: state)
        #expect(try await b.beginHandoff(roomID: "A", owner: other, now: now) == state)
        #expect(try await a.beginHandoff(roomID: "B", owner: owner, now: now) == HandoffCheckpoint())
        #expect(try await a.beginHandoff(roomID: "A", owner: owner, now: now.addingTimeInterval(46)) == state)
        try await #require(throws: HandoffError.stale) {
            try await b.finishHandoff(roomID: "A", owner: other, checkpoint: nil)
        }
    }

    @Test("A stalled socket or cloud request is bounded by the action's response deadline")
    func responseDeadline() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let phone = SyncCoordinator(deviceID: "phone", deviceName: "iPhone", store: InMemoryClipStore(),
                                    crypto: crypto, lanTransport: SlowLAN(), automaticHistorySync: false)
        let start = ContinuousClock.now
        let result = await phone.requestLatestFromLAN(discoveryWait: .zero, responseTimeout: .milliseconds(75))
        #expect(result == .unavailable)
        let cloud = await CloudKitTransport.boundedHandoffRequest(.milliseconds(65), fallback: false) {
            try? await Task.sleep(for: .seconds(2))
            return true
        }
        #expect(!cloud)
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test("Overlapping app triggers wait for the committed baseline and drop stale input")
    func overlappingTriggers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("clips.sqlite")
        let db = SQLiteClipStore(databaseURL: url)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let room = try crypto.deriveRoomID()
        let owner = UUID()
        var checkpoint = try await db.beginHandoff(roomID: room, owner: owner)
        checkpoint.record(clip("first", from: "phone"))
        checkpoint.hasAutomaticBaseline = true
        let session = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: preferences,
                                           store: SQLiteClipStore(databaseURL: url), crypto: crypto)
        async let result = session.perform(.pullUpdates, input: .text("unsent"))
        try await Task.sleep(for: .milliseconds(110))
        try await db.finishHandoff(roomID: room, owner: owner, checkpoint: checkpoint)
        guard case .preservedLocal = try await result else {
            Issue.record("the second trigger ignored the unsent local copy")
            return
        }
        try await #require(throws: HandoffError.stale) {
            try await session.perform(.send, input: .text("replaced"), inputIsCurrent: { false })
        }
        #expect(try await db.pendingHandoffs(roomID: room).isEmpty)
        #expect(try await db.beginHandoff(roomID: room, owner: owner) == checkpoint)
        try await db.finishHandoff(roomID: room, owner: owner, checkpoint: nil)
    }

    @Test("A deliberate pull follows the live Mac pasteboard even with a newer history-only item")
    func olderLiveClipboard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials().lan
        let macStore = SQLiteClipStore(databaseURL: root.appendingPathComponent("mac.sqlite"))
        let phoneStore = SQLiteClipStore(databaseURL: root.appendingPathComponent("phone.sqlite"))
        let live = clip("still on Mac", from: "mac", time: Date().addingTimeInterval(-360))
        let history = clip("history only", from: "phone", time: Date().addingTimeInterval(-10))
        _ = try await macStore.upsertBatch([live, history])
        _ = try await phoneStore.upsert(history)
        let server = LANTransport(deviceID: "mac", credentials: credentials, enableBonjour: false)
        let mac = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: macStore, crypto: crypto, lanTransport: server)
        await mac.setOnLatestRequest { live.copyTimestamp }
        await mac.start()
        defer { Task { await mac.stop() } }
        let port = try #require(await server.listeningPort)
        let client = LANTransport(deviceID: "phone", credentials: credentials, enableBonjour: false, handoffClient: true)
        let session = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: preferences,
                                           store: phoneStore, crypto: crypto, lanTransport: client)
        try await client.connect(host: "127.0.0.1", port: port)
        guard case .received(let answer, _) = try await session.perform(.pull) else {
            Issue.record("explicit pull failed")
            return
        }
        #expect(answer.representsSameCopy(as: live))
        #expect(try await phoneStore.newestItems(limit: 1).first?.id == history.id)
        let updated = clip("new local", from: "phone")
        _ = try await macStore.upsert(updated)
        #expect(await !mac.isCurrentCopy(live, previousOrder: history.copyOrder))
    }

    @Test("Pairing only shares a relay when enabled and a scanned device joins the same room")
    func pairingWithMac() throws {
        let mac = E2EECrypto(keyProvider: InMemoryKeyProvider())
        var settings = preferences
        settings.relayURL = "wss://relay.example.test"
        let local = try #require(settings.pairingURI(crypto: mac, deviceName: "Test Mac"))
        let payload = try QRPairingCodec.decode(local)
        #expect(payload.relayURL == nil)
        let phone = E2EECrypto(keyProvider: InMemoryKeyProvider())
        _ = try phone.importPairingURI(local)
        #expect(try phone.deriveRoomID() == mac.deriveRoomID())
        #expect(QRPairingCodec.generateQRCodeImage(from: local) != nil)
        settings.relayEnabled = true
        let configured = try #require(settings.pairingURI(crypto: mac, deviceName: "Test Mac"))
        #expect(try QRPairingCodec.decode(configured).relayURL == settings.normalizedRelayURL?.absoluteString)
    }

    @Test("A late receipt cannot clear a newer offline send or leak into a different room")
    func scopedRetries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clips.sqlite")
        let db = SQLiteClipStore(databaseURL: url)
        let first = clip("value", from: "phone")
        let second = clip("value", from: "phone", time: Date().addingTimeInterval(1))
        let saved = try await db.saveForHandoff(first, roomID: "A", owner: nil).item
        let newer = try await db.saveForHandoff(second, roomID: "A", owner: nil).item
        #expect(saved.id == newer.id)
        await db.close()
        try await db.removePendingHandoff(id: saved.id, order: saved.copyOrder, roomID: "A")
        let retry = try #require(try await db.pendingHandoffs(roomID: "A").first)
        #expect(retry.matches(newer))
        #expect(!retry.matches(saved))
        #expect(try await db.pendingHandoffs(roomID: "B").isEmpty)
        #expect(try await db.pendingHandoffs(roomID: "A", now: Date().addingTimeInterval(90_000)).isEmpty)
    }

    @Test("A cold shortcut can send, pull, retry a missing system paste and avoid sending the result back")
    func coldRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials().lan
        let macLAN = LANTransport(deviceID: "mac", credentials: credentials, enableBonjour: false)
        let macStore = InMemoryClipStore()
        let mac = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: macStore, crypto: crypto, lanTransport: macLAN)
        await mac.setOnRemoteItemReceived { [weak mac] item, _ in await mac?.didApplyCopy(item) }
        await mac.start()
        defer { Task { await mac.stop() } }
        let port = try #require(await macLAN.listeningPort)
        func perform(_ mode: HandoffMode, input: String) async throws -> HandoffResult {
            let lan = LANTransport(deviceID: "phone", credentials: credentials, enableBonjour: false, handoffClient: true)
            let action = try ClipboardHandoff(deviceID: "phone", deviceName: "iPhone", preferences: preferences,
                                              store: SQLiteClipStore(databaseURL: root.appendingPathComponent("history.sqlite")),
                                              mediaStore: MediaFileStore(baseDirectory: root.appendingPathComponent("media")),
                                              crypto: crypto, lanTransport: lan)
            try await lan.connect(host: "127.0.0.1", port: port)
            return try await action.perform(mode, input: .text(input))
        }
        guard case .sent(let report) = try await perform(.smart, input: "sent") else {
            Issue.record("missing first send")
            return
        }
        #expect(report.receipt == .copied)
        #expect(try await macStore.newestItems(limit: 1).first?.text == "sent")
        let remote = try await mac.captureLocalText("response").item
        for _ in 0..<2 {
            guard case .received(let received, _) = try await perform(.smart, input: "sent") else {
                Issue.record("missing latest response")
                return
            }
            #expect(received.id == remote.id)
        }
        guard case .unchanged = try await perform(.sendChanges, input: "response") else {
            Issue.record("shortcut echoed its own paste")
            return
        }
        guard case .sent(let second) = try await perform(.sendChanges, input: "sent") else {
            Issue.record("previously sent text never returned to the top")
            return
        }
        #expect(second.receipt == .copied)
        #expect(second.item.id == report.item.id)
        #expect(second.item.copyOrder > report.item.copyOrder)
        #expect(try await macStore.newestItems(limit: 1).first?.text == "sent")
        let recopy = try #require(try await mac.recopyStoredItem(id: second.item.id))
        #expect(recopy.item.originDeviceID == "phone")
        for _ in 0..<2 {
            guard case .received(let item, _) = try await perform(.pull, input: "ignored") else {
                Issue.record("the phone must be able to retrieve its own item after a new copy on Mac")
                return
            }
            #expect(item.representsSameCopy(as: recopy.item))
        }
    }
}
