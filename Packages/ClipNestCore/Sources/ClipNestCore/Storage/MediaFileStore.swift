import Foundation

public struct MediaFileStore: Sendable {
    public static let orphanGracePeriod: TimeInterval = 10 * 60
    public let baseDirectory: URL

    public init(baseDirectory: URL = MediaFileStore.defaultDirectory()) {
        self.baseDirectory = baseDirectory.standardizedFileURL
    }

    public static func defaultDirectory() -> URL {
        AppGroupConfig.sharedStoreURL().deletingLastPathComponent().appendingPathComponent("Media", isDirectory: true)
    }

    public func save(data: Data, id: UUID, fileExtension: String) throws -> String {
        let cleaned = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let fileName = "\(id.uuidString).\(cleaned.isEmpty ? "bin" : cleaned)"
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        guard let target = validatedURL(for: fileName) else { throw CocoaError(.fileWriteInvalidFileName) }
        try data.write(to: target, options: .atomic)
        return fileName
    }

    public func validatedURL(for fileName: String) -> URL? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.contains("\0"),
              trimmed != ".", trimmed != ".." else { return nil }
        // Standardizing an existing file can rewrite /private/var to /var while the base still
        // has its original spelling. Validate a single literal component and reject symlinks.
        let candidate = baseDirectory.appendingPathComponent(trimmed, isDirectory: false)
        guard candidate.lastPathComponent == trimmed,
              (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return nil }
        return candidate
    }

    public func fileURL(for fileName: String) -> URL {
        validatedURL(for: fileName) ?? baseDirectory.appendingPathComponent("invalid-\(UUID().uuidString).bin", isDirectory: false)
    }

    public func loadData(fileName: String) -> Data? {
        validatedURL(for: fileName).flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
    }
    public func exists(fileName: String) -> Bool { validatedURL(for: fileName).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    public func delete(fileName: String) { if let url = validatedURL(for: fileName) { try? FileManager.default.removeItem(at: url) } }

    public func pruneOrphans(keeping referencedFileNames: Set<String>, minimumAge: TimeInterval = MediaFileStore.orphanGracePeriod, now: Date = Date()) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in entries where !referencedFileNames.contains(url.lastPathComponent) {
            if minimumAge > 0, let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(m) < minimumAge { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func fileExtension(for kind: ClipContentKind, mimeType: String?, fileName: String?) -> String {
        if let fileName { let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased(); if !ext.isEmpty { return ext } }
        switch mimeType?.lowercased() {
        case "video/mp4": return "mp4"; case "video/quicktime": return "mov"; case "video/x-m4v": return "m4v"
        case "image/png": return "png"; case "image/heic": return "heic"; case "image/gif": return "gif"; case "image/jpeg": return "jpg"
        default: return kind == .video ? "mp4" : (kind == .image ? "jpg" : "bin")
        }
    }
}
