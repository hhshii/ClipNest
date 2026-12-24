import Foundation

/// Maps a synced device's display name to an SF Symbol, shared by the apps and the keyboard so the
/// same device always shows the same glyph.
public enum ClipDeviceSymbol {
    public static let unknown = "laptopcomputer.and.iphone"

    public static func systemName(for deviceName: String) -> String {
        let name = deviceName.lowercased()
        func matches(_ needles: String...) -> Bool {
            needles.contains { name.contains($0) }
        }

        if matches("iphone") { return "iphone" }
        if matches("ipad") { return "ipad" }
        if matches("imac", "mac mini", "mac studio", "mac pro") { return "desktopcomputer" }
        if matches("macbook") { return "laptopcomputer" }
        if matches("thinkpad", "matebook", "laptop", "笔记本") { return "laptopcomputer" }
        if matches("windows", "desktop", "win-", "台式") || name.hasSuffix("pc") { return "pc" }
        if matches("matepad", "tablet", "平板", " pad", "galaxy tab") { return "ipad" }
        if matches(
            "android", "安卓", "harmony", "鸿蒙", "huawei", "华为", "honor", "荣耀", "xiaomi", "小米",
            "redmi", "pixel", "galaxy", "samsung", "oppo", "vivo", "oneplus", "phone", "手机"
        ) {
            return "iphone"
        }
        if matches("mac") { return "laptopcomputer" }
        return unknown
    }
}
