import Foundation

public enum RelayBlobError: Error, Sendable, Equatable {
    case invalidBaseURL, httpStatus(Int), invalidResponse
}

public struct RelayBlobClient: Sendable {
    public let httpBaseURL: URL
    private let roomAuthToken: String?, session: URLSession

    public static let fastSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = false; c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 120
        return URLSession(configuration: c)
    }()

    /// A short-lived extension cannot wait for a desktop-sized media transfer timeout.
    static let handoffSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = 6
        return URLSession(configuration: configuration)
    }()

    public init?(relayBaseURL: URL, roomAuthToken: String? = nil, session: URLSession = RelayBlobClient.fastSession) {
        guard session.configuration.identifier == nil, var c = RelayEndpoint.validatedComponents(for: relayBaseURL) else { return nil }
        switch c.scheme { case "wss", "https": c.scheme = "https"; case "ws", "http": c.scheme = "http"; default: return nil }
        c.path = ""; c.query = nil; c.fragment = nil
        guard let normalized = c.url else { return nil }
        self.httpBaseURL = normalized; self.roomAuthToken = roomAuthToken; self.session = session
    }

    private func makeRequest(url: URL, method: String, contentType: String? = nil, timeout: TimeInterval, overrideToken: String?) -> URLRequest {
        var req = URLRequest(url: url); req.httpMethod = method; req.timeoutInterval = timeout
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let token = (overrideToken ?? roomAuthToken)?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-ClipNest-Room-Auth")
        }
        return req
    }

    private func checkHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw RelayBlobError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw RelayBlobError.httpStatus(http.statusCode) }
    }

    public func uploadEncryptedBlob(_ ciphertext: Data, roomID: String, blobID: String, roomAuthToken overrideToken: String? = nil) async throws {
        let url = httpBaseURL.appendingPathComponent("blob").appendingPathComponent(roomID).appendingPathComponent(blobID)
        let req = makeRequest(url: url, method: "PUT", contentType: "application/octet-stream", timeout: 120, overrideToken: overrideToken)
        let (_, resp) = try await session.upload(for: req, from: ciphertext, delegate: RelayRedirectDelegate.shared)
        try checkHTTP(resp)
    }

    public func downloadEncryptedBlob(roomID: String, blobID: String, roomAuthToken overrideToken: String? = nil) async throws -> Data {
        let url = httpBaseURL.appendingPathComponent("blob").appendingPathComponent(roomID).appendingPathComponent(blobID)
        let (data, resp) = try await session.data(for: makeRequest(url: url, method: "GET", timeout: 120, overrideToken: overrideToken), delegate: RelayRedirectDelegate.shared)
        try checkHTTP(resp); return data
    }

    public func publishEnvelope(_ envelope: SyncEnvelope, roomAuthToken overrideToken: String? = nil) async throws {
        guard var c = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false) else { throw RelayBlobError.invalidBaseURL }
        c.path = "/publish"
        c.queryItems = [URLQueryItem(name: "room", value: envelope.roomID), URLQueryItem(name: "device", value: envelope.senderDeviceID)]
        guard let url = c.url else { throw RelayBlobError.invalidBaseURL }
        let req = makeRequest(url: url, method: "POST", contentType: "application/json", timeout: 30, overrideToken: overrideToken)
        let (_, resp) = try await session.upload(for: req, from: try SyncJSON.encoder.encode(envelope), delegate: RelayRedirectDelegate.shared)
        try checkHTTP(resp)
    }

    public func makeRecentEnvelopesURL(roomID: String, deviceID: String, since: Date? = nil, limit: Int? = 8) throws -> URL {
        guard var c = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false) else { throw RelayBlobError.invalidBaseURL }
        c.path = "/recent"
        var q = [URLQueryItem(name: "room", value: roomID), URLQueryItem(name: "device", value: deviceID)]
        if let since, case let ms = Int64((since.timeIntervalSince1970 * 1000.0).rounded()), ms > 0 { q.append(URLQueryItem(name: "since", value: String(ms))) }
        if let limit, limit > 0 { q.append(URLQueryItem(name: "limit", value: String(limit))) }
        c.queryItems = q
        guard let url = c.url else { throw RelayBlobError.invalidBaseURL }
        return url
    }

    public func fetchRecentEnvelopes(roomID: String, deviceID: String, roomAuthToken overrideToken: String? = nil,
                                     since: Date? = nil, limit: Int? = 8) async throws -> [SyncEnvelope] {
        let url = try makeRecentEnvelopesURL(roomID: roomID, deviceID: deviceID, since: since, limit: limit)
        let (data, resp) = try await session.data(for: makeRequest(url: url, method: "GET", timeout: 8, overrideToken: overrideToken), delegate: RelayRedirectDelegate.shared)
        try checkHTTP(resp)
        struct RecentResponse: Decodable { let ok: Bool; let envelopes: [SyncEnvelope] }
        return try SyncJSON.decoder.decode(RecentResponse.self, from: data).envelopes.map { var e = $0; e.isBackfill = true; return e }
    }
}
