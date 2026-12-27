import CryptoKit
import Foundation
#if canImport(CoreImage)
import CoreImage
#endif

public enum QRPairingError: Error, Equatable, Sendable {
    case uriTooLong(Int), invalidURI, invalidScheme(String), unsupportedVersion(String)
    case missingMasterKey, invalidMasterKey, invalidRelayURL, invalidDeviceName
    case duplicateParameter(String), unexpectedParameter(String), invalidTimestamp
}

public struct QRPairingPayload: Equatable, Hashable, Sendable {
    public static let currentVersion = 2
    public let version: Int, masterKey: Data, relayURL: String?, deviceName: String?, issuedAt: Date

    public init(version: Int = QRPairingPayload.currentVersion, masterKey: Data, relayURL: String? = nil, deviceName: String? = nil, issuedAt: Date = Date()) {
        self.version = version; self.masterKey = masterKey; self.relayURL = relayURL; self.deviceName = deviceName; self.issuedAt = issuedAt
    }

    public init(version: Int = QRPairingPayload.currentVersion, symmetricKey: SymmetricKey, relayURL: String? = nil, deviceName: String? = nil, issuedAt: Date = Date()) {
        self.init(version: version, masterKey: symmetricKey.withUnsafeBytes { Data($0) }, relayURL: relayURL, deviceName: deviceName, issuedAt: issuedAt)
    }

    public var symmetricKey: SymmetricKey { SymmetricKey(data: masterKey) }
}

public enum QRPairingCodec {
    public static let scheme = "clipnest-pair", versionHost = "v2"
    public static let masterKeyByteCount = 32, maxURILength = 2048, maxRelayURLLength = 512, maxDeviceNameLength = 128

    private static let queryValueAllowed: CharacterSet = { var s = CharacterSet.urlQueryAllowed; s.remove(charactersIn: "&=+#"); return s }()
    #if canImport(CoreImage)
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])
    #endif

    public static func encode(_ payload: QRPairingPayload) throws -> String {
        guard payload.version == QRPairingPayload.currentVersion else { throw QRPairingError.unsupportedVersion("v\(payload.version)") }
        guard payload.masterKey.count == masterKeyByteCount else { throw QRPairingError.invalidMasterKey }
        var parts = ["k=\(base64URLEncode(payload.masterKey))"]
        if let rawRelay = payload.relayURL {
            let trimmed = rawRelay.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maxRelayURLLength, RelayEndpoint.validate(trimmed),
                  let enc = trimmed.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else { throw QRPairingError.invalidRelayURL }
            parts.append("r=\(enc)")
        }
        if let rawName = payload.deviceName {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidDeviceName(trimmed), let enc = trimmed.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else { throw QRPairingError.invalidDeviceName }
            parts.append("n=\(enc)")
        }
        let uri = "\(scheme)://\(versionHost)?\(parts.joined(separator: "&"))"
        guard uri.utf8.count <= maxURILength else { throw QRPairingError.uriTooLong(uri.utf8.count) }
        return uri
    }

    public static func decode(_ uriString: String, now: Date = Date()) throws -> QRPairingPayload {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw QRPairingError.invalidURI }
        guard trimmed.utf8.count <= maxURILength else { throw QRPairingError.uriTooLong(trimmed.utf8.count) }
        guard let c = URLComponents(string: trimmed) else { throw QRPairingError.invalidURI }
        guard c.scheme?.lowercased() == scheme else { throw QRPairingError.invalidScheme(c.scheme ?? "") }
        guard c.percentEncodedUser == nil, c.percentEncodedPassword == nil, c.port == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/" else { throw QRPairingError.invalidURI }
        guard c.host?.lowercased() == versionHost else { throw QRPairingError.unsupportedVersion(c.host ?? "") }
        guard let queryItems = c.queryItems, !queryItems.isEmpty else { throw QRPairingError.missingMasterKey }

        var seen: Set<String> = [], keyString: String?, relayURL: String?, deviceName: String?, issuedAt = now
        for item in queryItems {
            guard seen.insert(item.name).inserted else { throw QRPairingError.duplicateParameter(item.name) }
            switch item.name {
            case "k":
                guard let v = item.value, !v.isEmpty else { throw QRPairingError.missingMasterKey }
                keyString = v
            case "r":
                guard let v = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty,
                      v.count <= maxRelayURLLength, RelayEndpoint.validate(v) else { throw QRPairingError.invalidRelayURL }
                relayURL = v
            case "n":
                guard let v = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), isValidDeviceName(v) else { throw QRPairingError.invalidDeviceName }
                deviceName = v
            case "t":
                guard let v = item.value, let epoch = TimeInterval(v), epoch.isFinite, epoch >= 0 else { throw QRPairingError.invalidTimestamp }
                issuedAt = Date(timeIntervalSince1970: epoch)
            default: throw QRPairingError.unexpectedParameter(item.name)
            }
        }
        guard let encodedKey = keyString else { throw QRPairingError.missingMasterKey }
        guard let masterKey = base64URLDecode(encodedKey), masterKey.count == masterKeyByteCount else { throw QRPairingError.invalidMasterKey }
        return QRPairingPayload(version: QRPairingPayload.currentVersion, masterKey: masterKey, relayURL: relayURL, deviceName: deviceName, issuedAt: issuedAt)
    }

    public static func makeRandomPayload(relayURL: String? = nil, deviceName: String? = nil, issuedAt: Date = Date()) -> QRPairingPayload {
        QRPairingPayload(version: QRPairingPayload.currentVersion, symmetricKey: SymmetricKey(size: .bits256), relayURL: relayURL, deviceName: deviceName, issuedAt: issuedAt)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        guard !string.isEmpty, string.count % 4 != 1,
              string.unicodeScalars.allSatisfy({ let v = $0.value; return (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) || v == 0x2D || v == 0x5F }) else { return nil }
        var std = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = string.count % 4
        if rem > 0 { std.append(String(repeating: "=", count: 4 - rem)) }
        return Data(base64Encoded: std)
    }

    #if canImport(CoreImage)
    public static func generateQRCodeImage(from uri: String, scale: CGFloat = 10, correctionLevel: String = "M") -> CGImage? {
        guard !uri.isEmpty, uri.utf8.count <= maxURILength, scale > 0, let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(uri.utf8), forKey: "inputMessage")
        filter.setValue(correctionLevel, forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage?.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else { return nil }
        return sharedCIContext.createCGImage(out, from: out.extent)
    }

    public static func generateQRCodeImage(for payload: QRPairingPayload, scale: CGFloat = 10, correctionLevel: String = "M") throws -> CGImage? {
        generateQRCodeImage(from: try encode(payload), scale: scale, correctionLevel: correctionLevel)
    }
    #endif

    private static func isValidDeviceName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= maxDeviceNameLength && name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }
}
