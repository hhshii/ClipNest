import CryptoKit
import Foundation
import Network
import Testing
@testable import ClipNestCore

private actor DeliverySignal<Value: Sendable> {
    private var buffered: [Value] = []

    func post(_ value: Value) {
        buffered.append(value)
    }

    func next(timeout: Duration) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while buffered.isEmpty {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
        return buffered.removeFirst()
    }
}

private func waitUntil(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@Suite("LANTransport Loopback Tests")
struct LANTransportLoopbackTests {
    @Test("A shortcut pulls just the newest item, can repeat the request and gets an actual write receipt")
    func shortcutExchange() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials().lan
        let macLAN = LANTransport(deviceID: "mac", credentials: credentials, enableBonjour: false)
        let phoneLAN = LANTransport(deviceID: "phone", credentials: credentials, enableBonjour: false, handoffClient: true)
        let macStore = InMemoryClipStore()
        let phoneStore = InMemoryClipStore()
        let mac = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: macStore, crypto: crypto, lanTransport: macLAN)
        let phone = SyncCoordinator(deviceID: "phone", deviceName: "iPhone", store: phoneStore, crypto: crypto,
                                    lanTransport: phoneLAN, automaticHistorySync: false)
        let old = ClipItem(kind: .video, payloadData: Data(repeating: 1, count: 1024), originDeviceID: "mac",
                           originDeviceName: "Mac", createdAt: Date().addingTimeInterval(-10))
        let latest = ClipItem(kind: .text, text: "newest", originDeviceID: "mac", originDeviceName: "Mac")
        _ = try await macStore.upsertBatch([old, latest])
        await mac.start()
        await phone.start()
        defer { Task { await phone.stop(); await mac.stop() } }
        let port = try #require(await macLAN.listeningPort)
        try await phoneLAN.connect(host: "127.0.0.1", port: port)
        for _ in 0..<3 {
            #expect(await phone.pullLatestFromLAN()?.id == latest.id)
        }
        #expect(try await phoneStore.list().map(\.id) == [latest.id])
        await mac.setOnLatestRequest { nil }
        #expect(await phone.pullLatestFromLAN() == nil)
        let replies = DeliverySignal<String>()
        await mac.setOnRemoteItemReceivedWithSource { item, _, _ in
            await replies.post(item.text ?? "")
            if item.text != "keep local" { await mac.didApplyCopy(item) }
        }
        var clock = HybridLogicalClock(deviceID: "phone")
        for value in ["A", "B", "A", "keep local"] {
            let item = ClipItem(kind: .text, text: value, originDeviceID: "phone", originDeviceName: "iPhone",
                                copyTimestamp: clock.tick())
            let receipt = try await phone.sendForHandoff(item, media: nil, room: credentials.roomID)
            #expect(receipt == (value == "keep local" ? .received : .copied))
            #expect(try await replies.next(timeout: .seconds(1)) == value)
        }
        #expect(try await macStore.list().filter { $0.text == "A" }.count == 1)
    }

    @Test("A shortcut negotiates image parts, preserves bytes in both directions and handles an incomplete transfer",
          arguments: [false, true])
    func imageHandoff(v2: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials().lan
        let macLAN = LANTransport(deviceID: "mac", credentials: credentials, enableBonjour: false)
        let phoneLAN = LANTransport(deviceID: "phone", credentials: credentials, enableBonjour: false, handoffClient: true)
        let macStore = InMemoryClipStore()
        let phoneStore = InMemoryClipStore()
        let desktopMedia = MediaFileStore(baseDirectory: root.appendingPathComponent("mac"))
        let mobileMedia = MediaFileStore(baseDirectory: root.appendingPathComponent("phone"))
        let mac = SyncCoordinator(deviceID: "mac", deviceName: "Mac", store: macStore, mediaStore: desktopMedia,
                                  crypto: crypto, lanTransport: macLAN)
        let phone = SyncCoordinator(deviceID: "phone", deviceName: "iPhone", store: phoneStore, mediaStore: mobileMedia,
                                    crypto: crypto, lanTransport: phoneLAN, automaticHistorySync: false)
        await mac.setOnRemoteItemReceived { [weak mac] item, _ in await mac?.didApplyCopy(item) }
        await mac.start()
        await phone.start()
        defer { Task { await phone.stop(); await mac.stop() } }
        if v2 {
            let port = try #require(await macLAN.listeningV2Port)
            try await phoneLAN.connectV2(host: "127.0.0.1", port: port)
        } else {
            let port = try #require(await macLAN.listeningPort)
            try await phoneLAN.connect(host: "127.0.0.1", port: port)
        }
        #expect(await !phoneLAN.handoffRoute().supportsMediaParts)
        let bytes = Data(repeating: 41, count: 5 * LANMediaParts.partSize + 127)
        let photo = ClipItem(kind: .image, payloadData: bytes, mediaMimeType: "image/png",
                             originDeviceID: "mac", originDeviceName: "Mac")
        _ = try await macStore.upsert(photo)
        let received = try #require(await phone.pullLatestFromLAN())
        #expect(received.payloadData == nil)
        #expect(received.localMediaFileName.flatMap(mobileMedia.loadData(fileName:)) == bytes)
        #expect(await phoneLAN.handoffRoute().supportsMediaParts)

        var second = bytes
        second[LANMediaParts.partSize] = 73
        let image = ClipItem(kind: .image, payloadData: second, mediaMimeType: "image/png", originDeviceID: "phone",
                             originDeviceName: "iPhone", copyTimestamp: HybridLogicalClock.makeTimestamp(date: Date(), deviceID: "phone"))
        let receipt = try await phone.sendForHandoff(image, media: second, room: credentials.roomID)
        #expect(receipt == .copied)
        let saved = try #require(await macStore.item(id: image.id))
        #expect(saved.localMediaFileName.flatMap(desktopMedia.loadData(fileName:)) == second)

        var partial = ClipItem(kind: .image, payloadData: bytes, originDeviceID: "phone", originDeviceName: "iPhone")
        partial.payloadData = nil
        var message = try crypto.seal(item: partial, senderDeviceID: "phone")
        message.lanOperation = .push
        message.lanMedia = .attached
        let route = await phoneLAN.handoffRoute()
        try await LANMediaParts.send(bytes.prefix(LANMediaParts.partSize), for: message, crypto: crypto, over: phoneLAN, route: route)
        try await phoneLAN.send(message, using: route)
        // A subsequent correlated request is a barrier on this stream.
        _ = await phone.requestLatestFromLAN()
        #expect(await macStore.item(id: partial.id) == nil)
    }

    @Test("End-to-end encrypted loopback sync between two SyncCoordinators completes in under 1 second")
    func endToEndEncryptedLoopbackSync() async throws {
        let sharedKey = SymmetricKey(size: .bits256)
        let macCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))
        let iphoneCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey))

        let macLAN = try LANTransport(deviceID: "mac-loopback-1", credentials: macCrypto.transportCredentials().lan, enableBonjour: false)
        let iphoneLAN = try LANTransport(deviceID: "iphone-loopback-1", credentials: iphoneCrypto.transportCredentials().lan, enableBonjour: false)

        #expect(await macLAN.isAvailable() == false)
        #expect(await iphoneLAN.isAvailable() == false)
        #expect(await macLAN.listeningPort == nil)

        let macReceived = DeliverySignal<(ClipItem, SyncChannelKind)>()
        let iphoneReceived = DeliverySignal<(ClipItem, SyncChannelKind)>()
        let mediaDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

        let macCoordinator = SyncCoordinator(
            deviceID: "mac-loopback-1",
            deviceName: "MacBook Pro",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaDirectory.appendingPathComponent("mac", isDirectory: true)),
            crypto: macCrypto,
            lanTransport: macLAN,
            onRemoteItemReceived: { item, channel in
                await macReceived.post((item, channel))
            }
        )
        let iphoneCoordinator = SyncCoordinator(
            deviceID: "iphone-loopback-1",
            deviceName: "iPhone 16 Pro",
            store: InMemoryClipStore(),
            mediaStore: MediaFileStore(baseDirectory: mediaDirectory.appendingPathComponent("iphone", isDirectory: true)),
            crypto: iphoneCrypto,
            lanTransport: iphoneLAN,
            onRemoteItemReceived: { item, channel in
                await iphoneReceived.post((item, channel))
            }
        )

        await macCoordinator.start()
        await iphoneCoordinator.start()

        defer {
            Task {
                await macCoordinator.stop()
                await iphoneCoordinator.stop()
            }
        }

        let iphonePort = try #require(await iphoneLAN.listeningPort)
        #expect(iphonePort > 0)
        // Listening alone does not mark LANTransport as available until a peer reaches .ready.
        #expect(await macLAN.isAvailable() == false)
        #expect(await iphoneLAN.isAvailable() == false)

        try await macLAN.connect(host: "127.0.0.1", port: iphonePort)
        #expect(await macLAN.isAvailable() == true)
        #expect(await macLAN.readyConnectionCount == 1)

        // Calling connect again to the exact same host:port is deduplicated cleanly.
        try await macLAN.connect(host: "127.0.0.1", port: iphonePort)
        #expect(await macLAN.readyConnectionCount == 1)
        #expect(await macLAN.totalConnectionCount == 1)

        // Mac -> iPhone encrypted delivery
        let sendStart = ContinuousClock.now
        let sentReport = try await macCoordinator.captureLocalText("Encrypted loopback payload from Mac")
        #expect(sentReport.realtimeChannelUsed == .lan)

        let (deliveredItem, channel) = try await iphoneReceived.next(timeout: .seconds(2))
        let elapsed = ContinuousClock.now - sendStart

        #expect(elapsed < .seconds(1))
        #expect(channel == .lan)
        #expect(deliveredItem.id == sentReport.item.id)
        #expect(deliveredItem.text == "Encrypted loopback payload from Mac")
        #expect(deliveredItem.originDeviceID == "mac-loopback-1")

        let iphoneItems = try await iphoneCoordinator.recentItems()
        #expect(iphoneItems.count == 1)
        #expect(iphoneItems.first?.id == sentReport.item.id)

        // Bidirectional iPhone -> Mac delivery over the accepted TCP socket
        #expect(await iphoneLAN.isAvailable() == true)
        let replyStart = ContinuousClock.now
        let replyReport = try await iphoneCoordinator.captureLocalText("Reply from iPhone over same LAN socket")
        #expect(replyReport.realtimeChannelUsed == .lan)

        let (macItem, macChannel) = try await macReceived.next(timeout: .seconds(2))
        let replyElapsed = ContinuousClock.now - replyStart

        #expect(replyElapsed < .seconds(1))
        #expect(macChannel == .lan)
        #expect(macItem.id == replyReport.item.id)
        #expect(macItem.text == "Reply from iPhone over same LAN socket")

        await macCoordinator.stop()
        await iphoneCoordinator.stop()
        #expect(await macLAN.isAvailable() == false)
        #expect(await macLAN.listeningPort == nil)
    }

    @Test("Concurrent starts install one listener and a ready peer automatically pulls stored history")
    func automaticHistoryPullAfterConcurrentStart() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials().lan
        let first = LANTransport(deviceID: "source", credentials: credentials, enableBonjour: false)
        let second = LANTransport(deviceID: "reader", credentials: credentials, enableBonjour: false)
        let item = ClipItem(kind: .text, text: "saved before connecting", originDeviceID: "source", originDeviceName: "Mac")
        let source = SyncCoordinator(deviceID: "source", deviceName: "Mac", store: InMemoryClipStore(initialItems: [item]),
                                     crypto: crypto, lanTransport: first)
        let reader = SyncCoordinator(deviceID: "reader", deviceName: "Phone", store: InMemoryClipStore(),
                                     crypto: crypto, lanTransport: second)
        let received = DeliverySignal<SyncReceiveSource>()
        await reader.setOnRemoteItemReceivedWithSource { saved, channel, source in
            if saved.id == item.id && channel == .lan { await received.post(source) }
        }
        await source.start()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { await reader.start() } }
        }
        defer { Task { await reader.stop(); await source.stop() } }
        let port = try #require(await first.listeningPort)
        try await second.connect(host: "127.0.0.1", port: port)
        #expect(try await received.next(timeout: .seconds(3)) == .backfill)
        #expect(try await reader.recentItems().map(\.id) == [item.id])
    }

    @Test("Concurrent CNL2 sends deliver every frame over the same connection")
    func concurrentCNL2Sends() async throws {
        let credentials = try E2EECrypto(keyProvider: InMemoryKeyProvider()).transportCredentials()
        let sender = LANTransport(deviceID: "sender", credentials: credentials.lan, enableBonjour: false)
        let receiver = LANTransport(deviceID: "receiver", credentials: credentials.lan, enableBonjour: false)
        let incoming = await receiver.incomingStream()
        let received = DeliverySignal<UUID>()
        let reader = Task {
            for await message in incoming { await received.post(message.messageID) }
        }
        defer {
            reader.cancel()
            Task {
                await sender.stop()
                await receiver.stop()
            }
        }
        try await receiver.start()
        try await sender.start()
        let port = try #require(await receiver.listeningV2Port)
        try await sender.connectV2(host: "127.0.0.1", port: port)
        let envelopes = (0..<96).map { index in
            SyncEnvelope(roomID: credentials.roomID, senderDeviceID: "sender",
                         ciphertext: Data(repeating: UInt8(index), count: index.isMultiple(of: 3) ? 8192 : 64))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for envelope in envelopes { group.addTask { try await sender.send(envelope) } }
            try await group.waitForAll()
        }
        var ids: Set<UUID> = []
        for _ in envelopes { ids.insert(try await received.next(timeout: .seconds(3))) }
        #expect(ids == Set(envelopes.map(\.messageID)))
    }

    @Test("Rejects invalid connect endpoints and unavailable sends, and clears readiness on peer stop")
    func readinessAndErrorHandling() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials()
        let server = LANTransport(deviceID: "server-1", credentials: credentials.lan, enableBonjour: false)
        let client = LANTransport(deviceID: "client-1", credentials: credentials.lan, enableBonjour: false)

        await #expect(throws: SyncTransportError.self) {
            try await client.connect(host: "", port: 8080)
        }
        await #expect(throws: SyncTransportError.self) {
            try await client.connect(host: "127.0.0.1", port: 0)
        }

        let sampleEnvelope = SyncEnvelope(
            roomID: credentials.roomID,
            senderDeviceID: "client-1",
            ciphertext: Data([1, 2, 3, 4])
        )
        await #expect(throws: SyncTransportError.self) {
            try await client.send(sampleEnvelope)
        }

        try await server.start()
        try await client.start()
        let port = try #require(await server.listeningPort)

        try await client.connect(host: "127.0.0.1", port: port)
        #expect(await client.isAvailable() == true)

        // Stop server and verify client detects EOF and marks itself unavailable.
        await server.stop()

        let becameUnavailable = try await waitUntil { await !client.isAvailable() }
        #expect(becameUnavailable)

        await client.stop()
    }

    @Test("Different master keys fail TLS authentication even with a matching room hint")
    func rejectsDifferentMasterKey() async throws {
        let serverCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let otherCrypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let serverCredentials = try serverCrypto.transportCredentials().lan
        let otherCredentials = try otherCrypto.transportCredentials().lan
        let clientCredentials = LANSessionCredentials(
            roomID: serverCredentials.roomID,
            roomTag: serverCredentials.roomTag,
            preSharedKey: otherCredentials.preSharedKey
        )
        let server = LANTransport(deviceID: "server-2", credentials: serverCredentials, enableBonjour: false)
        let client = LANTransport(deviceID: "client-2", credentials: clientCredentials, enableBonjour: false)
        defer {
            Task {
                await client.stop()
                await server.stop()
            }
        }

        try await server.start()
        let port = try #require(await server.listeningPort)
        await #expect(throws: SyncTransportError.self) {
            try await client.connect(host: "127.0.0.1", port: port)
        }

        #expect(await !client.isAvailable())
        #expect(await !server.isAvailable())
        #expect(await client.totalConnectionCount == 0)
        let listenerReleasedConnection = try await waitUntil { await server.totalConnectionCount == 0 }
        #expect(listenerReleasedConnection)
    }

    @Test("Plain TCP stays unavailable, with pending connection count and lifetime bounded")
    func boundsUnauthenticatedConnections() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let credentials = try crypto.transportCredentials()
        let server = LANTransport(deviceID: "server-3", credentials: credentials.lan, enableBonjour: false)
        try await server.start()
        defer { Task { await server.stop() } }

        let port = try #require(await server.listeningPort)
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let sockets = (0..<12).map { _ in
            NWConnection(host: .ipv4(.loopback), port: nwPort, using: parameters)
        }
        defer { for socket in sockets { socket.forceCancel() } }

        let queue = DispatchQueue(label: "com.clipnest.lan-transport-tests")
        for socket in sockets {
            socket.start(queue: queue)
        }

        let capReached = try await waitUntil { await server.totalConnectionCount >= 8 }
        try #require(capReached)
        #expect(await server.totalConnectionCount == 8)
        #expect(await server.readyConnectionCount == 0)

        let envelope = SyncEnvelope(roomID: credentials.roomID, senderDeviceID: "server-3", ciphertext: Data([1]))
        await #expect(throws: SyncTransportError.self) { try await server.send(envelope) }

        let expired = try await waitUntil(timeout: .seconds(6)) { await server.totalConnectionCount == 0 }
        #expect(expired)
        #expect(await !server.isAvailable())

        let client = LANTransport(deviceID: "client-3", credentials: credentials.lan, enableBonjour: false)
        defer { Task { await client.stop() } }
        try await client.connect(host: "127.0.0.1", port: port)
        #expect(await client.isAvailable())
    }

    @Test("Redial backoff doubles from 2 s and is capped at 60 s")
    func redialBackoffIsCapped() {
        #expect((0...6).map(LANTransport.redialDelay(attempt:)) == [
            .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60), .seconds(60),
        ])
    }

    @Test("LAN interface classification distinguishes AWDL P2P, Wi-Fi, wired, and loopback")
    func classifiesLANInterfaces() {
        #expect(LANTransport.classifyInterface(name: "awdl0", type: .wifi) == .peerToPeer)
        #expect(LANTransport.classifyInterface(name: "llw0", type: .other) == .peerToPeer)
        #expect(LANTransport.classifyInterface(name: "en0", type: .wifi) == .wifi)
        #expect(LANTransport.classifyInterface(name: "en5", type: .wiredEthernet) == .wired)
        #expect(LANTransport.classifyInterface(name: "lo0", type: .loopback) == .loopback)

        let p2pOnly = LANConnectionDetails(readyPeerCount: 1, activeLinks: [.peerToPeer], interfaceNames: ["awdl0"])
        #expect(p2pOnly.isConnected)
        #expect(p2pOnly.isPurePeerToPeer)
        #expect(p2pOnly.shortLabel == "P2P 直连")
        #expect(p2pOnly.detailLabel == "P2P 点对点直连 (AWDL)")

        let wifiOnly = LANConnectionDetails(readyPeerCount: 1, activeLinks: [.wifi], interfaceNames: ["en0"])
        #expect(!wifiOnly.usesPeerToPeer)
        #expect(!wifiOnly.isPurePeerToPeer)
        #expect(wifiOnly.shortLabel == "Wi-Fi 直连")

        let dual = LANConnectionDetails(readyPeerCount: 2, activeLinks: [.wifi, .peerToPeer], interfaceNames: ["awdl0", "en0"])
        #expect(dual.usesPeerToPeer)
        #expect(!dual.isPurePeerToPeer)
        #expect(dual.shortLabel == "Wi-Fi + P2P")

        let waitingP2P = LANConnectionDetails(preferPeerToPeer: true)
        #expect(waitingP2P.shortLabel == "等待 P2P")
        #expect(waitingP2P.detailLabel.contains("不尝试 Wi-Fi"))

        #expect(LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["en0"], preferPeerToPeer: false))
        #expect(!LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["en0"], preferPeerToPeer: true))
        #expect(!LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["en0", "en1"], preferPeerToPeer: true))
        #expect(LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["awdl0"], preferPeerToPeer: true))
        #expect(LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["en0", "awdl0"], preferPeerToPeer: true))
        #expect(LANTransport.shouldDialDiscoveredInterfaces(interfaceNames: ["llw0"], preferPeerToPeer: true))
    }

    @Test("SyncRuntimeStatus reports loopback LANConnectionDetails when connected")
    func runtimeStatusIncludesLANDetails() async throws {
        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider())
        let creds = try crypto.transportCredentials()
        let serverLAN = LANTransport(deviceID: "server-details", credentials: creds.lan, enableBonjour: false)
        let clientLAN = LANTransport(deviceID: "client-details", credentials: creds.lan, enableBonjour: false)
        let coordinator = SyncCoordinator(
            deviceID: "client-details",
            deviceName: "Client",
            store: InMemoryClipStore(),
            crypto: crypto,
            lanTransport: clientLAN
        )
        defer {
            Task {
                await coordinator.stop()
                await serverLAN.stop()
            }
        }

        try await serverLAN.start()
        await coordinator.start()
        let port = try #require(await serverLAN.listeningPort)
        try await clientLAN.connect(host: "127.0.0.1", port: port)

        let status = await coordinator.runtimeStatus()
        #expect(status.lanConnected)
        #expect(status.lanDetails.readyPeerCount == 1)
        #expect(status.lanDetails.activeLinks.contains(.loopback))
    }
}
