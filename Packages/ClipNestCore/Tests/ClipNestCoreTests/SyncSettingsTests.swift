import Foundation
import Testing
@testable import ClipNestCore

@Suite("SyncSettings Tests")
struct SyncSettingsTests {
    @Test("Provides sensible defaults and loads default when storage is empty")
    func defaultsAndEmptyLoad() throws {
        let suiteName = "com.clipnest.tests.syncsettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let loaded = SyncSettings.load(from: defaults)
        #expect(loaded == SyncSettings.default)
        #expect(loaded.isLANEnabled == true)
        #expect(loaded.isRelayEnabled == false)
        #expect(loaded.isCloudKitEnabled == true)
        #expect(loaded.iCloudCleanupPolicy == .disabled)
        #expect(loaded.relayBaseURLString == nil)
        #expect(loaded.relayBaseURL == nil)
        #expect(loaded.autoCleanTrackingURLs == true)
        #expect(loaded.maxHistoryCount == 500)
    }

    @Test("Persists, reloads, and resets SyncSettings in UserDefaults")
    func persistenceRoundTrip() throws {
        let suiteName = "com.clipnest.tests.syncsettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let custom = SyncSettings(
            isLANEnabled: false,
            isRelayEnabled: true,
            isCloudKitEnabled: false,
            iCloudCleanupPolicy: ICloudCleanupPolicy(mode: .byDays, maxCount: 50, maxDays: 14),
            relayBaseURLString: "  wss://clipnest-relay.example.workers.dev  ",
            autoCleanTrackingURLs: false,
            maxHistoryCount: 250
        )

        try custom.save(to: defaults)
        let loaded = SyncSettings.load(from: defaults)

        #expect(loaded == custom)
        #expect(loaded.iCloudCleanupPolicy == ICloudCleanupPolicy(mode: .byDays, maxCount: 50, maxDays: 14))
        #expect(loaded.relayBaseURLString == "wss://clipnest-relay.example.workers.dev")
        #expect(loaded.relayBaseURL == URL(string: "wss://clipnest-relay.example.workers.dev"))
        #expect(loaded.isChannelEnabled(.lan) == false)
        #expect(loaded.isChannelEnabled(.relay) == true)
        #expect(loaded.isChannelEnabled(.cloudKit) == false)
        #expect(loaded.autoCleanTrackingURLs == false)
        #expect(loaded.maxHistoryCount == 250)

        SyncSettings.reset(in: defaults)
        #expect(SyncSettings.load(from: defaults) == .default)
    }

    @Test("Validates relay URLs, clamps history count, and decodes partial JSON payloads")
    func validationAndPartialDecoding() throws {
        let invalidScheme = SyncSettings(relayBaseURLString: "ftp://invalid.example.com")
        #expect(invalidScheme.relayBaseURL == nil)

        let whitespaceOnly = SyncSettings(relayBaseURLString: "   \n ")
        #expect(whitespaceOnly.relayBaseURLString == nil)
        #expect(whitespaceOnly.relayBaseURL == nil)

        let httpsRelay = SyncSettings(relayBaseURLString: "https://relay.clipnest.dev")
        #expect(httpsRelay.relayBaseURL == URL(string: "https://relay.clipnest.dev"))

        let clamped = SyncSettings(maxHistoryCount: 0)
        #expect(clamped.maxHistoryCount == 1)

        let partial = try JSONDecoder().decode(SyncSettings.self, from: Data("{\"isRelayEnabled\":true}".utf8))
        #expect(partial.isRelayEnabled == true)
        #expect(partial.isLANEnabled == true)
        #expect(partial.isCloudKitEnabled == true)
        #expect(partial.iCloudCleanupPolicy == .disabled)
        #expect(partial.maxHistoryCount == SyncSettings.defaultMaxHistoryCount)
    }
}
