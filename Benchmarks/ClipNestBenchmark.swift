import ClipNestCore
import CryptoKit
import Darwin
import Foundation

private struct ValidationError: Error, CustomStringConvertible {
    let description: String
}

private enum StoreBackend: String {
    case file
    case sqlite
}

private struct StorageMetrics {
    let syncShortMs: Double
    let syncDataURIMs: Double
    let recentWarmMs: Double
    let recentFirstReadMs: Double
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
        watchdog.schedule(deadline: .now() + .seconds(90))
        watchdog.setEventHandler {
            FileHandle.standardError.write(Data("Benchmark timed out after 90 seconds\n".utf8))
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

        let fileHistoryURL = directory.appendingPathComponent("history.json")
        let fileHistory = try await seedHistory(backend: .file, at: fileHistoryURL)
        print("seeded_history=\(fileHistory.count) store=file bytes=\(try Data(contentsOf: fileHistoryURL).count) transport=\(transport)")
        let fileMetrics = try await runStorageSuite(
            backend: .file,
            historyURL: fileHistoryURL,
            history: fileHistory,
            base64: base64
        )

        #if !BASELINE
        let sqliteHistoryURL = directory.appendingPathComponent("history.sqlite")
        let sqliteHistory = try await seedHistory(backend: .sqlite, at: sqliteHistoryURL)
        let persistentBytes = try ["", "-wal"].reduce(0) { total, suffix in
            let path = sqliteHistoryURL.path + suffix
            guard files.fileExists(atPath: path) else { return total }
            return total + (try files.attributesOfItem(atPath: path)[.size] as? Int ?? 0)
        }
        print("seeded_history=\(sqliteHistory.count) store=sqlite bytes=\(persistentBytes) transport=\(transport)")
        let sqliteMetrics = try await runStorageSuite(
            backend: .sqlite,
            historyURL: sqliteHistoryURL,
            history: sqliteHistory,
            base64: base64
        )

        print(String(
            format: "speedup_sqlite_vs_file sync_short=%.2fx sync_data_uri=%.2fx recent_warm=%.2fx recent_first_read=%.2fx",
            fileMetrics.syncShortMs / max(sqliteMetrics.syncShortMs, 0.001),
            fileMetrics.syncDataURIMs / max(sqliteMetrics.syncDataURIMs, 0.001),
            fileMetrics.recentWarmMs / max(sqliteMetrics.recentWarmMs, 0.001),
            fileMetrics.recentFirstReadMs / max(sqliteMetrics.recentFirstReadMs, 0.001)
        ))

        try runCoreComputeMicrobenchmarks(base6416K: base64)
        try measureTokenSelection()
        try await measureSearch(historyURL: sqliteHistoryURL, history: sqliteHistory)
        #else
        _ = fileMetrics
        #endif
    }

    private static func runStorageSuite(
        backend: StoreBackend,
        historyURL: URL,
        history: [ClipItem],
        base64: String
    ) async throws -> StorageMetrics {
        let syncShortMs = try await measureSync(
            "sync_short", backend: backend,
            text: "Send the revised draft to editor@example.com.", tags: ["email"],
            historyURL: historyURL, history: history
        )
        let syncDataURIMs = try await measureSync(
            "sync_data_uri", backend: backend,
            text: "data:application/octet-stream;base64,\(base64)", tags: [],
            historyURL: historyURL, history: history
        )
        let (recentWarmMs, recentFirstReadMs) = try await measureReads(
            backend: backend, historyURL: historyURL, history: history
        )
        return StorageMetrics(
            syncShortMs: syncShortMs,
            syncDataURIMs: syncDataURIMs,
            recentWarmMs: recentWarmMs,
            recentFirstReadMs: recentFirstReadMs
        )
    }

    private static func makeSeedItems() -> [ClipItem] {
        var history: [ClipItem] = []
        history.reserveCapacity(historyCount)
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
            history.append(item)
        }
        return history
    }

    private static func seedHistory(backend: StoreBackend, at fileURL: URL) async throws -> [ClipItem] {
        let items = makeSeedItems()
        switch backend {
        case .file:
            let store = FileClipStore(fileURL: fileURL)
            for (index, item) in items.enumerated() {
                guard case .inserted = try await store.upsert(item) else {
                    throw ValidationError(description: "Seed item \(index) was not inserted")
                }
            }
        case .sqlite:
            let store = SQLiteClipStore(databaseURL: fileURL)
            let outcomes = try await store.upsertBatch(items)
            for (index, outcome) in outcomes.enumerated() {
                guard case .inserted = outcome else {
                    throw ValidationError(description: "SQLite seed item \(index) was not inserted")
                }
            }
            await store.close()
        }
        return items.reversed()
    }

    private static func copyStoreFiles(backend: StoreBackend, from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.copyItem(at: source, to: destination)
        if backend == .sqlite {
            for suffix in ["-wal", "-shm"] {
                let srcSidecar = URL(fileURLWithPath: source.path + suffix)
                let dstSidecar = URL(fileURLWithPath: destination.path + suffix)
                if fm.fileExists(atPath: srcSidecar.path) {
                    try fm.copyItem(at: srcSidecar, to: dstSidecar)
                }
            }
        }
    }

    private static func measureSync(
        _ name: String, backend: StoreBackend, text: String, tags: [String], historyURL: URL, history: [ClipItem]
    ) async throws -> Double {
        let directory = historyURL.deletingLastPathComponent()
        let ext = backend == .file ? "json" : "sqlite"
        let senderURL = directory.appendingPathComponent("\(name)-\(backend.rawValue)-sender.\(ext)")
        let receiverURL = directory.appendingPathComponent("\(name)-\(backend.rawValue)-receiver.\(ext)")
        try copyStoreFiles(backend: backend, from: historyURL, to: senderURL)
        try copyStoreFiles(backend: backend, from: historyURL, to: receiverURL)

        let setupStart = ContinuousClock.now
        let senderLAN = try lanTransport(deviceID: senderID)
        let receiverLAN = try lanTransport(deviceID: receiverID)
        let (deliveries, receipt) = AsyncStream<(ClipItem, SyncChannelKind)>.makeStream(bufferingPolicy: .bufferingOldest(1))
        defer { receipt.finish() }
        let receiver = coordinator(
            backend: backend, at: receiverURL, deviceID: receiverID, deviceName: "Benchmark Phone", transport: receiverLAN
        ) {
            receipt.yield(($0, $1))
        }
        let sender = coordinator(
            backend: backend, at: senderURL, deviceID: senderID, deviceName: senderName, transport: senderLAN
        )
        try await receiverLAN.start()
        try await senderLAN.start()
        await receiver.start()
        await sender.start()
        guard let port = await receiverLAN.listeningPort else {
            throw ValidationError(description: "\(name) (\(backend.rawValue)) could not start the receiver listener")
        }
        try await senderLAN.connect(host: "127.0.0.1", port: port)

        let clock = ContinuousClock()
        let readyDeadline = clock.now + .seconds(5)
        while await receiverLAN.readyConnectionCount == 0 {
            try require(clock.now < readyDeadline, "\(name) (\(backend.rawValue)) receiver did not become ready")
            await Task.yield()
        }
        var delivery = deliveries.makeAsyncIterator()
        let start = clock.now
        let report = try await sender.captureLocalText(text)
        try require(report.realtimeChannelUsed == .lan && report.realtimeChannelsUsed == [.lan] && !report.archivedToCloudKit,
                    "\(name) (\(backend.rawValue)) did not report LAN delivery")
        guard let (received, channel) = await delivery.next(), channel == .lan else {
            throw ValidationError(description: "\(name) (\(backend.rawValue)) did not receive a LAN notification")
        }
        let sentItems = try await sender.recentItems(limit: readLimit)
        let receivedItems = try await receiver.recentItems(limit: readLimit)
        let end = clock.now
        let elapsed = start.duration(to: end)
        await sender.stop()
        await receiver.stop()

        let captured = report.item
        let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        let reopenedSender = try await reopenList(backend: backend, at: senderURL)
        let reopenedReceiver = try await reopenList(backend: backend, at: receiverURL)
        try require(!history.contains { $0.id == captured.id }, "\(name) (\(backend.rawValue)) reused a seed item ID")
        let observedItems = [captured, sentItems.first, receivedItems.first, received,
                             reopenedSender.first, reopenedReceiver.first]
        for item in observedItems {
            try require(item?.id == captured.id && item?.kind == .text && item?.text == text && item?.tags == tags &&
                        item?.contentHash == hash && item?.originDeviceID == senderID && item?.originDeviceName == senderName,
                        "\(name) (\(backend.rawValue)) captured, notified, or persisted the wrong item")
        }
        for items in [sentItems, receivedItems] {
            try require(items.count == readLimit && items.dropFirst().elementsEqual(history.prefix(readLimit - 1)),
                        "\(name) (\(backend.rawValue)) returned a different seeded history")
        }
        for items in [reopenedSender, reopenedReceiver] {
            try require(items.dropFirst().elementsEqual(history.dropLast()),
                        "\(name) (\(backend.rawValue)) persisted a different history")
        }

        let ms = millisecondsValue(elapsed)
        print("\(name) store=\(backend.rawValue) ms=\(formatMs(ms)) captures=1 payload_bytes=\(text.utf8.count) writes=2 delivered=1 " +
              "recent_calls=2 items=\(sentItems.count + receivedItems.count) " +
              "setup_ms=\(formatMs(millisecondsValue(setupStart.duration(to: start)))) " +
              "with_setup_ms=\(formatMs(millisecondsValue(setupStart.duration(to: end))))")
        return ms
    }

    private static func reopenList(backend: StoreBackend, at url: URL) async throws -> [ClipItem] {
        switch backend {
        case .file:
            return try await FileClipStore(fileURL: url).list()
        case .sqlite:
            let store = SQLiteClipStore(databaseURL: url)
            // Force a separate SQLite connection, even when the process has a matching shared snapshot.
            _ = try await store.journalMode()
            let items = try await store.list()
            await store.close()
            return items
        }
    }

    private static func measureReads(
        backend: StoreBackend, historyURL: URL, history: [ClipItem]
    ) async throws -> (warmMs: Double, firstReadMs: Double) {
        let warm = coordinator(backend: backend, at: historyURL)
        let expected = Array(history.prefix(readLimit))
        let initial = try await warm.recentItems(limit: readLimit)
        try require(initial == expected, "Warm-up read (\(backend.rawValue)) returned a different history")
        let fresh = (0..<readIterations).map { _ in coordinator(backend: backend, at: historyURL) }

        let warmMs = try await measureReadBatch("recent_warm", backend: backend, expected: expected) { _ in warm }
        let firstReadMs = try await measureReadBatch("recent_first_read", backend: backend, expected: expected) { fresh[$0] }
        return (warmMs, firstReadMs)
    }

    private static func measureReadBatch(
        _ name: String, backend: StoreBackend, expected: [ClipItem], coordinatorAt: (Int) -> SyncCoordinator
    ) async throws -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        var itemCount = 0
        for index in 0..<readIterations {
            let items = try await coordinatorAt(index).recentItems(limit: readLimit)
            try require(items.count == expected.count && items.first == expected.first && items.last == expected.last,
                        "\(name) (\(backend.rawValue)) returned a different history on read \(index)")
            itemCount += items.count
        }
        let elapsed = start.duration(to: clock.now)
        let ms = millisecondsValue(elapsed)
        print("\(name) store=\(backend.rawValue) ms=\(formatMs(ms)) calls=\(readIterations) items=\(itemCount) limit=\(readLimit)")
        return ms
    }

    private static func measureTokenSelection() throws {
        let csv = (0..<96).map { "record-\($0),sensor-west,2026-01-10,sample-ok\n" }.joined()
        let base64 = Data(csv.utf8.prefix(3072)).base64EncodedString()
        let text = "data:application/octet-stream;base64," + base64
        _ = TextTokenizer.tokenize("订单 SF1482930412 发往 team@example.com")
        let start = ContinuousClock.now
        let url = TextTokenizer.isSingleURL(text)
        let multipleLines = TextTokenizer.supportsLineMode(for: text)
        let tokens = TextTokenizer.tokenize(text, mode: .smart, preferURLBreakdown: url)
        let selection = TextTokenizer.assemble(tokens: tokens, selectedIndices: Set(tokens.indices), originalText: text)
        let ms = millisecondsValue(start.duration(to: .now))
        try require(!url && !multipleLines && selection == text && text.utf8.count == 4133,
                    "Big Bang failed to reconstruct the data URI")
        try require(!tokens.isEmpty && tokens.allSatisfy { text[$0.range] == $0.text }, "Invalid token ranges")
        let parts = tokens.map { "\($0.kind.rawValue):\($0.text):\($0.hasLineBreakAfter)" }.joined(separator: "|")
        let digest = ClipItem.computeHash(kind: .text, text: parts, payloadData: nil)
        print("big_bang ms=\(formatMs(ms)) payload_bytes=\(text.utf8.count) tokens=\(tokens.count) digest=\(digest)")
    }

    private static func measureSearch(historyURL: URL, history: [ClipItem]) async throws {
        let reader = coordinator(backend: .sqlite, at: historyURL)
        let expected = history.filter { $0.text?.contains("report") == true }
        let initial = try await reader.recentItems(limit: 500, query: "report")
        try require(!expected.isEmpty && initial == expected, "Unexpected search results")
        let start = ContinuousClock.now
        for _ in 0..<readIterations {
            let rows = try await reader.recentItems(limit: 500, query: "report")
            try require(rows == expected, "Repeated search returned a different history")
        }
        let ms = millisecondsValue(start.duration(to: .now))
        print("search_warm store=sqlite ms=\(formatMs(ms)) calls=\(readIterations) hits=\(expected.count)")
    }

    // MARK: - Core Compute Microbenchmarks

    private static func runCoreComputeMicrobenchmarks(base6416K: String) throws {
        let clock = ContinuousClock()
        let passphrase = "clipnest-benchmark-passphrase-2026"
        let salt = Data(repeating: 0x5A, count: E2EECrypto.kdf2SaltByteCount)

        // 1. argon2id_v2 (m=65536, t=3, p=1 — 1 iteration)
        let argonStart = clock.now
        let (argonKey, argonSalt) = try E2EECrypto.deriveMasterKeyV2(
            fromPassphrase: passphrase,
            salt: salt,
            memoryKiB: 65_536,
            iterations: 3,
            parallelism: 1
        )
        let argonMs = millisecondsValue(argonStart.duration(to: clock.now))
        try require(argonKey.bitCount == 256 && argonSalt == salt, "argon2id_v2 returned invalid key")
        print("micro_argon2id_v2 ms=\(formatMs(argonMs)) iterations=1 m_kib=65536 t=3 p=1")

        // 2. pbkdf2_v1 (600,000 iterations — 1 iteration)
        let pbkdf2Start = clock.now
        let pbkdf2Key = try E2EECrypto.deriveMasterKeyData(
            fromPassphrase: passphrase,
            iterations: E2EECrypto.passphrasePBKDF2Iterations
        )
        let pbkdf2Ms = millisecondsValue(pbkdf2Start.duration(to: clock.now))
        try require(pbkdf2Key.count == 32, "pbkdf2_v1 returned invalid key")
        print("micro_pbkdf2_v1 ms=\(formatMs(pbkdf2Ms)) iterations=1 rounds=\(E2EECrypto.passphrasePBKDF2Iterations)")

        // 3. aes_gcm_16k_x500 (500x Seal+Open of 16 KiB payload)
        let crypto = benchmarkCrypto()
        let payload16K = Data(base6416K.utf8)
        try require(payload16K.count == 16_384, "Expected 16 KiB payload for AES-GCM benchmark")
        let aad = E2EECrypto.blobAAD(roomID: "benchmark-room", blobID: "blob-16k")
        let aesIterations = 500
        let aesStart = clock.now
        var totalOpenedBytes = 0
        for _ in 0..<aesIterations {
            let sealed = try crypto.sealBlob(payload16K, authenticating: aad)
            let opened = try crypto.openBlob(sealed, authenticating: aad)
            totalOpenedBytes += opened.count
        }
        let aesMs = millisecondsValue(aesStart.duration(to: clock.now))
        try require(totalOpenedBytes == aesIterations * payload16K.count, "aes_gcm_16k_x500 byte count mismatch")
        print("micro_aes_gcm_16k_x500 ms=\(formatMs(aesMs)) iterations=\(aesIterations) payload_bytes=\(payload16K.count)")

        // 4. classify_text_x2000 (2000x mixed URL/email/color/code/text classifications)
        let classifySamples = [
            "https://example.com/docs/clipnest?utm_source=bench&section=42",
            "Please send the final invoice to billing-team@example.org before Friday.",
            "#3B82F6",
            "847291",
            "Plain clipboard note without links, colors, codes, or addresses for baseline scanning.",
        ]
        let classifyIterations = 2_000
        let classifyStart = clock.now
        var tagAccumulator = 0
        for i in 0..<classifyIterations {
            let result = ContentClassifier.classify(text: classifySamples[i % classifySamples.count])
            tagAccumulator += result.tags.count
        }
        let classifyMs = millisecondsValue(classifyStart.duration(to: clock.now))
        try require(tagAccumulator == (classifyIterations / 5) * 4, "classify_text_x2000 tag count mismatch: \(tagAccumulator)")
        print("micro_classify_text_x2000 ms=\(formatMs(classifyMs)) iterations=\(classifyIterations) tags=\(tagAccumulator)")

        // 5. content_hash_16k_x1000 (1000x SHA-256 contentHash of 16 KiB text)
        let hashSamples = (0..<8).map { idx in
            "\(idx)" + String(base6416K.dropFirst())
        }
        let hashIterations = 1_000
        let hashStart = clock.now
        var hashByteAccumulator = 0
        for i in 0..<hashIterations {
            let digest = ClipItem.computeHash(kind: .text, text: hashSamples[i & 7], payloadData: nil)
            hashByteAccumulator += digest.utf8.count
        }
        let hashMs = millisecondsValue(hashStart.duration(to: clock.now))
        try require(hashByteAccumulator == hashIterations * 64, "content_hash_16k_x1000 digest length mismatch")
        print("micro_content_hash_16k_x1000 ms=\(formatMs(hashMs)) iterations=\(hashIterations) payload_bytes=\(base6416K.utf8.count)")
    }

    private static func coordinator(
        backend: StoreBackend,
        at fileURL: URL, deviceID: String = "benchmark-reader", deviceName: String = "Benchmark Reader",
        transport: LANTransport? = nil, onReceive: (@Sendable (ClipItem, SyncChannelKind) async -> Void)? = nil
    ) -> SyncCoordinator {
        let store: any ClipStore = switch backend {
        case .file:
            FileClipStore(fileURL: fileURL)
        case .sqlite:
            SQLiteClipStore(databaseURL: fileURL)
        }
        return SyncCoordinator(
            deviceID: deviceID, deviceName: deviceName, store: store,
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

    private static func millisecondsValue(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    private static func formatMs(_ ms: Double) -> String {
        String(format: "%.3f", ms)
    }
}
