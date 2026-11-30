import Darwin
import Dispatch
import Foundation
import JoinerProtocol

/// Anything that can produce a `SystemSnapshot`. Lets tests inject fixed numbers.
public protocol SystemSampling: Sendable {
    func snapshot() async -> SystemSnapshot
}

/// Cheap, on-demand system sampler. Nothing runs while nobody asks: `snapshot()` is a handful of
/// mach/sysctl calls, and `updates(interval:)` only samples while a consumer is iterating.
public actor ResourceMonitor: SystemSampling {
    private let host: mach_port_t
    private let pageSize: UInt64
    private let totalMemory: UInt64
    private var lastCPU: (total: UInt64, idle: UInt64)
    private var lastCPUAt: ContinuousClock.Instant
    private var lastCPUUsage: Double = 0
    /// Shortest window CPU use is measured over. Two snapshots a moment apart (a tool's on-demand
    /// snapshot right after a stream tick) would otherwise measure a window of a few microseconds and
    /// report noise.
    static let minCPUWindow: Duration = .milliseconds(250)
    /// The "important usage" free space (includes purgeable space; slow: CacheDelete and IOKit) and
    /// the plain statfs free space read at the same moment.
    private var diskCache: (value: UInt64, statfs: UInt64, at: Date)?
    private let diskCacheSeconds: TimeInterval
    /// Read once: neither changes while the daemon runs.
    private let bootedAt: Date?
    private var diskTotal: UInt64?

    private var subscribers: [UUID: AsyncStream<SystemSnapshot>.Continuation] = [:]
    private var pressureSource: (any DispatchSourceMemoryPressure)?

    /// - Parameter diskCacheSeconds: the volume-capacity lookup is the slowest part of a sample, so it
    ///   is read this often; in between, statfs (a cheap syscall) tracks how free space moved. Pass 0
    ///   to always read fresh.
    public init(diskCacheSeconds: TimeInterval = 300) {
        host = mach_host_self()
        pageSize = UInt64(getpagesize())
        totalMemory = Self.readTotalMemory()
        lastCPU = Self.readCPUTicks(host: mach_host_self()) ?? (0, 0)
        lastCPUAt = .now
        self.diskCacheSeconds = diskCacheSeconds
        bootedAt = Self.readBootTime()
    }

    // MARK: Snapshot

    public func snapshot() -> SystemSnapshot {
        let used = readUsedMemory()
        return SystemSnapshot(
            timestamp: .now,
            memoryTotalBytes: totalMemory,
            memoryUsedBytes: min(used, totalMemory),
            memoryPressure: Self.readPressureLevel(),
            swapUsedBytes: Self.readSwapUsed(),
            cpuUsage: sampleCPU(),
            loadAverage1m: Self.readLoad1m(),
            thermal: Self.thermalLevel(ProcessInfo.processInfo.thermalState),
            diskFreeBytes: diskFree(),
            devices: [],
            maxDevices: AdmissionPolicy.default.maxBootedDevices,
            heavyJobs: [],
            verdict: AdmissionVerdict(level: .go),
            bootedAt: bootedAt,
            diskTotalBytes: diskTotalBytes()
        )
    }

    /// Samples every `interval` while the stream is being consumed, and immediately when the
    /// kernel reports a memory pressure change. Cancels its work when the consumer goes away.
    public nonisolated func updates(interval: Duration = .seconds(5)) -> AsyncStream<SystemSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            let task = Task { [self] in
                await register(id: id, subscriber: continuation)
                while !Task.isCancelled {
                    continuation.yield(await snapshot())
                    // A cancelled sleep throws; stop instead of looping without a pause.
                    do { try await Task.sleep(for: interval) } catch { break }
                }
            }
            continuation.onTermination = { [self] _ in
                task.cancel()
                Task { await unregister(id: id) }
            }
        }
    }

    private func register(id: UUID, subscriber: AsyncStream<SystemSnapshot>.Continuation) {
        subscribers[id] = subscriber
        if pressureSource == nil {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical, .normal], queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in
                Task { await self?.pressureEvent() }
            }
            source.resume()
            pressureSource = source
        }
    }

    private func unregister(id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty {
            pressureSource?.cancel()
            pressureSource = nil
        }
    }

    /// Pushes a fresh sample to every subscriber; the periodic loop keeps its own schedule.
    private func pressureEvent() {
        guard !subscribers.isEmpty else { return }
        let fresh = snapshot()
        for subscriber in subscribers.values { subscriber.yield(fresh) }
    }

    // MARK: Memory

    /// Activity Monitor's "Memory Used" (`usedBytes(_:pageSize:)`).
    private func readUsedMemory() -> UInt64 {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Self.usedBytes(stats, pageSize: pageSize)
    }

    /// Activity Monitor's "Memory Used": app memory (anonymous pages less purgeable ones) plus wired
    /// plus what the compressor occupies. File cache (`external_page_count`) and purgeable pages are
    /// left out: the system takes them back without compressing or swapping anything. Counting active
    /// pages instead (the earlier rule) took in active file cache and left out inactive app memory.
    static func usedBytes(_ s: vm_statistics64_data_t, pageSize: UInt64) -> UInt64 {
        let anonymous = UInt64(s.internal_page_count), purgeable = UInt64(s.purgeable_count)
        let app = anonymous > purgeable ? anonymous - purgeable : 0
        return (app + UInt64(s.wire_count) + UInt64(s.compressor_page_count)) &* pageSize
    }

    private static func readTotalMemory() -> UInt64 {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.memsize", &value, &size, nil, 0) == 0, value > 0 { return value }
        return ProcessInfo.processInfo.physicalMemory
    }

    static func readPressureLevel() -> MemoryPressure {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        switch level {
        case 2: return .warning
        case 4: return .critical
        default: return .normal
        }
    }

    static func readSwapUsed() -> UInt64 {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else { return 0 }
        return swap.xsu_used
    }

    /// Bytes swapped out since boot (cumulative `vm_statistics64.swapouts`), nil when unreadable.
    /// Growth between any two reads, however far apart, is what was pushed to swap in between.
    private static let swapHost = mach_host_self()

    static func readSwapOutBytes() -> UInt64? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(swapHost, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return UInt64(stats.swapouts) &* UInt64(getpagesize())
    }

    // MARK: CPU, load, thermal, disk

    private static func readCPUTicks(host: mach_port_t) -> (total: UInt64, idle: UInt64)? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        var total: UInt64 = 0, idle: UInt64 = 0
        let states = Int(CPU_STATE_MAX)
        for cpu in 0..<Int(cpuCount) {
            for state in 0..<states {
                let ticks = UInt64(UInt32(bitPattern: info[cpu * states + state]))
                total += ticks
                if state == Int(CPU_STATE_IDLE) { idle += ticks }
            }
        }
        return (total, idle)
    }

    private func sampleCPU() -> Double {
        let at = ContinuousClock.now
        guard at - lastCPUAt >= Self.minCPUWindow, let now = Self.readCPUTicks(host: host) else { return lastCPUUsage }
        let dTotal = now.total &- lastCPU.total
        let dIdle = now.idle &- lastCPU.idle
        lastCPU = now
        lastCPUAt = at
        guard dTotal > 0 else { return lastCPUUsage }
        lastCPUUsage = min(1, max(0, 1 - Double(dIdle) / Double(dTotal)))
        return lastCPUUsage
    }

    private static func readLoad1m() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) >= 1 ? loads[0] : 0
    }

    static func thermalLevel(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
    }

    private func diskFree() -> UInt64 {
        let plain = Self.statfsFree()
        if diskCacheSeconds > 0, let c = diskCache, Date().timeIntervalSince(c.at) < diskCacheSeconds {
            // Shift the last full reading by how much plain free space changed since.
            return Self.adjusted(c.value, then: c.statfs, now: plain)
        }
        let url = URL(fileURLWithPath: "/")
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free = UInt64(max(0, values?.volumeAvailableCapacityForImportantUsage ?? 0))
        diskCache = (free, plain, .now)
        return free
    }

    /// Size of the boot volume as Finder shows it. Cached after the first successful read.
    private func diskTotalBytes() -> UInt64? {
        if let diskTotal { return diskTotal }
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey])
        guard let total = values?.volumeTotalCapacity, total > 0 else { return nil }
        diskTotal = UInt64(total)
        return diskTotal
    }

    /// `kern.boottime`: when the Mac booted. Nil if the sysctl fails.
    static func readBootTime() -> Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0, tv.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000)
    }

    static func adjusted(_ important: UInt64, then: UInt64, now: UInt64) -> UInt64 {
        now >= then ? important + (now - then) : important - min(important, then - now)
    }

    private static func statfsFree() -> UInt64 {
        var s = statfs()
        guard statfs("/", &s) == 0 else { return 0 }
        return UInt64(s.f_bavail) * UInt64(s.f_bsize)
    }
}
