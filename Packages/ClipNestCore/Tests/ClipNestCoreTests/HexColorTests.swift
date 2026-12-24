import Foundation
import Testing
@testable import ClipNestCore

@Suite("HexColor parsing")
struct HexColorTests {
    @Test("Every length the classifier tags as a color parses", arguments: ["#F0A", "#ff00aa", "#FF00AACC", "  #f0A\n"])
    func parsesClassifiedColors(text: String) {
        #expect(ContentClassifier.classify(text: text).kind == .color)
        #expect(HexColor(hexString: text) != nil)
    }

    @Test("Short form expands each digit and defaults to opaque")
    func expandsShortForm() {
        #expect(HexColor(hexString: "#F0A") == HexColor(hexString: "#FF00AA"))
        #expect(HexColor(hexString: "#F0A")?.alpha == 1)
    }

    @Test("Eight digits are read as RGBA")
    func readsAlphaLast() {
        let color = HexColor(hexString: "#33669980")
        #expect(color?.red == Double(0x33) / 255)
        #expect(color?.green == Double(0x66) / 255)
        #expect(color?.blue == Double(0x99) / 255)
        #expect(color?.alpha == Double(0x80) / 255)
    }

    @Test("Malformed input is rejected", arguments: ["", "#", "#12", "#1234", "#12345", "#GGGGGG", "##FFFFF", "+FFFFF", "#１２３"])
    func rejectsMalformedInput(text: String) {
        #expect(HexColor(hexString: text) == nil)
    }
}
