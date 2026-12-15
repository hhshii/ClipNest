import Foundation

public enum AppGroupConfig {
    /// Update bundle prefix once finalized in Apple Developer Portal.
    public static let appGroupID = "group.com.clipnest.shared"
    public static let iCloudContainerID = "iCloud.com.clipnest.app"
    public static let keychainService = "com.clipnest.e2ee"
    public static let bonjourServiceType = "_clipnest._tcp"
    public static let storeFileName = "clips-v1.json"

    public static func sharedStoreURL() -> URL {
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return containerURL.appendingPathComponent(storeFileName)
        }
        let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return fallbackDir
            .appendingPathComponent("ClipNest", isDirectory: true)
            .appendingPathComponent(storeFileName)
    }
}
