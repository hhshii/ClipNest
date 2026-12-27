import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

public enum TextTokenizationMode: String, CaseIterable, Sendable, Identifiable {
    case smart, character, line
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .smart: "智能分词"; case .character: "按字"; case .line: "按行" }
    }
}

public enum TextTokenKind: String, Sendable, Equatable {
    case word, entity, urlScheme, urlHost, urlPath, urlQueryKey, urlQueryValue, urlFragment, punctuation, character, line
}

public struct TextToken: Identifiable, Hashable, Sendable {
    public let id: Int, text: String, kind: TextTokenKind, range: Range<String.Index>, hasLineBreakAfter: Bool
    public init(id: Int, text: String, kind: TextTokenKind, range: Range<String.Index>, hasLineBreakAfter: Bool = false) {
        self.id = id; self.text = text; self.kind = kind; self.range = range; self.hasLineBreakAfter = hasLineBreakAfter
    }
}

/// On-device Big Bang (大爆炸) tokenizer preserving exact `Range<String.Index>` slices into the source string.
public enum TextTokenizer {
    public static func supportsLineMode(for text: String) -> Bool {
        if !text.utf8.contains(where: { $0 < 32 || $0 >= 128 }) { return false }
        var seenLine = false, inLine = false
        for c in text {
            if c.isNewline { inLine = false }
            else if !inLine && !c.isWhitespace { if seenLine { return true }; seenLine = true; inLine = true }
        }
        return false
    }

    public static func isSingleURL(_ text: String) -> Bool {
        let trimmed = trim(text)
        guard let marker = trimmed.prefix(8).range(of: "://"),
              ["http", "https", "ftp", "ws", "wss"].contains(trimmed[..<marker.lowerBound].lowercased()),
              !trimmed.contains(where: \.isWhitespace) else { return false }
        return URLComponents(string: String(trimmed))?.host?.isEmpty == false
    }

    public static func tokenize(_ text: String, mode: TextTokenizationMode = .smart, preferURLBreakdown: Bool = true) -> [TextToken] {
        tokenize(text, mode: mode, preferURLBreakdown: preferURLBreakdown, limit: .max)
    }

    public static func tokenize(_ text: String, mode: TextTokenizationMode = .smart, preferURLBreakdown: Bool = true, limit: Int) -> [TextToken] {
        guard !text.isEmpty, limit > 0 else { return [] }
        var builder = TokenBuilder(text: text, limit: limit)
        switch mode {
        case .character: builder.appendCharacters(text[...], kind: .character)
        case .line:
            var start = text.startIndex
            while start < text.endIndex && !builder.full {
                let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
                builder.appendTrimmedLine(text[start..<end])
                guard end < text.endIndex else { break }
                start = text.index(after: end)
            }
        case .smart:
            if preferURLBreakdown && isSingleURL(text) { builder.appendURL() } else { builder.appendSmartText() }
        }
        return builder.tokens()
    }

    /// Slice contiguous selections from the source so all original separators survive.
    public static func assemble(tokens: [TextToken], selectedIndices: Set<Int>, originalText: String, mode: TextTokenizationMode = .smart) -> String {
        var output = ""
        for run in IndexSet(selectedIndices.filter { tokens.indices.contains($0) }).rangeView {
            let lower = tokens[run.lowerBound].range.lowerBound, upper = tokens[run.upperBound - 1].range.upperBound
            guard lower <= upper, upper <= originalText.endIndex else { continue }
            let slice = originalText[lower..<upper]
            if !output.isEmpty && mode == .line { output.append("\n") }
            else if let last = output.last, let first = slice.first,
                    last.isASCII && (last.isLetter || last.isNumber), first.isASCII && (first.isLetter || first.isNumber) { output.append(" ") }
            output.append(contentsOf: slice)
        }
        return output
    }

    // MARK: - Fast Byte Predicates

    @inline(__always) private static func isAlpha(_ b: UInt8) -> Bool { let l = b | 0x20; return l >= 0x61 && l <= 0x7A }
    @inline(__always) private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) private static func isAlnum(_ b: UInt8) -> Bool { isDigit(b) || isAlpha(b) }
    @inline(__always) private static func isCompoundSep(_ b: UInt8) -> Bool { b == 0x2E || b == 0x5F || b == 0x3A || b == 0x2D }

    private static func trim(_ text: String) -> Substring {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }), let last = text.lastIndex(where: { !$0.isWhitespace }) else {
            return text[text.startIndex..<text.startIndex]
        }
        return text[first...last]
    }

    // MARK: - TokenBuilder

    private struct TokenBuilder {
        let text: String, limit: Int
        #if canImport(NaturalLanguage)
        lazy var wordTokenizer = NLTokenizer(unit: .word)
        #endif
        var spans: [(Range<String.Index>, TextTokenKind)] = []
        var full: Bool { spans.count >= limit }

        mutating func append(_ slice: Substring, _ kind: TextTokenKind) {
            guard !slice.isEmpty, !full else { return }; spans.append((slice.startIndex..<slice.endIndex, kind))
        }

        mutating func appendCharacters(_ slice: Substring, kind: TextTokenKind) {
            for index in slice.indices {
                if full { break }
                if slice[index].isWhitespace { continue }
                append(slice[index..<slice.index(after: index)], kind)
            }
        }

        mutating func appendTrimmedLine(_ line: Substring) {
            guard let s = line.firstIndex(where: { !$0.isWhitespace }), let e = line.lastIndex(where: { !$0.isWhitespace }) else { return }
            append(line[s...e], .line)
        }

        mutating func appendURL() {
            guard let start = text.firstIndex(where: { !$0.isWhitespace }), let end = text.lastIndex(where: { !$0.isWhitespace }),
                  let scheme = text[start...end].range(of: "://") else { return }
            append(text[start..<scheme.upperBound], .urlScheme)
            let url = text[scheme.upperBound...end]
            let authEnd = url.firstIndex { "/?#".contains($0) } ?? url.endIndex
            append(url[..<authEnd], .urlHost)
            let rem = url[authEnd...], hash = rem.firstIndex(of: "#") ?? rem.endIndex
            let res = rem[..<hash], q = res.firstIndex(of: "?") ?? hash
            for seg in res[..<q].split(separator: "/") { if full { return }; append(seg, .urlPath) }
            for pair in res[q...].dropFirst().split(separator: "&") {
                if full { return }
                let eq = pair.firstIndex(of: "=") ?? pair.endIndex
                append(pair[..<eq], .urlQueryKey); append(pair[eq...].dropFirst(), .urlQueryValue)
            }
            append(rem[hash...].dropFirst(), .urlFragment)
        }

        mutating func appendSmartText() {
            var occupied = IndexSet(), entities: [Range<String.Index>] = []
            func protect(_ range: Range<String.Index>) {
                let lo = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
                let hi = text.utf8.distance(from: text.startIndex, to: range.upperBound)
                guard !occupied.intersects(integersIn: lo..<hi) else { return }
                occupied.insert(integersIn: lo..<hi); entities.append(range)
            }
            if text.utf8.contains(0x3A), text.utf8.contains(0x2F), text.range(of: "://", options: .literal) != nil {
                text.ranges(of: #/https?://[^\s<>"'，。！？、；：（）【】《》]+/#).forEach(protect)
            }
            if text.utf8.contains(0x40) {
                for m in text.matches(of: #/([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})|[A-Za-z0-9._%+-]+/#) where m.1 != nil { protect(m.range) }
            }
            if text.utf8.contains(0x23) {
                text.ranges(of: #/#(?:[0-9A-Fa-f]{8}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{3})(?![0-9A-Fa-f])/#).forEach(protect)
            }
            if let slash = text.firstIndex(of: "/"), text[..<slash].contains("~") || text[text.index(after: slash)...].contains("/") {
                text.ranges(of: #/[~/][A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)+/#).forEach(protect)
            }
            // Byte offsets are character boundaries for ASCII identifiers. The Unicode path
            // keeps combining marks and non-ASCII decimal digits together.
            var copy = text
            let ascii = copy.withUTF8 { bytes in
                guard bytes.allSatisfy({ $0 < 128 }) else { return false }
                findASCIICodes(bytes, protect: protect)
                return true
            }
            if !ascii { findUnicodeCodes(protect: protect) }
            var cursor = text.startIndex
            for range in entities.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if full { return }
                appendWords(text[cursor..<range.lowerBound], ascii: ascii)
                append(text[range], .entity)
                cursor = range.upperBound
            }
            if !full { appendWords(text[cursor...], ascii: ascii) }
        }

        private func findASCIICodes(_ bytes: UnsafeBufferPointer<UInt8>, protect: (Range<String.Index>) -> Void) {
            let end = bytes.count
            func skip(_ start: Int, while matches: (UInt8) -> Bool) -> Int {
                var index = start
                while index < end && matches(bytes[index]) { index += 1 }
                return index
            }
            func mark(_ start: Int, _ stop: Int) {
                let utf8 = text.utf8
                let lower = utf8.index(utf8.startIndex, offsetBy: start)
                protect(lower..<utf8.index(lower, offsetBy: stop - start))
            }
            var index = 0
            var wordEnd = 0
            while index < end {
                if index >= wordEnd && isAlnum(bytes[index]) {
                    wordEnd = skip(index, while: isAlnum)
                    var stop = wordEnd
                    while stop + 1 < end, isCompoundSep(bytes[stop]), isAlnum(bytes[stop + 1]) {
                        stop = skip(stop + 1, while: isAlnum)
                    }
                    if stop > wordEnd {
                        mark(index, stop)
                        index = stop
                        continue
                    }
                }
                let digits = skip(index, while: isAlpha)
                let stop = skip(digits, while: isDigit)
                let hasPrefix = digits > index
                if stop - digits >= (hasPrefix ? 3 : 4) {
                    let upper = hasPrefix ? skip(stop, while: isAlnum) : stop
                    mark(index, upper)
                    index = upper
                } else {
                    index = digits + 1
                }
            }
        }

        private func findUnicodeCodes(protect: (Range<String.Index>) -> Void) {
            func isId(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
            var index = text.startIndex, wordEnd = index
            while index < text.endIndex {
                let c = text[index]
                if index >= wordEnd && isId(c) {
                    wordEnd = text[index...].prefix(while: isId).endIndex
                    var end = wordEnd
                    while end < text.endIndex && "._:-".contains(text[end]) {
                        let part = text[text.index(after: end)...].prefix(while: isId)
                        if part.isEmpty { break }; end = part.endIndex
                    }
                    if end > wordEnd { protect(index..<end); index = end; continue }
                }
                let start = index
                if c.isLetter && c.isASCII { index = text[index...].prefix { $0.isASCII && $0.isLetter }.endIndex }
                let digits = text[index...].prefix { $0.unicodeScalars.first?.properties.generalCategory == .decimalNumber }
                if digits.isEmpty { if start == index { text.formIndex(after: &index) }; continue }
                let hasPrefix = start < index
                if digits.prefix(4).count >= (hasPrefix ? 3 : 4) {
                    index = digits.endIndex
                    if hasPrefix { index = text[index...].prefix(while: isId).endIndex }
                    protect(start..<index)
                } else { text.formIndex(after: &index) }
            }
        }

        mutating func appendWords(_ slice: Substring, ascii: Bool) {
            guard let start = slice.firstIndex(where: { !$0.isWhitespace }) else { return }
            if slice.utf8.allSatisfy(isAlnum) {
                append(slice, .word)
                return
            }
            if ascii && !slice.utf8.contains(where: isAlnum) {
                appendCharacters(slice, kind: .punctuation)
                return
            }
            var cursor = start
            #if canImport(NaturalLanguage)
            let local = String(slice), tokenizer = wordTokenizer
            tokenizer.string = local
            tokenizer.enumerateTokens(in: local.startIndex..<local.endIndex) { range, _ in
                let lo = slice.utf8.index(slice.startIndex, offsetBy: local.utf8.distance(from: local.startIndex, to: range.lowerBound))
                let hi = slice.utf8.index(lo, offsetBy: local.utf8.distance(from: range.lowerBound, to: range.upperBound))
                guard cursor <= lo, lo < hi, hi <= slice.endIndex else { return true }
                appendCharacters(slice[cursor..<lo], kind: .punctuation); append(slice[lo..<hi], .word); cursor = hi
                return !full
            }
            #else
            while cursor < slice.endIndex && !full {
                let rest = slice[cursor...], word = rest.prefix { $0.isLetter || $0.isNumber }
                if word.isEmpty { appendCharacters(rest.prefix(1), kind: .punctuation); cursor = rest.index(after: cursor) }
                else { append(word, .word); cursor = word.endIndex }
            }
            #endif
            if !full { appendCharacters(slice[cursor...], kind: .punctuation) }
        }

        func tokens() -> [TextToken] {
            spans.indices.map { i in
                let (range, kind) = spans[i]
                let brk = i + 1 < spans.count && text[range.upperBound..<spans[i + 1].0.lowerBound].contains(where: \.isNewline)
                return TextToken(id: i, text: String(text[range]), kind: kind, range: range, hasLineBreakAfter: brk)
            }
        }
    }
}
