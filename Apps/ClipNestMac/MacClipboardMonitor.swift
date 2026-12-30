import AppKit
import ClipNestCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CapturedMacMedia: Sendable {
    let data: Data, thumbnailData: Data?, fileName: String, mimeType: String
}

/// Keep the original image available immediately. Older paste destinations may
/// request TIFF, which can cost much more to produce than the original transfer.
private final class TIFFProvider: NSObject, NSPasteboardItemDataProvider {
    let data: Data

    init(data: Data) { self.data = data }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .tiff, let tiff = NSImage(data: data)?.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
    }
}

/// Polls `NSPasteboard.general.changeCount` on macOS for text, images, and copied video files,
/// while skipping concealed/transient items written by password managers.
@MainActor
final class MacClipboardMonitor {
    private enum CaptureKind: Sendable { case image, video }
    private enum ImageInput: Sendable { case fileURL(URL), data(Data), cgImage(CGImage) }

    nonisolated private static let maxVideoBytes = 50 * 1024 * 1024, maxImageBytes = 25 * 1024 * 1024
    nonisolated private static let jpegQualities: [Double] = [0.85, 0.72, 0.55, 0.35]
    nonisolated private static let thumbnailMaxPixels = 240, thumbnailQuality = 0.65

    static let clipNestInternalType = NSPasteboard.PasteboardType("app.fawen.clipnest.internal")
    private static let ignoredTypes = Set(ClipItem.protectedPasteboardTypes.map { NSPasteboard.PasteboardType($0) })
    private static let concealedTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"), .init("com.agilebits.onepassword"),
    ]
    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .init("public.jpeg"), .init("public.heic"), .tiff]
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "webp", "gif"]

    /// `Bool` is `true` when the user explicitly pushed the pasteboard instead of auto-capturing.
    var onLocalCopy: ((String, Bool) -> Void)?
    var onLocalImageCopy: ((CapturedMacMedia, Bool) -> Void)?
    var onLocalVideoCopy: ((CapturedMacMedia, Bool) -> Void)?
    var onManualCaptureFailed: ((String) -> Void)?

    private let pasteboard: NSPasteboard
    private var timer: Timer?
    private var fixedInterval: TimeInterval?
    private var lastChangeCount: Int
    private var lastActivity = ContinuousClock.now
    private var retry: Task<Void, Never>?
    private var processingMedia: Task<Void, Never>?
    private var currentStamp: String?
    private var isProtected = false
    private(set) var generation: UInt64 = 0
    private(set) var captureInProgress = false
    private(set) var lastExternalChange: Date?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        lastChangeCount = pasteboard.changeCount
    }

    var changeCount: Int { pasteboard.changeCount }
    var automaticReadDenied: Bool {
        if #available(macOS 15.4, *) { return pasteboard.accessBehavior == .alwaysDeny }
        return false
    }

    func markCurrentPasteboardHandled() {
        generation &+= 1
        retry?.cancel()
        processingMedia?.cancel()
        retry = nil
        processingMedia = nil
        lastChangeCount = changeCount
        currentStamp = nil
        isProtected = false
        captureInProgress = false
    }

    @discardableResult
    func writeTextLocally(_ text: String) -> Bool {
        let item = NSPasteboardItem()
        return item.setString(text, forType: .string) && writeLocally(item)
    }

    @discardableResult
    func writeMediaLocally(imageData: Data?, fileURL: URL) -> Bool {
        let item = NSPasteboardItem()
        if let imageData {
            guard let type = ClipImageEncoding.pasteboardType(for: imageData),
                  item.setData(imageData, forType: .init(type.identifier)) else { return false }
            if type != .tiff { item.setDataProvider(TIFFProvider(data: imageData), forTypes: [.tiff]) }
        }
        guard fileURL.isFileURL, item.setString(fileURL.absoluteString, forType: .fileURL) else { return false }
        return writeLocally(item)
    }

    private func writeLocally(_ item: NSPasteboardItem) -> Bool {
        guard item.setData(Data([1]), forType: Self.clipNestInternalType) else { return false }
        let count = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]), pasteboard.changeCount == count else { return false }
        markCurrentPasteboardHandled()
        return true
    }

    func start(interval: TimeInterval? = nil) {
        guard timer == nil else { return }
        fixedInterval = interval
        let changedDuringLaunch = generation == 0 && changeCount != lastChangeCount
        if !changedDuringLaunch { markCurrentPasteboardHandled() }
        lastActivity = .now
        scheduleTimer()
        if changedDuringLaunch { checkPasteboard() }
    }

    private func scheduleTimer() {
        let interval = fixedInterval ?? adaptiveInterval
        guard interval != timer?.timeInterval else { return }
        timer?.invalidate()
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                self.checkPasteboard()
                if self.fixedInterval == nil { self.scheduleTimer() }
            }
        }
        next.tolerance = interval <= 0.1 ? 0.008 : 0.08
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private var adaptiveInterval: TimeInterval {
        if ContinuousClock.now - lastActivity < .seconds(8) { return 0.1 }
        if let anyInput = CGEventType(rawValue: UInt32.max),
           CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < 8 {
            lastActivity = .now
            return 0.1
        }
        return 0.4
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        markCurrentPasteboardHandled()
    }

    /// A fresh LAN request can arrive before the next timer tick, or during an image conversion.
    func latestCopyStamp() async -> String? {
        let deadline = ContinuousClock.now + .seconds(1)
        while !Task.isCancelled {
            checkPasteboard()
            guard lastChangeCount == changeCount else { return nil }
            if !captureInProgress { return currentStamp }
            guard ContinuousClock.now < deadline else { break }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return nil
    }

    func isCurrent(_ token: UInt64) -> Bool {
        generation == token && changeCount == lastChangeCount
    }

    func beginHistoryCopy() {
        markCurrentPasteboardHandled()
        captureInProgress = true
    }

    func finishCapture(_ token: UInt64, stamp: String?) {
        guard isCurrent(token) else { return }
        currentStamp = stamp
        captureInProgress = false
    }

    @discardableResult
    func captureCurrentPasteboardNow() -> Bool {
        readChange(isManual: true)
    }

    @discardableResult
    func checkPasteboard() -> Bool {
        guard timer != nil, changeCount != lastChangeCount else { return false }
        _ = readChange(isManual: false)
        return true
    }

    func canReplaceClipboard(expectedCount: Int) -> Bool {
        guard changeCount == expectedCount else { return false }
        if changeCount != lastChangeCount {
            if timer != nil { checkPasteboard() }
            else {
                markCurrentPasteboardHandled()
                lastExternalChange = Date()
            }
            return false
        }
        return !captureInProgress && !isProtected && pasteboard.types?.contains(where: Self.concealedTypes.contains) != true
    }

    private func readChange(isManual: Bool) -> Bool {
        markCurrentPasteboardHandled()
        lastExternalChange = Date()
        lastActivity = .now
        guard isManual || !automaticReadDenied else { return false }
        captureInProgress = true
        // Some writers clear first, then supply the types without changing ownership again.
        if pasteboard.types?.isEmpty != false {
            let token = generation
            retry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
                guard let self, isCurrent(token) else { return }
                if !processPasteboard(pasteboard, isManual: isManual) {
                    captureInProgress = false
                    if isManual { onManualCaptureFailed?("当前剪贴板没有可同步的内容") }
                }
            }
            return true
        }
        guard processPasteboard(pasteboard, isManual: isManual) else {
            captureInProgress = false
            return false
        }
        return true
    }

    private func processPasteboard(_ pb: NSPasteboard, isManual: Bool) -> Bool {
        guard let types = pb.types, !types.isEmpty else { return false }
        if types.contains(where: Self.ignoredTypes.contains) {
            isProtected = types.contains(where: Self.concealedTypes.contains)
            return false
        }
        let text = types.contains(.string) ? pb.string(forType: .string) : nil
        if let text, ClipItem.isExcludedSecretText(text) { isProtected = true; return false }
        guard pb.changeCount == lastChangeCount else { return false }

        if types.contains(.fileURL),
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let firstURL = urls.first {
            let ext = firstURL.pathExtension.lowercased()
            if Self.videoExtensions.contains(ext) {
                dispatchMedia(.video, isManual: isManual) { await Self.processVideoFile(at: firstURL) }
                return true
            }
            if Self.imageExtensions.contains(ext) {
                let name = firstURL.lastPathComponent
                dispatchMedia(.image, isManual: isManual) { Self.processImage(.fileURL(firstURL), preferredName: name) }
                return true
            }
        }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onLocalCopy?(text, isManual)
            return true
        }
        for type in Self.imageTypes where types.contains(type) {
            if let raw = pb.data(forType: type), !raw.isEmpty {
                dispatchMedia(.image, isManual: isManual) { Self.processImage(.data(raw), preferredName: "image.jpg") }
                return true
            }
        }
        if NSImage.canInit(with: pb),
           let cgImage = NSImage(pasteboard: pb)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            dispatchMedia(.image, isManual: isManual) { Self.processImage(.cgImage(cgImage), preferredName: "image.jpg") }
            return true
        }
        return false
    }

    private func dispatchMedia(_ kind: CaptureKind, isManual: Bool, work: @escaping @Sendable () async -> CapturedMacMedia?) {
        let token = generation
        processingMedia = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let media = await work()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.isCurrent(token) else { return }
                guard let media else {
                    self.captureInProgress = false
                    if isManual { self.onManualCaptureFailed?(kind == .video ? "无法读取该视频，或视频超过 50 MB" : "无法读取剪贴板中的图片") }
                    return
                }
                if kind == .video { self.onLocalVideoCopy?(media, isManual) } else { self.onLocalImageCopy?(media, isManual) }
            }
        }
    }

    nonisolated private static func processVideoFile(at url: URL) async -> CapturedMacMedia? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile != false, let size = values.fileSize, size > 0, size <= maxVideoBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        let mime = url.pathExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"
        return CapturedMacMedia(data: data, thumbnailData: await ClipImageEncoding.videoThumbnail(for: url), fileName: url.lastPathComponent, mimeType: mime)
    }

    nonisolated private static func processImage(_ input: ImageInput, preferredName: String) -> CapturedMacMedia? {
        autoreleasepool {
            let original: Data?
            switch input {
            case let .fileURL(url):
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { return nil }
                original = size <= maxImageBytes ? try? Data(contentsOf: url) : nil
            case let .data(data): original = data
            case .cgImage: original = nil
            }
            if let original, let image = ClipImageEncoding.originalImage(original, fileName: preferredName) {
                return CapturedMacMedia(data: image.data, thumbnailData: image.thumbnail, fileName: image.fileName, mimeType: image.mimeType)
            }
            let source: CGImageSource? = switch input {
            case let .fileURL(url): CGImageSourceCreateWithURL(url as CFURL, nil)
            case let .data(data): CGImageSourceCreateWithData(data as CFData, nil)
            case .cgImage: nil
            }
            let cgImage: CGImage
            var orientation: UInt32?
            if case let .cgImage(image) = input {
                cgImage = image
            } else {
                guard let source,
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
                if width > 20_000_000 / height {
                    guard let scaled = ClipImageEncoding.thumbnail(from: source, maxPixelSize: 4096) else { return nil }
                    cgImage = scaled
                } else {
                    guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                    orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
                    cgImage = decoded
                }
            }
            guard !Task.isCancelled else { return nil }
            let opaque = ClipImageEncoding.flattenedOntoWhite(cgImage)
            guard let jpeg = jpegQualities.lazy.compactMap({ ClipImageEncoding.jpegData(from: opaque, quality: $0, orientation: orientation) }).first(where: { $0.count <= maxImageBytes }) else { return nil }
            let thumb = (source ?? CGImageSourceCreateWithData(jpeg as CFData, nil))
                .flatMap { ClipImageEncoding.thumbnail(from: $0, maxPixelSize: thumbnailMaxPixels) }
                .flatMap { ClipImageEncoding.jpegData(from: $0, quality: thumbnailQuality) }
            let stem = URL(fileURLWithPath: preferredName).deletingPathExtension().lastPathComponent
            return CapturedMacMedia(data: jpeg, thumbnailData: thumb, fileName: "\(stem.isEmpty ? "image" : stem).jpg", mimeType: "image/jpeg")
        }
    }
}
