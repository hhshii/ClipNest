import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

public enum TextTokenizationMode: String, CaseIterable, Sendable, Identifiable {
    case smart
    case character
    case line

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .smart: return "智能分词"
        case .character: return "按字"
        case .line: return "按行"
        }
    }
}

public enum TextTokenKind: String, Sendable, Equatable {
    case word
    case entity
    case urlScheme
    case urlHost
    case urlPath
    case urlQueryKey
    case urlQueryValue
    case urlFragment
    case punctuation
    case character
    case line
}

public struct TextToken: Identifiable, Hashable, Sendable {
    public let id: Int
    public let text: String
    public let kind: TextTokenKind
    public let range: Range<String.Index>
    public let hasLineBreakAfter: Bool

    public init(
        id: Int,
        text: String,
        kind: TextTokenKind,
        range: Range<String.Index>,
        hasLineBreakAfter: Bool = false
    ) {
        self.id = id
        self.text = text
        self.kind = kind
        self.range = range
        self.hasLineBreakAfter = hasLineBreakAfter
    }
}

/// On-device Big Bang (大爆炸) tokenizer tailored for clipboard text, URLs, codes, and mixed CJK/Latin text.
/// Preserves exact `Range<String.Index>` slices into the original string so contiguous swipe selections
/// copy the exact original substring (whitespace, punctuation, URL delimiters, and newlines intact).
public enum TextTokenizer {
    private nonisolated(unsafe) static let urlRegex = try! Regex(#"https?://[^\s<>"'，。！？、；：（）【】《》]+"#)
    private nonisolated(unsafe) static let emailRegex = try! Regex(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)
    private nonisolated(unsafe) static let hexColorRegex = try! Regex(#"#(?:[0-9A-Fa-f]{8}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{3})(?![0-9A-Fa-f])"#)
    private nonisolated(unsafe) static let pathRegex = try! Regex(#"(?:~|/)[A-Za-z0-9._\-]+(?:/[A-Za-z0-9._\-]+)+"#)
    private nonisolated(unsafe) static let structuredCodeRegex = try! Regex(#"[A-Za-z0-9]+(?:[._\-:][A-Za-z0-9]+)+|[A-Za-z]+\d{3,}[A-Za-z0-9]*|\d{4,}"#)

    public static func supportsLineMode(for text: String) -> Bool {
        let nonEmptyLines = text.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return nonEmptyLines.count >= 2
    }

    public static func isSingleURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "ftp", "ws", "wss"].contains(scheme),
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    public static func tokenize(
        _ text: String,
        mode: TextTokenizationMode = .smart,
        preferURLBreakdown: Bool = true
    ) -> [TextToken] {
        guard !text.isEmpty else { return [] }
        switch mode {
        case .character:
            return tokenizeCharacters(in: text)
        case .line:
            return tokenizeLines(in: text)
        case .smart:
            if preferURLBreakdown, isSingleURL(text) {
                let urlTokens = tokenizeURL(in: text)
                if !urlTokens.isEmpty {
                    return urlTokens
                }
            }
            return tokenizeSmartText(in: text)
        }
    }

    /// Reconstructs the selected text:
    /// - Contiguous index runs slice directly from `originalText` (preserving original spaces,
    ///   slashes, `=`, `&`, punctuation, and formatting with 100% fidelity).
    /// - Non-contiguous runs join smartly (newline in `.line` mode, space between ASCII alphanumerics,
    ///   seamless concatenation for CJK).
    public static func assemble(
        tokens: [TextToken],
        selectedIndices: Set<Int>,
        originalText: String,
        mode: TextTokenizationMode = .smart
    ) -> String {
        let sorted = selectedIndices
            .filter { $0 >= 0 && $0 < tokens.count }
            .sorted()
        guard !sorted.isEmpty else { return "" }

        var runs: [ClosedRange<Int>] = []
        var runStart = sorted[0]
        var runEnd = sorted[0]
        for idx in sorted.dropFirst() {
            if idx == runEnd + 1 {
                runEnd = idx
            } else {
                runs.append(runStart...runEnd)
                runStart = idx
                runEnd = idx
            }
        }
        runs.append(runStart...runEnd)

        var output = ""
        for run in runs {
            let lower = tokens[run.lowerBound].range.lowerBound
            let upper = tokens[run.upperBound].range.upperBound
            let slice: Substring
            if lower <= upper {
                slice = originalText[lower..<upper]
            } else {
                slice = Substring(tokens[run].map(\.text).joined())
            }
            if !output.isEmpty {
                if mode == .line {
                    output.append("\n")
                } else if shouldInsertSpace(between: output, and: slice) {
                    output.append(" ")
                }
            }
            output.append(contentsOf: slice)
        }
        return output
    }

    // MARK: - Character & Line Modes

    private static func tokenizeCharacters(in text: String) -> [TextToken] {
        var raw: [(Range<String.Index>, TextTokenKind)] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let ch = text[idx]
            if !ch.isWhitespace {
                raw.append((idx..<next, .character))
            }
            idx = next
        }
        return finalizeTokens(raw, in: text)
    }

    private static func tokenizeLines(in text: String) -> [TextToken] {
        var raw: [(Range<String.Index>, TextTokenKind)] = []
        var lineStart = text.startIndex
        var idx = text.startIndex

        func flushLine(end: String.Index) {
            var start = lineStart
            var finish = end
            while start < finish && text[start].isWhitespace {
                start = text.index(after: start)
            }
            while finish > start && text[text.index(before: finish)].isWhitespace {
                finish = text.index(before: finish)
            }
            if start < finish {
                raw.append((start..<finish, .line))
            }
        }

        while idx < text.endIndex {
            if text[idx].isNewline {
                flushLine(end: idx)
                idx = text.index(after: idx)
                lineStart = idx
            } else {
                idx = text.index(after: idx)
            }
        }
        flushLine(end: text.endIndex)
        return finalizeTokens(raw, in: text)
    }

    // MARK: - Structured URL Breakdown

    private static func tokenizeURL(in text: String) -> [TextToken] {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && text[start].isWhitespace { start = text.index(after: start) }
        while end > start && text[text.index(before: end)].isWhitespace { end = text.index(before: end) }
        guard start < end else { return [] }

        var raw: [(Range<String.Index>, TextTokenKind)] = []
        var cursor = start

        // 1. Scheme (`https://`)
        if let schemeSep = text[cursor..<end].range(of: "://") {
            raw.append((cursor..<schemeSep.upperBound, .urlScheme))
            cursor = schemeSep.upperBound
        }

        // 2. Authority / Host (up to first `/`, `?`, or `#`)
        let authorityEnd = text[cursor..<end].firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? end
        if cursor < authorityEnd {
            raw.append((cursor..<authorityEnd, .urlHost))
            cursor = authorityEnd
        }

        // 3. Path segments (between `/` delimiters, up to `?` or `#`)
        let pathEnd = text[cursor..<end].firstIndex { $0 == "?" || $0 == "#" } ?? end
        if cursor < pathEnd {
            var segCursor = cursor
            while segCursor < pathEnd {
                if text[segCursor] == "/" {
                    segCursor = text.index(after: segCursor)
                    continue
                }
                let nextSlash = text[segCursor..<pathEnd].firstIndex(of: "/") ?? pathEnd
                if segCursor < nextSlash {
                    raw.append((segCursor..<nextSlash, .urlPath))
                }
                segCursor = nextSlash
            }
            cursor = pathEnd
        }

        // 4. Query parameters (`key=value` split cleanly into key + value chips)
        if cursor < end && text[cursor] == "?" {
            cursor = text.index(after: cursor)
            let queryEnd = text[cursor..<end].firstIndex(of: "#") ?? end
            var qCursor = cursor
            while qCursor < queryEnd {
                if text[qCursor] == "&" {
                    qCursor = text.index(after: qCursor)
                    continue
                }
                let pairEnd = text[qCursor..<queryEnd].firstIndex(of: "&") ?? queryEnd
                if let eqIdx = text[qCursor..<pairEnd].firstIndex(of: "=") {
                    if qCursor < eqIdx {
                        raw.append((qCursor..<eqIdx, .urlQueryKey))
                    }
                    let valStart = text.index(after: eqIdx)
                    if valStart < pairEnd {
                        raw.append((valStart..<pairEnd, .urlQueryValue))
                    }
                } else if qCursor < pairEnd {
                    raw.append((qCursor..<pairEnd, .urlQueryKey))
                }
                qCursor = pairEnd
            }
            cursor = queryEnd
        }

        // 5. Fragment (`#section`)
        if cursor < end && text[cursor] == "#" {
            let fragStart = text.index(after: cursor)
            if fragStart < end {
                raw.append((fragStart..<end, .urlFragment))
            }
        }

        return finalizeTokens(raw, in: text)
    }

    // MARK: - Smart Mixed CJK / Latin / Entity Tokenization

    private static func tokenizeSmartText(in text: String) -> [TextToken] {
        let protectedSpans = findProtectedSpans(in: text)
        var raw: [(Range<String.Index>, TextTokenKind)] = []
        var cursor = text.startIndex

        for span in protectedSpans {
            if cursor < span.lowerBound {
                appendNaturalTokens(in: text, subrange: cursor..<span.lowerBound, into: &raw)
            }
            raw.append((span, .entity))
            cursor = span.upperBound
        }

        if cursor < text.endIndex {
            appendNaturalTokens(in: text, subrange: cursor..<text.endIndex, into: &raw)
        }

        return finalizeTokens(raw, in: text)
    }

    private static func findProtectedSpans(in text: String) -> [Range<String.Index>] {
        let patterns: [Regex<AnyRegexOutput>] = [
            urlRegex,
            emailRegex,
            hexColorRegex,
            pathRegex,
            structuredCodeRegex,
        ]

        var accepted: [Range<String.Index>] = []
        for pattern in patterns {
            for match in text.matches(of: pattern) {
                let candidate = match.range
                let overlaps = accepted.contains { existing in
                    candidate.lowerBound < existing.upperBound && existing.lowerBound < candidate.upperBound
                }
                if !overlaps {
                    accepted.append(candidate)
                }
            }
        }
        accepted.sort { $0.lowerBound < $1.lowerBound }
        return accepted
    }

    private static func appendNaturalTokens(
        in text: String,
        subrange: Range<String.Index>,
        into output: inout [(Range<String.Index>, TextTokenKind)]
    ) {
        guard subrange.lowerBound < subrange.upperBound else { return }

        #if canImport(NaturalLanguage)
        // Tokenize an isolated copy of `subrange` so NLTokenizer can never expand a token
        // past `subrange` into an adjacent protected span (which would create inverted gap ranges
        // in `finalizeTokens`) and stays O(|subrange|) even when a long string has many spans.
        let slice = String(text[subrange])
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = slice
        var wordRanges: [Range<String.Index>] = []
        var sliceUTF8Cursor = slice.utf8.startIndex
        var textUTF8Cursor = subrange.lowerBound
        tokenizer.enumerateTokens(in: slice.startIndex..<slice.endIndex) { range, _ in
            let clampedSliceLower = max(range.lowerBound, sliceUTF8Cursor)
            let clampedSliceUpper = min(range.upperBound, slice.utf8.endIndex)
            guard clampedSliceLower < clampedSliceUpper else { return true }
            let delta = slice.utf8.distance(from: sliceUTF8Cursor, to: clampedSliceLower)
            let length = slice.utf8.distance(from: clampedSliceLower, to: clampedSliceUpper)
            let mappedLower = text.utf8.index(textUTF8Cursor, offsetBy: delta)
            let mappedUpper = text.utf8.index(mappedLower, offsetBy: length)
            sliceUTF8Cursor = clampedSliceUpper
            textUTF8Cursor = mappedUpper
            let safeLower = max(mappedLower, subrange.lowerBound)
            let safeUpper = min(mappedUpper, subrange.upperBound)
            if safeLower < safeUpper {
                wordRanges.append(safeLower..<safeUpper)
            }
            return true
        }
        #else
        var wordRanges: [Range<String.Index>] = []
        var idx = subrange.lowerBound
        while idx < subrange.upperBound {
            if text[idx].isLetter || text[idx].isNumber {
                let start = idx
                while idx < subrange.upperBound && (text[idx].isLetter || text[idx].isNumber) {
                    idx = text.index(after: idx)
                }
                let end = min(idx, subrange.upperBound)
                if start < end {
                    wordRanges.append(start..<end)
                }
            } else {
                idx = text.index(after: idx)
            }
        }
        #endif

        var cursor = subrange.lowerBound
        for wordRange in wordRanges {
            let safeLower = max(wordRange.lowerBound, cursor)
            let safeUpper = min(wordRange.upperBound, subrange.upperBound)
            guard safeLower < safeUpper else { continue }
            if cursor < safeLower {
                appendPunctuationTokens(in: text, subrange: cursor..<safeLower, into: &output)
            }
            output.append((safeLower..<safeUpper, .word))
            cursor = safeUpper
        }
        if cursor < subrange.upperBound {
            appendPunctuationTokens(in: text, subrange: cursor..<subrange.upperBound, into: &output)
        }
    }

    private static func appendPunctuationTokens(
        in text: String,
        subrange: Range<String.Index>,
        into output: inout [(Range<String.Index>, TextTokenKind)]
    ) {
        var idx = subrange.lowerBound
        while idx < subrange.upperBound {
            let stepped = text.index(after: idx)
            let next = stepped <= subrange.upperBound ? stepped : subrange.upperBound
            guard next > idx else { break }
            if !text[idx..<next].allSatisfy(\.isWhitespace) {
                output.append((idx..<next, .punctuation))
            }
            idx = next
        }
    }

    private static func finalizeTokens(
        _ raw: [(Range<String.Index>, TextTokenKind)],
        in text: String
    ) -> [TextToken] {
        guard !raw.isEmpty else { return [] }
        // Enforce strictly monotonic, non-overlapping ranges as a final invariant so
        // gap slicing and contiguous reassembly can never trap on malformed boundaries.
        var sanitized: [(Range<String.Index>, TextTokenKind)] = []
        sanitized.reserveCapacity(raw.count)
        var lastUpper = text.startIndex
        for (range, kind) in raw {
            let clampedLower = max(range.lowerBound, lastUpper)
            let clampedUpper = min(range.upperBound, text.endIndex)
            guard clampedLower < clampedUpper else { continue }
            sanitized.append((clampedLower..<clampedUpper, kind))
            lastUpper = clampedUpper
        }
        guard !sanitized.isEmpty else { return [] }

        var result: [TextToken] = []
        result.reserveCapacity(sanitized.count)
        for index in sanitized.indices {
            let (range, kind) = sanitized[index]
            let hasBreak: Bool
            if index + 1 < sanitized.count {
                let nextLower = sanitized[index + 1].0.lowerBound
                if range.upperBound <= nextLower {
                    let gap = range.upperBound..<nextLower
                    hasBreak = text[gap].contains(where: \.isNewline)
                } else {
                    hasBreak = false
                }
            } else {
                hasBreak = false
            }
            result.append(
                TextToken(
                    id: index,
                    text: String(text[range]),
                    kind: kind,
                    range: range,
                    hasLineBreakAfter: hasBreak
                )
            )
        }
        return result
    }

    private static func shouldInsertSpace(between left: String, and right: Substring) -> Bool {
        guard let last = left.last, let first = right.first else { return false }
        let isLeftASCIIWord = last.isASCII && (last.isLetter || last.isNumber)
        let isRightASCIIWord = first.isASCII && (first.isLetter || first.isNumber)
        return isLeftASCIIWord && isRightASCIIWord
    }
}
