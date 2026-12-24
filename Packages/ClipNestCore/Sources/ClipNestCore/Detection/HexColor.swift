import Foundation

/// sRGB color parsed from clipboard text such as `#F0A`, `#FF00AA`, or `#FF00AACC` (RGBA order).
///
/// Accepts exactly the lengths `ContentClassifier` tags as `.color`, so every clip classified as a
/// color can render a swatch in the app, the keyboard, and the widgets.
public struct HexColor: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = Array((trimmed.hasPrefix("#") ? trimmed.dropFirst() : trimmed[...]).utf8)
        var nibbles: [UInt8] = []
        nibbles.reserveCapacity(digits.count)
        for byte in digits {
            switch byte {
            case 0x30...0x39: nibbles.append(byte - 0x30)
            case 0x41...0x46: nibbles.append(byte - 0x41 + 10)
            case 0x61...0x66: nibbles.append(byte - 0x61 + 10)
            default: return nil
            }
        }

        let channels: [UInt8]
        switch nibbles.count {
        case 3:
            channels = nibbles.map { $0 * 17 }
        case 6, 8:
            channels = stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] * 16 + nibbles[$0 + 1] }
        default:
            return nil
        }

        red = Double(channels[0]) / 255.0
        green = Double(channels[1]) / 255.0
        blue = Double(channels[2]) / 255.0
        alpha = channels.count == 4 ? Double(channels[3]) / 255.0 : 1.0
    }
}
