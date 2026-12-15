import Foundation

public enum AppGroupConfig {
    public static let appGroupID = "group.app.fawen.clipnest.shared"
    public static let iCloudContainerID = "iCloud.app.fawen.clipnest"
    public static let keychainService = "app.fawen.clipnest.e2ee"
    public static let bonjourServiceType = "_clipnest._tcp"
    public static let storeFileName = "clips-v1.json"
    public static let defaultRelayURLString = "wss://clipnest-relay.fawen.workers.dev"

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
