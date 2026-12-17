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
        } else if isHexColor(trimmed) {
            kind = .color
            tags.append("color")
        }

        if isVerificationCode(trimmed) {
            tags.append("code")
        }
        if containsEmail(trimmed) {
            tags.append("email")
        }
        if !tags.contains("url"), containsHTTPURL(trimmed) {
            tags.append("url")
        }

        return ClassificationResult(kind: kind, tags: tags)
    }

    /// Removes common analytics/share tracking query parameters from URLs.
    public static func cleanTrackingParameters(from urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.contains(UInt8(ascii: "?")),
              var components = URLComponents(string: trimmed),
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
        if filtered.count == queryItems.count {
            return trimmed
        }
        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.string ?? trimmed
    }

    private static func isStandaloneURL(_ text: String) -> Bool {
        guard hasHTTPPrefix(text),
              !text.contains(where: \.isWhitespace),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            return false
        }
        return true
    }

    private static func hasHTTPPrefix(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count >= 8 else { return false }
        var i = utf8.startIndex
        let b0 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b1 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b2 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b3 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        guard b0 == 0x68, b1 == 0x74, b2 == 0x74, b3 == 0x70 else { return false }
        let next = utf8[i]
        if (next | 0x20) == 0x73 {
            utf8.formIndex(after: &i)
            guard i < utf8.endIndex else { return false }
        }
        let c0 = utf8[i]; utf8.formIndex(after: &i)
        guard i < utf8.endIndex else { return false }
        let c1 = utf8[i]; utf8.formIndex(after: &i)
        guard i < utf8.endIndex else { return false }
        let c2 = utf8[i]
        return c0 == 0x3A && c1 == 0x2F && c2 == 0x2F
    }

    private static func isHexColor(_ text: String) -> Bool {
        let bytes = text.utf8
        let count = bytes.count
        guard count == 4 || count == 7 || count == 9 else { return false }
        var i = bytes.startIndex
        guard bytes[i] == 0x23 else { return false }
        bytes.formIndex(after: &i)
        while i < bytes.endIndex {
            let b = bytes[i]
            let isHex = (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x46)
                || (b >= 0x61 && b <= 0x66)
            if !isHex { return false }
            bytes.formIndex(after: &i)
        }
        return true
    }

    private static func isVerificationCode(_ text: String) -> Bool {
        let count = text.count
        guard count >= 4 && count <= 8 else { return false }
        return text.firstMatch(of: codeRegex) != nil
    }

    private static func containsEmail(_ text: String) -> Bool {
        guard text.utf8.contains(64) else { return false }
        return text.firstMatch(of: emailRegex) != nil
    }

    /// Fast zero-regex scanner matching `https?://\S+`.
    private static func containsHTTPURL(_ text: String) -> Bool {
        guard text.utf8.contains(0x3A) else { return false }
        let bytes = Array(text.utf8)
        let count = bytes.count
        guard count >= 8 else { return false }
        var i = 0
        while i <= count - 8 {
            if bytes[i] == 0x68,
               bytes[i + 1] == 0x74,
               bytes[i + 2] == 0x74,
               bytes[i + 3] == 0x70 {
                var p = i + 4
                if p < count && bytes[p] == 0x73 { p += 1 }
                if p + 3 < count,
                   bytes[p] == 0x3A, bytes[p + 1] == 0x2F, bytes[p + 2] == 0x2F {
                    let after = bytes[p + 3]
                    if after != 0x20 && after != 0x09 && after != 0x0A && after != 0x0D {
                        return true
                    }
                }
            }
            i += 1
        }
        return false
    }
}
