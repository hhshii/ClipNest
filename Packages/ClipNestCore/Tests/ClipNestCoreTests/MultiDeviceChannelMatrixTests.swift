import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

private actor SignalQueue<Value: Sendable> {
    private var values: [Value] = []

    func push(_ value: Value) {
        values.append(value)
    }

    func next(timeout: Duration = .seconds(2)) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while values.isEmpty {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
        return values.removeFirst()
    }

    func snapshot() -> [Value] {
        values
    }
}

/// Shared in-memory bus simulating Relay or CloudKit multi-device delivery in unit tests.
private actor SimulatedChannelBus {
    let channel: SyncChannelKind
    private var subscribers: [String: AsyncStream<SyncEnvelope>.Continuation] = [:]
    private(set) var archivedEnvelopes: [SyncEnvelope] = []

    init(channel: SyncChannelKind) {
        self.channel = channel
    }

    func register(deviceID: String) -> AsyncStream<SyncEnvelope> {
        let (stream, continuation) = AsyncStream<SyncEnvelope>.makeStream()
        subscribers[deviceID] = continuation
        return stream
    }

    func unregister(deviceID: String) {
        subscribers.removeValue(forKey: deviceID)?.finish()
    }

    func broadcast(_ envelope: SyncEnvelope) {
        archivedEnvelopes.append(envelope)
        for (targetID, continuation) in subscribers where targetID != envelope.senderDeviceID {
            continuation.yield(envelope)
        }
    }
}

private actor BusBackedTransport: SyncTransport {
    nonisolated let channel: SyncChannelKind
    private let deviceID: String
    private let bus: SimulatedChannelBus
    private var started = false
    private var stream: AsyncStream<SyncEnvelope>?

    init(channel: SyncChannelKind, deviceID: String, bus: SimulatedChannelBus) {
        self.channel = channel
        self.deviceID = deviceID
        self.bus = bus
    }

    func isAvailable() async -> Bool { started }

    func start() async throws {
        started = true
        if stream == nil {
            stream = await bus.register(deviceID: deviceID)
        }
    }

    func stop() async {
        started = false
        await bus.unregister(deviceID: deviceID)
        stream = nil
    }

    func send(_ envelope: SyncEnvelope) async throws {
        guard started else { throw SyncTransportError.notConnected }
        await bus.broadcast(envelope)
    }

    func incomingStream() async -> AsyncStream<SyncEnvelope> {
        if let stream { return stream }
        let registered = await bus.register(deviceID: deviceID)
        stream = registered
        return registered
    }
}

struct ChannelSwitchCombo: CustomTestStringConvertible, Sendable {
    let lan: Bool
    let relay: Bool
    let cloudKit: Bool

    var testDescription: String {
        "LAN=\(lan ? "ON" : "OFF"), Relay=\(relay ? "ON" : "OFF"), iCloud=\(cloudKit ? "ON" : "OFF")"
    }

    static let allCombinations: [ChannelSwitchCombo] = [
        ChannelSwitchCombo(lan: false, relay: false, cloudKit: false),
        ChannelSwitchCombo(lan: true, relay: false, cloudKit: false),
        ChannelSwitchCombo(lan: false, relay: true, cloudKit: false),
        ChannelSwitchCombo(lan: false, relay: false, cloudKit: true),
        ChannelSwitchCombo(lan: true, relay: true, cloudKit: false),
        ChannelSwitchCombo(lan: true, relay: false, cloudKit: true),
        ChannelSwitchCombo(lan: false, relay: true, cloudKit: true),
        ChannelSwitchCombo(lan: true, relay: true, cloudKit: true),
    ]
}

private func waitUntil(timeout: Duration = .seconds(2), _ predicate: () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: .milliseconds(15))
    }
    return true
}

@Suite("Multi-Device 3-Channel Switch Matrix Tests")
struct MultiDeviceChannelMatrixTests {

    @Test("All 8 combinations of (LAN, Relay, iCloud) report exact runtimeStatus and route strictly to enabled channels", arguments: ChannelSwitchCombo.allCombinations)
    func allEightChannelToggleCombinations(combo: ChannelSwitchCombo) async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let lanBus = SimulatedChannelBus(channel: .lan)
        let relayBus = SimulatedChannelBus(channel: .relay)
        let cloudBus = SimulatedChannelBus(channel: .cloudKit)

        let coordinator = SyncCoordinator(
            deviceID: "iphone-matrix",
            deviceName: "iPhone 18 Pro",
            store: InMemoryClipStore(),
            crypto: crypto,
            lanTransport: combo.lan ? BusBackedTransport(channel: .lan, deviceID: "iphone-matrix", bus: lanBus) : nil,
            relayTransport: combo.relay ? BusBackedTransport(channel: .relay, deviceID: "iphone-matrix", bus: relayBus) : nil,
            cloudKitTransport: combo.cloudKit ? BusBackedTransport(channel: .cloudKit, deviceID: "iphone-matrix", bus: cloudBus) : nil
        )
        await coordinator.start()
        defer { Task { await coordinator.stop() } }

        let status = await coordinator.runtimeStatus()
        #expect(status.lanConnected == combo.lan)
        #expect(status.relayConnected == combo.relay)
        #expect(status.cloudKitAvailable == combo.cloudKit)

        let report = try await coordinator.captureLocalText("Matrix payload \(combo.testDescription)")
        #expect(report.realtimeChannelsUsed.contains(.lan) == combo.lan)
        #expect(report.realtimeChannelsUsed.contains(.relay) == combo.relay)
        #expect(report.archivedToCloudKit == combo.cloudKit)

        #expect(await lanBus.archivedEnvelopes.count == (combo.lan ? 1 : 0))
        #expect(await relayBus.archivedEnvelopes.count == (combo.relay ? 1 : 0))
        #expect(await cloudBus.archivedEnvelopes.count == (combo.cloudKit ? 1 : 0))
    }

    @Test("LAN-only iPad pushes while iPhone is disconnected; iPhone reconnects and pulls text + image over LAN")
    func lanOnlyIPadPushThenIPhonePullTextAndImage() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let iPadCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let iPhoneCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let mediaRoot = FileManager.default.temporaryDirectory.appendingPathComponent("clipnest-lan-pull-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: mediaRoot) }

        let iPadLAN = try LANTransport(deviceID: "ipad-lan-only", credentials: iPadCrypto.transportCredentials().lan, enableBonjour: false)
        let iPhoneLAN = try LANTransport(deviceID: "iphone-lan-only", credentials: iPhoneCrypto.transportCredentials().lan, enableBonjour: false)

        let iPadCoordinator = SyncCoordinator(
            deviceID: "ipad-lan-only",
            deviceName: "Fawen iPad Pro",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaRoot.appendingPathComponent("ipad", isDirectory: true)),
            crypto: iPadCrypto,
            lanTransport: iPadLAN,
            relayTransport: nil,
            cloudKitTransport: nil
        )

        let iPhoneReceived = SignalQueue<(ClipItem, SyncChannelKind)>()
        let iPhoneCoordinator = SyncCoordinator(
            deviceID: "iphone-lan-only",
            deviceName: "Fawen iPhone",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaRoot.appendingPathComponent("iphone", isDirectory: true)),
            crypto: iPhoneCrypto,
            lanTransport: iPhoneLAN,
            relayTransport: nil,
            cloudKitTransport: nil,
            onRemoteItemReceived: { item, channel in
                await iPhoneReceived.push((item, channel))
            }
        )

        await iPadCoordinator.start()
        defer {
            Task {
                await iPadCoordinator.stop()
                await iPhoneCoordinator.stop()
            }
        }

        // Step 1: iPad is LAN-only and pushes BOTH a text clip and an image clip BEFORE iPhone is connected.
        let textReport = try await iPadCoordinator.captureLocalText("iPad LAN-only text before iPhone wakes")
        let sampleImageBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])
        let imageReport = try await iPadCoordinator.captureLocalImage(
            sampleImageBytes,
            thumbnailData: sampleImageBytes,
            fileName: "ipad-shot.jpg",
            mimeType: "image/jpeg"
        )
        #expect(textReport.realtimeChannelsUsed.isEmpty) // iPhone wasn't connected yet
        #expect(imageReport.realtimeChannelsUsed.isEmpty)

        // Step 2: iPhone starts in LAN-only mode, connects to iPad, and triggers LAN pull.
        await iPhoneCoordinator.start()
        let iPadPort = try #require(await iPadLAN.listeningPort)
        try await iPhoneLAN.connect(host: "127.0.0.1", port: iPadPort)

        _ = await iPhoneCoordinator.pullFromLANPeers()

        let syncedBoth = try await waitUntil(timeout: .seconds(3)) {
            let items = (try? await iPhoneCoordinator.recentItems()) ?? []
            return items.contains(where: { $0.id == textReport.item.id })
                && items.contains(where: { $0.id == imageReport.item.id && $0.localMediaFileName != nil })
        }
        #expect(syncedBoth)

        let iphoneItems = try await iPhoneCoordinator.recentItems()
        #expect(iphoneItems.first(where: { $0.id == textReport.item.id })?.text == "iPad LAN-only text before iPhone wakes")
        let pulledImageItem = try #require(iphoneItems.first(where: { $0.id == imageReport.item.id }))
        let localURL = await iPhoneCoordinator.ensureLocalMediaURL(for: pulledImageItem)
        #expect(localURL != nil)
        if let localURL {
            #expect((try? Data(contentsOf: localURL)) == sampleImageBytes)
        }
    }

    @Test("Re-copying / promoting an existing item on iPad notifies and updates both iPhone and Mac over LAN")
    func recopyPromotionUpdatesRemoteDevices() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let iPadCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let iPhoneCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let macCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))

        let iPadLAN = try LANTransport(deviceID: "ipad-promo", credentials: iPadCrypto.transportCredentials().lan, enableBonjour: false)
        let iPhoneLAN = try LANTransport(deviceID: "iphone-promo", credentials: iPhoneCrypto.transportCredentials().lan, enableBonjour: false)
        let macLAN = try LANTransport(deviceID: "mac-promo", credentials: macCrypto.transportCredentials().lan, enableBonjour: false)

        let iPhoneEvents = SignalQueue<ClipItem>()
        let macEvents = SignalQueue<ClipItem>()

        let iPadCoordinator = SyncCoordinator(
            deviceID: "ipad-promo",
            deviceName: "Fawen iPad Pro",
            store: InMemoryClipStore(),
            crypto: iPadCrypto,
            lanTransport: iPadLAN
        )
        let iPhoneCoordinator = SyncCoordinator(
            deviceID: "iphone-promo",
            deviceName: "Fawen iPhone",
            store: InMemoryClipStore(),
            crypto: iPhoneCrypto,
            lanTransport: iPhoneLAN,
            onRemoteItemReceived: { item, _ in await iPhoneEvents.push(item) }
        )
        let macCoordinator = SyncCoordinator(
            deviceID: "mac-promo",
            deviceName: "MacBook Pro",
            store: InMemoryClipStore(),
            crypto: macCrypto,
            lanTransport: macLAN,
            onRemoteItemReceived: { item, _ in await macEvents.push(item) }
        )

        await iPadCoordinator.start()
        await iPhoneCoordinator.start()
        await macCoordinator.start()
        defer {
            Task {
                await iPadCoordinator.stop()
                await iPhoneCoordinator.stop()
                await macCoordinator.stop()
            }
        }

        let iPhonePort = try #require(await iPhoneLAN.listeningPort)
        let macPort = try #require(await macLAN.listeningPort)
        try await iPadLAN.connect(host: "127.0.0.1", port: iPhonePort)
        try await iPadLAN.connect(host: "127.0.0.1", port: macPort)

        let first = try await iPadCoordinator.captureLocalText("Older clip")
        _ = try await iPhoneEvents.next()
        _ = try await macEvents.next()

        let second = try await iPadCoordinator.captureLocalText("Newer clip")
        _ = try await iPhoneEvents.next()
        _ = try await macEvents.next()

        // Re-copy & promote `first` on iPad
        var promoted = first.item
        promoted.createdAt = second.item.createdAt.addingTimeInterval(5)
        promoted.updatedAt = second.item.updatedAt.addingTimeInterval(5)
        _ = try await iPadCoordinator.captureLocalItem(promoted)

        let iPhoneUpdated = try await iPhoneEvents.next(timeout: .seconds(2))
        let macUpdated = try await macEvents.next(timeout: .seconds(2))
        #expect(iPhoneUpdated.id == first.item.id)
        #expect(macUpdated.id == first.item.id)

        let iPhoneList = try await iPhoneCoordinator.recentItems()
        let macList = try await macCoordinator.recentItems()
        #expect(iPhoneList.first?.id == first.item.id)
        #expect(macList.first?.id == first.item.id)
    }

    @Test("3-device mixed switch combinations (iPhone, iPad, Mac) route properly and isolate disabled channels")
    func threeDeviceMixedSwitchCombinations() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let lanBus = SimulatedChannelBus(channel: .lan)
        let relayBus = SimulatedChannelBus(channel: .relay)
        let cloudBus = SimulatedChannelBus(channel: .cloudKit)

        func makeDevice(id: String, name: String, combo: ChannelSwitchCombo) -> SyncCoordinator {
            let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
            return SyncCoordinator(
                deviceID: id,
                deviceName: name,
                store: InMemoryClipStore(),
                crypto: crypto,
                lanTransport: combo.lan ? BusBackedTransport(channel: .lan, deviceID: id, bus: lanBus) : nil,
                relayTransport: combo.relay ? BusBackedTransport(channel: .relay, deviceID: id, bus: relayBus) : nil,
                cloudKitTransport: combo.cloudKit ? BusBackedTransport(channel: .cloudKit, deviceID: id, bus: cloudBus) : nil
            )
        }

        // Topology A: iPhone (LAN only), iPad (LAN + Relay), Mac (Relay + iCloud)
        let iphone = makeDevice(id: "iphone-a", name: "iPhone", combo: ChannelSwitchCombo(lan: true, relay: false, cloudKit: false))
        let ipad = makeDevice(id: "ipad-a", name: "iPad", combo: ChannelSwitchCombo(lan: true, relay: true, cloudKit: false))
        let mac = makeDevice(id: "mac-a", name: "Mac", combo: ChannelSwitchCombo(lan: false, relay: true, cloudKit: true))
        await iphone.start()
        await ipad.start()
        await mac.start()

        // 1. iPad (LAN + Relay) pushes -> BOTH iPhone (via LAN) and Mac (via Relay) receive it!
        let fromIPad = try await ipad.captureLocalText("From iPad to LAN + Relay")
        #expect(fromIPad.realtimeChannelsUsed == [.lan, .relay])
        let bothGotIPad = try await waitUntil {
            let pItems = (try? await iphone.recentItems()) ?? []
            let mItems = (try? await mac.recentItems()) ?? []
            return pItems.contains(where: { $0.id == fromIPad.item.id })
                && mItems.contains(where: { $0.id == fromIPad.item.id })
        }
        #expect(bothGotIPad)

        // 2. Mac (Relay + iCloud) pushes -> iPad gets via Relay; iPhone (LAN only) doesn't get Relay directly,
        //    then iPhone pulls from LAN peer (iPad) and receives Mac's item!
        let fromMac = try await mac.captureLocalText("From Mac over Relay -> bridged via iPad LAN pull")
        let iPadGotMac = try await waitUntil {
            ((try? await ipad.recentItems()) ?? []).contains(where: { $0.id == fromMac.item.id })
        }
        #expect(iPadGotMac)
        #expect(((try? await iphone.recentItems()) ?? []).contains(where: { $0.id == fromMac.item.id }) == false)

        let pulledCount = await iphone.pullFromLANPeers()
        #expect(pulledCount >= 1)
        let iPhoneGotMacViaLANPull = try await waitUntil {
            ((try? await iphone.recentItems()) ?? []).contains(where: { $0.id == fromMac.item.id })
        }
        #expect(iPhoneGotMacViaLANPull)

        await iphone.stop()
        await ipad.stop()
        await mac.stop()

        // Topology B: iPhone (iCloud only), iPad (iCloud only), Mac (All OFF = Local Only)
        let iphoneB = makeDevice(id: "iphone-b", name: "iPhone", combo: ChannelSwitchCombo(lan: false, relay: false, cloudKit: true))
        let ipadB = makeDevice(id: "ipad-b", name: "iPad", combo: ChannelSwitchCombo(lan: false, relay: false, cloudKit: true))
        let macOffline = makeDevice(id: "mac-b", name: "Mac", combo: ChannelSwitchCombo(lan: false, relay: false, cloudKit: false))
        await iphoneB.start()
        await ipadB.start()
        await macOffline.start()

        let cloudClip = try await iphoneB.captureLocalText("iCloud-only clip")
        #expect(cloudClip.archivedToCloudKit == true)
        #expect(cloudClip.realtimeChannelsUsed.isEmpty)

        let iPadGotCloud = try await waitUntil {
            ((try? await ipadB.recentItems()) ?? []).contains(where: { $0.id == cloudClip.item.id })
        }
        #expect(iPadGotCloud)
        #expect(((try? await macOffline.recentItems()) ?? []).isEmpty)

        // Offline Mac pushes locally -> zero leakage to iPhone or iPad
        let localOnlyClip = try await macOffline.captureLocalText("Strictly local on Mac")
        #expect(localOnlyClip.realtimeChannelsUsed.isEmpty)
        #expect(localOnlyClip.archivedToCloudKit == false)
        try await Task.sleep(for: .milliseconds(80))
        #expect(((try? await iphoneB.recentItems()) ?? []).contains(where: { $0.id == localOnlyClip.item.id }) == false)
        #expect(((try? await ipadB.recentItems()) ?? []).contains(where: { $0.id == localOnlyClip.item.id }) == false)

        await iphoneB.stop()
        await ipadB.stop()
        await macOffline.stop()

        // Topology C: All 3 devices have ALL 3 channels ON -> deduplicates to exactly 1 record per device!
        let iphoneC = makeDevice(id: "iphone-c", name: "iPhone", combo: ChannelSwitchCombo(lan: true, relay: true, cloudKit: true))
        let ipadC = makeDevice(id: "ipad-c", name: "iPad", combo: ChannelSwitchCombo(lan: true, relay: true, cloudKit: true))
        let macC = makeDevice(id: "mac-c", name: "Mac", combo: ChannelSwitchCombo(lan: true, relay: true, cloudKit: true))
        await iphoneC.start()
        await ipadC.start()
        await macC.start()

        let tripleClip = try await macC.captureLocalText("All 3 channels active dedup check")
        #expect(tripleClip.realtimeChannelsUsed == [.lan, .relay])
        #expect(tripleClip.archivedToCloudKit == true)

        let bothGotTriple = try await waitUntil {
            let phoneItems = (try? await iphoneC.recentItems()) ?? []
            let padItems = (try? await ipadC.recentItems()) ?? []
            return phoneItems.contains(where: { $0.id == tripleClip.item.id })
                && padItems.contains(where: { $0.id == tripleClip.item.id })
        }
        #expect(bothGotTriple)
        try await Task.sleep(for: .milliseconds(100))
        #expect(((try? await iphoneC.recentItems()) ?? []).filter { $0.id == tripleClip.item.id }.count == 1)
        #expect(((try? await ipadC.recentItems()) ?? []).filter { $0.id == tripleClip.item.id }.count == 1)

        await iphoneC.stop()
        await ipadC.stop()
        await macC.stop()
    }

    @Test("Batch incoming import persists 20 envelopes cleanly and short-circuits duplicate replays")
    func batchIncomingPersistsInSingleTransactionAndDeduplicates() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-batch-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: tempURL.appendingPathExtension("lock"))
        }

        let store = FileClipStore(fileURL: tempURL)
        let coordinator = SyncCoordinator(
            deviceID: "mac-batch",
            deviceName: "Mac",
            store: store,
            crypto: crypto
        )
        await coordinator.start()
        defer { Task { await coordinator.stop() } }

        let now = Date()
        let envelopes: [SyncEnvelope] = try (0..<20).map { idx in
            let item = ClipItem(
                kind: .text,
                text: "Batch item #\(idx) - \(UUID().uuidString)",
                originDeviceID: "iphone-sender",
                originDeviceName: "iPhone",
                createdAt: now.addingTimeInterval(Double(idx)),
                updatedAt: now.addingTimeInterval(Double(idx))
            )
            return try crypto.seal(item: item, senderDeviceID: "iphone-sender")
        }

        let importedFirst = await coordinator.handleIncomingBatch(envelopes, via: .relay)
        #expect(importedFirst.count == 20)

        // Replaying the exact same batch from another channel (e.g. CloudKit) must short-circuit with zero duplicates
        let importedSecond = await coordinator.handleIncomingBatch(envelopes, via: .cloudKit)
        #expect(importedSecond.isEmpty)

        let stored = try await coordinator.recentItems(limit: 50)
        #expect(stored.count == 20)
    }

    @Test("Randomized 3-channel combinations across 4 devices converge rapidly with zero duplicates")
    func randomizedMultiDeviceThreeChannelBurstIsFastAndConsistent() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let lanBus = SimulatedChannelBus(channel: .lan)
        let relayBus = SimulatedChannelBus(channel: .relay)
        let cloudBus = SimulatedChannelBus(channel: .cloudKit)

        // 4 devices covering distinct mixed combinations of (LAN, Relay, iCloud)
        let specs: [(id: String, name: String, combo: ChannelSwitchCombo)] = [
            ("mac-all", "Mac", ChannelSwitchCombo(lan: true, relay: true, cloudKit: true)),
            ("iphone-lan-cloud", "iPhone", ChannelSwitchCombo(lan: true, relay: false, cloudKit: true)),
            ("ipad-relay-cloud", "iPad", ChannelSwitchCombo(lan: false, relay: true, cloudKit: true)),
            ("mini-lan-relay", "Mac mini", ChannelSwitchCombo(lan: true, relay: true, cloudKit: false)),
        ]

        let devices: [(spec: (id: String, name: String, combo: ChannelSwitchCombo), coord: SyncCoordinator)] = specs.map { spec in
            let coord = SyncCoordinator(
                deviceID: spec.id,
                deviceName: spec.name,
                store: InMemoryClipStore(),
                crypto: crypto,
                lanTransport: spec.combo.lan ? BusBackedTransport(channel: .lan, deviceID: spec.id, bus: lanBus) : nil,
                relayTransport: spec.combo.relay ? BusBackedTransport(channel: .relay, deviceID: spec.id, bus: relayBus) : nil,
                cloudKitTransport: spec.combo.cloudKit ? BusBackedTransport(channel: .cloudKit, deviceID: spec.id, bus: cloudBus) : nil
            )
            return (spec, coord)
        }

        for device in devices {
            await device.coord.start()
        }
        defer {
            Task {
                for device in devices {
                    await device.coord.stop()
                }
            }
        }

        let startedAt = ContinuousClock.now
        var sentByDevice: [String: Set<UUID>] = [:]
        for round in 0..<10 {
            for device in devices {
                let report = try await device.coord.captureLocalText("Burst r\(round) from \(device.spec.id)")
                sentByDevice[device.spec.id, default: []].insert(report.item.id)
            }
        }

        // Every pair of devices shares at least one enabled channel, so all 40 unique items must reach all 4 devices.
        let converged = try await waitUntil(timeout: .seconds(3)) {
            for device in devices {
                let count = ((try? await device.coord.recentItems(limit: 100)) ?? []).count
                if count != 40 { return false }
            }
            return true
        }
        let elapsed = ContinuousClock.now - startedAt
        #expect(converged)
        #expect(elapsed < .seconds(2))

        for device in devices {
            let items = try await device.coord.recentItems(limit: 100)
            #expect(items.count == 40)
            #expect(Set(items.map(\.id)).count == 40)
        }
    }

    @Test("ClipItem.previewSnippet caps massive text payloads without full-string allocation")
    func previewSnippetCapsMassiveText() {
        let huge = "   " + String(repeating: "ClipNestFastRender ", count: 10_000) + "   "
        let item = ClipItem(kind: .text, text: huge, originDeviceID: "mac", originDeviceName: "Mac")
        let snippet = item.previewSnippet(maxLength: 200)
        #expect(snippet.count <= 201)
        #expect(snippet.hasPrefix("ClipNestFastRender"))
        #expect(snippet.hasSuffix("…"))
    }

    @Test("Cross-platform CNL2 handshake authenticates PSK, rejects wrong PSK, and syncs text + image over LAN v2 loopback")
    func cnl2HandshakeAndLoopbackTransfer() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let wrongKey = SymmetricKey(size: .bits256)
        let cryptoA = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let cryptoB = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let wrongCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: wrongKey))

        // 1. Unit-level CNL2 handshake & tamper rejection
        let psk = try cryptoA.transportCredentials().lan.preSharedKey
        let badPSK = try wrongCrypto.transportCredentials().lan.preSharedKey
        let clientHello = try LANv2Protocol.makeClientHello(psk: psk)
        #expect(clientHello.wireMessage.count == LANv2Protocol.helloByteCount)
        #expect(throws: LANv2Error.authenticationFailed) {
            _ = try LANv2Protocol.processClientHello(clientHello.wireMessage, psk: badPSK)
        }
        let serverRes = try LANv2Protocol.processClientHello(clientHello.wireMessage, psk: psk)
        let clientSess = try LANv2Protocol.finishClientHandshake(
            clientState: clientHello,
            serverHelloWire: serverRes.serverHelloWire,
            psk: psk
        )
        let msg = Data("CNL2 cross-platform hello".utf8)
        let framed = try clientSess.sealFramedRecord(msg)
        let opened = try serverRes.session.openRecordBody(framed.dropFirst(4))
        #expect(opened == msg)

        var tampered = Data(framed.dropFirst(4))
        tampered[0] ^= 0xFF
        #expect(throws: LANv2Error.decryptionFailed) {
            _ = try serverRes.session.openRecordBody(tampered)
        }

        // 2. Real TCP loopback via LANTransport.connectV2 + SyncCoordinator (text + image)
        let mediaRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-cnl2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: mediaRoot) }

        let lanA = try LANTransport(deviceID: "mac-cnl2", credentials: cryptoA.transportCredentials().lan, enableBonjour: false)
        let lanB = try LANTransport(deviceID: "android-sim-cnl2", credentials: cryptoB.transportCredentials().lan, enableBonjour: false)

        let coordA = SyncCoordinator(
            deviceID: "mac-cnl2",
            deviceName: "Mac",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaRoot.appendingPathComponent("a", isDirectory: true)),
            crypto: cryptoA,
            lanTransport: lanA
        )
        let coordB = SyncCoordinator(
            deviceID: "android-sim-cnl2",
            deviceName: "Android",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaRoot.appendingPathComponent("b", isDirectory: true)),
            crypto: cryptoB,
            lanTransport: lanB
        )
        await coordA.start()
        await coordB.start()
        defer {
            Task {
                await coordA.stop()
                await coordB.stop()
            }
        }

        let v2PortB = try #require(await lanB.listeningV2Port)
        try await lanA.connectV2(host: "127.0.0.1", port: v2PortB)

        // The client may return from connectV2 before the server processes its send completion.
        let receiverReady = try await waitUntil { await lanB.isAvailable() }
        try #require(receiverReady)
        let textReport = try await coordA.captureLocalText("Hello over CNL2!")
        #expect(textReport.realtimeChannelsUsed.contains(.lan))
        let imgData = Data(repeating: 0x5A, count: 64 * 1024)
        let imgReport = try await coordB.captureLocalImage(imgData, fileName: "shot.jpg", mimeType: "image/jpeg")
        #expect(imgReport.realtimeChannelsUsed.contains(.lan))

        let syncedBothWays = try await waitUntil {
            let itemsB = (try? await coordB.recentItems()) ?? []
            let itemsA = (try? await coordA.recentItems()) ?? []
            return itemsB.contains(where: { $0.id == textReport.item.id })
                && itemsA.contains(where: { $0.id == imgReport.item.id && $0.localMediaFileName != nil })
        }
        #expect(syncedBothWays)
    }
}
