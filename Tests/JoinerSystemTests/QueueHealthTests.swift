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

        let r = DiskRelief.run(derivedData: dd, attachments: att, avdHome: root.appending(path: "avd"), runningAVDs: [],
                               deviceSupport: root.appending(path: "ds"))
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(r.freedBytes > 0)
        #expect(r.removed.count == 2)
    }

    func folder(_ u: URL, age days: Double, file: String = "blob") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: u, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: u.appending(path: file))
        let d = Date().addingTimeInterval(-days * 86_400)
        try fm.setAttributes([.modificationDate: d], ofItemAtPath: u.appending(path: file).path)
        try fm.setAttributes([.modificationDate: d], ofItemAtPath: u.path)
    }

    @Test func removesOldQuickbootSnapshotsOfStoppedEmulatorsOnly() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let avd = root.appending(path: "avd"), fm = FileManager.default
        let old = avd.appending(path: "Old.avd/snapshots/default_boot")
        let named = avd.appending(path: "Old.avd/snapshots/checkout")
        let running = avd.appending(path: "Busy.avd/snapshots/default_boot")
        let recent = avd.appending(path: "Recent.avd/snapshots/default_boot")
        try folder(old, age: 5); try folder(named, age: 5); try folder(running, age: 5); try folder(recent, age: 0.5)

        let r = DiskRelief.run(derivedData: root.appending(path: "dd"), attachments: nil, avdHome: avd,
                               runningAVDs: ["Busy"], deviceSupport: root.appending(path: "ds"))
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: named.path))
        #expect(fm.fileExists(atPath: running.path))
        #expect(fm.fileExists(atPath: recent.path))
        #expect(r.removed == ["Old quickboot snapshot (0.0 GB)"])

        // Not knowing what runs leaves every snapshot alone.
        try folder(old, age: 5)
        _ = DiskRelief.run(derivedData: root.appending(path: "dd"), attachments: nil, avdHome: avd,
                           runningAVDs: nil, deviceSupport: root.appending(path: "ds"))
        #expect(fm.fileExists(atPath: old.path))
    }

    @Test func removesOldDeviceSupportButKeepsTheNewestPerModel() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ds = root.appending(path: "ds"), fm = FileManager.default
        let newest = ds.appending(path: "iPhone14,4 27.0 (24A437)")
        let stale = ds.appending(path: "iPhone14,4 26.5 (23F77)")
        let onlyOne = ds.appending(path: "iPad13,18 26.0 (23A1)")
        try folder(newest, age: 60); try folder(stale, age: 90); try folder(onlyOne, age: 90)
        let target = root.appending(path: "elsewhere/iPhone16,1 26.0 (23A2)")
        try folder(target, age: 90)
        try fm.createSymbolicLink(at: ds.appending(path: "iPhone16,1 26.0 (23A2)"), withDestinationURL: target)
        try folder(ds.appending(path: "iPhone16,1 27.0 (24A1)"), age: 0)

        let r = DiskRelief.run(derivedData: root.appending(path: "dd"), attachments: nil, avdHome: root.appending(path: "avd"),
                               runningAVDs: [], deviceSupport: ds)
        #expect(fm.fileExists(atPath: newest.path))
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(fm.fileExists(atPath: onlyOne.path))
        #expect(fm.fileExists(atPath: target.path))
        #expect(r.removed.count == 1)
    }

    @Test func findsAVDNamesInTheProcessList() {
        let ps = """
        /Users/x/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64 -netdelay none -avd Relay_API36 -no-window
        /Users/x/Library/Android/sdk/emulator/emulator @Mow_Fold -no-snapshot-save
        /usr/bin/ssh user@host -avd NotThis
        """
        #expect(DiskRelief.avdNames(inProcessList: ps) == ["Relay_API36", "Mow_Fold"])
    }

    // MARK: What the log says

    @Test func theLogSaysWhatTheLineWaitsForAndHowASlotEnded() async throws {
        let c = AdmissionController(policy: .recommended, monitor: FakeMonitor(), inspector: CPUInspector(),
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        let lines = LineLog()
        await c.setEventLog { lines.add($0) }
        let a = try #require(await c.acquireHeavyJob(kind: .archive, command: "xcodebuild archive", sessionID: "a", timeout: .zero))
        let next = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "b", timeout: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(300))   // about ten looks at the line
        let waits = lines.all.filter { $0.contains("is first in line and waits") }
        #expect(waits.count == 1, "one line per reason, not one per look: \(waits)")
        #expect(waits.first?.contains("An exclusive job is running") == true && waits.first?.contains("memory") == true)
        await c.release(a)
        #expect(await next.value != nil)
        #expect(lines.all.contains { $0.contains("started") && $0.contains("(exclusive)") })
        #expect(lines.all.contains { $0.contains("ended") && $0.contains("(exclusive)") && $0.hasSuffix("released") })
    }
}

final class LineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
