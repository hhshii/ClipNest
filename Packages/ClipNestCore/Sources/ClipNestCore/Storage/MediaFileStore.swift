import Foundation

/// Stores raw image/video binaries as standalone files inside the App Group container's `Media/` folder
/// so `clips-v1.json` stays tiny and extensions stay well under iOS memory limits.
public struct MediaFileStore: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL = MediaFileStore.defaultDirectory()) {
        self.baseDirectory = baseDirectory.standardizedFileURL
    }

    public static func defaultDirectory() -> URL {
        let storeDir = AppGroupConfig.sharedStoreURL().deletingLastPathComponent()
        return storeDir.appendingPathComponent("Media", isDirectory: true)
    }

    public func save(data: Data, id: UUID, fileExtension: String) throws -> String {
        let cleanedExt = fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let ext = cleanedExt.isEmpty ? "bin" : cleanedExt
        let fileName = "\(id.uuidString).\(ext)"
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        guard let targetURL = validatedURL(for: fileName) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try data.write(to: targetURL, options: .atomic)
        return fileName
    }

    /// Returns a validated URL strictly contained within `baseDirectory` (blocks path traversal).
    public func validatedURL(for fileName: String) -> URL? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed != ".",
              trimmed != ".." else {
            return nil
        }
        let candidate = baseDirectory.appendingPathComponent(trimmed, isDirectory: false).standardizedFileURL
        let basePath = baseDirectory.path.hasSuffix("/") ? baseDirectory.path : baseDirectory.path + "/"
        guard candidate.path.hasPrefix(basePath) else {
            return nil
        }
        return candidate
    }

    public func fileURL(for fileName: String) -> URL {
        if let safe = validatedURL(for: fileName) {
            return safe
        }
        return baseDirectory.appendingPathComponent("invalid-\(UUID().uuidString).bin", isDirectory: false)
    }

    public func loadData(fileName: String) -> Data? {
        guard let url = validatedURL(for: fileName) else { return nil }
        return try? Data(contentsOf: url)
    }

    public func exists(fileName: String) -> Bool {
        guard let url = validatedURL(for: fileName) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func delete(fileName: String) {
        guard let url = validatedURL(for: fileName) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Files younger than this are never treated as orphans: a capture, a finished download, or an
    /// extension saves the file first and attaches it to its `ClipItem` a moment later.
    public static let orphanGracePeriod: TimeInterval = 10 * 60

    /// Garbage-collects media files not referenced by any retained ClipItem and older than `minimumAge`.
    public func pruneOrphans(
        keeping referencedFileNames: Set<String>,
        minimumAge: TimeInterval = MediaFileStore.orphanGracePeriod,
        now: Date = Date()
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        for url in entries where !referencedFileNames.contains(url.lastPathComponent) {
            if minimumAge > 0,
               let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(modified) < minimumAge {
                continue
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func fileExtension(for kind: ClipContentKind, mimeType: String?, fileName: String?) -> String {
        if let fileName {
            let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        if let mimeType = mimeType?.lowercased() {
            switch mimeType {
            case "video/mp4": return "mp4"
            case "video/quicktime": return "mov"
            case "video/x-m4v": return "m4v"
            case "image/png": return "png"
            case "image/heic": return "heic"
            case "image/gif": return "gif"
            case "image/jpeg": return "jpg"
            default: break
            }
        }
        switch kind {
        case .video: return "mp4"
        case .image: return "jpg"
        default: return "bin"
        }
    }
}
