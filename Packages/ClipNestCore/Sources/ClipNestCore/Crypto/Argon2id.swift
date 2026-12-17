import Foundation

public enum Argon2Error: Error, Equatable, Sendable {
    case invalidParameters(String)
}

/// Pure-Swift RFC 9106 Argon2id (v1.3 / 0x13) memory-hard key derivation function
/// with embedded RFC 7693 BLAKE2b primitive.
public enum Argon2id {
    public static let version: UInt32 = 0x13
    public static let typeArgon2id: UInt32 = 2
    public static let syncPoints = 4
    private static let blockWords = 128 // 1024 bytes = 128 * UInt64

    /// Derives a key of `keyLength` bytes using Argon2id (RFC 9106).
    public static func deriveKey(
        password: Data,
        salt: Data,
        memoryKiB: UInt32 = 65_536,
        iterations: UInt32 = 3,
        parallelism: UInt32 = 1,
        keyLength: Int = 32,
        secret: Data = Data(),
        associatedData: Data = Data()
    ) throws -> Data {
        guard parallelism >= 1, parallelism <= 0x00FF_FFFF else {
            throw Argon2Error.invalidParameters("parallelism must be in 1...16777215")
        }
        guard keyLength >= 4 else {
            throw Argon2Error.invalidParameters("keyLength must be >= 4")
        }
        guard iterations >= 1 else {
            throw Argon2Error.invalidParameters("iterations must be >= 1")
        }
        guard memoryKiB >= 8 * parallelism else {
            throw Argon2Error.invalidParameters("memoryKiB must be >= 8 * parallelism")
        }
        guard salt.count >= 8 else {
            throw Argon2Error.invalidParameters("salt must be at least 8 bytes")
        }

        if keyLength == 32,
           secret.isEmpty,
           associatedData.isEmpty,
           let rustDerived = RustCoreBridge.argon2idV2(
               password: password,
               salt: salt,
               memoryKiB: memoryKiB,
               iterations: iterations,
               parallelism: parallelism
           ) {
            return rustDerived
        }

        let lanes = Int(parallelism)
        let memoryBlocks = Int(4 * parallelism * (memoryKiB / (4 * parallelism)))
        let laneLength = memoryBlocks / lanes
        let segmentLength = laneLength / syncPoints

        // Step 1: Compute H_0 (64 bytes)
        let h0 = computeInitialHash(
            password: password,
            salt: salt,
            secret: secret,
            associatedData: associatedData,
            memoryKiB: memoryKiB,
            iterations: iterations,
            parallelism: parallelism,
            keyLength: UInt32(keyLength)
        )

        // Step 2: Allocate flat memory matrix: memoryBlocks * 128 UInt64 words
        var memory = [UInt64](repeating: 0, count: memoryBlocks * blockWords)

        // Step 3: Initialize first two blocks of each lane
        var blockInput = Data(capacity: 72)
        for lane in 0..<lanes {
            for blockIndex in 0..<2 {
                blockInput.removeAll(keepingCapacity: true)
                blockInput.append(h0)
                appendLE32(&blockInput, UInt32(blockIndex))
                appendLE32(&blockInput, UInt32(lane))
                let blockBytes = hashPrime(blockInput, outputLength: 1024)
                let dstOffset = (lane * laneLength + blockIndex) * blockWords
                loadBlockWords(from: blockBytes, into: &memory, at: dstOffset)
            }
        }

        // Scratch buffers reused across all iterations to avoid per-block heap allocations
        var zeroBlock = [UInt64](repeating: 0, count: blockWords)
        var inputBlock = [UInt64](repeating: 0, count: blockWords)
        var tempBlock = [UInt64](repeating: 0, count: blockWords)
        var addressBlock = [UInt64](repeating: 0, count: blockWords)
        var rScratch = [UInt64](repeating: 0, count: blockWords)
        var qScratch = [UInt64](repeating: 0, count: blockWords)

        memory.withUnsafeMutableBufferPointer { memBuf in
            let memBase = memBuf.baseAddress!
            zeroBlock.withUnsafeMutableBufferPointer { zeroBuf in
                let zeroPtr = zeroBuf.baseAddress!
                inputBlock.withUnsafeMutableBufferPointer { inBuf in
                    let inPtr = inBuf.baseAddress!
                    tempBlock.withUnsafeMutableBufferPointer { tmpBuf in
                        let tmpPtr = tmpBuf.baseAddress!
                        addressBlock.withUnsafeMutableBufferPointer { addrBuf in
                            let addrPtr = addrBuf.baseAddress!
                            rScratch.withUnsafeMutableBufferPointer { rBuf in
                                let rPtr = rBuf.baseAddress!
                                qScratch.withUnsafeMutableBufferPointer { qBuf in
                                    let qPtr = qBuf.baseAddress!

                                    for pass in 0..<Int(iterations) {
                                        for slice in 0..<syncPoints {
                                            let dataIndependent = (pass == 0 && slice < 2)
                                            for lane in 0..<lanes {
                                                let startIndex = (pass == 0 && slice == 0) ? 2 : 0
                                                var addressCounter: UInt64 = 0

                                                if dataIndependent {
                                                    for i in 0..<blockWords { inPtr[i] = 0 }
                                                    inPtr[0] = UInt64(pass)
                                                    inPtr[1] = UInt64(lane)
                                                    inPtr[2] = UInt64(slice)
                                                    inPtr[3] = UInt64(memoryBlocks)
                                                    inPtr[4] = UInt64(iterations)
                                                    inPtr[5] = UInt64(typeArgon2id)
                                                    if pass == 0 && slice == 0 {
                                                        addressCounter += 1
                                                        inPtr[6] = addressCounter
                                                        compressBlock(zeroPtr, inPtr, into: tmpPtr, xorMode: false, r: rPtr, q: qPtr)
                                                        compressBlock(zeroPtr, tmpPtr, into: addrPtr, xorMode: false, r: rPtr, q: qPtr)
                                                    }
                                                }

                                                let laneBaseOffset = lane * laneLength
                                                for index in startIndex..<segmentLength {
                                                    let currOffset = slice * segmentLength + index
                                                    let prevOffset = (currOffset == 0) ? (laneLength - 1) : (currOffset - 1)

                                                    let pseudoRand: UInt64
                                                    if dataIndependent {
                                                        let addrIdx = index % blockWords
                                                        if addrIdx == 0 {
                                                            addressCounter += 1
                                                            inPtr[6] = addressCounter
                                                            compressBlock(zeroPtr, inPtr, into: tmpPtr, xorMode: false, r: rPtr, q: qPtr)
                                                            compressBlock(zeroPtr, tmpPtr, into: addrPtr, xorMode: false, r: rPtr, q: qPtr)
                                                        }
                                                        pseudoRand = addrPtr[addrIdx]
                                                    } else {
                                                        pseudoRand = memBase[(laneBaseOffset + prevOffset) * blockWords]
                                                    }

                                                    let j1 = UInt32(truncatingIfNeeded: pseudoRand)
                                                    let j2 = UInt32(truncatingIfNeeded: pseudoRand >> 32)
                                                    let refLane = (pass == 0 && slice == 0) ? lane : Int(j2 % parallelism)
                                                    let sameLane = (refLane == lane)

                                                    let refAreaSize: Int
                                                    if pass == 0 {
                                                        if slice == 0 {
                                                            refAreaSize = index - 1
                                                        } else if sameLane {
                                                            refAreaSize = slice * segmentLength + index - 1
                                                        } else {
                                                            refAreaSize = slice * segmentLength + (index == 0 ? -1 : 0)
                                                        }
                                                    } else {
                                                        if sameLane {
                                                            refAreaSize = laneLength - segmentLength + index - 1
                                                        } else {
                                                            refAreaSize = laneLength - segmentLength + (index == 0 ? -1 : 0)
                                                        }
                                                    }

                                                    let x = (UInt64(j1) &* UInt64(j1)) >> 32
                                                    let y = (UInt64(refAreaSize) &* x) >> 32
                                                    let relativePosition = UInt64(refAreaSize) &- 1 &- y
                                                    let startPosition: Int
                                                    if pass == 0 {
                                                        startPosition = 0
                                                    } else {
                                                        startPosition = (slice == syncPoints - 1) ? 0 : (slice + 1) * segmentLength
                                                    }
                                                    let refIndex = (startPosition + Int(relativePosition)) % laneLength

                                                    let prevPtr = memBase + (laneBaseOffset + prevOffset) * blockWords
                                                    let refPtr = memBase + (refLane * laneLength + refIndex) * blockWords
                                                    let currPtr = memBase + (laneBaseOffset + currOffset) * blockWords

                                                    compressBlock(prevPtr, refPtr, into: currPtr, xorMode: pass > 0, r: rPtr, q: qPtr)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Step 4: Finalization — XOR last block of every lane, then H'(C, keyLength)
        var finalBlock = [UInt64](repeating: 0, count: blockWords)
        for lane in 0..<lanes {
            let lastOffset = (lane * laneLength + (laneLength - 1)) * blockWords
            for i in 0..<blockWords {
                finalBlock[i] ^= memory[lastOffset + i]
            }
        }

        var finalBytes = Data(count: 1024)
        finalBytes.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<blockWords {
                var le = finalBlock[i].littleEndian
                withUnsafeBytes(of: &le) { src in
                    for b in 0..<8 {
                        dst[i * 8 + b] = src[b]
                    }
                }
            }
        }

        return hashPrime(finalBytes, outputLength: keyLength)
    }

    // MARK: - Argon2 Helpers

    private static func computeInitialHash(
        password: Data,
        salt: Data,
        secret: Data,
        associatedData: Data,
        memoryKiB: UInt32,
        iterations: UInt32,
        parallelism: UInt32,
        keyLength: UInt32
    ) -> Data {
        var input = Data(capacity: 40 + password.count + salt.count + secret.count + associatedData.count)
        appendLE32(&input, parallelism)
        appendLE32(&input, keyLength)
        appendLE32(&input, memoryKiB)
        appendLE32(&input, iterations)
        appendLE32(&input, version)
        appendLE32(&input, typeArgon2id)
        appendLE32(&input, UInt32(password.count))
        input.append(password)
        appendLE32(&input, UInt32(salt.count))
        input.append(salt)
        appendLE32(&input, UInt32(secret.count))
        input.append(secret)
        appendLE32(&input, UInt32(associatedData.count))
        input.append(associatedData)
        return Blake2b.hash(input, outputLength: 64)
    }

    /// Variable-length hash function H'(X, T) from RFC 9106 Section 3.3.
    private static func hashPrime(_ input: Data, outputLength: Int) -> Data {
        var prefixed = Data(capacity: 4 + input.count)
        appendLE32(&prefixed, UInt32(outputLength))
        prefixed.append(input)

        if outputLength <= 64 {
            return Blake2b.hash(prefixed, outputLength: outputLength)
        }

        let r = ((outputLength + 31) / 32) - 2
        var result = Data(capacity: outputLength)
        var v = Blake2b.hash(prefixed, outputLength: 64)
        result.append(v.prefix(32))

        if r >= 2 {
            for _ in 2...r {
                v = Blake2b.hash(v, outputLength: 64)
                result.append(v.prefix(32))
            }
        }

        let remaining = outputLength - 32 * r
        let vLast = Blake2b.hash(v, outputLength: remaining)
        result.append(vLast)
        return result
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func loadBlockWords(from data: Data, into memory: inout [UInt64], at offset: Int) {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<blockWords {
                let base = i * 8
                let word = UInt64(bytes[base])
                    | (UInt64(bytes[base + 1]) << 8)
                    | (UInt64(bytes[base + 2]) << 16)
                    | (UInt64(bytes[base + 3]) << 24)
                    | (UInt64(bytes[base + 4]) << 32)
                    | (UInt64(bytes[base + 5]) << 40)
                    | (UInt64(bytes[base + 6]) << 48)
                    | (UInt64(bytes[base + 7]) << 56)
                memory[offset + i] = word
            }
        }
    }

    // MARK: - Compression Function G (RFC 9106 Section 3.5)

    @inline(__always)
    private static func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
        let m: UInt64 = 0xFFFF_FFFF
        let xy = (x & m) &* (y & m)
        return x &+ y &+ (xy &<< 1)
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x &>> n) | (x &<< (64 &- n))
    }

    @inline(__always)
    private static func gb(_ a: inout UInt64, _ b: inout UInt64, _ c: inout UInt64, _ d: inout UInt64) {
        a = fBlaMka(a, b); d = rotr64(d ^ a, 32)
        c = fBlaMka(c, d); b = rotr64(b ^ c, 24)
        a = fBlaMka(a, b); d = rotr64(d ^ a, 16)
        c = fBlaMka(c, d); b = rotr64(b ^ c, 63)
    }

    @inline(__always)
    private static func blake2RoundNoMsg(
        _ v0: inout UInt64, _ v1: inout UInt64, _ v2: inout UInt64, _ v3: inout UInt64,
        _ v4: inout UInt64, _ v5: inout UInt64, _ v6: inout UInt64, _ v7: inout UInt64,
        _ v8: inout UInt64, _ v9: inout UInt64, _ v10: inout UInt64, _ v11: inout UInt64,
        _ v12: inout UInt64, _ v13: inout UInt64, _ v14: inout UInt64, _ v15: inout UInt64
    ) {
        gb(&v0, &v4, &v8, &v12)
        gb(&v1, &v5, &v9, &v13)
        gb(&v2, &v6, &v10, &v14)
        gb(&v3, &v7, &v11, &v15)
        gb(&v0, &v5, &v10, &v15)
        gb(&v1, &v6, &v11, &v12)
        gb(&v2, &v7, &v8, &v13)
        gb(&v3, &v4, &v9, &v14)
    }

    private static func compressBlock(
        _ x: UnsafePointer<UInt64>,
        _ y: UnsafePointer<UInt64>,
        into dst: UnsafeMutablePointer<UInt64>,
        xorMode: Bool,
        r: UnsafeMutablePointer<UInt64>,
        q: UnsafeMutablePointer<UInt64>
    ) {
        for i in 0..<blockWords {
            let v = x[i] ^ y[i]
            r[i] = v
            q[i] = v
        }

        // Apply P row-wise (8 rows of 16 UInt64 words)
        for row in 0..<8 {
            let base = row * 16
            blake2RoundNoMsg(
                &q[base + 0], &q[base + 1], &q[base + 2], &q[base + 3],
                &q[base + 4], &q[base + 5], &q[base + 6], &q[base + 7],
                &q[base + 8], &q[base + 9], &q[base + 10], &q[base + 11],
                &q[base + 12], &q[base + 13], &q[base + 14], &q[base + 15]
            )
        }

        // Apply P column-wise (8 columns of 8 pairs = 16 UInt64 words)
        for col in 0..<8 {
            let c = col * 2
            blake2RoundNoMsg(
                &q[0 + c], &q[1 + c], &q[16 + c], &q[17 + c],
                &q[32 + c], &q[33 + c], &q[48 + c], &q[49 + c],
                &q[64 + c], &q[65 + c], &q[80 + c], &q[81 + c],
                &q[96 + c], &q[97 + c], &q[112 + c], &q[113 + c]
            )
        }

        if xorMode {
            for i in 0..<blockWords {
                dst[i] ^= r[i] ^ q[i]
            }
        } else {
            for i in 0..<blockWords {
                dst[i] = r[i] ^ q[i]
            }
        }
    }
}

// MARK: - RFC 7693 BLAKE2b (Unkeyed, 1..64 bytes)

enum Blake2b {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b,
        0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f,
        0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]

    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    static func hash(_ data: Data, outputLength: Int) -> Data {
        precondition(outputLength >= 1 && outputLength <= 64)
        var h = iv
        h[0] ^= 0x01010000 ^ UInt64(outputLength)

        var t0: UInt64 = 0
        var t1: UInt64 = 0
        var block = [UInt8](repeating: 0, count: 128)

        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            if count == 0 {
                compress(&h, block: block, t0: 0, t1: 0, isLast: true)
            } else {
                var offset = 0
                while count - offset > 128 {
                    for i in 0..<128 { block[i] = bytes[offset + i] }
                    let (nextT0, overflow) = t0.addingReportingOverflow(128)
                    t0 = nextT0
                    if overflow { t1 &+= 1 }
                    compress(&h, block: block, t0: t0, t1: t1, isLast: false)
                    offset += 128
                }
                let rem = count - offset
                for i in 0..<rem { block[i] = bytes[offset + i] }
                for i in rem..<128 { block[i] = 0 }
                let (nextT0, overflow) = t0.addingReportingOverflow(UInt64(rem))
                t0 = nextT0
                if overflow { t1 &+= 1 }
                compress(&h, block: block, t0: t0, t1: t1, isLast: true)
            }
        }

        var out = Data(count: outputLength)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for i in 0..<outputLength {
                dst[i] = UInt8(truncatingIfNeeded: h[i >> 3] >> ((i & 7) * 8))
            }
        }
        return out
    }

    @inline(__always)
    private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x &>> n) | (x &<< (64 &- n))
    }

    @inline(__always)
    private static func g(
        _ v: inout [UInt64],
        _ a: Int, _ b: Int, _ c: Int, _ d: Int,
        _ x: UInt64, _ y: UInt64
    ) {
        v[a] = v[a] &+ v[b] &+ x
        v[d] = rotr64(v[d] ^ v[a], 32)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y
        v[d] = rotr64(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]
        v[b] = rotr64(v[b] ^ v[c], 63)
    }

    private static func compress(
        _ h: inout [UInt64],
        block: [UInt8],
        t0: UInt64,
        t1: UInt64,
        isLast: Bool
    ) {
        var m = [UInt64](repeating: 0, count: 16)
        for i in 0..<16 {
            let b = i * 8
            m[i] = UInt64(block[b])
                | (UInt64(block[b + 1]) << 8)
                | (UInt64(block[b + 2]) << 16)
                | (UInt64(block[b + 3]) << 24)
                | (UInt64(block[b + 4]) << 32)
                | (UInt64(block[b + 5]) << 40)
                | (UInt64(block[b + 6]) << 48)
                | (UInt64(block[b + 7]) << 56)
        }

        var v = [UInt64](repeating: 0, count: 16)
        for i in 0..<8 {
            v[i] = h[i]
            v[i + 8] = iv[i]
        }
        v[12] ^= t0
        v[13] ^= t1
        if isLast {
            v[14] ^= UInt64.max
        }

        for round in 0..<12 {
            let s = sigma[round % 10]
            g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }

        for i in 0..<8 {
            h[i] ^= v[i] ^ v[i + 8]
        }
    }
}
