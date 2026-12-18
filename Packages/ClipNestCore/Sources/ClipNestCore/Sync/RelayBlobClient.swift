import Foundation

public enum RelayBlobError: Error, Sendable, Equatable {
    case invalidBaseURL
    case httpStatus(Int)
    case invalidResponse
}

/// HTTP client for uploading/downloading E2EE media blobs (`PUT/GET /blob/:room/:blobID`)
/// and publishing single envelopes (`POST /publish`) from short-lived extensions (Share Extension / App Intents).
public struct RelayBlobClient: Sendable {
    public let httpBaseURL: URL
    private let roomAuthToken: String?
    private let session: URLSession

    public static let fastSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config)
    }()

    public init?(relayBaseURL: URL, roomAuthToken: String? = nil, session: URLSession = RelayBlobClient.fastSession) {
        guard session.configuration.identifier == nil,
              var components = RelayEndpoint.validatedComponents(for: relayBaseURL) else {
            return nil
        }
        switch components.scheme {
        case "wss", "https":
            components.scheme = "https"
        case "ws", "http":
            components.scheme = "http"
        default:
            return nil
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let normalized = components.url else { return nil }
        self.httpBaseURL = normalized
        self.roomAuthToken = roomAuthToken
        self.session = session
    }

    private func applyAuthHeader(to request: inout URLRequest, overrideToken: String?) {
        let token = (overrideToken ?? roomAuthToken)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let token, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-ClipNest-Room-Auth")
        }
    }

    public func uploadEncryptedBlob(
        _ ciphertext: Data,
        roomID: String,
        blobID: String,
        roomAuthToken overrideToken: String? = nil
    ) async throws {
        let url = httpBaseURL
            .appendingPathComponent("blob")
            .appendingPathComponent(roomID)
            .appendingPathComponent(blobID)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(to: &request, overrideToken: overrideToken)
        request.timeoutInterval = 120

        let (_, response) = try await session.upload(for: request, from: ciphertext, delegate: RelayRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else {
            throw RelayBlobError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayBlobError.httpStatus(http.statusCode)
        }
    }

    public func downloadEncryptedBlob(
        roomID: String,
        blobID: String,
        roomAuthToken overrideToken: String? = nil
    ) async throws -> Data {
        let url = httpBaseURL
            .appendingPathComponent("blob")
            .appendingPathComponent(roomID)
            .appendingPathComponent(blobID)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuthHeader(to: &request, overrideToken: overrideToken)
        request.timeoutInterval = 120

        let (data, response) = try await session.data(for: request, delegate: RelayRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else {
            throw RelayBlobError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayBlobError.httpStatus(http.statusCode)
        }
        return data
    }

    /// Publishes an encrypted envelope via HTTP POST (ideal for Share Extension / App Intents without a long-lived WebSocket).
    public func publishEnvelope(_ envelope: SyncEnvelope, roomAuthToken overrideToken: String? = nil) async throws {
        guard var components = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false) else {
            throw RelayBlobError.invalidBaseURL
        }
        components.path = "/publish"
        components.queryItems = [
            URLQueryItem(name: "room", value: envelope.roomID),
            URLQueryItem(name: "device", value: envelope.senderDeviceID),
        ]
        guard let url = components.url else {
            throw RelayBlobError.invalidBaseURL
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(envelope)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(to: &request, overrideToken: overrideToken)
        request.timeoutInterval = 30

        let (_, response) = try await session.upload(for: request, from: body, delegate: RelayRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else {
            throw RelayBlobError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayBlobError.httpStatus(http.statusCode)
        }
    }

    /// Builds the `/recent` query URL with optional `since` (epoch ms) and `limit` bounds.
    public func makeRecentEnvelopesURL(
        roomID: String,
        deviceID: String,
        since: Date? = nil,
        limit: Int? = 8
    ) throws -> URL {
        guard var components = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false) else {
            throw RelayBlobError.invalidBaseURL
        }
        components.path = "/recent"
        var queryItems = [
            URLQueryItem(name: "room", value: roomID),
            URLQueryItem(name: "device", value: deviceID),
        ]
        if let since {
            let sinceMs = Int64((since.timeIntervalSince1970 * 1000.0).rounded())
            if sinceMs > 0 {
                queryItems.append(URLQueryItem(name: "since", value: String(sinceMs)))
            }
        }
        if let limit, limit > 0 {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw RelayBlobError.invalidBaseURL
        }
        return url
    }

    /// Fetches hot-cached recent encrypted envelopes over HTTP GET (used by manual pull, Widgets & App Intents).
    /// Returned envelopes are marked `isBackfill = true`.
    public func fetchRecentEnvelopes(
        roomID: String,
        deviceID: String,
        roomAuthToken overrideToken: String? = nil,
        since: Date? = nil,
        limit: Int? = 8
    ) async throws -> [SyncEnvelope] {
        let url = try makeRecentEnvelopesURL(
            roomID: roomID,
            deviceID: deviceID,
            since: since,
            limit: limit
        )

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuthHeader(to: &request, overrideToken: overrideToken)
        request.timeoutInterval = 8

        let (data, response) = try await session.data(for: request, delegate: RelayRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else {
            throw RelayBlobError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayBlobError.httpStatus(http.statusCode)
        }

        struct RecentResponse: Decodable {
            let ok: Bool
            let envelopes: [SyncEnvelope]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RecentResponse.self, from: data)
        return decoded.envelopes.map { envelope in
            var tagged = envelope
            tagged.isBackfill = true
            return tagged
        }
    }
}
