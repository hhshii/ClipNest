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
    public static let sqliteStoreFileName = "clips-v2.sqlite"
    public static let relayURLPlaceholder = "wss://your-relay.workers.dev"

    /// Local Debug-only default Relay URL injected via environment variable or `Config/Local.xcconfig`.
    /// Release / TestFlight / App Store builds never embed a default Relay URL.
    public static var defaultRelayURLString: String {
        #if DEBUG
        if let env = ProcessInfo.processInfo.environment["CLIPNEST_DEFAULT_RELAY_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty,
           RelayEndpoint.baseURL(from: env) != nil {
            return env
        }
        if let raw = Bundle.main.object(forInfoDictionaryKey: "CLIPNEST_DEFAULT_RELAY_URL") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$("), RelayEndpoint.baseURL(from: trimmed) != nil {
                return trimmed
            }
        }
        #endif
        return ""
    }

    public static var hasDefaultRelayURL: Bool {
        !defaultRelayURLString.isEmpty
    }

    public static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        #if os(macOS)
        let shared: UserDefaults? = nil
        #else
        let shared = UserDefaults(suiteName: appGroupID)
        #endif
        let local = UserDefaults.standard
        let id = [shared?.string(forKey: key), local.string(forKey: key)]
            .compactMap { $0 }.first { !$0.isEmpty } ?? UUID().uuidString
        if local.string(forKey: key) != id { local.set(id, forKey: key) }
        if shared?.string(forKey: key) != id { shared?.set(id, forKey: key) }
        return id
    }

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

    public static func sharedSQLiteStoreURL() -> URL {
        sharedStoreURL()
            .deletingLastPathComponent()
            .appendingPathComponent(sqliteStoreFileName)
    }
}
