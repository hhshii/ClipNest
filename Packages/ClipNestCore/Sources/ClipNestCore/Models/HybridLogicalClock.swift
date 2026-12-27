import Foundation

public struct HLCTimestamp: Comparable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let physicalMs: Int64, counter: UInt16, deviceID: String

    public init(physicalMs: Int64, counter: UInt16, deviceID: String) {
        self.physicalMs = max(0, physicalMs); self.counter = counter; self.deviceID = deviceID
    }

    public init?(rawValue: String) {
        guard let d1 = rawValue.firstIndex(of: "-") else { return nil }
        let a1 = rawValue.index(after: d1)
        guard a1 < rawValue.endIndex, let d2 = rawValue[a1...].firstIndex(of: "-") else { return nil }
        let msSlice = rawValue[..<d1], cSlice = rawValue[a1..<d2], devSlice = rawValue[rawValue.index(after: d2)...]
        guard !msSlice.isEmpty, !cSlice.isEmpty, !devSlice.isEmpty,
              let ms = Int64(msSlice, radix: 10), ms >= 0, let cnt = UInt16(cSlice, radix: 16) else { return nil }
        self.physicalMs = ms; self.counter = cnt; self.deviceID = String(devSlice)
    }

    public var rawValue: String {
        let ms = String(max(0, physicalMs)), cnt = String(counter, radix: 16, uppercase: false)
        let msPad = ms.count < 13 ? String(repeating: "0", count: 13 - ms.count) + ms : ms
        let cntPad = cnt.count < 4 ? String(repeating: "0", count: 4 - cnt.count) + cnt : cnt
        return "\(msPad)-\(cntPad)-\(deviceID)"
    }

    public var description: String { rawValue }

    public static func < (lhs: HLCTimestamp, rhs: HLCTimestamp) -> Bool {
        if lhs.physicalMs != rhs.physicalMs { return lhs.physicalMs < rhs.physicalMs }
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.deviceID < rhs.deviceID
    }
}

public struct HybridLogicalClock: Sendable, Equatable {
    public let deviceID: String
    public private(set) var lastPhysicalMs: Int64, counter: UInt16

    public init(deviceID: String, lastPhysicalMs: Int64 = 0, counter: UInt16 = 0) {
        self.deviceID = deviceID.isEmpty ? "unknown" : deviceID
        self.lastPhysicalMs = max(0, lastPhysicalMs); self.counter = counter
    }

    public mutating func tick(now: Date = Date()) -> String {
        let ms = Self.milliseconds(from: now)
        if ms > lastPhysicalMs { lastPhysicalMs = ms; counter = 0 }
        else if counter < UInt16.max { counter += 1 }
        else { lastPhysicalMs += 1; counter = 0 }
        return HLCTimestamp(physicalMs: lastPhysicalMs, counter: counter, deviceID: deviceID).rawValue
    }

    @discardableResult
    public mutating func receive(_ remoteRaw: String, now: Date = Date()) -> String {
        guard let remote = HLCTimestamp(rawValue: remoteRaw) else { return tick(now: now) }
        let ms = Self.milliseconds(from: now), maxP = max(ms, max(lastPhysicalMs, remote.physicalMs))
        if maxP == lastPhysicalMs && maxP == remote.physicalMs {
            let next = max(counter, remote.counter)
            if next < UInt16.max { counter = next + 1 } else { lastPhysicalMs = maxP + 1; counter = 0 }
        } else if maxP == lastPhysicalMs {
            if counter < UInt16.max { counter += 1 } else { lastPhysicalMs = maxP + 1; counter = 0 }
        } else if maxP == remote.physicalMs {
            lastPhysicalMs = maxP
            if remote.counter < UInt16.max { counter = remote.counter + 1 } else { lastPhysicalMs = maxP + 1; counter = 0 }
        } else { lastPhysicalMs = ms; counter = 0 }
        return HLCTimestamp(physicalMs: lastPhysicalMs, counter: counter, deviceID: deviceID).rawValue
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let l = HLCTimestamp(rawValue: lhs), let r = HLCTimestamp(rawValue: rhs) {
            return l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
        }
        return lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
    }

    public static func makeTimestamp(date: Date, counter: UInt16 = 0, deviceID: String) -> String {
        HLCTimestamp(physicalMs: milliseconds(from: date), counter: counter, deviceID: deviceID.isEmpty ? "unknown" : deviceID).rawValue
    }

    private static func milliseconds(from date: Date) -> Int64 {
        let s = (date.timeIntervalSince1970 * 1000.0).rounded(.down)
        if !s.isFinite || s <= 0 { return 0 }
        return s >= Double(Int64.max) ? Int64.max : Int64(s)
    }
}
