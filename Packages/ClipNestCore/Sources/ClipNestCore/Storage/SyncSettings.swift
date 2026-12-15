import Foundation

/// User-configurable sync and history preferences shared across host apps and extensions via App Group `UserDefaults`.
public struct SyncSettings: Codable, Equatable, Hashable, Sendable {
    public static let storageKey = "com.clipnest.sync-settings.v1"
    public static let defaultMaxHistoryCount = 500
    public static let `default` = SyncSettings()

    public var isLANEnabled: Bool
    public var isRelayEnabled: Bool
    public var isCloudKitEnabled: Bool
    public var relayBaseURLString: String?
    public var autoCleanTrackingURLs: Bool
    public var maxHistoryCount: Int

    public init(
        isLANEnabled: Bool = true,
        isRelayEnabled: Bool = false,
        isCloudKitEnabled: Bool = true,
        relayBaseURLString: String? = nil,
        autoCleanTrackingURLs: Bool = true,
        maxHistoryCount: Int = SyncSettings.defaultMaxHistoryCount
    ) {
        self.isLANEnabled = isLANEnabled
        self.isRelayEnabled = isRelayEnabled
        self.isCloudKitEnabled = isCloudKitEnabled
        self.relayBaseURLString = Self.normalizedURLString(relayBaseURLString)
        self.autoCleanTrackingURLs = autoCleanTrackingURLs
        self.maxHistoryCount = max(1, maxHistoryCount)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lan = try container.decodeIfPresent(Bool.self, forKey: .isLANEnabled) ?? true
        let relay = try container.decodeIfPresent(Bool.self, forKey: .isRelayEnabled) ?? false
        let cloudKit = try container.decodeIfPresent(Bool.self, forKey: .isCloudKitEnabled) ?? true
        let relayURL = try container.decodeIfPresent(String.self, forKey: .relayBaseURLString)
        let cleanURLs = try container.decodeIfPresent(Bool.self, forKey: .autoCleanTrackingURLs) ?? true
        let historyCount = try container.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? Self.defaultMaxHistoryCount

        self.init(
            isLANEnabled: lan,
            isRelayEnabled: relay,
            isCloudKitEnabled: cloudKit,
            relayBaseURLString: relayURL,
            autoCleanTrackingURLs: cleanURLs,
            maxHistoryCount: historyCount
        )
    }

    /// Validated Relay base URL parsed from `relayBaseURLString`, if present and syntactically valid.
    public var relayBaseURL: URL? {
        guard let raw = Self.normalizedURLString(relayBaseURLString),
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              ["ws", "wss", "http", "https"].contains(scheme),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    public func isChannelEnabled(_ channel: SyncChannelKind) -> Bool {
        switch channel {
        case .lan:
            return isLANEnabled
        case .relay:
            return isRelayEnabled
        case .cloudKit:
            return isCloudKitEnabled
        }
    }

    /// Returns the App Group shared `UserDefaults` suite, falling back to `.standard` if unavailable.
    public static func sharedUserDefaults() -> UserDefaults {
        UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard
    }

    public static func load(
        from userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(),
        key: String = SyncSettings.storageKey
    ) -> SyncSettings {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(SyncSettings.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save(
        to userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(),
        key: String = SyncSettings.storageKey
    ) throws {
        let data = try JSONEncoder().encode(self)
        userDefaults.set(data, forKey: key)
    }

    public static func reset(
        in userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(),
        key: String = SyncSettings.storageKey
    ) {
        userDefaults.removeObject(forKey: key)
    }

    private static func normalizedURLString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
