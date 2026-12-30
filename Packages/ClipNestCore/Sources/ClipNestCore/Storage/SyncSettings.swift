import Foundation

private enum ICloudKVSLWW {
    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()

    static func encode<T: Encodable>(_ value: T) -> Data? { try? encoder.encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? { try? decoder.decode(type, from: data) }

    static func loadDate(key: String, primary: UserDefaults, fallback: UserDefaults?) -> Date? {
        let raw = (primary.object(forKey: key) as? Double) ?? (fallback?.object(forKey: key) as? Double)
        guard let raw, raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    enum Winner { case unchanged, remote, local }

    static func compare(localUpdatedAt: Date?, remoteUpdatedAt: Date?) -> Winner {
        guard let remote = remoteUpdatedAt else { return localUpdatedAt != nil ? .local : .unchanged }
        guard let local = localUpdatedAt else { return .remote }
        let delta = remote.timeIntervalSince1970 - local.timeIntervalSince1970
        if delta > 0.001 { return .remote }
        if delta < -0.001 { return .local }
        return .unchanged
    }
}

public enum ICloudCleanupMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case off, byCount, byDays
    public var displayName: String {
        switch self { case .off: return "关闭"; case .byCount: return "按条数"; case .byDays: return "按天数" }
    }
}

public struct ICloudCleanupPolicy: Codable, Equatable, Hashable, Sendable {
    public enum UserDefaultsKeys {
        public static let mode = "clipnest.sync.cloudkit.cleanup.mode"
        public static let maxCount = "clipnest.sync.cloudkit.cleanup.max_count"
        public static let maxDays = "clipnest.sync.cloudkit.cleanup.max_days"
        public static let updatedAt = "clipnest.sync.cloudkit.cleanup.updated_at"
    }

    public static let iCloudKVSKey = "clipnest.settings.icloud_cleanup.v1"

    public struct SyncedPayload: Codable, Equatable, Sendable {
        public let version: Int, policy: ICloudCleanupPolicy, updatedAt: Date
        public init(version: Int = 1, policy: ICloudCleanupPolicy, updatedAt: Date) {
            self.version = version; self.policy = policy; self.updatedAt = updatedAt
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
    public var maxCount: Int { didSet { if maxCount < 1 { maxCount = 1 } } }
    public var maxDays: Int { didSet { if maxDays < 1 { maxDays = 1 } } }

    public init(mode: ICloudCleanupMode = .off, maxCount: Int = ICloudCleanupPolicy.defaultMaxCount, maxDays: Int = ICloudCleanupPolicy.defaultMaxDays) {
        self.mode = mode; self.maxCount = max(1, maxCount); self.maxDays = max(1, maxDays)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try c.decodeIfPresent(ICloudCleanupMode.self, forKey: .mode) ?? .off,
            maxCount: try c.decodeIfPresent(Int.self, forKey: .maxCount) ?? Self.defaultMaxCount,
            maxDays: try c.decodeIfPresent(Int.self, forKey: .maxDays) ?? Self.defaultMaxDays
        )
    }

    public var isEnabled: Bool { mode != .off }
    public var summaryText: String {
        switch mode { case .off: return "关闭"; case .byCount: return "保留最新 \(maxCount) 条"; case .byDays: return "保留最近 \(maxDays) 天" }
    }

    public func cutoffDate(relativeTo now: Date = Date()) -> Date? {
        mode == .byDays ? now.addingTimeInterval(-Double(maxDays) * 86_400) : nil
    }

    public func recordIDsToDelete<ID>(from records: [(id: ID, sentAt: Date)], now: Date = Date()) -> [ID] {
        switch mode {
        case .off: return []
        case .byCount: return records.count > maxCount ? records.sorted { $0.sentAt > $1.sentAt }.dropFirst(maxCount).map(\.id) : []
        case .byDays:
            guard let cutoff = cutoffDate(relativeTo: now) else { return [] }
            return records.compactMap { $0.sentAt < cutoff ? $0.id : nil }
        }
    }

    public static func load(from primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)) -> ICloudCleanupPolicy {
        let rawMode = primary.string(forKey: UserDefaultsKeys.mode) ?? fallback?.string(forKey: UserDefaultsKeys.mode)
        let count = (primary.object(forKey: UserDefaultsKeys.maxCount) ?? fallback?.object(forKey: UserDefaultsKeys.maxCount)) as? Int
        let days = (primary.object(forKey: UserDefaultsKeys.maxDays) ?? fallback?.object(forKey: UserDefaultsKeys.maxDays)) as? Int
        return ICloudCleanupPolicy(mode: rawMode.flatMap(ICloudCleanupMode.init(rawValue:)) ?? .off, maxCount: count ?? defaultMaxCount, maxDays: days ?? defaultMaxDays)
    }

    public static func loadUpdatedAt(from primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)) -> Date? {
        ICloudKVSLWW.loadDate(key: UserDefaultsKeys.updatedAt, primary: primary, fallback: fallback)
    }

    public func save(to targets: [UserDefaults], updatedAt: Date? = nil) {
        for t in targets {
            t.set(mode.rawValue, forKey: UserDefaultsKeys.mode)
            t.set(max(1, maxCount), forKey: UserDefaultsKeys.maxCount)
            t.set(max(1, maxDays), forKey: UserDefaultsKeys.maxDays)
            if let updatedAt { t.set(updatedAt.timeIntervalSince1970, forKey: UserDefaultsKeys.updatedAt) }
        }
    }

    @discardableResult
    public func saveAndSyncToICloud(targets: [UserDefaults], updatedAt: Date = Date(), keyValueStore: NSUbiquitousKeyValueStore = .default) -> Bool {
        save(to: targets, updatedAt: updatedAt)
        return Self.pushToICloudKVS(self, updatedAt: updatedAt, keyValueStore: keyValueStore)
    }

    public static func encodeSyncedPayload(_ policy: ICloudCleanupPolicy, updatedAt: Date) -> Data? {
        ICloudKVSLWW.encode(SyncedPayload(policy: policy, updatedAt: updatedAt))
    }

    public static func decodeSyncedPayload(from data: Data) -> SyncedPayload? {
        ICloudKVSLWW.decode(SyncedPayload.self, from: data)
    }

    @discardableResult
    public static func pushToICloudKVS(_ policy: ICloudCleanupPolicy, updatedAt: Date = Date(), keyValueStore: NSUbiquitousKeyValueStore = .default) -> Bool {
        guard let encoded = encodeSyncedPayload(policy, updatedAt: updatedAt) else { return false }
        keyValueStore.set(encoded, forKey: iCloudKVSKey)
        return keyValueStore.synchronize()
    }

    public static func readFromICloudKVS(keyValueStore: NSUbiquitousKeyValueStore = .default) -> SyncedPayload? {
        keyValueStore.data(forKey: iCloudKVSKey).flatMap(decodeSyncedPayload(from:))
    }

    public static func resolveSync(localPolicy: ICloudCleanupPolicy, localUpdatedAt: Date?, remotePayload: SyncedPayload?) -> SyncResolution {
        switch ICloudKVSLWW.compare(localUpdatedAt: localUpdatedAt, remoteUpdatedAt: remotePayload?.updatedAt) {
        case .unchanged: return .unchanged
        case .remote: return .applyRemote(policy: remotePayload!.policy, updatedAt: remotePayload!.updatedAt)
        case .local: return .pushLocal(policy: localPolicy, updatedAt: localUpdatedAt!)
        }
    }

    @discardableResult
    public static func reconcileWithICloudKVS(
        primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> ICloudCleanupPolicy? {
        _ = keyValueStore.synchronize()
        switch resolveSync(localPolicy: load(from: primary, fallback: fallback),
                           localUpdatedAt: loadUpdatedAt(from: primary, fallback: fallback),
                           remotePayload: readFromICloudKVS(keyValueStore: keyValueStore)) {
        case .unchanged: return nil
        case .applyRemote(let policy, let at): policy.save(to: [primary, fallback].compactMap { $0 }, updatedAt: at); return policy
        case .pushLocal(let policy, let at): _ = pushToICloudKVS(policy, updatedAt: at, keyValueStore: keyValueStore); return nil
        }
    }
}

public enum ICloudRelayURLSync {
    public enum UserDefaultsKeys {
        public static let url = "clipnest.sync.relay.url"
        public static let updatedAt = "clipnest.sync.relay.url.updated_at"
    }

    public static let iCloudKVSKey = "clipnest.settings.relay_url.v1"

    public struct SyncedPayload: Codable, Equatable, Sendable {
        public let version: Int, relayURL: String, updatedAt: Date
        public init(version: Int = 1, relayURL: String, updatedAt: Date) {
            self.version = version; self.relayURL = relayURL; self.updatedAt = updatedAt
        }
    }

    public enum SyncResolution: Equatable, Sendable {
        case unchanged
        case applyRemote(relayURL: String, updatedAt: Date)
        case pushLocal(relayURL: String, updatedAt: Date)
    }

    public static func normalizedValidURLString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, RelayEndpoint.baseURL(from: trimmed) != nil else { return nil }
        return trimmed
    }

    public static func loadLocalURL(from primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)) -> String? {
        primary.string(forKey: UserDefaultsKeys.url) ?? fallback?.string(forKey: UserDefaultsKeys.url)
    }

    public static func loadUpdatedAt(from primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)) -> Date? {
        ICloudKVSLWW.loadDate(key: UserDefaultsKeys.updatedAt, primary: primary, fallback: fallback)
    }

    public static func saveLocal(_ urlString: String, to targets: [UserDefaults], updatedAt: Date? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        for t in targets {
            t.set(trimmed, forKey: UserDefaultsKeys.url)
            if let updatedAt { t.set(updatedAt.timeIntervalSince1970, forKey: UserDefaultsKeys.updatedAt) }
        }
    }

    @discardableResult
    public static func saveAndSyncToICloud(_ urlString: String, targets: [UserDefaults], updatedAt: Date = Date(), keyValueStore: NSUbiquitousKeyValueStore = .default) -> Bool {
        guard let validURL = normalizedValidURLString(urlString) else { saveLocal(urlString, to: targets, updatedAt: nil); return false }
        saveLocal(validURL, to: targets, updatedAt: updatedAt)
        return pushToICloudKVS(validURL, updatedAt: updatedAt, keyValueStore: keyValueStore)
    }

    public static func encodeSyncedPayload(_ relayURL: String, updatedAt: Date) -> Data? {
        normalizedValidURLString(relayURL).flatMap { ICloudKVSLWW.encode(SyncedPayload(relayURL: $0, updatedAt: updatedAt)) }
    }

    public static func decodeSyncedPayload(from data: Data) -> SyncedPayload? {
        guard let d = ICloudKVSLWW.decode(SyncedPayload.self, from: data), let valid = normalizedValidURLString(d.relayURL) else { return nil }
        return SyncedPayload(version: d.version, relayURL: valid, updatedAt: d.updatedAt)
    }

    @discardableResult
    public static func pushToICloudKVS(_ relayURL: String, updatedAt: Date = Date(), keyValueStore: NSUbiquitousKeyValueStore = .default) -> Bool {
        guard let encoded = encodeSyncedPayload(relayURL, updatedAt: updatedAt) else { return false }
        keyValueStore.set(encoded, forKey: iCloudKVSKey)
        return keyValueStore.synchronize()
    }

    public static func readFromICloudKVS(keyValueStore: NSUbiquitousKeyValueStore = .default) -> SyncedPayload? {
        keyValueStore.data(forKey: iCloudKVSKey).flatMap(decodeSyncedPayload(from:))
    }

    public static func resolveSync(localURL: String?, localUpdatedAt: Date?, remotePayload: SyncedPayload?) -> SyncResolution {
        let validLocal = normalizedValidURLString(localURL)
        let validRemote = remotePayload.flatMap { p in normalizedValidURLString(p.relayURL).map { SyncedPayload(version: p.version, relayURL: $0, updatedAt: p.updatedAt) } }
        switch ICloudKVSLWW.compare(localUpdatedAt: validLocal != nil ? localUpdatedAt : nil, remoteUpdatedAt: validRemote?.updatedAt) {
        case .unchanged: return .unchanged
        case .remote: return .applyRemote(relayURL: validRemote!.relayURL, updatedAt: validRemote!.updatedAt)
        case .local: return .pushLocal(relayURL: validLocal!, updatedAt: localUpdatedAt!)
        }
    }

    @discardableResult
    public static func reconcileWithICloudKVS(
        primary: UserDefaults = .standard, fallback: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID),
        keyValueStore: NSUbiquitousKeyValueStore = .default
    ) -> String? {
        _ = keyValueStore.synchronize()
        switch resolveSync(localURL: loadLocalURL(from: primary, fallback: fallback),
                           localUpdatedAt: loadUpdatedAt(from: primary, fallback: fallback),
                           remotePayload: readFromICloudKVS(keyValueStore: keyValueStore)) {
        case .unchanged: return nil
        case .applyRemote(let url, let at): saveLocal(url, to: [primary, fallback].compactMap { $0 }, updatedAt: at); return url
        case .pushLocal(let url, let at): _ = pushToICloudKVS(url, updatedAt: at, keyValueStore: keyValueStore); return nil
        }
    }
}

public struct SyncSettings: Codable, Equatable, Hashable, Sendable {
    public static let storageKey = "com.clipnest.sync-settings.v1"
    public static let defaultMaxHistoryCount = 500
    public static let `default` = SyncSettings()

    public var isLANEnabled: Bool, preferLANPeerToPeer: Bool, isRelayEnabled: Bool, isCloudKitEnabled: Bool
    public var iCloudCleanupPolicy: ICloudCleanupPolicy, relayBaseURLString: String?, autoCleanTrackingURLs: Bool, maxHistoryCount: Int

    public init(
        isLANEnabled: Bool = true, preferLANPeerToPeer: Bool = false, isRelayEnabled: Bool = false, isCloudKitEnabled: Bool = true,
        iCloudCleanupPolicy: ICloudCleanupPolicy = .disabled, relayBaseURLString: String? = nil,
        autoCleanTrackingURLs: Bool = true, maxHistoryCount: Int = SyncSettings.defaultMaxHistoryCount
    ) {
        self.isLANEnabled = isLANEnabled; self.preferLANPeerToPeer = preferLANPeerToPeer
        self.isRelayEnabled = isRelayEnabled; self.isCloudKitEnabled = isCloudKitEnabled
        self.iCloudCleanupPolicy = iCloudCleanupPolicy
        let trimmed = relayBaseURLString?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.relayBaseURLString = trimmed?.isEmpty == false ? trimmed : nil
        self.autoCleanTrackingURLs = autoCleanTrackingURLs; self.maxHistoryCount = max(1, maxHistoryCount)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isLANEnabled: try c.decodeIfPresent(Bool.self, forKey: .isLANEnabled) ?? true,
            preferLANPeerToPeer: try c.decodeIfPresent(Bool.self, forKey: .preferLANPeerToPeer) ?? false,
            isRelayEnabled: try c.decodeIfPresent(Bool.self, forKey: .isRelayEnabled) ?? false,
            isCloudKitEnabled: try c.decodeIfPresent(Bool.self, forKey: .isCloudKitEnabled) ?? true,
            iCloudCleanupPolicy: try c.decodeIfPresent(ICloudCleanupPolicy.self, forKey: .iCloudCleanupPolicy) ?? .disabled,
            relayBaseURLString: try c.decodeIfPresent(String.self, forKey: .relayBaseURLString),
            autoCleanTrackingURLs: try c.decodeIfPresent(Bool.self, forKey: .autoCleanTrackingURLs) ?? true,
            maxHistoryCount: try c.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? Self.defaultMaxHistoryCount
        )
    }

    public var relayBaseURL: URL? { relayBaseURLString.flatMap(RelayEndpoint.baseURL(from:)) }

    public func isChannelEnabled(_ channel: SyncChannelKind) -> Bool {
        switch channel { case .lan: return isLANEnabled; case .relay: return isRelayEnabled; case .cloudKit: return isCloudKitEnabled }
    }

    public static func sharedUserDefaults() -> UserDefaults { UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard }

    public static func load(from userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(), key: String = SyncSettings.storageKey) -> SyncSettings {
        userDefaults.data(forKey: key).flatMap { try? JSONDecoder().decode(SyncSettings.self, from: $0) } ?? .default
    }

    public func save(to userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(), key: String = SyncSettings.storageKey) throws {
        userDefaults.set(try JSONEncoder().encode(self), forKey: key)
    }

    public static func reset(in userDefaults: UserDefaults = SyncSettings.sharedUserDefaults(), key: String = SyncSettings.storageKey) {
        userDefaults.removeObject(forKey: key)
    }
}

public struct AppleSyncPreferences: Equatable, Sendable {
    private enum Key {
        static let lan = "clipnest.sync.lan.enabled", p2p = "clipnest.sync.lan.p2p_only"
        static let relay = "clipnest.sync.relay.enabled", url = "clipnest.sync.relay.url", cloud = "clipnest.sync.cloudkit.enabled"
        #if os(macOS)
        static let capture = "clipnest.sync.auto_sync_local_copies", write = "clipnest.sync.auto_write_remote_pasteboard"
        #else
        static let capture = "clipnest.sync.autocapture.foreground", write = "clipnest.sync.autowrite.remote"
        #endif
    }

    public var lanEnabled: Bool, lanPreferPeerToPeer: Bool, relayEnabled: Bool, relayURL: String
    public var cloudKitEnabled: Bool, autoCapture: Bool, autoWriteRemoteToPasteboard: Bool, iCloudCleanupPolicy: ICloudCleanupPolicy

    public init(lanEnabled: Bool, lanPreferPeerToPeer: Bool, relayEnabled: Bool, relayURL: String,
                cloudKitEnabled: Bool, autoCapture: Bool, autoWriteRemoteToPasteboard: Bool, iCloudCleanupPolicy: ICloudCleanupPolicy) {
        self.lanEnabled = lanEnabled; self.lanPreferPeerToPeer = lanPreferPeerToPeer; self.relayEnabled = relayEnabled; self.relayURL = relayURL
        self.cloudKitEnabled = cloudKitEnabled; self.autoCapture = autoCapture
        self.autoWriteRemoteToPasteboard = autoWriteRemoteToPasteboard; self.iCloudCleanupPolicy = iCloudCleanupPolicy
    }

    public static func load(from defaults: UserDefaults = .standard,
                            shared: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID), preferShared: Bool = false) -> Self {
        #if os(macOS)
        let primary = defaults, fallback: UserDefaults? = nil
        #else
        let primary = preferShared ? shared ?? defaults : defaults, fallback = preferShared ? defaults : shared
        #endif
        func flag(_ k: String, default d: Bool) -> Bool {
            if primary.object(forKey: k) != nil { return primary.bool(forKey: k) }
            if let fallback, fallback.object(forKey: k) != nil { return fallback.bool(forKey: k) }
            return d
        }
        let stored = (primary.string(forKey: Key.url) ?? fallback?.string(forKey: Key.url) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(
            lanEnabled: flag(Key.lan, default: true), lanPreferPeerToPeer: flag(Key.p2p, default: false),
            relayEnabled: flag(Key.relay, default: AppGroupConfig.hasDefaultRelayURL),
            relayURL: stored.isEmpty ? AppGroupConfig.defaultRelayURLString : stored,
            cloudKitEnabled: flag(Key.cloud, default: false), autoCapture: flag(Key.capture, default: true),
            autoWriteRemoteToPasteboard: flag(Key.write, default: true),
            iCloudCleanupPolicy: ICloudCleanupPolicy.load(from: primary, fallback: preferShared ? defaults : shared)
        )
    }

    public func save(to defaults: UserDefaults = .standard, shared: UserDefaults? = UserDefaults(suiteName: AppGroupConfig.appGroupID)) {
        let targets = [defaults, shared].compactMap { $0 }
        #if os(macOS)
        let hosts = [defaults]
        #else
        let hosts = targets
        #endif
        for host in hosts {
            host.set(lanEnabled, forKey: Key.lan); host.set(lanPreferPeerToPeer, forKey: Key.p2p)
            host.set(relayEnabled, forKey: Key.relay); host.set(relayURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Key.url)
            host.set(cloudKitEnabled, forKey: Key.cloud); host.set(autoCapture, forKey: Key.capture); host.set(autoWriteRemoteToPasteboard, forKey: Key.write)
        }
        iCloudCleanupPolicy.save(to: targets)
    }

    public var normalizedRelayURL: URL? { RelayEndpoint.baseURL(from: relayURL) }

    public func pairingURI(crypto: E2EECrypto, deviceName: String) -> String? {
        guard let value = try? crypto.exportMasterKeyBase64(), let key = Data(base64Encoded: value) else { return nil }
        let relay = relayEnabled ? normalizedRelayURL?.absoluteString : nil
        let payload = QRPairingPayload(masterKey: key, relayURL: relay, deviceName: deviceName)
        return try? QRPairingCodec.encode(payload)
    }

    public var activeChannelsSummary: String {
        var names: [String] = []
        if lanEnabled { names.append(lanPreferPeerToPeer ? "局域网(仅P2P)" : "局域网") }
        if relayEnabled, normalizedRelayURL != nil { names.append("云中继") }
        if cloudKitEnabled { names.append("iCloud") }
        return names.isEmpty ? "仅本地模式" : names.joined(separator: " · ")
    }

    public func relayClient(roomAuthToken: String?, session: URLSession = RelayBlobClient.fastSession) -> RelayBlobClient? {
        guard relayEnabled, let url = normalizedRelayURL else { return nil }
        return RelayBlobClient(relayBaseURL: url, roomAuthToken: roomAuthToken, session: session)
    }

    public func makeCoordinator(deviceID: String, deviceName: String, store: any ClipStore, mediaStore: MediaFileStore, crypto: E2EECrypto) -> (SyncCoordinator, CloudKitTransport?) {
        let creds = try? crypto.transportCredentials()
        let lan = lanEnabled ? creds.map { LANTransport(deviceID: deviceID, credentials: $0.lan, preferPeerToPeer: lanPreferPeerToPeer) } : nil
        let relay: RelayTransport? = creds.flatMap { s in
            guard relayEnabled, let url = normalizedRelayURL else { return nil }
            return RelayTransport(baseURL: url, roomID: s.roomID, deviceID: deviceID, roomAuthToken: s.roomAuthToken)
        }
        let cloud = cloudKitEnabled && creds != nil ? CloudKitTransport(cleanupPolicy: iCloudCleanupPolicy) : nil
        let coordinator = SyncCoordinator(
            deviceID: deviceID, deviceName: deviceName, store: store, mediaStore: mediaStore, crypto: crypto,
            lanTransport: lan, relayTransport: relay, cloudKitTransport: cloud,
            blobClient: creds.flatMap { relayClient(roomAuthToken: $0.roomAuthToken) }
        )
        return (coordinator, cloud)
    }
}
