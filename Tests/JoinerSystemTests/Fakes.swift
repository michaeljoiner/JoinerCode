import Foundation
import JoinerProtocol
@testable import JoinerSystem

final class FakeMonitor: SystemSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var _snap: SystemSnapshot
    init(_ snap: SystemSnapshot = FakeMonitor.calm()) { _snap = snap }
    var snap: SystemSnapshot {
        get { lock.lock(); defer { lock.unlock() }; return _snap }
        set { lock.lock(); defer { lock.unlock() }; _snap = newValue }
    }
    func snapshot() async -> SystemSnapshot { snap }

    static let gib: UInt64 = 1_073_741_824
    static func calm(usedGiB: Double = 8, diskGB: UInt64 = 200, swapMB: UInt64 = 0) -> SystemSnapshot {
        SystemSnapshot(memoryTotalBytes: 24 * gib, memoryUsedBytes: UInt64(usedGiB * Double(gib)),
                       memoryPressure: .normal, swapUsedBytes: swapMB * 1_048_576, cpuUsage: 0.1,
                       loadAverage1m: 1, thermal: .nominal, diskFreeBytes: diskGB * 1_000_000_000,
                       devices: [], maxDevices: 2, heavyJobs: [], verdict: AdmissionVerdict(level: .go))
    }
}

final class FakeInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [DeviceLease] = []
    private var _dead: Set<Int32> = []
    var devices: [DeviceLease] {
        get { lock.lock(); defer { lock.unlock() }; return _devices }
        set { lock.lock(); defer { lock.unlock() }; _devices = newValue }
    }
    var dead: Set<Int32> {
        get { lock.lock(); defer { lock.unlock() }; return _dead }
        set { lock.lock(); defer { lock.unlock() }; _dead = newValue }
    }
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { devices }
    func isAlive(pid: Int32) -> Bool { !dead.contains(pid) }
}
