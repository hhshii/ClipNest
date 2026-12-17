import Foundation

/// A lexicographically sortable Hybrid Logical Clock (HLC) timestamp combining:
/// - 13-digit zero-padded wall-clock milliseconds since Unix epoch (covers 1970..2286)
/// - 4-digit lowercase hex 16-bit logical counter (`0000`..`ffff`)
/// - `deviceID` tie-breaker
///
/// Format: `<13-digit-ms>-<4-hex-counter>-<deviceID>`
public struct HLCTimestamp: Comparable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let physicalMs: Int64
    public let counter: UInt16
    public let deviceID: String

    public init(physicalMs: Int64, counter: UInt16, deviceID: String) {
        self.physicalMs = max(0, physicalMs)
        self.counter = counter
        self.deviceID = deviceID
    }

    public init?(rawValue: String) {
        let firstDash = rawValue.firstIndex(of: "-")
        guard let firstDash else { return nil }
        let afterFirst = rawValue.index(after: firstDash)
        guard afterFirst < rawValue.endIndex,
              let secondDash = rawValue[afterFirst...].firstIndex(of: "-") else {
            return nil
        }

        let msSlice = rawValue[..<firstDash]
        let counterSlice = rawValue[afterFirst..<secondDash]
        let afterSecond = rawValue.index(after: secondDash)
        let deviceSlice = rawValue[afterSecond...]

        guard !msSlice.isEmpty,
              !counterSlice.isEmpty,
              !deviceSlice.isEmpty,
              let physicalMs = Int64(msSlice, radix: 10),
              physicalMs >= 0,
              let counter = UInt16(counterSlice, radix: 16) else {
            return nil
        }

        self.physicalMs = physicalMs
        self.counter = counter
        self.deviceID = String(deviceSlice)
    }

    public var rawValue: String {
        let msPart = Self.formatMilliseconds(physicalMs)
        let counterPart = Self.formatCounter(counter)
        return "\(msPart)-\(counterPart)-\(deviceID)"
    }

    public var description: String {
        rawValue
    }

    public static func < (lhs: HLCTimestamp, rhs: HLCTimestamp) -> Bool {
        if lhs.physicalMs != rhs.physicalMs {
            return lhs.physicalMs < rhs.physicalMs
        }
        if lhs.counter != rhs.counter {
            return lhs.counter < rhs.counter
        }
        return lhs.deviceID < rhs.deviceID
    }

    private static func formatMilliseconds(_ ms: Int64) -> String {
        let raw = String(max(0, ms))
        if raw.count >= 13 { return raw }
        return String(repeating: "0", count: 13 - raw.count) + raw
    }

    private static func formatCounter(_ counter: UInt16) -> String {
        let raw = String(counter, radix: 16, uppercase: false)
        if raw.count >= 4 { return raw }
        return String(repeating: "0", count: 4 - raw.count) + raw
    }
}

/// Lightweight, deterministic Hybrid Logical Clock (Kulkarni et al. 2014).
/// Produces monotonically increasing, lexicographically sortable timestamps across devices
/// even when wall clocks drift or multiple events occur within the same millisecond.
public struct HybridLogicalClock: Sendable, Equatable {
    public let deviceID: String
    public private(set) var lastPhysicalMs: Int64
    public private(set) var counter: UInt16

    public init(deviceID: String, lastPhysicalMs: Int64 = 0, counter: UInt16 = 0) {
        self.deviceID = deviceID.isEmpty ? "unknown" : deviceID
        self.lastPhysicalMs = max(0, lastPhysicalMs)
        self.counter = counter
    }

    /// Generates a strictly newer local HLC timestamp.
    public mutating func tick(now: Date = Date()) -> String {
        let physicalMs = Self.milliseconds(from: now)
        if physicalMs > lastPhysicalMs {
            lastPhysicalMs = physicalMs
            counter = 0
        } else if counter < UInt16.max {
            counter += 1
        } else {
            lastPhysicalMs += 1
            counter = 0
        }
        return HLCTimestamp(physicalMs: lastPhysicalMs, counter: counter, deviceID: deviceID).rawValue
    }

    /// Advances the local clock upon receiving a remote HLC timestamp and returns the new local HLC.
    @discardableResult
    public mutating func receive(_ remoteRaw: String, now: Date = Date()) -> String {
        guard let remote = HLCTimestamp(rawValue: remoteRaw) else {
            return tick(now: now)
        }
        let physicalMs = Self.milliseconds(from: now)
        let maxPhysical = max(physicalMs, max(lastPhysicalMs, remote.physicalMs))

        if maxPhysical == lastPhysicalMs && maxPhysical == remote.physicalMs {
            let nextBase = max(counter, remote.counter)
            if nextBase < UInt16.max {
                counter = nextBase + 1
            } else {
                lastPhysicalMs = maxPhysical + 1
                counter = 0
            }
        } else if maxPhysical == lastPhysicalMs {
            if counter < UInt16.max {
                counter += 1
            } else {
                lastPhysicalMs = maxPhysical + 1
                counter = 0
            }
        } else if maxPhysical == remote.physicalMs {
            lastPhysicalMs = maxPhysical
            if remote.counter < UInt16.max {
                counter = remote.counter + 1
            } else {
                lastPhysicalMs = maxPhysical + 1
                counter = 0
            }
        } else {
            lastPhysicalMs = physicalMs
            counter = 0
        }

        return HLCTimestamp(physicalMs: lastPhysicalMs, counter: counter, deviceID: deviceID).rawValue
    }

    /// Compares two HLC timestamp strings using structured HLC order (with lexicographical fallback).
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let parsedLHS = HLCTimestamp(rawValue: lhs),
           let parsedRHS = HLCTimestamp(rawValue: rhs) {
            if parsedLHS < parsedRHS { return .orderedAscending }
            if parsedLHS > parsedRHS { return .orderedDescending }
            return .orderedSame
        }
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }

    public static func makeTimestamp(date: Date, counter: UInt16 = 0, deviceID: String) -> String {
        HLCTimestamp(
            physicalMs: milliseconds(from: date),
            counter: counter,
            deviceID: deviceID.isEmpty ? "unknown" : deviceID
        ).rawValue
    }

    private static func milliseconds(from date: Date) -> Int64 {
        let scaled = (date.timeIntervalSince1970 * 1000.0).rounded(.down)
        if !scaled.isFinite || scaled <= 0 { return 0 }
        if scaled >= Double(Int64.max) { return Int64.max }
        return Int64(scaled)
    }
}
