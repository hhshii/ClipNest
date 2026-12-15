import Foundation

public enum AppGroupConfig {
    #if os(macOS)
    public static let appGroupID = "ZT785TJU38.group.app.fawen.clipnest.shared"
    #else
    public static let appGroupID = "group.app.fawen.clipnest.shared"
    #endif
    public static let iCloudContainerID = "iCloud.app.fawen.clipnest"
    public static let keychainService = "app.fawen.clipnest.e2ee"
    public static let bonjourServiceType = "_clipnest._tcp"
    public static let storeFileName = "clips-v1.json"
    public static let defaultRelayURLString = "wss://clipnest-relay.fawen.workers.dev"

    public static func sharedStoreURL() -> URL {
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            do {
                try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
                return containerURL.appendingPathComponent(storeFileName)
            } catch {
                // Fall back to sandbox Application Support when running unentitled (e.g. CLI/tests).
            }
        }
        let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return fallbackDir
            .appendingPathComponent("ClipNest", isDirectory: true)
            .appendingPathComponent(storeFileName)
    }
}
