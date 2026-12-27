import Foundation

public enum Argon2Error: Error, Equatable, Sendable { case invalidParameters(String) }

public enum Argon2id {
    public static let version: UInt32 = 0x13, typeArgon2id: UInt32 = 2, syncPoints = 4
    private static let blockWords = 128

    public static func deriveKey(
        password: Data, salt: Data, memoryKiB: UInt32 = 65_536, iterations: UInt32 = 3,
        parallelism: UInt32 = 1, keyLength: Int = 32, secret: Data = Data(), associatedData: Data = Data()
    ) throws -> Data {
        guard parallelism >= 1, parallelism <= 0x00FF_FFFF else { throw Argon2Error.invalidParameters("parallelism must be in 1...16777215") }
        guard keyLength >= 4 else { throw Argon2Error.invalidParameters("keyLength must be >= 4") }
        guard iterations >= 1 else { throw Argon2Error.invalidParameters("iterations must be >= 1") }
        guard memoryKiB >= 8 * parallelism else { throw Argon2Error.invalidParameters("memoryKiB must be >= 8 * parallelism") }
        guard salt.count >= 8 else { throw Argon2Error.invalidParameters("salt must be at least 8 bytes") }
        if keyLength == 32, secret.isEmpty, associatedData.isEmpty,
           let rust = RustCoreBridge.argon2idV2(password: password, salt: salt, memoryKiB: memoryKiB, iterations: iterations, parallelism: parallelism) {
            return rust
        }
        let lanes = Int(parallelism), memoryBlocks = Int(4 * parallelism * (memoryKiB / (4 * parallelism)))
        let laneLength = memoryBlocks / lanes, segmentLength = laneLength / syncPoints
        let h0 = computeInitialHash(password: password, salt: salt, secret: secret, associatedData: associatedData,
                                    memoryKiB: memoryKiB, iterations: iterations, parallelism: parallelism, keyLength: UInt32(keyLength))
        var memory = [UInt64](repeating: 0, count: memoryBlocks * blockWords), blockInput = Data(capacity: 72)
        for lane in 0..<lanes {
            for bIdx in 0..<2 {
                blockInput.removeAll(keepingCapacity: true); blockInput.append(h0)
                appendLE32(&blockInput, UInt32(bIdx)); appendLE32(&blockInput, UInt32(lane))
                loadBlockWords(from: hashPrime(blockInput, outputLength: 1024), into: &memory, at: (lane * laneLength + bIdx) * blockWords)
            }
        }
        var zero = [UInt64](repeating: 0, count: blockWords), inp = zero, tmp = zero, addr = zero, rS = zero, qS = zero
        memory.withUnsafeMutableBufferPointer { memBuf in
            zero.withUnsafeMutableBufferPointer { zBuf in
                inp.withUnsafeMutableBufferPointer { iBuf in
                    tmp.withUnsafeMutableBufferPointer { tBuf in
                        addr.withUnsafeMutableBufferPointer { aBuf in
                            rS.withUnsafeMutableBufferPointer { rBuf in
                                qS.withUnsafeMutableBufferPointer { qBuf in
                                    let mem = memBuf.baseAddress!, zPtr = zBuf.baseAddress!, inPtr = iBuf.baseAddress!
                                    let tPtr = tBuf.baseAddress!, aPtr = aBuf.baseAddress!, rPtr = rBuf.baseAddress!, qPtr = qBuf.baseAddress!
                                    for pass in 0..<Int(iterations) {
                                        for slice in 0..<syncPoints {
                                            let dataInd = (pass == 0 && slice < 2)
                                            for lane in 0..<lanes {
                                                let startIdx = (pass == 0 && slice == 0) ? 2 : 0
                                                var addrCnt: UInt64 = 0
                                                func nextAddr() {
                                                    addrCnt += 1; inPtr[6] = addrCnt
                                                    compressBlock(zPtr, inPtr, into: tPtr, xorMode: false, r: rPtr, q: qPtr)
                                                    compressBlock(zPtr, tPtr, into: aPtr, xorMode: false, r: rPtr, q: qPtr)
                                                }
                                                if dataInd {
                                                    for i in 0..<blockWords { inPtr[i] = 0 }
                                                    inPtr[0] = UInt64(pass); inPtr[1] = UInt64(lane); inPtr[2] = UInt64(slice)
                                                    inPtr[3] = UInt64(memoryBlocks); inPtr[4] = UInt64(iterations); inPtr[5] = UInt64(typeArgon2id)
                                                    if pass == 0 && slice == 0 { nextAddr() }
                                                }
                                                let base = lane * laneLength
                                                for idx in startIdx..<segmentLength {
                                                    let cur = slice * segmentLength + idx, prev = cur == 0 ? laneLength - 1 : cur - 1
                                                    let prand: UInt64
                                                    if dataInd {
                                                        let ai = idx % blockWords
                                                        if ai == 0 { nextAddr() }
                                                        prand = aPtr[ai]
                                                    } else { prand = mem[(base + prev) * blockWords] }
                                                    let j1 = UInt32(truncatingIfNeeded: prand), j2 = UInt32(truncatingIfNeeded: prand >> 32)
                                                    let refLane = (pass == 0 && slice == 0) ? lane : Int(j2 % parallelism)
                                                    let refArea: Int = if pass == 0 {
                                                        slice == 0 ? idx - 1 : (refLane == lane ? slice * segmentLength + idx - 1 : slice * segmentLength + (idx == 0 ? -1 : 0))
                                                    } else {
                                                        refLane == lane ? laneLength - segmentLength + idx - 1 : laneLength - segmentLength + (idx == 0 ? -1 : 0)
                                                    }
                                                    let x = (UInt64(j1) &* UInt64(j1)) >> 32, y = (UInt64(refArea) &* x) >> 32
                                                    let rel = UInt64(refArea) &- 1 &- y
                                                    let startPos = pass == 0 ? 0 : (slice == syncPoints - 1 ? 0 : (slice + 1) * segmentLength)
                                                    let refIdx = (startPos + Int(rel)) % laneLength
                                                    compressBlock(mem + (base + prev) * blockWords, mem + (refLane * laneLength + refIdx) * blockWords,
                                                                  into: mem + (base + cur) * blockWords, xorMode: pass > 0, r: rPtr, q: qPtr)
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
        var finalBlock = [UInt64](repeating: 0, count: blockWords)
        for lane in 0..<lanes {
            let off = (lane * laneLength + laneLength - 1) * blockWords
            for i in 0..<blockWords { finalBlock[i] ^= memory[off + i] }
        }
        var finalBytes = Data(count: 1024)
        finalBytes.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<blockWords {
                var le = finalBlock[i].littleEndian
                withUnsafeBytes(of: &le) { src in for b in 0..<8 { dst[i * 8 + b] = src[b] } }
            }
        }
        return hashPrime(finalBytes, outputLength: keyLength)
    }

    private static func computeInitialHash(password: Data, salt: Data, secret: Data, associatedData: Data,
                                           memoryKiB: UInt32, iterations: UInt32, parallelism: UInt32, keyLength: UInt32) -> Data {
        var inp = Data(capacity: 40 + password.count + salt.count + secret.count + associatedData.count)
        for v in [parallelism, keyLength, memoryKiB, iterations, version, typeArgon2id] { appendLE32(&inp, v) }
        for d in [password, salt, secret, associatedData] { appendLE32(&inp, UInt32(d.count)); inp.append(d) }
        return Blake2b.hash(inp, outputLength: 64)
    }

    private static func hashPrime(_ input: Data, outputLength: Int) -> Data {
        var prefixed = Data(capacity: 4 + input.count)
        appendLE32(&prefixed, UInt32(outputLength)); prefixed.append(input)
        if outputLength <= 64 { return Blake2b.hash(prefixed, outputLength: outputLength) }
        let r = ((outputLength + 31) / 32) - 2
        var result = Data(capacity: outputLength), v = Blake2b.hash(prefixed, outputLength: 64)
        result.append(v.prefix(32))
        if r >= 2 { for _ in 2...r { v = Blake2b.hash(v, outputLength: 64); result.append(v.prefix(32)) } }
        result.append(Blake2b.hash(v, outputLength: outputLength - 32 * r))
        return result
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func loadBlockWords(from data: Data, into memory: inout [UInt64], at offset: Int) {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<blockWords {
                let b = i * 8
                memory[offset + i] = UInt64(bytes[b]) | (UInt64(bytes[b + 1]) << 8) | (UInt64(bytes[b + 2]) << 16) | (UInt64(bytes[b + 3]) << 24)
                    | (UInt64(bytes[b + 4]) << 32) | (UInt64(bytes[b + 5]) << 40) | (UInt64(bytes[b + 6]) << 48) | (UInt64(bytes[b + 7]) << 56)
            }
        }
    }

    @inline(__always) private static func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 { x &+ y &+ (((x & 0xFFFF_FFFF) &* (y & 0xFFFF_FFFF)) &<< 1) }
    @inline(__always) private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 { (x &>> n) | (x &<< (64 &- n)) }
    @inline(__always) private static func gb(_ a: inout UInt64, _ b: inout UInt64, _ c: inout UInt64, _ d: inout UInt64) {
        a = fBlaMka(a, b); d = rotr64(d ^ a, 32); c = fBlaMka(c, d); b = rotr64(b ^ c, 24)
        a = fBlaMka(a, b); d = rotr64(d ^ a, 16); c = fBlaMka(c, d); b = rotr64(b ^ c, 63)
    }

    @inline(__always) private static func pRound(_ q: UnsafeMutablePointer<UInt64>, _ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int,
                                                 _ i4: Int, _ i5: Int, _ i6: Int, _ i7: Int, _ i8: Int, _ i9: Int,
                                                 _ i10: Int, _ i11: Int, _ i12: Int, _ i13: Int, _ i14: Int, _ i15: Int) {
        gb(&q[i0], &q[i4], &q[i8], &q[i12]); gb(&q[i1], &q[i5], &q[i9], &q[i13])
        gb(&q[i2], &q[i6], &q[i10], &q[i14]); gb(&q[i3], &q[i7], &q[i11], &q[i15])
        gb(&q[i0], &q[i5], &q[i10], &q[i15]); gb(&q[i1], &q[i6], &q[i11], &q[i12])
        gb(&q[i2], &q[i7], &q[i8], &q[i13]); gb(&q[i3], &q[i4], &q[i9], &q[i14])
    }

    private static func compressBlock(_ x: UnsafePointer<UInt64>, _ y: UnsafePointer<UInt64>, into dst: UnsafeMutablePointer<UInt64>,
                                      xorMode: Bool, r: UnsafeMutablePointer<UInt64>, q: UnsafeMutablePointer<UInt64>) {
        for i in 0..<blockWords { let v = x[i] ^ y[i]; r[i] = v; q[i] = v }
        for row in 0..<8 {
            let b = row * 16
            pRound(q, b, b+1, b+2, b+3, b+4, b+5, b+6, b+7, b+8, b+9, b+10, b+11, b+12, b+13, b+14, b+15)
        }
        for col in 0..<8 {
            let c = col * 2
            pRound(q, c, c+1, 16+c, 17+c, 32+c, 33+c, 48+c, 49+c, 64+c, 65+c, 80+c, 81+c, 96+c, 97+c, 112+c, 113+c)
        }
        if xorMode { for i in 0..<blockWords { dst[i] ^= r[i] ^ q[i] } }
        else { for i in 0..<blockWords { dst[i] = r[i] ^ q[i] } }
    }
}

enum Blake2b {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    private static let sigma: [[Int]] = [
        [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15], [14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3],
        [11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4], [7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8],
        [9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13], [2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9],
        [12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11], [13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10],
        [6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5], [10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0],
    ]

    static func hash(_ data: Data, outputLength: Int) -> Data {
        precondition(outputLength >= 1 && outputLength <= 64)
        var h = iv; h[0] ^= 0x01010000 ^ UInt64(outputLength)
        var t0: UInt64 = 0, t1: UInt64 = 0, block = [UInt8](repeating: 0, count: 128)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self), count = bytes.count
            if count == 0 { compress(&h, block: block, t0: 0, t1: 0, isLast: true) }
            else {
                var off = 0
                while count - off > 128 {
                    for i in 0..<128 { block[i] = bytes[off + i] }
                    let (n, ov) = t0.addingReportingOverflow(128); t0 = n; if ov { t1 &+= 1 }
                    compress(&h, block: block, t0: t0, t1: t1, isLast: false); off += 128
                }
                let rem = count - off
                for i in 0..<rem { block[i] = bytes[off + i] }; for i in rem..<128 { block[i] = 0 }
                let (n, ov) = t0.addingReportingOverflow(UInt64(rem)); t0 = n; if ov { t1 &+= 1 }
                compress(&h, block: block, t0: t0, t1: t1, isLast: true)
            }
        }
        var out = Data(count: outputLength)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for i in 0..<outputLength { dst[i] = UInt8(truncatingIfNeeded: h[i >> 3] >> ((i & 7) * 8)) }
        }
        return out
    }

    @inline(__always) private static func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 { (x &>> n) | (x &<< (64 &- n)) }
    @inline(__always) private static func g(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
        v[a] = v[a] &+ v[b] &+ x; v[d] = rotr64(v[d] ^ v[a], 32); v[c] = v[c] &+ v[d]; v[b] = rotr64(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y; v[d] = rotr64(v[d] ^ v[a], 16); v[c] = v[c] &+ v[d]; v[b] = rotr64(v[b] ^ v[c], 63)
    }

    private static func compress(_ h: inout [UInt64], block: [UInt8], t0: UInt64, t1: UInt64, isLast: Bool) {
        var m = [UInt64](repeating: 0, count: 16), v = [UInt64](repeating: 0, count: 16)
        for i in 0..<16 {
            let b = i * 8
            m[i] = UInt64(block[b]) | (UInt64(block[b+1]) << 8) | (UInt64(block[b+2]) << 16) | (UInt64(block[b+3]) << 24)
                | (UInt64(block[b+4]) << 32) | (UInt64(block[b+5]) << 40) | (UInt64(block[b+6]) << 48) | (UInt64(block[b+7]) << 56)
        }
        for i in 0..<8 { v[i] = h[i]; v[i + 8] = iv[i] }
        v[12] ^= t0; v[13] ^= t1; if isLast { v[14] ^= UInt64.max }
        for round in 0..<12 {
            let s = sigma[round % 10]
            g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]]); g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]]); g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]]); g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]]); g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}
