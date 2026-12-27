import Foundation

public enum SyncChannelKind: String, Codable, Hashable, Sendable, CaseIterable {
    case lan
    case relay
    case cloudKit

    public var displayName: String {
        switch self {
        case .lan: return "局域网"
        case .relay: return "云中继"
        case .cloudKit: return "iCloud"
        }
    }
}

public enum SyncReceiveSource: String, Equatable, Hashable, Sendable {
    case realtime
    case backfill
}

public enum SyncTransportError: Error, Sendable {
    case notConnected
    case invalidEndpoint
    case encodingFailed
    case sendFailed(String)
}

public protocol SyncTransport: Sendable {
    var channel: SyncChannelKind { get }
    func isAvailable() async -> Bool
    func start() async throws
    func stop() async
    func send(_ envelope: SyncEnvelope) async throws
    func incomingStream() async -> AsyncStream<SyncEnvelope>
}
