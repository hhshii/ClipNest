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

    @Test("Handles long alphanumeric identifiers, apostrophes, combining marks, and emoji adjacent to protected spans without crashing")
    func handlesAdjacentProtectedSpansSafely() {
        let edgeCases = [
            "don't12345",
            "aaaaaaaaa12345",
            "screenshot20261218",
            "cafe\u{0301}12345",
            "superlongidentifier12345suffix",
            "abcdefghij1234klmnop",
            "订单号123456已发货",
            "👨‍👩‍👧‍👦12345👨‍👩‍👧‍👦",
            "hello\r\n1234\r\nworld",
            "resumé/path/to/file.swift",
            "color#ff00aabbcc结束",
            "https://example.com/a?x=1中文紧跟",
        ]

        for sample in edgeCases {
            for mode in TextTokenizationMode.allCases {
                let tokens = TextTokenizer.tokenize(sample, mode: mode)
                #expect(!tokens.isEmpty)
                for idx in tokens.indices {
                    #expect(tokens[idx].range.lowerBound < tokens[idx].range.upperBound)
                    if idx + 1 < tokens.count {
                        #expect(tokens[idx].range.upperBound <= tokens[idx + 1].range.lowerBound)
                    }
                }
                let all = TextTokenizer.assemble(
                    tokens: tokens,
                    selectedIndices: Set(tokens.indices),
                    originalText: sample,
                    mode: mode
                )
                #expect(!all.isEmpty)
            }
        }
    }

    @Test("Bounded tokenization preserves original graphemes, protected entities and URL delimiters")
    func boundedSelection() {
        let samples = [
            "a1234\u{301} 联系 sf456@mail.example.com /bin/tool x1B1234 好👩🏽‍💻",
            "https://example.org//a/b?empty=&x=a=b&&q=1234#top",
            " \n  one \r\n \t\n two \n 三",
            "data:text/plain;base64," + String(repeating: "a1B2", count: 1024),
        ]
        for text in samples {
            for mode in TextTokenizationMode.allCases {
                let full = TextTokenizer.tokenize(text, mode: mode)
                let limited = TextTokenizer.tokenize(text, mode: mode, limit: 3)
                #expect(limited.map(\.text) == full.prefix(3).map(\.text))
                #expect(limited.map(\.kind) == full.prefix(3).map(\.kind))
                #expect(full.allSatisfy { text[$0.range] == $0.text })
                let assembled = TextTokenizer.assemble(tokens: full, selectedIndices: Set(full.indices), originalText: text, mode: mode)
                #expect(assembled == text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        #expect(TextTokenizer.tokenize("a1234\u{301} 发货").first?.text == "a1234\u{301}")
        #expect(TextTokenizer.tokenize("012345", limit: 0).isEmpty)
    }
}
