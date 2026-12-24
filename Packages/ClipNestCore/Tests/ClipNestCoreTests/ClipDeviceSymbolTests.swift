import Testing
@testable import ClipNestCore

@Suite("Device glyph mapping")
struct ClipDeviceSymbolTests {
    @Test(arguments: [
        ("小明的 iPhone", "iphone"),
        ("iPad Pro", "ipad"),
        ("MacBook Pro", "laptopcomputer"),
        ("小明的 Mac mini", "desktopcomputer"),
        ("iMac", "desktopcomputer"),
        ("Mac", "laptopcomputer"),
        ("DESKTOP-7QK2A1B", "pc"),
        ("LAPTOP-9XZ", "laptopcomputer"),
        ("ThinkPad X1", "laptopcomputer"),
        ("WIN-SERVER01", "pc"),
        ("HUAWEI MatePad 11", "ipad"),
        ("Pixel 9", "iphone"),
        ("HUAWEI Mate 70", "iphone"),
        ("书房", ClipDeviceSymbol.unknown),
    ])
    func mapsDeviceNames(name: String, symbol: String) {
        #expect(ClipDeviceSymbol.systemName(for: name) == symbol)
    }
}
