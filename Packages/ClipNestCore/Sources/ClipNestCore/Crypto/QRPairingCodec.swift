import CryptoKit
import Foundation
#if canImport(CoreImage)
import CoreImage
#endif

public enum QRPairingError: Error, Equatable, Sendable {
    case uriTooLong(Int)
    case invalidURI
    case invalidScheme(String)
    case unsupportedVersion(String)
    case missingMasterKey
    case invalidMasterKey
    case invalidRelayURL
    case invalidDeviceName
    case duplicateParameter(String)
    case unexpectedParameter(String)
    case invalidTimestamp
}

/// High-entropy QR pairing payload carrying a 256-bit Master Key and optional room metadata.
public struct QRPairingPayload: Equatable, Hashable, Sendable {
    public static let currentVersion = 2

    public let version: Int
    public let masterKey: Data
    public let relayURL: String?
    public let deviceName: String?
    public let issuedAt: Date

    public init(
        version: Int = QRPairingPayload.currentVersion,
        masterKey: Data,
        relayURL: String? = nil,
        deviceName: String? = nil,
        issuedAt: Date = Date()
    ) {
        self.version = version
        self.masterKey = masterKey
        self.relayURL = relayURL
        self.deviceName = deviceName
        self.issuedAt = issuedAt
    }

    public init(
        version: Int = QRPairingPayload.currentVersion,
        symmetricKey: SymmetricKey,
        relayURL: String? = nil,
        deviceName: String? = nil,
        issuedAt: Date = Date()
    ) {
        self.init(
            version: version,
            masterKey: symmetricKey.withUnsafeBytes { Data($0) },
            relayURL: relayURL,
            deviceName: deviceName,
            issuedAt: issuedAt
        )
    }

    public var symmetricKey: SymmetricKey {
        SymmetricKey(data: masterKey)
    }
}

/// Encodes and decodes high-entropy ClipNest v2 QR pairing URIs:
/// `clipnest-pair://v2?k=<base64url-masterKey>&r=<optional-percent-encoded-relayURL>&n=<optional-deviceName>`
public enum QRPairingCodec {
    public static let scheme = "clipnest-pair"
    public static let versionHost = "v2"
    public static let masterKeyByteCount = 32
    public static let maxURILength = 2048
    public static let maxRelayURLLength = 512
    public static let maxDeviceNameLength = 128

    /// Encodes a `QRPairingPayload` into a canonical `clipnest-pair://v2?...` URI.
    public static func encode(_ payload: QRPairingPayload) throws -> String {
        guard payload.version == QRPairingPayload.currentVersion else {
            throw QRPairingError.unsupportedVersion("v\(payload.version)")
        }
        guard payload.masterKey.count == masterKeyByteCount else {
            throw QRPairingError.invalidMasterKey
        }

        let encodedKey = base64URLEncode(payload.masterKey)
        var queryParts: [String] = ["k=\(encodedKey)"]

        if let rawRelay = payload.relayURL {
            let trimmedRelay = rawRelay.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRelay.isEmpty,
                  trimmedRelay.count <= maxRelayURLLength,
                  RelayEndpoint.validate(trimmedRelay),
                  let encodedRelay = percentEncodeQueryValue(trimmedRelay) else {
                throw QRPairingError.invalidRelayURL
            }
            queryParts.append("r=\(encodedRelay)")
        }

        if let rawName = payload.deviceName {
            let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidDeviceName(trimmedName),
                  let encodedName = percentEncodeQueryValue(trimmedName) else {
                throw QRPairingError.invalidDeviceName
            }
            queryParts.append("n=\(encodedName)")
        }

        let uri = "\(scheme)://\(versionHost)?\(queryParts.joined(separator: "&"))"
        guard uri.utf8.count <= maxURILength else {
            throw QRPairingError.uriTooLong(uri.utf8.count)
        }
        return uri
    }

    /// Strictly decodes and validates a `clipnest-pair://v2?...` URI.
    public static func decode(_ uriString: String, now: Date = Date()) throws -> QRPairingPayload {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QRPairingError.invalidURI
        }
        guard trimmed.utf8.count <= maxURILength else {
            throw QRPairingError.uriTooLong(trimmed.utf8.count)
        }
        guard let components = URLComponents(string: trimmed) else {
            throw QRPairingError.invalidURI
        }
        guard let parsedScheme = components.scheme?.lowercased(), parsedScheme == scheme else {
            throw QRPairingError.invalidScheme(components.scheme ?? "")
        }
        guard components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.port == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw QRPairingError.invalidURI
        }
        guard let host = components.host?.lowercased(), host == versionHost else {
            throw QRPairingError.unsupportedVersion(components.host ?? "")
        }
        guard let queryItems = components.queryItems, !queryItems.isEmpty else {
            throw QRPairingError.missingMasterKey
        }

        var seenKeys: Set<String> = []
        var keyString: String?
        var relayURL: String?
        var deviceName: String?
        var issuedAt = now

        for item in queryItems {
            guard !seenKeys.contains(item.name) else {
                throw QRPairingError.duplicateParameter(item.name)
            }
            seenKeys.insert(item.name)

            switch item.name {
            case "k":
                guard let value = item.value, !value.isEmpty else {
                    throw QRPairingError.missingMasterKey
                }
                keyString = value

            case "r":
                guard let value = item.value else {
                    throw QRPairingError.invalidRelayURL
                }
                let trimmedRelay = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedRelay.isEmpty,
                      trimmedRelay.count <= maxRelayURLLength,
                      RelayEndpoint.validate(trimmedRelay) else {
                    throw QRPairingError.invalidRelayURL
                }
                relayURL = trimmedRelay

            case "n":
                guard let value = item.value else {
                    throw QRPairingError.invalidDeviceName
                }
                let trimmedName = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidDeviceName(trimmedName) else {
                    throw QRPairingError.invalidDeviceName
                }
                deviceName = trimmedName

            case "t":
                guard let value = item.value,
                      let epoch = TimeInterval(value),
                      epoch.isFinite,
                      epoch >= 0 else {
                    throw QRPairingError.invalidTimestamp
                }
                issuedAt = Date(timeIntervalSince1970: epoch)

            default:
                throw QRPairingError.unexpectedParameter(item.name)
            }
        }

        guard let encodedKey = keyString else {
            throw QRPairingError.missingMasterKey
        }
        guard let masterKey = base64URLDecode(encodedKey),
              masterKey.count == masterKeyByteCount else {
            throw QRPairingError.invalidMasterKey
        }

        return QRPairingPayload(
            version: QRPairingPayload.currentVersion,
            masterKey: masterKey,
            relayURL: relayURL,
            deviceName: deviceName,
            issuedAt: issuedAt
        )
    }

    /// Generates a new random 256-bit `QRPairingPayload` ready to be encoded as a QR URI.
    public static func makeRandomPayload(
        relayURL: String? = nil,
        deviceName: String? = nil,
        issuedAt: Date = Date()
    ) -> QRPairingPayload {
        QRPairingPayload(
            version: QRPairingPayload.currentVersion,
            symmetricKey: SymmetricKey(size: .bits256),
            relayURL: relayURL,
            deviceName: deviceName,
            issuedAt: issuedAt
        )
    }

    // MARK: - Base64url (RFC 4648 §5, unpadded)

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        guard !string.isEmpty else { return nil }
        for scalar in string.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A)           // a-z
                || (v >= 0x30 && v <= 0x39)           // 0-9
            if !(isAlphaNum || v == 0x2D || v == 0x5F) { // '-' or '_'
                return nil
            }
        }
        let remainder = string.count % 4
        if remainder == 1 { return nil }
        var standard = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        if remainder > 0 {
            standard.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: standard)
    }

    // MARK: - CoreImage QR Code Generator

    #if canImport(CoreImage)
    /// Renders a crisp, nearest-neighbor scaled `CGImage` QR code for a pairing URI on iOS & macOS.
    public static func generateQRCodeImage(
        from uri: String,
        scale: CGFloat = 10,
        correctionLevel: String = "M"
    ) -> CGImage? {
        guard !uri.isEmpty, uri.utf8.count <= maxURILength, scale > 0 else { return nil }
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(uri.utf8), forKey: "inputMessage")
        filter.setValue(correctionLevel, forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let scaledImage = outputImage
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(scaledImage, from: scaledImage.extent)
    }

    /// Encodes a `QRPairingPayload` and renders it directly as a crisp `CGImage`.
    public static func generateQRCodeImage(
        for payload: QRPairingPayload,
        scale: CGFloat = 10,
        correctionLevel: String = "M"
    ) throws -> CGImage? {
        let uri = try encode(payload)
        return generateQRCodeImage(from: uri, scale: scale, correctionLevel: correctionLevel)
    }
    #endif

    // MARK: - Helpers

    private static let queryValueAllowedCharacters: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        return allowed
    }()

    private static func percentEncodeQueryValue(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowedCharacters)
    }

    private static func isValidDeviceName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxDeviceNameLength else { return false }
        for scalar in name.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return true
    }
}
