import ClipNestCore
import CryptoKit
import Darwin
import Foundation

private struct ValidationError: Error, CustomStringConvertible {
    let description: String
}

@main
struct ClipNestBenchmark {
    private static let historyCount = 200
    private static let readLimit = 120
    private static let readIterations = 100
    private static let senderID = "benchmark-sender"
    private static let senderName = "Benchmark Mac"
    private static let receiverID = "benchmark-receiver"
    private static let masterKey = SymmetricKey(size: .bits256)

    static func main() async {
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "clipnest-benchmark-timeout"))
        watchdog.schedule(deadline: .now() + .seconds(60))
        watchdog.setEventHandler {
            FileHandle.standardError.write(Data("Benchmark timed out after 60 seconds\n".utf8))
            exit(EXIT_FAILURE)
        }
        watchdog.resume()
        defer { watchdog.cancel() }

        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Benchmark failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("clipnest-benchmark-\(UUID())")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }

        let historyURL = directory.appendingPathComponent("history.json")
        let history = try await seedHistory(at: historyURL)
        let export = (0..<300).map { index in
            "record-\(1000 + index),sensor-west,2025-01-10,\(20 + index % 7).\(index % 10),sample-ok\n"
        }.joined()
        let base64 = Data(export.utf8.prefix(12_288)).base64EncodedString()
        try require(base64.utf8.count == 16_384, "Expected a 16 KiB Base64 payload")

        #if BASELINE
        let transport = "tcp-loopback"
        #else
        let transport = "tls-psk-loopback"
        #endif
        print("seeded_history=\(history.count) bytes=\(try Data(contentsOf: historyURL).count) transport=\(transport)")
        try await measureSync(
            "sync_short", text: "Send the revised draft to editor@example.com.", tags: ["email"],
            historyURL: historyURL, history: history
        )
        try await measureSync(
            "sync_data_uri", text: "data:application/octet-stream;base64,\(base64)", tags: [],
            historyURL: historyURL, history: history
        )
        try await measureReads(historyURL: historyURL, history: history)
    }

    private static func seedHistory(at fileURL: URL) async throws -> [ClipItem] {
        let store = FileClipStore(fileURL: fileURL)
        var history: [ClipItem] = []
        for index in 0..<historyCount {
            let (kind, text, tags): (ClipContentKind, String, [String]) = switch index % 4 {
            case 0: (.url, "https://example.com/docs/clipboard-guide?section=\(index)", ["url"])
            case 1: (.text, "Review the synthetic report for sample \(index) before the afternoon meeting.", [])
            case 2: (.text, "Sample \(index): follow up with editor\(index)@example.com about the draft.", ["email"])
            default: (.color, String(format: "#16%02X8C", index), ["color"])
            }
            let date = Date(timeIntervalSince1970: 1_735_689_600 + Double(index) * 60)
            let item = ClipItem(
                id: UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, UInt8(index))),
                kind: kind, text: text, originDeviceID: "benchmark-history", originDeviceName: "Benchmark History",
                tags: tags, createdAt: date
            )
            guard case .inserted = try await store.upsert(item) else {
                throw ValidationError(description: "Seed item \(index) was not inserted")
            }
            history.append(item)
        }
        return history.reversed()
    }

    private static func measureSync(
        _ name: String, text: String, tags: [String], historyURL: URL, history: [ClipItem]
    ) async throws {
        let directory = historyURL.deletingLastPathComponent()
        let senderURL = directory.appendingPathComponent("\(name)-sender.json")
        let receiverURL = directory.appendingPathComponent("\(name)-receiver.json")
        try FileManager.default.copyItem(at: historyURL, to: senderURL)
        try FileManager.default.copyItem(at: historyURL, to: receiverURL)

        let senderLAN = try lanTransport(deviceID: senderID)
        let receiverLAN = try lanTransport(deviceID: receiverID)
        let (deliveries, receipt) = AsyncStream<(ClipItem, SyncChannelKind)>.makeStream(bufferingPolicy: .bufferingOldest(1))
        defer { receipt.finish() }
        let receiver = coordinator(at: receiverURL, deviceID: receiverID, deviceName: "Benchmark Phone", transport: receiverLAN) {
            receipt.yield(($0, $1))
        }
        let sender = coordinator(at: senderURL, deviceID: senderID, deviceName: senderName, transport: senderLAN)
        try await receiverLAN.start()
        try await senderLAN.start()
        await receiver.start()
        await sender.start()
        guard let port = await receiverLAN.listeningPort else {
            throw ValidationError(description: "\(name) could not start the receiver listener")
        }
        try await senderLAN.connect(host: "127.0.0.1", port: port)

        let clock = ContinuousClock()
        let readyDeadline = clock.now + .seconds(5)
        while await receiverLAN.readyConnectionCount == 0 {
            try require(clock.now < readyDeadline, "\(name) receiver did not become ready")
            await Task.yield()
        }
        var delivery = deliveries.makeAsyncIterator()
        let start = clock.now
        let report = try await sender.captureLocalText(text)
        try require(report.realtimeChannelUsed == .lan && report.realtimeChannelsUsed == [.lan] && !report.archivedToCloudKit,
                    "\(name) did not report LAN delivery")
        guard let (received, channel) = await delivery.next(), channel == .lan else {
            throw ValidationError(description: "\(name) did not receive a LAN notification")
        }
        let sentItems = try await sender.recentItems(limit: readLimit)
        let receivedItems = try await receiver.recentItems(limit: readLimit)
        let elapsed = start.duration(to: clock.now)
        await sender.stop()
        await receiver.stop()

        let captured = report.item
        let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        let reopenedSender = try await FileClipStore(fileURL: senderURL).list()
        let reopenedReceiver = try await FileClipStore(fileURL: receiverURL).list()
        try require(!history.contains { $0.id == captured.id }, "\(name) reused a seed item ID")
        let observedItems = [captured, sentItems.first, receivedItems.first, received,
                             reopenedSender.first, reopenedReceiver.first]
        for item in observedItems {
            try require(item?.id == captured.id && item?.kind == .text && item?.text == text && item?.tags == tags &&
                        item?.contentHash == hash && item?.originDeviceID == senderID && item?.originDeviceName == senderName,
                        "\(name) captured, notified, or persisted the wrong item")
        }
        for items in [sentItems, receivedItems] {
            try require(items.count == readLimit && items.dropFirst().elementsEqual(history.prefix(readLimit - 1)),
                        "\(name) returned a different seeded history")
        }
        for items in [reopenedSender, reopenedReceiver] {
            try require(items.dropFirst().elementsEqual(history.dropLast()), "\(name) persisted a different history")
        }

        print("\(name) ms=\(milliseconds(elapsed)) captures=1 payload_bytes=\(text.utf8.count) writes=2 delivered=1 " +
              "recent_calls=2 items=\(sentItems.count + receivedItems.count)")
    }

    private static func measureReads(historyURL: URL, history: [ClipItem]) async throws {
        let warm = coordinator(at: historyURL)
        let expected = Array(history.prefix(readLimit))
        let initial = try await warm.recentItems(limit: readLimit)
        try require(initial == expected, "Warm-up read returned a different history")
        let fresh = (0..<readIterations).map { _ in coordinator(at: historyURL) }

        try await measureReadBatch("recent_warm", expected: expected) { _ in warm }
        try await measureReadBatch("recent_first_read", expected: expected) { fresh[$0] }
    }

    private static func measureReadBatch(
        _ name: String, expected: [ClipItem], coordinatorAt: (Int) -> SyncCoordinator
    ) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        var itemCount = 0
        for index in 0..<readIterations {
            let items = try await coordinatorAt(index).recentItems(limit: readLimit)
            try require(items.count == expected.count && items.first == expected.first && items.last == expected.last,
                        "\(name) returned a different history on read \(index)")
            itemCount += items.count
        }
        let elapsed = start.duration(to: clock.now)
        print("\(name) ms=\(milliseconds(elapsed)) calls=\(readIterations) items=\(itemCount) limit=\(readLimit)")
    }

    private static func coordinator(
        at fileURL: URL, deviceID: String = "benchmark-reader", deviceName: String = "Benchmark Reader",
        transport: LANTransport? = nil, onReceive: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) -> SyncCoordinator {
        SyncCoordinator(
            deviceID: deviceID, deviceName: deviceName, store: FileClipStore(fileURL: fileURL),
            mediaStore: MediaFileStore(baseDirectory: fileURL.deletingPathExtension().appendingPathExtension("media")),
            crypto: benchmarkCrypto(), lanTransport: transport, onRemoteItemReceived: onReceive
        )
    }

    private static func lanTransport(deviceID: String) throws -> LANTransport {
        let crypto = benchmarkCrypto()
        #if BASELINE
        return LANTransport(deviceID: deviceID, expectedRoomID: try crypto.deriveRoomID(), enableBonjour: false)
        #else
        return LANTransport(deviceID: deviceID, credentials: try crypto.transportCredentials().lan, enableBonjour: false)
        #endif
    }

    private static func benchmarkCrypto() -> E2EECrypto {
        E2EECrypto(keyProvider: InMemoryKeyProvider(key: masterKey))
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
        guard condition() else { throw ValidationError(description: message()) }
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.3f", Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
    }
}
