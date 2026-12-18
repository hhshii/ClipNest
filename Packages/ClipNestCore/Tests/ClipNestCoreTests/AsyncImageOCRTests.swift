@testable import ClipNestCore
import CryptoKit
import Foundation
import Testing
#if canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
#endif

private actor AsyncOCRMockTransport: SyncTransport {
    nonisolated let channel: SyncChannelKind
    var available: Bool
    private(set) var sentEnvelopes: [SyncEnvelope] = []
    private var continuation: AsyncStream<SyncEnvelope>.Continuation?
    private var stream: AsyncStream<SyncEnvelope>?

    init(channel: SyncChannelKind, available: Bool = true) {
        self.channel = channel
        self.available = available
    }

    func isAvailable() async -> Bool { available }
    func start() async throws { ensureStream() }
    func stop() async { continuation?.finish() }

    func send(_ envelope: SyncEnvelope) async throws {
        sentEnvelopes.append(envelope)
    }

    func incomingStream() async -> AsyncStream<SyncEnvelope> {
        ensureStream()
        return stream!
    }

    private func ensureStream() {
        if stream == nil {
            let (s, c) = AsyncStream<SyncEnvelope>.makeStream()
            stream = s
            continuation = c
        }
    }
}

private actor EventCollector {
    private(set) var events: [SyncDiagnosticEvent] = []
    private var waiters: [(UUID, CheckedContinuation<SyncDiagnosticEvent?, Never>)] = []

    func record(_ event: SyncDiagnosticEvent) {
        events.append(event)
        if case .ocrCompleted(let itemID) = event {
            var remaining: [(UUID, CheckedContinuation<SyncDiagnosticEvent?, Never>)] = []
            for waiter in waiters {
                if waiter.0 == itemID {
                    waiter.1.resume(returning: event)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
        }
    }

    func waitForOCRCompleted(itemID: UUID, timeout: Duration = .seconds(10)) async -> SyncDiagnosticEvent? {
        if let existing = events.first(where: { $0 == .ocrCompleted(itemID: itemID) }) {
            return existing
        }
        return await withTaskGroup(of: SyncDiagnosticEvent?.self) { group in
            group.addTask {
                await self.registerWaiter(for: itemID)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func registerWaiter(for itemID: UUID) async -> SyncDiagnosticEvent? {
        if let existing = events.first(where: { $0 == .ocrCompleted(itemID: itemID) }) {
            return existing
        }
        return await withCheckedContinuation { continuation in
            waiters.append((itemID, continuation))
        }
    }
}

private actor OCRGate {
    private var started = false
    private var cancelled = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func markCancelled() {
        cancelled = true
        release()
    }

    func wasCancelled() -> Bool {
        cancelled
    }

    func waitUntilReleased() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@Suite("Async Image OCR Tests")
struct AsyncImageOCRTests {
    @Test("ClipItem.matchesMediaHash succeeds before and after local OCR attachment")
    func matchesMediaHashBeforeAndAfterOCR() {
        let imageBytes = Data("synthetic-image-bytes-12345".utf8)
        let baseHash = ClipItem.computeHash(kind: .image, text: nil, payloadData: imageBytes)

        var item = ClipItem(
            kind: .image,
            text: nil,
            payloadData: nil,
            mediaFileName: "clip.png",
            mediaMimeType: "image/png",
            mediaByteSize: imageBytes.count,
            contentHash: baseHash,
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )

        #expect(item.matchesMediaHash(imageBytes) == true)
        #expect(item.matchesMediaHash(Data("tampered".utf8)) == false)

        // Attach local OCR text while keeping contentHash unchanged.
        item.text = "Recognized OCR Text"
        #expect(item.contentHash == baseHash)
        #expect(item.matchesMediaHash(imageBytes) == true)
        #expect(item.matchesMediaHash(Data("tampered".utf8)) == false)

        // Legacy image item whose contentHash was computed with text still matches.
        let legacyText = "Legacy OCR"
        let legacyItem = ClipItem(
            kind: .image,
            text: legacyText,
            payloadData: nil,
            contentHash: ClipItem.computeHash(kind: .image, text: legacyText, payloadData: imageBytes),
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )
        #expect(legacyItem.matchesMediaHash(imageBytes) == true)

        // Non-image media does not ignore text differences.
        let videoBytes = Data("video-bytes".utf8)
        var videoItem = ClipItem(
            kind: .video,
            text: nil,
            payloadData: nil,
            contentHash: ClipItem.computeHash(kind: .video, text: nil, payloadData: videoBytes),
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )
        #expect(videoItem.matchesMediaHash(videoBytes) == true)
        videoItem.text = "Mutated"
        #expect(videoItem.matchesMediaHash(videoBytes) == false)
    }

    @Test("SQLiteClipStore.attachLocalOCRText updates FTS5, invalidates warm snapshot, preserves hash/order, and enforces guards")
    func sqliteAttachLocalOCRTextSemantics() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-async-ocr-sqlite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("clips.sqlite"))
        let imageBytes = Data("fake-png-bytes".utf8)
        let expectedHash = ClipItem.computeHash(kind: .image, text: nil, payloadData: imageBytes)
        let originalUpdatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let originalHLC = "1700000000000-0001-mac1"

        let imageItem = ClipItem(
            kind: .image,
            text: nil,
            payloadData: nil,
            mediaFileName: "receipt.png",
            mediaMimeType: "image/png",
            mediaByteSize: imageBytes.count,
            contentHash: expectedHash,
            originDeviceID: "mac-1",
            originDeviceName: "Mac",
            createdAt: originalUpdatedAt,
            updatedAt: originalUpdatedAt,
            hlcTimestamp: originalHLC
        )
        _ = try await store.upsert(imageItem)

        // Populate warmSnapshot before attaching OCR text.
        let beforeList = try await store.list()
        #expect(beforeList.count == 1)
        #expect(beforeList[0].text == nil)

        // Refuses empty/whitespace and secret text.
        #expect(try await store.attachLocalOCRText(id: imageItem.id, expectedContentHash: expectedHash, recognizedText: "   \n\t  ") == nil)
        #expect(try await store.attachLocalOCRText(id: imageItem.id, expectedContentHash: expectedHash, recognizedText: "clipnest-key:supersecret") == nil)
        #expect(try await store.attachLocalOCRText(id: imageItem.id, expectedContentHash: "wrong-hash", recognizedText: "Invoice 9981") == nil)

        // Attaches OCR text cleanly.
        let updated = try #require(
            try await store.attachLocalOCRText(
                id: imageItem.id,
                expectedContentHash: expectedHash,
                recognizedText: "Invoice Quantum9981 Total"
            )
        )
        #expect(updated.text == "Invoice Quantum9981 Total")
        #expect(updated.contentHash == expectedHash)
        #expect(updated.updatedAt == originalUpdatedAt)
        #expect(updated.hlcTimestamp == originalHLC)

        // Warm snapshot was invalidated, so unfiltered list reflects the attached OCR text.
        let afterList = try await store.list()
        #expect(afterList.first?.text == "Invoice Quantum9981 Total")

        // FTS5 search now finds the image item by recognized OCR token.
        let ftsMatches = try await store.list(query: "Quantum9981")
        #expect(ftsMatches.map(\.id) == [imageItem.id])

        // Refuses overwriting existing non-empty OCR text.
        #expect(try await store.attachLocalOCRText(id: imageItem.id, expectedContentHash: expectedHash, recognizedText: "Different Text") == nil)

        // Refuses non-image items.
        let videoItem = ClipItem(
            kind: .video,
            text: nil,
            contentHash: ClipItem.computeHash(kind: .video, text: nil, payloadData: Data("vid".utf8)),
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )
        _ = try await store.upsert(videoItem)
        #expect(try await store.attachLocalOCRText(id: videoItem.id, expectedContentHash: videoItem.contentHash, recognizedText: "Video Caption") == nil)

        // Refuses deleted items.
        let deletedImage = ClipItem(
            kind: .image,
            text: nil,
            contentHash: ClipItem.computeHash(kind: .image, text: nil, payloadData: Data("del-img".utf8)),
            originDeviceID: "mac-1",
            originDeviceName: "Mac"
        )
        _ = try await store.upsert(deletedImage)
        try await store.delete(id: deletedImage.id)
        #expect(try await store.attachLocalOCRText(id: deletedImage.id, expectedContentHash: deletedImage.contentHash, recognizedText: "Deleted OCR") == nil)

        // Refuses expired items.
        let expiredImage = ClipItem(
            kind: .image,
            text: nil,
            contentHash: ClipItem.computeHash(kind: .image, text: nil, payloadData: Data("exp-img".utf8)),
            originDeviceID: "mac-1",
            originDeviceName: "Mac",
            expiresAt: Date().addingTimeInterval(0.05)
        )
        _ = try await store.upsert(expiredImage)
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await store.attachLocalOCRText(id: expiredImage.id, expectedContentHash: expiredImage.contentHash, recognizedText: "Expired OCR") == nil)
    }

    @Test("InMemoryClipStore and FileClipStore support attachLocalOCRText consistently")
    func memoryAndFileStoreAttachLocalOCRText() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-async-ocr-stores-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stores: [any ClipStore] = [
            InMemoryClipStore(),
            FileClipStore(fileURL: tempDir.appendingPathComponent("clips.json")),
        ]

        for store in stores {
            let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: Data("img-bytes".utf8))
            let item = ClipItem(
                kind: .image,
                text: nil,
                contentHash: hash,
                originDeviceID: "mac-1",
                originDeviceName: "Mac"
            )
            _ = try await store.upsert(item)

            #expect(try await store.attachLocalOCRText(id: item.id, expectedContentHash: hash, recognizedText: "clipnest-pair://secret") == nil)
            let updated = try #require(
                try await store.attachLocalOCRText(id: item.id, expectedContentHash: hash, recognizedText: "NebulaReceipt42")
            )
            #expect(updated.text == "NebulaReceipt42")
            #expect(updated.contentHash == hash)

            let matches = try await store.list(limit: nil, query: "NebulaReceipt42", pinnedOnly: false, originDeviceID: nil)
            #expect(matches.map(\.id) == [item.id])

            #expect(try await store.attachLocalOCRText(id: item.id, expectedContentHash: hash, recognizedText: "Overwrite") == nil)
        }
    }

    #if canImport(Vision) && canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
    @Test("captureLocalImage dispatches immediately with text == nil and populates OCR text asynchronously via .ocrCompleted")
    func captureLocalImageDispatchesImmediatelyThenCompletesOCRAsynchronously() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-async-ocr-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngData = try renderTextPNG(
            lines: ["CLIPNEST ASYNC 2026", "HELLO OCR"],
            width: 960,
            height: 280
        )

        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: SymmetricKey(size: .bits256)))
        let store = SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("clips.sqlite"))
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("media", isDirectory: true))
        let lan = AsyncOCRMockTransport(channel: .lan, available: true)
        let collector = EventCollector()

        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "MacBook",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto,
            lanTransport: lan
        )
        await coordinator.setOnDiagnosticEvent { event in
            await collector.record(event)
        }

        let expectedHash = ClipItem.computeHash(kind: .image, text: nil, payloadData: pngData)
        let report = try await coordinator.captureLocalImage(
            pngData,
            fileName: "async-ocr.png",
            mimeType: "image/png"
        )

        // Dispatched immediately with nil OCR text and stable image-only contentHash.
        #expect(report.item.text == nil)
        #expect(report.item.contentHash == expectedHash)
        #expect(report.realtimeChannelUsed == .lan)

        let sent = await lan.sentEnvelopes
        #expect(sent.count == 1)
        let wireItem = try crypto.open(envelope: sent[0])
        #expect(wireItem.id == report.item.id)
        #expect(wireItem.text == nil)
        #expect(wireItem.contentHash == expectedHash)
        #expect(wireItem.matchesMediaHash(pngData) == true)

        // Wait for background Vision OCR to finish and emit .ocrCompleted.
        let event = await collector.waitForOCRCompleted(itemID: report.item.id)
        #expect(event == .ocrCompleted(itemID: report.item.id))

        let updated = try #require(try await store.item(id: report.item.id, includeDeleted: false))
        let recognized = try #require(updated.text)
        let upper = recognized.uppercased()
        #expect(upper.contains("CLIPNEST"))
        #expect(upper.contains("2026"))
        #expect(updated.contentHash == expectedHash)
        #expect(updated.matchesMediaHash(pngData) == true)

        // FTS5 search finds the image via its newly attached OCR text.
        let searchResults = try await store.list(query: "CLIPNEST")
        #expect(searchResults.map(\.id) == [report.item.id])

        #expect(await coordinator.inFlightOCRTaskCount == 0)
        await coordinator.stop()
    }
    #endif

    @Test("SyncCoordinator.stop() cancels in-flight OCR tasks cleanly")
    func coordinatorStopCancelsInFlightOCR() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-async-ocr-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: SymmetricKey(size: .bits256)))
        let store = SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("clips.sqlite"))
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("media", isDirectory: true))
        let collector = EventCollector()
        let gate = OCRGate()

        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "MacBook",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        await coordinator.setOnDiagnosticEvent { event in
            await collector.record(event)
        }
        await coordinator.setOCRRecognizer { _ in
            await gate.markStarted()
            await withTaskCancellationHandler {
                await gate.waitUntilReleased()
            } onCancel: {
                Task { await gate.markCancelled() }
            }
            return Task.isCancelled ? nil : "Should Not Attach After Stop"
        }

        let imageData = Data("sample-image-payload".utf8)
        let report = try await coordinator.captureLocalImage(imageData, fileName: "cancel.png", mimeType: "image/png")
        #expect(report.item.text == nil)

        await gate.waitUntilStarted()
        #expect(await coordinator.inFlightOCRTaskCount == 1)

        await coordinator.stop()
        #expect(await coordinator.inFlightOCRTaskCount == 0)

        // Allow cancellation handler to propagate.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await gate.wasCancelled() == true)

        let events = await collector.events
        #expect(!events.contains(.ocrCompleted(itemID: report.item.id)))

        let stored = try #require(try await store.item(id: report.item.id, includeDeleted: false))
        #expect(stored.text == nil)
    }

    @Test("SyncCoordinator.deleteAndSync(id:) cancels the item's in-flight OCR task")
    func coordinatorDeleteCancelsInFlightOCR() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-async-ocr-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let crypto = E2EECrypto(keyProvider: InMemoryKeyProvider(key: SymmetricKey(size: .bits256)))
        let store = SQLiteClipStore(databaseURL: tempDir.appendingPathComponent("clips.sqlite"))
        let mediaStore = MediaFileStore(baseDirectory: tempDir.appendingPathComponent("media", isDirectory: true))
        let collector = EventCollector()
        let gate = OCRGate()

        let coordinator = SyncCoordinator(
            deviceID: "mac-1",
            deviceName: "MacBook",
            store: store,
            mediaStore: mediaStore,
            crypto: crypto
        )
        await coordinator.setOnDiagnosticEvent { event in
            await collector.record(event)
        }
        await coordinator.setOCRRecognizer { _ in
            await gate.markStarted()
            await withTaskCancellationHandler {
                await gate.waitUntilReleased()
            } onCancel: {
                Task { await gate.markCancelled() }
            }
            return "Late OCR Result"
        }

        let report = try await coordinator.captureLocalImage(Data("delete-me-img".utf8), fileName: "del.png", mimeType: "image/png")
        await gate.waitUntilStarted()
        #expect(await coordinator.inFlightOCRTaskCount == 1)

        try await coordinator.deleteAndSync(id: report.item.id)
        #expect(await coordinator.inFlightOCRTaskCount == 0)

        try await Task.sleep(for: .milliseconds(50))
        #expect(await gate.wasCancelled() == true)

        let events = await collector.events
        #expect(!events.contains(.ocrCompleted(itemID: report.item.id)))
        #expect(try await store.item(id: report.item.id, includeDeleted: false) == nil)
    }

    #if canImport(Vision) && canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
    private func renderTextPNG(lines: [String], width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 56, nil)
        let textColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor,
        ]

        context.textMatrix = .identity
        let lineSpacing: CGFloat = 86
        let startY = CGFloat(height) - 96

        for (index, text) in lines.enumerated() {
            let attrString = CFAttributedStringCreate(
                kCFAllocatorDefault,
                text as CFString,
                attributes as CFDictionary
            )!
            let ctLine = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: 48, y: startY - CGFloat(index) * lineSpacing)
            CTLineDraw(ctLine, context)
        }

        guard let cgImage = context.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }
    #endif
}
