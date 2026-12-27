import Foundation

public struct ClassificationResult: Equatable, Sendable {
    public let kind: ClipContentKind
    public let tags: [String]
}

public enum ContentClassifier {
    private static let trackingParamExact: Set<String> = [
        "fbclid", "gclid", "spm", "vd_source", "share_source",
        "share_medium", "share_plat", "share_from", "from_spmid", "xsec_source",
    ]

    private nonisolated(unsafe) static let codeRegex = try! Regex(#"^\d{4,8}$"#)
    private nonisolated(unsafe) static let emailRegex = try! Regex(#"[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    public static func classify(text: String) -> ClassificationResult {
        if text.utf8.allSatisfy({ $0 < 0x80 }), let fast = RustCoreBridge.classifyFast(text) {
            return fast
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var tags: [String] = []
        var kind: ClipContentKind = .text

        if isStandaloneURL(trimmed) {
            kind = .url
            tags.append("url")
        } else if trimmed.hasPrefix("#"), trimmed.utf8.count <= 9, HexColor(hexString: trimmed) != nil {
            kind = .color
            tags.append("color")
        }

        if trimmed.prefix(9).count <= 8, trimmed.firstMatch(of: codeRegex) != nil {
            tags.append("code")
        }
        if trimmed.utf8.contains(UInt8(ascii: "@")), trimmed.firstMatch(of: emailRegex) != nil {
            tags.append("email")
        }
        if kind != .url, trimmed.utf8.contains(UInt8(ascii: ":")),
           trimmed.contains(#/https?://\S/#) {
            tags.append("url")
        }

        return ClassificationResult(kind: kind, tags: tags)
    }

    /// Removes common analytics/share tracking query parameters from URLs.
    public static func cleanTrackingParameters(from urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let question = trimmed.firstIndex(of: "?"), isStandaloneURL(trimmed) else { return trimmed }
        let fragment = trimmed.firstIndex(of: "#") ?? trimmed.endIndex
        guard question < fragment else { return trimmed }

        // Decode only names for comparison. Re-encoding values changes escaped '+' and signed URLs.
        let query = trimmed[trimmed.index(after: question)..<fragment]
        let pairs = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = pairs.filter { pair in
            let raw = String(pair.prefix { $0 != "=" })
            let name = (raw.removingPercentEncoding ?? raw).lowercased()
            return !name.hasPrefix("utm_") && !trackingParamExact.contains(name)
        }
        guard kept.count != pairs.count else { return trimmed }
        let remaining = kept.joined(separator: "&")
        return String(trimmed[..<question]) + (remaining.isEmpty ? "" : "?" + remaining) + trimmed[fragment...]
    }

    private static func isStandaloneURL(_ text: String) -> Bool {
        let prefix = text.prefix(8).lowercased()
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://"),
              !text.contains(where: \.isWhitespace) else { return false }
        return URL(string: text)?.host?.isEmpty == false
    }
}
