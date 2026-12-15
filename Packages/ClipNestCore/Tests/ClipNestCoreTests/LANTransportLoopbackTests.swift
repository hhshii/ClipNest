import CryptoKit
import Foundation
import Testing
@testable import ClipNestCore

private actor DeliverySignal<T: Sendable> {
    private var buffered: [T] = []
    private var waiters: [CheckedContinuation<T, any Error>] = []

    func post(_ value: T) {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume(returning: value)
        } else {
            buffered.append(value)
        }
    }

    func next(timeout: Duration = .seconds(3)) async throws -> T {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await self.waitNext()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CancellationError()
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }

    private func waitNext() async throws -> T {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

@Suite("LANTransport Loopback Tests")
struct LANTransportLoopbackTests {
    @Test("End-to-end encrypted loopback sync between two SyncCoordinators completes in under 1 second")
    func endToEndEncryptedLoopbackSync() async throws {
        let sharedKey = SymmetricKey(size: .bits256)

        let macLAN = LANTransport(deviceID: "mac-loopback-1", enableBonjour: false)
        let iphoneLAN = LANTransport(deviceID: "iphone-loopback-1", enableBonjour: false)

        #expect(await macLAN.isAvailable() == false)
        #expect(await iphoneLAN.isAvailable() == false)
        #expect(await macLAN.listeningPort == nil)

        let macReceived = DeliverySignal<(ClipItem, SyncChannelKind)>()
        let iphoneReceived = DeliverySignal<(ClipItem, SyncChannelKind)>()

        let macCoordinator = SyncCoordinator(
            deviceID: "mac-loopback-1",
            deviceName: "MacBook Pro",
            store: InMemoryClipStore(),
            crypto: E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey)),
            lanTransport: macLAN,
            onRemoteItemReceived: { item, channel in
                await macReceived.post((item, channel))
            }
        )
        let iphoneCoordinator = SyncCoordinator(
            deviceID: "iphone-loopback-1",
            deviceName: "iPhone 16 Pro",
            store: InMemoryClipStore(),
            crypto: E2EECrypto(keyProvider: InMemoryKeyProvider(key: sharedKey)),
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

    @Test("Rejects invalid connect endpoints and unavailable sends, and clears readiness on peer stop")
    func readinessAndErrorHandling() async throws {
        let server = LANTransport(deviceID: "server-1", enableBonjour: false)
        let client = LANTransport(deviceID: "client-1", enableBonjour: false)

        await #expect(throws: SyncTransportError.self) {
            try await client.connect(host: "", port: 8080)
        }
        await #expect(throws: SyncTransportError.self) {
            try await client.connect(host: "127.0.0.1", port: 0)
        }

        let sampleEnvelope = SyncEnvelope(
            roomID: "0123456789abcdef",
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

        var becameUnavailable = false
        for _ in 0..<40 {
            if await client.isAvailable() == false {
                becameUnavailable = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(becameUnavailable == true)

        await client.stop()
    }
}
