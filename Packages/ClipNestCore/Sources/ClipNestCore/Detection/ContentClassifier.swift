import Foundation

public struct ClassificationResult: Equatable, Sendable {
    public let kind: ClipContentKind
    public let tags: [String]
}

public enum ContentClassifier {
    private static let trackingParamPrefixes = ["utm_"]
    private static let trackingParamExact: Set<String> = [
        "fbclid", "gclid", "spm", "vd_source", "share_source",
        "share_medium", "share_plat", "share_from", "from_spmid", "xsec_source",
    ]

    public static func classify(text: String) -> ClassificationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var tags: [String] = []
        var kind: ClipContentKind = .text

        if isStandaloneURL(trimmed) {
            kind = .url
            tags.append("url")
        } else if isHexColor(trimmed) {
            kind = .color
            tags.append("color")
        }

        if trimmed.range(of: #"^\d{4,8}$"#, options: .regularExpression) != nil {
            tags.append("code")
        }
        if trimmed.utf8.contains(64),
           trimmed.range(of: #"[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression) != nil {
            tags.append("email")
        }
        if trimmed.range(of: #"https?://\S+"#, options: .regularExpression) != nil, !tags.contains("url") {
            tags.append("url")
        }

        return ClassificationResult(kind: kind, tags: tags)
    }

    /// Removes common analytics/share tracking query parameters from URLs.
    public static func cleanTrackingParameters(from urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let queryItems = components.queryItems,
              !queryItems.isEmpty else {
            return trimmed
        }

        let filtered = queryItems.filter { item in
            let lower = item.name.lowercased()
            if trackingParamExact.contains(lower) { return false }
            if trackingParamPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
            return true
        }
        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.string ?? trimmed
    }

    private static func isStandaloneURL(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            return false
        }
        return true
    }

    private static func isHexColor(_ text: String) -> Bool {
        text.range(of: #"^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$"#, options: .regularExpression) != nil
    }
}
