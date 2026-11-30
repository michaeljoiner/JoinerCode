import Testing
import Darwin
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// Memory rules of the build pool: used memory as Activity Monitor counts it, a running job's memory
/// counted once, peaks learned per command, and a waiting reason with real numbers.
@Suite struct PoolMemoryTests {
    static let gib = FakeMonitor.gib
    static let mib: UInt64 = 1_048_576
    let shared = AdmissionPolicy.recommended

    func stats(anonymous: UInt32, purgeable: UInt32, wired: UInt32, compressor: UInt32,
               active: UInt32 = 0, external: UInt32 = 0) -> vm_statistics64_data_t {
        var s = vm_statistics64_data_t()
        s.internal_page_count = anonymous; s.purgeable_count = purgeable; s.wire_count = wired
        s.compressor_page_count = compressor; s.active_count = active; s.external_page_count = external
        return s
    }

    // MARK: Used memory

    @Test func usedMemoryIsAppPlusWiredPlusCompressed() {
        // Active and file-backed pages don't count; purgeable pages come off app memory.
        let s = stats(anonymous: 1000, purgeable: 100, wired: 500, compressor: 300, active: 5000, external: 2000)
        #expect(ResourceMonitor.usedBytes(s, pageSize: 16384) == (900 + 500 + 300) * 16384)
        // More purgeable than anonymous (can't happen, but never wraps).
        #expect(ResourceMonitor.usedBytes(stats(anonymous: 10, purgeable: 50, wired: 1, compressor: 1), pageSize: 4096) == 2 * 4096)
    }

    @Test func usedMemoryOnNov15() {
        // vm_stat at 8 PM on the 24 GB mini: anonymous 481011, purgeable 3039, wired 277644, compressor 528872,
        // active 363284 (16 KB pages). Activity Monitor's rule gives 19.6 GB; active + wired + compressed gave 17.8.
        let s = stats(anonymous: 481_011, purgeable: 3039, wired: 277_644, compressor: 528_872, active: 363_284, external: 242_398)
        let used = Double(ResourceMonitor.usedBytes(s, pageSize: 16384)) / Double(Self.gib)
        #expect(abs(used - 19.59) < 0.05)
    }

    // MARK: Reservations

    func resources(usedGiB: Double, pressure: MemoryPressure = .normal, swapGrowing: Bool = false) -> HeavyJobPool.Resources {
        .init(totalBytes: 24 * Self.gib, usedBytes: UInt64(usedGiB * Double(Self.gib)), pressure: pressure, swapGrowing: swapGrowing)
    }

    @Test func aRunningJobReservesOnlyWhatIsNotInUsedYet() {
        let unmeasured = HeavyJobPool.Member(weight: .standard, label: "a")
        #expect(unmeasured.unseenBytes == 4 * Self.gib)
        let partway = HeavyJobPool.Member(weight: .standard, label: "a", measuredBytes: 1 * Self.gib)
        #expect(partway.unseenBytes == 3 * Self.gib)
        let past = HeavyJobPool.Member(weight: .standard, label: "a", measuredBytes: 5 * Self.gib)
        #expect(past.unseenBytes == 0)
        #expect(HeavyJobPool.reserved([unmeasured, partway, past]) == 7 * Self.gib)
        // Counted in full, not halved: 20 of 24 used leaves 0.4 GB under the 85% line, and 1 GB still to come fills it.
        let r = resources(usedGiB: 20)
        let free = Double(r.free(holdAt: 0.85, reserved: 0)) / Double(Self.gib)
        #expect(free > 0.39 && free < 0.41)
        #expect(r.free(holdAt: 0.85, reserved: 1 * Self.gib) == 0)
    }

    @Test func aMeasuredJobLeavesRoomForASecond() {
        // 17.3 of 24 GB used with one job running that already takes its 4 GB: 3.1 GB under the line.
        let measured = [HeavyJobPool.Member(weight: .standard, label: "test.sh core", measuredBytes: 4 * Self.gib)]
        let need = UInt64(2.5 * Double(Self.gib))
        #expect(HeavyJobPool.decide(weight: .light, quick: false, running: measured, others: 0, policy: shared,
                                    resources: resources(usedGiB: 17.3), need: need).block == nil)
        // Not measured yet: its 4 GB may still come, so the second job waits.
        let blind = [HeavyJobPool.Member(weight: .standard, label: "test.sh core")]
        guard case .memory(let n, let f, _) = HeavyJobPool.decide(weight: .light, quick: false, running: blind, others: 0, policy: shared,
                                                                  resources: resources(usedGiB: 17.3), need: need).block
        else { Issue.record("expected a memory wait"); return }
        #expect(n == need && f == 0)
    }

    @Test func learnedPeaksReplaceTheFlatFigure() {
        #expect(HeavyJobPool.estimate(peaks: [], weight: .standard) == 4 * Self.gib)
        #expect(HeavyJobPool.estimate(peaks: [1200 * Self.mib, 1600 * Self.mib], weight: .standard) == 2000 * Self.mib)
        #expect(HeavyJobPool.estimate(peaks: [100 * Self.mib], weight: .light) == HeavyJobPool.smallestEstimate)
        // A job measured above its weight's figure is expected at what it really took.
        #expect(HeavyJobPool.estimate(peaks: [6 * Self.gib], weight: .standard) == UInt64(7.5 * Double(Self.gib)))
    }

    @Test func theWaitingReasonHasRealNumbers() {
        let block = HeavyJobPool.Block.memory(neededBytes: 4 * Self.gib, freeBytes: UInt64(1.1 * Double(Self.gib)), holdAt: 0.85)
        #expect(block.reason == "Waiting for memory: needs about 4 GB, 1.1 GB free (keeping 15% of memory spare)")
        let running = [HeavyJobPool.Member(weight: .standard, label: "a", measuredBytes: 4 * Self.gib)]
        let d = HeavyJobPool.decide(weight: .standard, quick: false, running: running, others: 0, policy: shared, resources: resources(usedGiB: 19))
        #expect(d.block?.reason == "Waiting for memory: needs about 4 GB, 1.4 GB free (keeping 15% of memory spare)")
    }

    @Test func guardsStillHoldWithRoomToSpare() {
        let one = [HeavyJobPool.Member(weight: .light, label: "a", measuredBytes: 2 * Self.gib)]
        for p in [MemoryPressure.warning, .critical] {
            guard case .pressure = HeavyJobPool.decide(weight: .light, quick: false, running: one, others: 0, policy: shared,
                                                       resources: resources(usedGiB: 6, pressure: p), need: Self.gib).block
            else { Issue.record("pressure \(p) should hold"); return }
        }
        guard case .pressure = HeavyJobPool.decide(weight: .light, quick: false, running: one, others: 0, policy: shared,
                                                   resources: resources(usedGiB: 6, swapGrowing: true), need: Self.gib).block
        else { Issue.record("swap growth should hold"); return }
        let ex = [HeavyJobPool.Member(weight: .exclusive, label: "archive", measuredBytes: 8 * Self.gib)]
        #expect(HeavyJobPool.decide(weight: .light, quick: true, running: ex, others: 0, policy: shared,
                                    resources: resources(usedGiB: 6), need: Self.gib).block == .exclusiveRunning("archive"))
        #expect(HeavyJobPool.decide(weight: .exclusive, quick: false, running: one, others: 0, policy: shared,
                                    resources: resources(usedGiB: 6)).block == .waitsForIdle(running: 1))
    }

    // MARK: The controller

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "peaks\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func make(_ i: FootprintInspector, usedGiB: Double = 8) -> AdmissionController {
        AdmissionController(policy: .recommended, monitor: FakeMonitor(FakeMonitor.calm(usedGiB: usedGiB)), inspector: i,
                            recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
    }

    @Test func aJobsPeakIsLearnedSavedAndUsed() async throws {
        let dir = try tempDir()
        let i = FootprintInspector()
        let c = make(i)
        await c.restoreRunTimes(from: dir.appending(path: "slot-times.json"))
        let cmd = "xcrun swift test --filter PoolMemoryTests"
        #expect(await c.expectedPeakBytes(kind: .swiftBuild, command: cmd) == HeavyJobPool.reservedBytes(.light))
        let t = try #require(await c.acquireHeavyJob(kind: .swiftBuild, command: cmd, sessionID: "s1", pid: 4242, hook: true,
                                                     toolUseID: "a", timeout: .zero))
        i.set(4242, 600 * Self.mib); await c.sampleJobMemory()
        i.set(4242, 1200 * Self.mib); await c.sampleJobMemory()
        i.set(4242, 900 * Self.mib); await c.sampleJobMemory()
        let m = try #require(await c.jobMemoryBytes(t))
        #expect(m.now == 900 * Self.mib && m.peak == 1200 * Self.mib)
        try await Task.sleep(for: .milliseconds(1100))
        await c.hookCallEnded(session: "s1", toolUseID: "a")
        i.dead = [4242]
        _ = await c.currentSnapshot()
        #expect(await c.runningTickets.isEmpty)
        #expect(await c.expectedPeakBytes(kind: .swiftBuild, command: cmd) == 1500 * Self.mib)
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: AdmissionController.peaksFileName).path))

        // The next daemon reads it back.
        let next = make(FootprintInspector())
        await next.restoreRunTimes(from: dir.appending(path: "slot-times.json"))
        #expect(await next.expectedPeakBytes(kind: .swiftBuild, command: cmd) == 1500 * Self.mib)
    }

    @Test func aCorruptPeaksFileIsIgnored() async throws {
        let dir = try tempDir()
        try Data("[1,2".utf8).write(to: dir.appending(path: AdmissionController.peaksFileName))
        let c = make(FootprintInspector())
        await c.restoreRunTimes(from: dir.appending(path: "slot-times.json"))
        #expect(await c.expectedPeakBytes(kind: .swiftBuild, command: "swift build") == HeavyJobPool.reservedBytes(.standard))
    }

    @Test func aSecondJobStartsBesideAMeasuredOne() async throws {
        // 17.3 of 24 GB used, the running test already at 3.5 GB of its 4: 0.5 GB still to come, 2.6 GB
        // left under the line, room for a light 2 GB job but not a standard 4 GB one.
        let i = FootprintInspector()
        let c = make(i, usedGiB: 17.3)
        _ = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild test -scheme A", sessionID: "a", pid: 77,
                                                 hook: true, toolUseID: "x", timeout: .zero))
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .zero) == nil)
        i.set(77, UInt64(3.5 * Double(Self.gib)))
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme C", sessionID: "c", timeout: .zero) == nil)
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .zero) != nil)
    }
}

extension PoolMemoryTests {
    // MARK: First job

    @Test func aFirstJobStartsThroughTheMemoryLineButNotCriticalPressure() async throws {
        // Over the 85% line, elevated pressure and swap growing: nothing runs, so the first job starts.
        var snap = FakeMonitor.calm(usedGiB: 23, swapMB: 1000)
        snap.memoryPressure = .warning
        let m = FakeMonitor(snap)
        let c = AdmissionController(policy: .recommended, monitor: m, inspector: FootprintInspector(),
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        _ = await c.verdict(forHeavyWork: .xcodebuild)            // swap baseline
        snap.swapUsedBytes += 600 * Self.mib
        m.snap = snap
        let first = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build -scheme A", sessionID: "a", timeout: .zero))
        // The second waits.
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .zero) == nil)
        await c.release(first)
        // Critical pressure holds even the first.
        snap.memoryPressure = .critical
        m.snap = snap
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target B", sessionID: "b", timeout: .zero) == nil)
    }

    // MARK: Announced slots

    @Test func announcedLabelsNormalize() {
        #expect(AdmissionController.announcedWork("Mow shop: build + MowTests") == "build+test")
        #expect(AdmissionController.announcedWork("xcodebuild -scheme Mow test") == "scheme:mow")
        #expect(AdmissionController.announcedWork("streets #46 maple hedge bake + build + review shots 2") == "bake+build+captures")
        #expect(AdmissionController.announcedWork("ember slim build + paywall UI tests (iPad)") == "build+uitest")
        #expect(AdmissionController.announcedWork("harness full run 360 at text 2 and 1 (#185)") == "")
    }

    @Test func announcedSlotsLearnByProjectAndWork() async throws {
        let dir = try tempDir()
        let i = FootprintInspector()
        i.current = ProcessScan(managed: [10: [HeavyProcess(pid: 500, name: "xcodebuild", kind: .xcodebuild)]],
                                rootSessions: [10: "s1"], liveRoots: [10])
        let c = make(i)
        await c.setSessionNamer { _ in "kernel (atlas)" }
        await c.restoreRunTimes(from: dir.appending(path: "slot-times.json"))
        let label = "atlas harness: build + tests"
        // Not measured yet: 3 GB, not the gated 4.
        #expect(await c.expectedPeakBytes(announcedLabel: label, session: "s1") == 3 * Self.gib)
        let t = try #require(await c.acquireHeavyJob(kind: .other, command: label, sessionID: "s1", announced: true, timeout: .zero))
        i.set(500, 2 * Self.gib)
        await c.sampleJobMemory()
        #expect(await c.jobMemoryBytes(t)?.peak == 2 * Self.gib)
        try await Task.sleep(for: .milliseconds(1100))
        await c.release(t)
        // The next run of the same sort in that project expects 2 GB plus the margin; another project doesn't.
        #expect(await c.expectedPeakBytes(announcedLabel: "atlas: rebuild, run the tests", session: "s1") == UInt64(2.5 * Double(Self.gib)))
        await c.setSessionNamer { _ in "mower (Mow)" }
        #expect(await c.expectedPeakBytes(announcedLabel: label, session: "s1") == 3 * Self.gib)
    }
}

/// Process trees with set footprints.
final class FootprintInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var sizes: [Int32: UInt64] = [:]
    private var _dead: Set<Int32> = []
    var dead: Set<Int32> {
        get { lock.lock(); defer { lock.unlock() }; return _dead }
        set { lock.lock(); defer { lock.unlock() }; _dead = newValue }
    }
    private var _scan = ProcessScan()
    var current: ProcessScan {
        get { lock.lock(); defer { lock.unlock() }; return _scan }
        set { lock.lock(); defer { lock.unlock() }; _scan = newValue }
    }
    func scan(managedRoots roots: Set<Int32>) async -> ProcessScan { current }
    func set(_ pid: Int32, _ bytes: UInt64) { lock.lock(); sizes[pid] = bytes; lock.unlock() }
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { [] }
    func isAlive(pid: Int32) -> Bool { !dead.contains(pid) }
    func footprint(ofTree pid: Int32) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return _dead.contains(pid) ? nil : sizes[pid]
    }
}
