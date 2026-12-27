import CryptoKit
import Foundation
#if canImport(ClipNestCoreFFI)
import ClipNestCoreFFI
#endif

public enum RustCoreBridge: Sendable {
    public struct ClassificationOutput: Sendable {
        public let kind: ClipContentKind, cleanedText: String, tags: [String]
    }

    public static var isAvailable: Bool {
        #if canImport(ClipNestCoreFFI)
        cn_core_version() == 1
        #else
        false
        #endif
    }

    public static func argon2idV2(password: Data, salt: Data, memoryKiB: UInt32, iterations: UInt32, parallelism: UInt32) -> Data? {
        #if canImport(ClipNestCoreFFI)
        var out = Data(count: 32)
        let rc: Int32 = password.withUnsafeBytes { p in
            salt.withUnsafeBytes { s in
                out.withUnsafeMutableBytes { o in
                    cn_argon2id_v2(p.bindMemory(to: UInt8.self).baseAddress, password.count,
                                   s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                   memoryKiB, iterations, parallelism, o.bindMemory(to: UInt8.self).baseAddress)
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
        var out = Data(count: 32), copy = passphrase
        let rc: Int32 = copy.withUTF8 { p in out.withUnsafeMutableBytes { o in cn_pbkdf2_v1(p.baseAddress, p.count, o.bindMemory(to: UInt8.self).baseAddress) } }
        return rc == 0 ? out : nil
        #else
        return nil
        #endif
    }

    #if canImport(ClipNestCoreFFI)
    private static func takeBuffer(_ buffer: CnByteBuf, status: Int32) -> Data? {
        guard status == 0, let bytes = buffer.ptr else { if buffer.ptr != nil { cn_free_buf(buffer) }; return nil }
        return Data(bytesNoCopy: bytes, count: buffer.len, deallocator: .custom { ptr, len in
            cn_free_buf(CnByteBuf(ptr: ptr.assumingMemoryBound(to: UInt8.self), len: len))
        })
    }
    #endif

    public static func aesGCMSeal(key: SymmetricKey, plaintext: Data, aad: Data? = nil) -> Data? {
        #if canImport(ClipNestCoreFFI)
        guard key.bitCount == 256 else { return nil }
        var out = CnByteBuf(ptr: nil, len: 0)
        let rc = key.withUnsafeBytes { k in plaintext.withUnsafeBytes { i in (aad ?? Data()).withUnsafeBytes { a in
            cn_aes_gcm_seal(k.bindMemory(to: UInt8.self).baseAddress, nil, i.bindMemory(to: UInt8.self).baseAddress, i.count,
                            a.bindMemory(to: UInt8.self).baseAddress, a.count, &out)
        } } }
        return takeBuffer(out, status: rc)
        #else
        return nil
        #endif
    }

    public static func aesGCMOpen(key: SymmetricKey, combined: Data, aad: Data? = nil) -> Data? {
        #if canImport(ClipNestCoreFFI)
        guard key.bitCount == 256 else { return nil }
        var out = CnByteBuf(ptr: nil, len: 0)
        let rc = key.withUnsafeBytes { k in combined.withUnsafeBytes { i in (aad ?? Data()).withUnsafeBytes { a in
            cn_aes_gcm_open(k.bindMemory(to: UInt8.self).baseAddress, i.bindMemory(to: UInt8.self).baseAddress, i.count,
                            a.bindMemory(to: UInt8.self).baseAddress, a.count, &out)
        } } }
        return takeBuffer(out, status: rc)
        #else
        return nil
        #endif
    }

    public static func computeContentHash(kind: String, text: String?, payloadData: Data?) -> String? {
        #if canImport(ClipNestCoreFFI)
        var outHex = [UInt8](repeating: 0, count: 64), kindCopy = kind, textCopy = text ?? ""
        let rc = kindCopy.withUTF8 { k in textCopy.withUTF8 { t in (payloadData ?? Data()).withUnsafeBytes { p in
            cn_compute_content_hash(k.baseAddress, k.count, t.baseAddress, t.count, p.bindMemory(to: UInt8.self).baseAddress, p.count, &outHex)
        } } }
        return rc == 0 ? String(decoding: outHex, as: UTF8.self) : nil
        #else
        return nil
        #endif
    }

    public static func isExcludedSecret(_ text: String) -> Bool? {
        #if canImport(ClipNestCoreFFI)
        var copy = text
        let rc: Int32 = copy.withUTF8 { cn_is_excluded_secret($0.baseAddress, $0.count) }
        return rc == 1 ? true : (rc == 0 ? false : nil)
        #else
        return nil
        #endif
    }

    public static func classifyFast(_ text: String) -> ClassificationResult? {
        #if canImport(ClipNestCoreFFI)
        var copy = text
        let mask: UInt32 = copy.withUTF8 { cn_classify_fast($0.baseAddress, $0.count) }
        let kind: ClipContentKind = switch mask & 0x03 { case 1: .url; case 2: .color; default: .text }
        var tags: [String] = kind == .url ? ["url"] : (kind == .color ? ["color"] : [])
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
        var out = CnByteBuf(ptr: nil, len: 0), copy = text
        let rc: Int32 = copy.withUTF8 { cn_classify_text($0.baseAddress, $0.count, &out) }
        guard let data = takeBuffer(out, status: rc) else { return nil }
        struct Raw: Decodable { let kind: String, cleanedText: String, tags: [String] }
        guard let d = try? JSONDecoder().decode(Raw.self, from: data), let kind = ClipContentKind(rawValue: d.kind) else { return nil }
        return ClassificationOutput(kind: kind, cleanedText: d.cleanedText, tags: d.tags)
        #else
        return nil
        #endif
    }
}
