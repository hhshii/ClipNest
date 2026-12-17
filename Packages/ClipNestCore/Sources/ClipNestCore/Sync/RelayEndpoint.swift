import Foundation

public enum RelayEndpoint {
    public static func validate(_ text: String) -> Bool {
        baseURL(from: text) != nil
    }

    public static func baseURL(from text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let components = validatedComponents(for: url) else { return nil }
        return components.url
    }

    static func validatedComponents(for url: URL) -> URLComponents? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.percentEncodedHost?.lowercased(), !host.isEmpty,
              components.percentEncodedUser == nil, components.percentEncodedPassword == nil else { return nil }

        switch scheme {
        case "wss", "https": break
        case "ws", "http":
            guard isLoopback(host) else { return nil }
        default: return nil
        }
        components.scheme = scheme
        return components
    }

    private static func isLoopback(_ host: String) -> Bool {
        if host == "localhost" || host == "[::1]" || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy { octet in
            guard let value = UInt8(octet) else { return false }
            return String(value) == octet
        }
    }

    static func allowsRedirect(from originalURL: URL, to redirectedURL: URL) -> Bool {
        guard let original = validatedComponents(for: originalURL),
              let redirected = validatedComponents(for: redirectedURL),
              let originalScheme = original.scheme,
              let redirectedScheme = redirected.scheme,
              original.percentEncodedHost?.lowercased() == redirected.percentEncodedHost?.lowercased() else { return false }

        let originalIsSecure = originalScheme == "https" || originalScheme == "wss"
        let redirectedIsSecure = redirectedScheme == "https" || redirectedScheme == "wss"
        let defaultPort = originalIsSecure ? 443 : 80
        return originalIsSecure == redirectedIsSecure
            && (original.port ?? defaultPort) == (redirected.port ?? defaultPort)
    }
}

final class RelayRedirectDelegate: NSObject, URLSessionTaskDelegate {
    static let shared = RelayRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
              let redirectedURL = request.url,
              RelayEndpoint.allowsRedirect(from: originalURL, to: redirectedURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
