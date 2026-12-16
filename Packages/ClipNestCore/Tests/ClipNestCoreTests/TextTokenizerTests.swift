import ClipNestCore
import Foundation
import Testing

@Suite("TextTokenizer (Big Bang)")
struct TextTokenizerTests {
    @Test("Preserves order codes, emails, URLs, and hex colors in mixed CJK/Latin text")
    func preservesStructuredEntities() {
        let text = "顺丰单号 SF1482930412 已发出，联系 team@example.com，色值 #2563EB，验证码 849201"
        let tokens = TextTokenizer.tokenize(text, mode: .smart)
        let texts = tokens.map(\.text)

        #expect(texts.contains("SF1482930412"))
        #expect(texts.contains("team@example.com"))
        #expect(texts.contains("#2563EB"))
        #expect(texts.contains("849201"))

        let entityKinds = Dictionary(tokens.map { ($0.text, $0.kind) }, uniquingKeysWith: { first, _ in first })
        #expect(entityKinds["SF1482930412"] == .entity)
        #expect(entityKinds["team@example.com"] == .entity)
        #expect(entityKinds["#2563EB"] == .entity)
        #expect(entityKinds["849201"] == .entity)
    }

    @Test("Decomposes URLs into scheme, host, path segments, query keys/values, and fragment")
    func decomposesURLStructure() {
        let url = "https://developer.apple.com/documentation/swiftui?utm_source=x&id=94821#overview"
        #expect(TextTokenizer.isSingleURL(url))

        let tokens = TextTokenizer.tokenize(url, mode: .smart)
        #expect(tokens.map(\.text) == [
            "https://",
            "developer.apple.com",
            "documentation",
            "swiftui",
            "utm_source",
            "x",
            "id",
            "94821",
            "overview",
        ])
        #expect(tokens[1].kind == .urlHost)
        #expect(tokens[2].kind == .urlPath)
        #expect(tokens[6].kind == .urlQueryKey)
        #expect(tokens[7].kind == .urlQueryValue)
        #expect(tokens[8].kind == .urlFragment)

        // Swiping contiguous URL tokens preserves exact delimiters (`/`, `=`)!
        let cleanURL = TextTokenizer.assemble(tokens: tokens, selectedIndices: [0, 1, 2, 3], originalText: url)
        #expect(cleanURL == "https://developer.apple.com/documentation/swiftui")

        let queryPair = TextTokenizer.assemble(tokens: tokens, selectedIndices: [6, 7], originalText: url)
        #expect(queryPair == "id=94821")

        let singleValue = TextTokenizer.assemble(tokens: tokens, selectedIndices: [7], originalText: url)
        #expect(singleValue == "94821")
    }

    @Test("Contiguous selection preserves original spacing and non-contiguous selection joins smartly")
    func assemblesContiguousAndDisjointSelections() {
        let text = "Hello ClipNest world 剪存 跨设备 同步"
        let tokens = TextTokenizer.tokenize(text, mode: .smart)

        let contiguous = TextTokenizer.assemble(tokens: tokens, selectedIndices: [0, 1, 2], originalText: text)
        #expect(contiguous == "Hello ClipNest world")

        // Non-contiguous ASCII words get a single space between them
        let disjointASCII = TextTokenizer.assemble(tokens: tokens, selectedIndices: [0, 2], originalText: text)
        #expect(disjointASCII == "Hello world")

        // Selecting all tokens reproduces full trimmed content cleanly
        let all = TextTokenizer.assemble(tokens: tokens, selectedIndices: Set(tokens.indices), originalText: text)
        #expect(all == text)
    }

    @Test("Character mode splits every non-whitespace character")
    func characterModeSplitsGranularly() {
        let text = "A1 你好"
        let tokens = TextTokenizer.tokenize(text, mode: .character)
        #expect(tokens.map(\.text) == ["A", "1", "你", "好"])
        let assembled = TextTokenizer.assemble(tokens: tokens, selectedIndices: [1, 2], originalText: text)
        #expect(assembled == "1 你")
    }

    @Test("Line mode splits multi-line snippets and joins non-contiguous lines with newline")
    func lineModeSplitsMultiLine() {
        let text = "git fetch origin\ngit rebase origin/main\ngit push --force-with-lease"
        #expect(TextTokenizer.supportsLineMode(for: text))

        let tokens = TextTokenizer.tokenize(text, mode: .line)
        #expect(tokens.count == 3)
        let picked = TextTokenizer.assemble(tokens: tokens, selectedIndices: [0, 2], originalText: text, mode: .line)
        #expect(picked == "git fetch origin\ngit push --force-with-lease")
    }
}
