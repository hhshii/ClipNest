import Foundation

/// Automatic cleanup mode for iCloud sync records (CloudKit private database + iCloud KVS).
public enum ICloudCleanupMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case off
    case byCount
    case byDays

    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .byCount: return "按条数"
        case .byDays: return "按天数"
        }
    }
}

/// User-configurable automatic cleanup policy for iCloud sync records.
/// Cleanup only removes old cloud sync records to save personal iCloud storage and never deletes local history.
public struct ICloudCleanupPolicy: Codable, Equatable, Hashable, Sendable {
    public enum UserDefaultsKeys {
        public static let mode = "clipnest.sync.cloudkit.cleanup.mode"
        public static let maxCount = "clipnest.sync.cloudkit.cleanup.max_count"
        public static let maxDays = "clipnest.sync.cloudkit.cleanup.max_days"
        public static let updatedAt = "clipnest.sync.cloudkit.cleanup.updated_at"
    }

    /// Dedicated iCloud KVS key for syncing the cleanup toggle and configuration across Apple devices.
    /// Uses a separate prefix from clipboard envelopes (`clipnest.env.v1.`) so envelope pruning never touches it.
    public static let iCloudKVSKey = "clipnest.settings.icloud_cleanup.v1"

    public struct SyncedPayload: Codable, Equatable, Sendable {
        public let version: Int
        public let policy: ICloudCleanupPolicy
        public let updatedAt: Date

        public init(version: Int = 1, policy: ICloudCleanupPolicy, updatedAt: Date) {
            self.version = version
            self.policy = policy
            self.updatedAt = updatedAt
        }
    }

    public enum SyncResolution: Equatable, Sendable {
        case unchanged
        case applyRemote(policy: ICloudCleanupPolicy, updatedAt: Date)
        case pushLocal(policy: ICloudCleanupPolicy, updatedAt: Date)
    }

    public static let disabled = ICloudCleanupPolicy(mode: .off)
    public static let defaultMaxCount = 100
    public static let defaultMaxDays = 30
    public static let presetCounts = [10, 20, 50, 100, 200, 500, 1000]
    public static let presetDays = [1, 3, 7, 14, 30, 60, 90, 180]

    public var mode: ICloudCleanupMode
    public var maxCount: Int {
        didSet {
            if maxCount < 1 { maxCount = 1 }
        }
    }
    public var maxDays: Int {
        didSet {
            if maxDays < 1 { maxDays = 1 }
        }
    }

    public init(
        mode: ICloudCleanupMode = .off,
        maxCount: Int = ICloudCleanupPolicy.defaultMaxCount,
        maxDays: Int = ICloudCleanupPolicy.defaultMaxDays
    ) {
        self.mode = mode
        self.maxCount = max(1, maxCount)
        self.maxDays = max(1, maxDays)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decodeIfPresent(ICloudCleanupMode.self, forKey: .mode) ?? .off
        let maxCount = try container.decodeIfPresent(Int.self, forKey: .maxCount) ?? Self.defaultMaxCount
        let maxDays = try container.decodeIfPresent(Int.self, forKey: .maxDays) ?? Self.defaultMaxDays
        self.init(mode: mode, maxCount: maxCount, maxDays: maxDays)
    }

    public var isEnabled: Bool {
        mode != .off
    }

    public var summaryText: String {
        switch mode {
        case .off:
            return "关闭"
        case .byCount:
            return "保留最新 \(maxCount) 条"
        case .byDays:
            return "保留最近 \(maxDays) 天"
        }
    }

    /// Returns the cutoff date for `.byDays` cleanup (`sentAt < cutoff` should be deleted), or `nil` for other modes.
    public func cutoffDate(relativeTo now: Date = Date()) -> Date? {
        guard mode == .byDays else { return nil }
        return now.addingTimeInterval(-Double(maxDays) * 86_400)
    }

    /// Evaluates which record identifiers should be deleted from cloud storage under this policy.
    public func recordIDsToDelete<ID>(
        from records: [(id: ID, sentAt: Date)],
        now: Date = Date()
    ) -> [ID] {
        switch mode {
        case .off:
            return []
        case .byCount:
            guard records.count > maxCount else { return [] }
            let sorted = records.sorted { $0.sentAt > $1.sentAt }
            return sorted.dropFirst(maxCount).map(\.id)
        case .byDays:
            guard let cutoff = cutoffDate(relativeTo: now) else { return [] }
            return records.compactMap { record in
                record.sentAt < cutoff ? record.id : nil
            }
        }
    }

    public static func load(
        from primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)
    ) -> ICloudCleanupPolicy {
        let rawMode = primary.string(forKey: UserDefaultsKeys.mode)
            ?? fallback?.string(forKey: UserDefaultsKeys.mode)
        let mode = rawMode.flatMap(ICloudCleanupMode.init(rawValue:)) ?? .off

        let countObj = primary.object(forKey: UserDefaultsKeys.maxCount)
            ?? fallback?.object(forKey: UserDefaultsKeys.maxCount)
        let maxCount = (countObj as? Int) ?? Self.defaultMaxCount

        let daysObj = primary.object(forKey: UserDefaultsKeys.maxDays)
            ?? fallback?.object(forKey: UserDefaultsKeys.maxDays)
        let maxDays = (daysObj as? Int) ?? Self.defaultMaxDays

        return ICloudCleanupPolicy(mode: mode, maxCount: maxCount, maxDays: maxDays)
    }

    public static func loadUpdatedAt(
        from primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)
    ) -> Date? {
        let raw = (primary.object(forKey: UserDefaultsKeys.updatedAt) as? Double)
            ?? (fallback?.object(forKey: UserDefaultsKeys.updatedAt) as? Double)
        guard let raw, raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    public func save(to targets: [UserDefaults], updatedAt: Date? = nil) {
        for target in targets {
            target.set(mode.rawValue, forKey: UserDefaultsKeys.mode)
            target.set(max(1, maxCount), forKey: UserDefaultsKeys.maxCount)
            target.set(max(1, maxDays), forKey: UserDefaultsKeys.maxDays)
            if let updatedAt {
                target.set(updatedAt.timeIntervalSince1970, forKey: UserDefaultsKeys.updatedAt)
            }
        }
    }

    /// Saves a user-initiated local change and pushes the updated configuration to iCloud KVS.
    @discardableResult
    public func saveAndSyncToICloud(
        targets: [UserDefaults],
        updatedAt: Date = Date(),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> Bool {
        save(to: targets, updatedAt: updatedAt)
        return Self.pushToICloudKVS(self, updatedAt: updatedAt, keyValueStore: keyValueStore)
    }

    public static func encodeSyncedPayload(_ policy: ICloudCleanupPolicy, updatedAt: Date) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try? encoder.encode(SyncedPayload(policy: policy, updatedAt: updatedAt))
    }

    public static func decodeSyncedPayload(from data: Data) -> SyncedPayload? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(SyncedPayload.self, from: data)
    }

    @discardableResult
    public static func pushToICloudKVS(
        _ policy: ICloudCleanupPolicy,
        updatedAt: Date = Date(),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> Bool {
        guard let encoded = encodeSyncedPayload(policy, updatedAt: updatedAt) else {
            return false
        }
        keyValueStore.set(encoded, forKey: iCloudKVSKey)
        return keyValueStore.synchronize()
    }

    public static func readFromICloudKVS(
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> SyncedPayload? {
        guard let data = keyValueStore.data(forKey: iCloudKVSKey) else {
            return nil
        }
        return decodeSyncedPayload(from: data)
    }

    /// Resolves conflicts between local and remote cleanup configurations using Last-Write-Wins timestamps.
    public static func resolveSync(
        localPolicy: ICloudCleanupPolicy,
        localUpdatedAt: Date?,
        remotePayload: SyncedPayload?
    ) -> SyncResolution {
        guard let remote = remotePayload else {
            if let localUpdatedAt {
                return .pushLocal(policy: localPolicy, updatedAt: localUpdatedAt)
            }
            return .unchanged
        }
        guard let localUpdatedAt else {
            return .applyRemote(policy: remote.policy, updatedAt: remote.updatedAt)
        }
        let delta = remote.updatedAt.timeIntervalSince1970 - localUpdatedAt.timeIntervalSince1970
        if delta > 0.001 {
            return .applyRemote(policy: remote.policy, updatedAt: remote.updatedAt)
        }
        if delta < -0.001 {
            return .pushLocal(policy: localPolicy, updatedAt: localUpdatedAt)
        }
        return .unchanged
    }

    /// Reconciles local UserDefaults with iCloud KVS. Returns the newly applied remote policy if local state changed.
    @discardableResult
    public static func reconcileWithICloudKVS(
        primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> ICloudCleanupPolicy? {
        _ = keyValueStore.synchronize()
        let localPolicy = load(from: primary, fallback: fallback)
        let localUpdatedAt = loadUpdatedAt(from: primary, fallback: fallback)
        let remotePayload = readFromICloudKVS(keyValueStore: keyValueStore)
        let targets = [primary, fallback].compactMap { $0 }

        switch resolveSync(
            localPolicy: localPolicy,
            localUpdatedAt: localUpdatedAt,
            remotePayload: remotePayload
        ) {
        case .unchanged:
            return nil
        case .applyRemote(let remotePolicy, let remoteUpdatedAt):
            remotePolicy.save(to: targets, updatedAt: remoteUpdatedAt)
            return remotePolicy
        case .pushLocal(let policy, let updatedAt):
            _ = pushToICloudKVS(policy, updatedAt: updatedAt, keyValueStore: keyValueStore)
            return nil
        }
    }
}

/// Synchronizes the configured Relay server URL across Apple devices via iCloud KVS (`NSUbiquitousKeyValueStore`)
/// using Last-Write-Wins timestamps and strict endpoint validation.
public enum ICloudRelayURLSync {
    public enum UserDefaultsKeys {
        public static let url = "clipnest.sync.relay.url"
        public static let updatedAt = "clipnest.sync.relay.url.updated_at"
    }

    /// Dedicated iCloud KVS key separate from clipboard envelopes (`clipnest.env.v1.`).
    public static let iCloudKVSKey = "clipnest.settings.relay_url.v1"

    public struct SyncedPayload: Codable, Equatable, Sendable {
        public let version: Int
        public let relayURL: String
        public let updatedAt: Date

        public init(version: Int = 1, relayURL: String, updatedAt: Date) {
            self.version = version
            self.relayURL = relayURL
            self.updatedAt = updatedAt
        }
    }

    public enum SyncResolution: Equatable, Sendable {
        case unchanged
        case applyRemote(relayURL: String, updatedAt: Date)
        case pushLocal(relayURL: String, updatedAt: Date)
    }

    public static func normalizedValidURLString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              RelayEndpoint.baseURL(from: trimmed) != nil else {
            return nil
        }
        return trimmed
    }

    public static func loadLocalURL(
        from primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)
    ) -> String? {
        primary.string(forKey: UserDefaultsKeys.url)
            ?? fallback?.string(forKey: UserDefaultsKeys.url)
    }

    public static func loadUpdatedAt(
        from primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)
    ) -> Date? {
        let raw = (primary.object(forKey: UserDefaultsKeys.updatedAt) as? Double)
            ?? (fallback?.object(forKey: UserDefaultsKeys.updatedAt) as? Double)
        guard let raw, raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    public static func saveLocal(
        _ urlString: String,
        to targets: [UserDefaults],
        updatedAt: Date? = nil
    ) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        for target in targets {
            target.set(trimmed, forKey: UserDefaultsKeys.url)
            if let updatedAt {
                target.set(updatedAt.timeIntervalSince1970, forKey: UserDefaultsKeys.updatedAt)
            }
        }
    }

    /// Saves a user-initiated Relay URL change locally and, if the URL is valid, syncs it to iCloud KVS.
    /// Invalid URLs are never pushed to iCloud and do not overwrite the sync timestamp.
    @discardableResult
    public static func saveAndSyncToICloud(
        _ urlString: String,
        targets: [UserDefaults],
        updatedAt: Date = Date(),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> Bool {
        guard let validURL = normalizedValidURLString(urlString) else {
            saveLocal(urlString, to: targets, updatedAt: nil)
            return false
        }
        saveLocal(validURL, to: targets, updatedAt: updatedAt)
        return pushToICloudKVS(validURL, updatedAt: updatedAt, keyValueStore: keyValueStore)
    }

    public static func encodeSyncedPayload(_ relayURL: String, updatedAt: Date) -> Data? {
        guard let validURL = normalizedValidURLString(relayURL) else { return nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try? encoder.encode(SyncedPayload(relayURL: validURL, updatedAt: updatedAt))
    }

    public static func decodeSyncedPayload(from data: Data) -> SyncedPayload? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let decoded = try? decoder.decode(SyncedPayload.self, from: data),
              let validURL = normalizedValidURLString(decoded.relayURL) else {
            return nil
        }
        return SyncedPayload(version: decoded.version, relayURL: validURL, updatedAt: decoded.updatedAt)
    }

    @discardableResult
    public static func pushToICloudKVS(
        _ relayURL: String,
        updatedAt: Date = Date(),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> Bool {
        guard let encoded = encodeSyncedPayload(relayURL, updatedAt: updatedAt) else {
            return false
        }
        keyValueStore.set(encoded, forKey: iCloudKVSKey)
        return keyValueStore.synchronize()
    }

    public static func readFromICloudKVS(
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> SyncedPayload? {
        guard let data = keyValueStore.data(forKey: iCloudKVSKey) else {
            return nil
        }
        return decodeSyncedPayload(from: data)
    }

    public static func resolveSync(
        localURL: String?,
        localUpdatedAt: Date?,
        remotePayload: SyncedPayload?
    ) -> SyncResolution {
        let validLocalURL = normalizedValidURLString(localURL)
        let validRemote: SyncedPayload? = remotePayload.flatMap { payload in
            normalizedValidURLString(payload.relayURL).map {
                SyncedPayload(version: payload.version, relayURL: $0, updatedAt: payload.updatedAt)
            }
        }

        guard let remote = validRemote else {
            if let validLocalURL, let localUpdatedAt {
                return .pushLocal(relayURL: validLocalURL, updatedAt: localUpdatedAt)
            }
            return .unchanged
        }
        guard let localUpdatedAt, let validLocalURL else {
            return .applyRemote(relayURL: remote.relayURL, updatedAt: remote.updatedAt)
        }
        let delta = remote.updatedAt.timeIntervalSince1970 - localUpdatedAt.timeIntervalSince1970
        if delta > 0.001 {
            return .applyRemote(relayURL: remote.relayURL, updatedAt: remote.updatedAt)
        }
        if delta < -0.001 {
            return .pushLocal(relayURL: validLocalURL, updatedAt: localUpdatedAt)
        }
        return .unchanged
    }

    /// Reconciles local Relay URL with iCloud KVS. Returns the newly applied remote URL if local state changed.
    @discardableResult
    public static func reconcileWithICloudKVS(
        primary: UserDefaults = .standard,
        fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> String? {
        _ = keyValueStore.synchronize()
        let localURL = loadLocalURL(from: primary, fallback: fallback)
        let localUpdatedAt = loadUpdatedAt(from: primary, fallback: fallback)
        let remotePayload = readFromICloudKVS(keyValueStore: keyValueStore)
        let targets = [primary, fallback].compactMap { $0 }

        switch resolveSync(
            localURL: localURL,
            localUpdatedAt: localUpdatedAt,
            remotePayload: remotePayload
        ) {
        case .unchanged:
            return nil
        case .applyRemote(let remoteURL, let remoteUpdatedAt):
            saveLocal(remoteURL, to: targets, updatedAt: remoteUpdatedAt)
            return remoteURL
        case .pushLocal(let validLocalURL, let updatedAt):
            _ = pushToICloudKVS(validLocalURL, updatedAt: updatedAt, keyValueStore: keyValueStore)
            return nil
        }
    }
}

/// User-configurable sync and history preferences shared across host apps and extensions via App Group `UserDefaults`.
public struct SyncSettings: Codable, Equatable, Hashable, Sendable {
    public static let storageKey = "com.clipnest.sync-settings.v1"
    public static let defaultMaxHistoryCount = 500
    public static let `default` = SyncSettings()

    public var isLANEnabled: Bool
    public var preferLANPeerToPeer: Bool
    public var isRelayEnabled: Bool
    public var isCloudKitEnabled: Bool
    public var iCloudCleanupPolicy: ICloudCleanupPolicy
    public var relayBaseURLString: String?
    public var autoCleanTrackingURLs: Bool
    public var maxHistoryCount: Int

    public init(
        isLANEnabled: Bool = true,
        preferLANPeerToPeer: Bool = false,
        isRelayEnabled: Bool = false,
        isCloudKitEnabled: Bool = true,
        iCloudCleanupPolicy: ICloudCleanupPolicy = .disabled,
        relayBaseURLString: String? = nil,
        autoCleanTrackingURLs: Bool = true,
        maxHistoryCount: Int = SyncSettings.defaultMaxHistoryCount
    ) {
        self.isLANEnabled = isLANEnabled
        self.preferLANPeerToPeer = preferLANPeerToPeer
        self.isRelayEnabled = isRelayEnabled
        self.isCloudKitEnabled = isCloudKitEnabled
        self.iCloudCleanupPolicy = iCloudCleanupPolicy
        self.relayBaseURLString = Self.normalizedURLString(relayBaseURLString)
        self.autoCleanTrackingURLs = autoCleanTrackingURLs
        self.maxHistoryCount = max(1, maxHistoryCount)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lan = try container.decodeIfPresent(Bool.self, forKey: .isLANEnabled) ?? true
        let preferP2P = try container.decodeIfPresent(Bool.self, forKey: .preferLANPeerToPeer) ?? false
        let relay = try container.decodeIfPresent(Bool.self, forKey: .isRelayEnabled) ?? false
        let cloudKit = try container.decodeIfPresent(Bool.self, forKey: .isCloudKitEnabled) ?? true
        let cleanupPolicy = try container.decodeIfPresent(ICloudCleanupPolicy.self, forKey: .iCloudCleanupPolicy) ?? .disabled
        let relayURL = try container.decodeIfPresent(String.self, forKey: .relayBaseURLString)
        let cleanURLs = try container.decodeIfPresent(Bool.self, forKey: .autoCleanTrackingURLs) ?? true
        let historyCount = try container.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? Self.defaultMaxHistoryCount

        self.init(
            isLANEnabled: lan,
            preferLANPeerToPeer: preferP2P,
            isRelayEnabled: relay,
            isCloudKitEnabled: cloudKit,
            iCloudCleanupPolicy: cleanupPolicy,
            relayBaseURLString: relayURL,
            autoCleanTrackingURLs: cleanURLs,
            maxHistoryCount: historyCount
        )
    }

    /// Validated Relay base URL parsed from `relayBaseURLString`, if present and syntactically valid.
    public var relayBaseURL: URL? {
        relayBaseURLString.flatMap { RelayEndpoint.baseURL(from: $0) }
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
