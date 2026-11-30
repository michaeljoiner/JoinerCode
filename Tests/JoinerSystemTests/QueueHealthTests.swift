import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// An inspector whose processes' CPU time the test sets. Pids are above the macOS pid limit, so a stop
/// that signals them reaches no real process.
final class CPUInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _cpu: [Int32: UInt64] = [:]
    func set(_ pid: Int32, seconds: Double) { lock.lock(); _cpu[pid] = UInt64(seconds * 1e9); lock.unlock() }
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { [] }
    func isAlive(pid: Int32) -> Bool { true }
    func cpuNanos(ofTree pid: Int32) -> UInt64? { lock.lock(); defer { lock.unlock() }; return _cpu[pid] }
}

@Suite struct QueueHealthTests {
    static let pid: Int32 = 900_001

    func make(_ snap: SystemSnapshot = FakeMonitor.calm()) async -> (AdmissionController, CPUInspector, NoticeLog, FakeMonitor) {
        let i = CPUInspector()
        let m = FakeMonitor(snap)
        let c = AdmissionController(policy: .default, monitor: m, inspector: i, recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        let log = NoticeLog()
        await c.setSlotNoticeHandler { log.add($0) }
        return (c, i, log, m)
    }

    func gradle(_ c: AdmissionController, _ s: SessionID = "s1") async -> HeavyJobTicket? {
        await c.acquireHeavyJob(kind: .gradle, command: "./gradlew test", sessionID: s, pid: Self.pid, hook: true,
                                toolUseID: "t-\(s)", timeout: .zero)
    }

    @Test func idleCommandIsWarnedThenStoppedWhileOthersWait() async throws {
        let (c, cpu, log, _) = await make()
        cpu.set(Self.pid, seconds: 5)
        let t = try #require(await gradle(c))
        // Someone waits behind it.
        let waiter = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(50))
        let t0 = Date()
        await c.checkProgress(now: t0)
        for m in stride(from: 1.0, through: 11, by: 1) { await c.checkProgress(now: t0.addingTimeInterval(m * 60)) }
        #expect(log.all.contains { if case .looksStuck(let s, _, _) = $0 { s.id == t.id } else { false } })
        #expect(await c.stuckMinutes(t, now: t0.addingTimeInterval(11 * 60)) == 11)
        #expect(await c.runningTickets.contains { $0.id == t.id })
        for m in stride(from: 12.0, through: 21, by: 1) { await c.checkProgress(now: t0.addingTimeInterval(m * 60)) }
        #expect(log.all.contains { if case .stoppedStuck(let s, _) = $0 { s.id == t.id } else { false } })
        #expect(!(await c.runningTickets.contains { $0.id == t.id }))
        let next = await waiter.value
        #expect(next?.sessionID == "s2")
    }

    @Test func workingCommandIsLeftAlone() async throws {
        let (c, cpu, log, _) = await make()
        cpu.set(Self.pid, seconds: 1)
        let t = try #require(await gradle(c))
        let t0 = Date()
        await c.checkProgress(now: t0)
        for m in 1...30 {
            cpu.set(Self.pid, seconds: 1 + Double(m) * 20)   // 20 s of CPU a minute: a build at work
            await c.checkProgress(now: t0.addingTimeInterval(Double(m) * 60))
        }
        #expect(log.all.isEmpty)
        #expect(await c.stuckMinutes(t) == nil)
        #expect(await c.runningTickets.contains { $0.id == t.id })
    }

    @Test func aWaitingAgentGoesAheadOfOneThatIsAway() async throws {
        let (c, _, log, _) = await make()
        let held = try #require(await c.acquireHeavyJob(kind: .other, command: "held", sessionID: "s1", timeout: .zero))
        // s2 asked first, through heavy_job_begin, and its call has returned "queued".
        guard case .stillQueued = await c.acquireHeavyJobSliced(kind: .other, command: "away job", sessionID: "s2", announced: true,
                                                                  timeout: .seconds(60), slice: .milliseconds(50)) else {
            Issue.record("s2 should be queued"); return
        }
        // s3's call is still waiting.
        let present = Task { await c.acquireHeavyJob(kind: .other, command: "present job", sessionID: "s3", timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        await c.release(held)
        let got = await present.value
        #expect(got?.sessionID == "s3")
        #expect(log.grants.isEmpty)
    }

    @Test func waitingCPUShareIsNotWork() {
        // A JVM idling on a lock: a few ms a second.
        #expect(!AdmissionController.isActive(cpuDelta: 100_000_000, window: 30))
        #expect(AdmissionController.isActive(cpuDelta: 3_000_000_000, window: 30))
    }

    @Test func overrunIsThreeTimesOrHalfAnHourPast() {
        #expect(AdmissionController.overrunLimit(typical: 60) == 60 + 30 * 60)
        #expect(AdmissionController.overrunLimit(typical: 3600) == 3 * 3600)
    }

    @Test func holdKeyIgnoresChangingFigures() {
        let a = AdmissionController.holdKey(["Disk 19.8 GB free, under the 20 GB floor"])
        let b = AdmissionController.holdKey(["Disk 19.6 GB free, under the 20 GB floor"])
        let c = AdmissionController.holdKey(["Thermal state is serious, the Mac is throttling"])
        #expect(a == b)
        #expect(a != c)
    }

    @Test func loneJobStartsJustUnderTheDiskFloor() async throws {
        let (c, _, _, m) = await make(FakeMonitor.calm(diskGB: 19))
        let t = await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s1", timeout: .zero)
        #expect(t != nil)
        if let t { await c.release(t) }
        m.snap = FakeMonitor.calm(diskGB: 15)
        let held = await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s1", timeout: .zero)
        #expect(held == nil)
    }
}

@Suite struct DiskReliefTests {
    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "diskrelief-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func derived(_ root: URL, _ name: String, workspace: String) throws -> URL {
        let d = root.appending(path: name)
        try FileManager.default.createDirectory(at: d.appending(path: "Build"), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace], format: .xml, options: 0)
        try plist.write(to: d.appending(path: "info.plist"))
        try Data(count: 4096).write(to: d.appending(path: "Build/blob"))
        return d
    }

    @Test func removesDerivedDataOfGoneWorkspacesAndOldUploadsOnly() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dd = root.appending(path: "DerivedData")
        let live = root.appending(path: "Live.xcodeproj")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        let gone = try derived(dd, "Gone-abc", workspace: root.appending(path: "Gone.xcodeproj").path)
        let kept = try derived(dd, "Live-def", workspace: live.path)
        let att = root.appending(path: "attachments")
        try FileManager.default.createDirectory(at: att, withIntermediateDirectories: true)
        let old = att.appending(path: "phone-old-1234.png"), fresh = att.appending(path: "phone-new-5678.png"), other = att.appending(path: "notes.txt")
        for f in [old, fresh, other] { try Data(count: 100).write(to: f) }
        let past = Date().addingTimeInterval(-20 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: other.path)

        let r = DiskRelief.run(derivedData: dd, attachments: att)
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(r.freedBytes > 0)
        #expect(r.removed.count == 2)
    }
}
