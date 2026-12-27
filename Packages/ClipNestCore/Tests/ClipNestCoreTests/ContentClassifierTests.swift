import ClipNestCore
import Foundation
import Testing

struct ContentClassifierTests {
    @Test(arguments: [
        "user.name+folder@sub.mail.example.com",
        "Email: <name@host.co.uk>, please reply.",
        "_@host.AB",
        "%@host.AB",
        "+@host.AB",
        "-@-.ab",
        ".@..ab",
        "name@host.ab9",
        "name@host.ab.9",
        "name@host.a.12.ab",
        "name@other@example.com",
        "你好👋name@example.com，欢迎",
        "éa@host.abé",
    ])
    func recognizesEmailSubstrings(text: String) {
        #expect(ContentClassifier.classify(text: text).tags.contains("email"))
    }

    @Test(arguments: [
        "@example.com",
        "name@.com",
        "name@host",
        "name@host.c",
        "name@host.a9b",
        "name@host_ab.cd",
        "name@host+ab.cd",
        "name@host%ab.cd",
        "name@@host.ab",
        "name @host.ab",
        "名字@host.ab",
        "é@host.ab",
        "name@例子.ab",
        "name@host.aK",
    ])
    func rejectsIncompleteEmailSubstrings(text: String) {
        #expect(!ContentClassifier.classify(text: text).tags.contains("email"))
    }

    @Test
    func matchesOriginalEmailRegexAtUnicodeBoundaries() {
        let original = #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
        let variations = [
            ["", "\u{600}", "👩\u{200D}"],
            ["", "name", "e\u{301}"],
            ["", "a", "_"],
            ["@", "@\u{301}", "＠"],
            ["", "host", "例子"],
            [".", ".\u{FE0F}", ".."],
            ["ab", "a", "aK"],
            ["", "\u{301}", "\u{200D}"],
            ["", " other@host.cd", " 👋"],
        ]
        let inputs = variations.reduce([""]) { prefixes, endings in
            prefixes.flatMap { prefix in endings.map { prefix + $0 } }
        }
        for text in inputs {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = trimmed.range(of: original, options: .regularExpression) != nil
            #expect(ContentClassifier.classify(text: text).tags.contains("email") == expected, "\(text.debugDescription)")
        }
    }

    @Test
    func scansLongTextWithoutSkippingEmailDetection() {
        let base64 = Data(repeating: 65, count: 12_288).base64EncodedString()
        let dataURL = "data:application/octet-stream;base64,\(base64)"
        let plain = ContentClassifier.classify(text: dataURL)
        #expect(plain.kind == .text)
        #expect(plain.tags.isEmpty)

        let longLocal = String(repeating: "a", count: 16_384)
        let longDomain = String(repeating: "part.9-", count: 2_048)
        #expect(ContentClassifier.classify(text: "\(longLocal)@\(longDomain).z").tags.isEmpty)
        #expect(ContentClassifier.classify(text: "\(longLocal)@\(longDomain).io").tags == ["email"])
        #expect(ContentClassifier.classify(text: "\(dataURL) 👋 contact@example.com").tags == ["email"])
    }

    @Test
    func keepsContentKindsAndTagOrder() {
        let standalone = ContentClassifier.classify(text: " \nhttps://example.com/?from=user@example.com\t")
        #expect(standalone.kind == .url)
        #expect(standalone.tags == ["url", "email"])

        let embedded = ContentClassifier.classify(text: "Ask user@example.com or visit https://example.com.")
        #expect(embedded.kind == .text)
        #expect(embedded.tags == ["email", "url"])

        let color = ContentClassifier.classify(text: " #AcF \n")
        #expect(color.kind == .color)
        #expect(color.tags == ["color"])

        let code = ContentClassifier.classify(text: "\n١٢٣٤\t")
        #expect(code.kind == .text)
        #expect(code.tags == ["code"])
    }

    @Test("Cleaning a link leaves the surviving query bytes and fragment intact")
    func preservesEncodedParameters() {
        let clean = "https://example.org/p?next=a%2Fb%3Fc%3D1&tag=1&tag=2&sig=a%2Bb%3D#frag?utm_test=1"
        let dirty = clean.replacingOccurrences(of: "?next", with: "?%75tm_source=x&next")
        #expect(ContentClassifier.cleanTrackingParameters(from: dirty) == clean)
        #expect(ContentClassifier.cleanTrackingParameters(from: clean) == clean)
        if RustCoreBridge.isAvailable {
            #expect(RustCoreBridge.classifyText(dirty)?.cleanedText == clean)
            let fragment = "https://example.org/#/details?utm_medium=keep"
            #expect(RustCoreBridge.classifyText(fragment)?.cleanedText == fragment)
        }
    }
}
