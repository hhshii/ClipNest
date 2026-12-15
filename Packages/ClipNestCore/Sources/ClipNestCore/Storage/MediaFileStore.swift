import Foundation

/// Stores raw image/video binaries as standalone files inside the App Group container's `Media/` folder
/// so `clips-v1.json` stays tiny and extensions stay well under iOS memory limits.
public struct MediaFileStore: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL = MediaFileStore.defaultDirectory()) {
        self.baseDirectory = baseDirectory
    }

    public static func defaultDirectory() -> URL {
        let storeDir = AppGroupConfig.sharedStoreURL().deletingLastPathComponent()
        return storeDir.appendingPathComponent("Media", isDirectory: true)
    }

    public func save(data: Data, id: UUID, fileExtension: String) throws -> String {
        let cleanedExt = fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
        let ext = cleanedExt.isEmpty ? "bin" : cleanedExt
        let fileName = "\(id.uuidString).\(ext)"
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let targetURL = baseDirectory.appendingPathComponent(fileName)
        try data.write(to: targetURL, options: .atomic)
        return fileName
    }

    public func fileURL(for fileName: String) -> URL {
        baseDirectory.appendingPathComponent(fileName)
    }

    public func loadData(fileName: String) -> Data? {
        let url = fileURL(for: fileName)
        return try? Data(contentsOf: url)
    }

    public func exists(fileName: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: fileName).path)
    }

    public func delete(fileName: String) {
        try? FileManager.default.removeItem(at: fileURL(for: fileName))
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
