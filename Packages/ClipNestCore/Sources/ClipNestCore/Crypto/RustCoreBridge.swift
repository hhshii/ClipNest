import CryptoKit
import Foundation
#if canImport(ClipNestCoreFFI)
import ClipNestCoreFFI
#endif

/// Zero-overhead Swift bridge to the shared Rust core (`ClipNestCoreFFI.xcframework`).
/// All 5 ClipNest platforms (macOS, iOS, Windows/Go, Android, HarmonyOS NEXT) share this exact C-ABI.
public enum RustCoreBridge: Sendable {
    public struct ClassificationOutput: Sendable {
        public let kind: ClipContentKind
        public let cleanedText: String
        public let tags: [String]
    }

    public static var isAvailable: Bool {
        #if canImport(ClipNestCoreFFI)
        return cn_core_version() == 1
        #else
        return false
        #endif
    }

    public static func argon2idV2(
        password: Data,
        salt: Data,
        memoryKiB: UInt32,
        iterations: UInt32,
        parallelism: UInt32
    ) -> Data? {
        #if canImport(ClipNestCoreFFI)
        var out = Data(count: 32)
        let rc: Int32 = password.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                out.withUnsafeMutableBytes { outRaw in
                    cn_argon2id_v2(
                        passRaw.bindMemory(to: UInt8.self).baseAddress,
                        password.count,
                        saltRaw.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        memoryKiB,
                        iterations,
                        parallelism,
                        outRaw.bindMemory(to: UInt8.self).baseAddress
                    )
                }
            }
        }
        return rc == 0 ? out : nil
        #else
        return nil
        #endif
    }

    public static func pbkdf2V1(passphrase: String) -> Data? {
        #if canImport(ClipNestCoreFFI)
        var out = Data(count: 32)
        var copy = passphrase
        let rc: Int32 = copy.withUTF8 { passBuf in
            out.withUnsafeMutableBytes { outRaw in
                cn_pbkdf2_v1(
                    passBuf.baseAddress,
                    passBuf.count,
                    outRaw.bindMemory(to: UInt8.self).baseAddress
                )
            }
        }
        return rc == 0 ? out : nil
        #else
        return nil
        #endif
    }

    public static func aesGCMSeal(
        key: SymmetricKey,
        plaintext: Data,
        aad: Data? = nil
    ) -> Data? {
        #if canImport(ClipNestCoreFFI)
        var outBuf = CnByteBuf(ptr: nil, len: 0)
        let rc: Int32 = key.withUnsafeBytes { keyRaw in
            plaintext.withUnsafeBytes { ptRaw in
                if let aad, !aad.isEmpty {
                    return aad.withUnsafeBytes { aadRaw in
                        cn_aes_gcm_seal(
                            keyRaw.bindMemory(to: UInt8.self).baseAddress,
                            nil,
                            ptRaw.bindMemory(to: UInt8.self).baseAddress,
                            plaintext.count,
                            aadRaw.bindMemory(to: UInt8.self).baseAddress,
                            aad.count,
                            &outBuf
                        )
                    }
                } else {
                    return cn_aes_gcm_seal(
                        keyRaw.bindMemory(to: UInt8.self).baseAddress,
                        nil,
                        ptRaw.bindMemory(to: UInt8.self).baseAddress,
                        plaintext.count,
                        nil,
                        0,
                        &outBuf
                    )
                }
            }
        }
        guard rc == 0, let ptr = outBuf.ptr else {
            if outBuf.ptr != nil { cn_free_buf(outBuf) }
            return nil
        }
        defer { cn_free_buf(outBuf) }
        return Data(bytes: ptr, count: outBuf.len)
        #else
        return nil
        #endif
    }

    public static func aesGCMOpen(
        key: SymmetricKey,
        combined: Data,
        aad: Data? = nil
    ) -> Data? {
        #if canImport(ClipNestCoreFFI)
        var outBuf = CnByteBuf(ptr: nil, len: 0)
        let rc: Int32 = key.withUnsafeBytes { keyRaw in
            combined.withUnsafeBytes { ctRaw in
                if let aad, !aad.isEmpty {
                    return aad.withUnsafeBytes { aadRaw in
                        cn_aes_gcm_open(
                            keyRaw.bindMemory(to: UInt8.self).baseAddress,
                            ctRaw.bindMemory(to: UInt8.self).baseAddress,
                            combined.count,
                            aadRaw.bindMemory(to: UInt8.self).baseAddress,
                            aad.count,
                            &outBuf
                        )
                    }
                } else {
                    return cn_aes_gcm_open(
                        keyRaw.bindMemory(to: UInt8.self).baseAddress,
                        ctRaw.bindMemory(to: UInt8.self).baseAddress,
                        combined.count,
                        nil,
                        0,
                        &outBuf
                    )
                }
            }
        }
        guard rc == 0, let ptr = outBuf.ptr else {
            if outBuf.ptr != nil { cn_free_buf(outBuf) }
            return nil
        }
        defer { cn_free_buf(outBuf) }
        return Data(bytes: ptr, count: outBuf.len)
        #else
        return nil
        #endif
    }

    public static func computeContentHash(
        kind: String,
        text: String?,
        payloadData: Data?
    ) -> String? {
        #if canImport(ClipNestCoreFFI)
        var outHex = [UInt8](repeating: 0, count: 64)
        var kindCopy = kind
        var textCopy = text
        let rc: Int32 = kindCopy.withUTF8 { kindBuf in
            let invokeWithPayload: (UnsafePointer<UInt8>?, Int) -> Int32 = { textPtr, textLen in
                if let payloadData {
                    return payloadData.withUnsafeBytes { payloadRaw in
                        cn_compute_content_hash(
                            kindBuf.baseAddress,
                            kindBuf.count,
                            textPtr,
                            textLen,
                            payloadRaw.bindMemory(to: UInt8.self).baseAddress,
                            payloadData.count,
                            &outHex
                        )
                    }
                } else {
                    return cn_compute_content_hash(
                        kindBuf.baseAddress,
                        kindBuf.count,
                        textPtr,
                        textLen,
                        nil,
                        0,
                        &outHex
                    )
                }
            }
            if textCopy != nil {
                return textCopy!.withUTF8 { textBuf in
                    invokeWithPayload(textBuf.baseAddress, textBuf.count)
                }
            } else {
                return invokeWithPayload(nil, 0)
            }
        }
        guard rc == 0 else { return nil }
        return String(decoding: outHex, as: UTF8.self)
        #else
        return nil
        #endif
    }

    public static func isExcludedSecret(_ text: String) -> Bool? {
        #if canImport(ClipNestCoreFFI)
        var copy = text
        let rc: Int32 = copy.withUTF8 { buf in
            cn_is_excluded_secret(buf.baseAddress, buf.count)
        }
        if rc == 1 { return true }
        if rc == 0 { return false }
        return nil
        #else
        return nil
        #endif
    }

    public static func classifyFast(_ text: String) -> ClassificationResult? {
        #if canImport(ClipNestCoreFFI)
        var copy = text
        let mask: UInt32 = copy.withUTF8 { buf in
            cn_classify_fast(buf.baseAddress, buf.count)
        }
        let kind: ClipContentKind
        switch mask & 0x03 {
        case 1: kind = .url
        case 2: kind = .color
        default: kind = .text
        }
        var tags: [String] = []
        tags.reserveCapacity(4)
        if kind == .url {
            tags.append("url")
        } else if kind == .color {
            tags.append("color")
        }
        if (mask & 0x10) != 0 { tags.append("code") }
        if (mask & 0x20) != 0 { tags.append("email") }
        if kind != .url, (mask & 0x04) != 0 { tags.append("url") }
        return ClassificationResult(kind: kind, tags: tags)
        #else
        return nil
        #endif
    }

    public static func classifyText(_ text: String) -> ClassificationOutput? {
        #if canImport(ClipNestCoreFFI)
        var outBuf = CnByteBuf(ptr: nil, len: 0)
        var copy = text
        let rc: Int32 = copy.withUTF8 { buf in
            cn_classify_text(buf.baseAddress, buf.count, &outBuf)
        }
        guard rc == 0, let ptr = outBuf.ptr else {
            if outBuf.ptr != nil { cn_free_buf(outBuf) }
            return nil
        }
        defer { cn_free_buf(outBuf) }
        let jsonData = Data(bytesNoCopy: ptr, count: outBuf.len, deallocator: .none)
        struct RawClassification: Decodable {
            let kind: String
            let cleanedText: String
            let tags: [String]
        }
        guard let decoded = try? JSONDecoder().decode(RawClassification.self, from: jsonData),
              let kind = ClipContentKind(rawValue: decoded.kind) else {
            return nil
        }
        return ClassificationOutput(kind: kind, cleanedText: decoded.cleanedText, tags: decoded.tags)
        #else
        return nil
        #endif
    }
}
