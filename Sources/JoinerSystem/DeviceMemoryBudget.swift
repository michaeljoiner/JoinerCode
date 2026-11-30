import Foundation
import JoinerProtocol

/// One booted device's measured memory, and for a simulator how simslim has it set up.
public struct DeviceFootprint: Sendable, Hashable {
    public var bytes: UInt64
    /// "slim" or "stock" for a simulator; nil when unknown.
    public var mode: String?
    /// Categories a slim simulator keeps on.
    public var kept: [String]?
    public var at: Date

    public init(bytes: UInt64, mode: String? = nil, kept: [String]? = nil, at: Date = .now) {
        self.bytes = bytes; self.mode = mode; self.kept = kept; self.at = at
    }
}

/// The memory-aware device cap used when simslim is installed. Each booted device counts by its measured
/// footprint (an estimate until measured), and another one is admitted while the total, the newcomer and
/// a margin stay under a share of physical memory that shrinks with memory pressure. The first
/// `floor` devices (the policy's `maxBootedDevices`, two by default) are always admitted, as before.
///
/// Measured on this 24 GB M4 (iOS 27.1, iPhone Duo, Nov 14): stock 2.6 GB settled (3.4 GB while its
/// services start), slim 0.8 GB.
public struct DeviceMemoryBudget: Sendable, Hashable {
    public var hardCap: Int
    public var marginBytes: UInt64
    public var stockSimBytes: UInt64
    public var slimSimBytes: UInt64
    public var androidBytes: UInt64
    /// Share of physical memory devices may use at normal pressure, and at warning. Critical: none past the floor.
    public var normalShare: Double
    public var warningShare: Double

    public init(hardCap: Int = 5, marginBytes: UInt64 = 1 << 30, stockSimBytes: UInt64 = 3 << 30,
                slimSimBytes: UInt64 = 1 << 30, androidBytes: UInt64 = 3584 << 20,
                normalShare: Double = 0.35, warningShare: Double = 0.25) {
        self.hardCap = hardCap; self.marginBytes = marginBytes; self.stockSimBytes = stockSimBytes
        self.slimSimBytes = slimSimBytes; self.androidBytes = androidBytes
        self.normalShare = normalShare; self.warningShare = warningShare
    }

    public static let standard = DeviceMemoryBudget()

    /// A device not measured yet: a simulator as stock (the safe guess), an emulator at a fixed size.
    public func estimate(_ platform: DevicePlatform) -> UInt64 { platform == .android ? androidBytes : stockSimBytes }

    public func budget(physical: UInt64, pressure: MemoryPressure) -> UInt64 {
        switch pressure {
        case .normal: UInt64(Double(physical) * normalShare)
        case .warning: UInt64(Double(physical) * warningShare)
        case .critical: 0
        }
    }

    /// Whether one more device using `newBytes` may boot next to `booted` (bytes per booted device).
    /// A floor of zero means no devices at all.
    public func admits(booted: [UInt64], newBytes: UInt64, floor: Int, physical: UInt64, pressure: MemoryPressure) -> Bool {
        guard floor > 0 else { return false }
        if booted.count < floor { return true }
        if booted.count >= max(hardCap, floor) { return false }
        return booted.reduce(0, +) + newBytes + marginBytes <= budget(physical: physical, pressure: pressure)
    }

    /// How many devices may run in all right now: the booted ones plus the slim simulators that would
    /// still be admitted one after another.
    public func capacity(booted: [UInt64], floor: Int, physical: UInt64, pressure: MemoryPressure) -> Int {
        var running = booted
        while admits(booted: running, newBytes: slimSimBytes, floor: floor, physical: physical, pressure: pressure) {
            running.append(slimSimBytes)
        }
        return running.count
    }
}
