import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

@Suite struct AdmissionTests {
    func make(_ snap: SystemSnapshot = FakeMonitor.calm(), policy: AdmissionPolicy = .default)
        -> (AdmissionController, FakeMonitor, FakeInspector) {
        let m = FakeMonitor(snap), i = FakeInspector()
        return (AdmissionController(policy: policy, monitor: m, inspector: i, recheckInterval: .milliseconds(30), deviceCacheSeconds: 0), m, i)
    }

    @Test func singleSlotAndFIFO() async throws {
        let (c, _, _) = make()
        let first = try #require(await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s1"))
        actor Order { var items: [String] = []; func add(_ s: String) { items.append(s) } }
        let order = Order()
        let b = Task { let t = await c.acquireHeavyJob(kind: .xcodebuild, command: "x", sessionID: "s2", timeout: .seconds(5)); await order.add("b"); return t }
        try await Task.sleep(for: .milliseconds(50))
        let d = Task { let t = await c.acquireHeavyJob(kind: .ffmpeg, command: "f", sessionID: "s3", timeout: .seconds(5)); await order.add("d"); return t }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await c.queuedJobCount == 2)
        await c.release(first)
        let tb = try #require(await b.value)
        #expect(await order.items == ["b"])
        #expect(await c.queuedJobCount == 1)
        await c.release(tb)
        let td = try #require(await d.value)
        #expect(await order.items == ["b", "d"])
        await c.release(td)
        #expect(await c.runningTickets.isEmpty)
    }

    @Test func queuedRequestCanBeCancelledByItsOwnSessionOnly() async throws {
        let (c, _, _) = make()
        let held = try #require(await c.acquireHeavyJob(kind: .other, command: "archive", sessionID: "s1", announced: true))
        let waiting = Task { await c.acquireHeavyJob(kind: .other, command: "compile check", sessionID: "s2", announced: true, timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        let queued = try #require(await c.currentSnapshot().heavyJobs.first { $0.phase == .queued })
        let short = String(queued.id.prefix(8))
        // Another session can't take it out of line, and too short an id matches nothing.
        #expect(await c.cancelQueued(id: short, session: "s1").isEmpty)
        #expect(await c.cancelQueued(id: "abc", session: "s2").isEmpty)
        #expect(await c.cancelQueued(id: short + "…", session: "s2") == ["compile check"])
        #expect(await waiting.value == nil)
        #expect(await c.queuedJobCount == 0)
        await c.release(held)
    }

    @Test func announcedJobCoversItsOwnCommandsOnly() async throws {
        let (c, _, _) = make()
        // heavy_job_begin, then the agent's own encode: runs at once instead of waiting on itself.
        let outer = try #require(await c.acquireHeavyJob(kind: .other, command: "4K render", sessionID: "s1", announced: true))
        let inner = await c.acquireHeavyJob(kind: .ffmpeg, command: "ffmpeg", sessionID: "s1", timeout: .milliseconds(100))
        #expect(inner != nil)
        // Another agent still waits for the slot.
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s2", timeout: .milliseconds(100)) == nil)
        await c.release(try #require(inner))
        await c.release(outer)
        // A plain (gate-taken) ticket doesn't cover the next command from the same session.
        let plain = try #require(await c.acquireHeavyJob(kind: .ffmpeg, command: "a", sessionID: "s1"))
        #expect(await c.acquireHeavyJob(kind: .ffmpeg, command: "b", sessionID: "s1", timeout: .milliseconds(100)) == nil)
        await c.release(plain)
    }

    @Test func timeoutReturnsNil() async {
        let (c, _, _) = make()
        _ = await c.acquireHeavyJob(kind: .gradle, command: "g")
        let t0 = ContinuousClock.now
        let t = await c.acquireHeavyJob(kind: .xcodebuild, command: "x", timeout: .milliseconds(150))
        #expect(t == nil)
        #expect(ContinuousClock.now - t0 >= .milliseconds(140))
        #expect(await c.queuedJobCount == 0)
    }

    @Test func zeroTimeoutDoesNotQueue() async {
        let (c, _, _) = make()
        _ = await c.acquireHeavyJob(kind: .gradle, command: "g")
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "g2", timeout: .zero) == nil)
        #expect(await c.queuedJobCount == 0)
    }

    @Test func holdsWhileRAMHighThenAdmits() async throws {
        // Over the line, the first job starts anyway (nothing else runs); a second one waits.
        let (c, m, _) = make(FakeMonitor.calm(usedGiB: 22), policy: .recommended)
        #expect(await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero) != nil)
        let task = Task { await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target X", sessionID: "x", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await c.queuedJobCount == 1)
        m.snap = FakeMonitor.calm(usedGiB: 10)
        #expect(await task.value != nil)
    }

    @Test func holdsOnLowDisk() async {
        let (c, _, _) = make(FakeMonitor.calm(diskGB: 9))
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "g", timeout: .milliseconds(100)) == nil)
        let v = await c.verdict(forHeavyWork: .gradle)
        #expect(v.level == .hold)
        #expect(v.reasons.contains("Disk 9 GB free, under the 20 GB floor"))
    }

    @Test func stickyWarningWithPlentyOfFreeMemoryDoesNotHold() async {
        var snap = FakeMonitor.calm(usedGiB: 12, swapMB: 3000)   // 50% used
        snap.memoryPressure = .warning
        let (c, _, _) = make(snap)
        let v = await c.verdict(forHeavyWork: .xcodebuild)
        #expect(v.level == .caution)
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "x", timeout: .milliseconds(200)) != nil)
    }

    @Test func warningWithLowFreeMemoryHolds() async {
        var snap = FakeMonitor.calm(usedGiB: 18)                  // 75% used, 25% free
        snap.memoryPressure = .warning
        let (c, _, _) = make(snap)
        // Alone it would start; beside a running job it holds.
        #expect(await c.verdict(forHeavyWork: .xcodebuild).level == .caution)
        _ = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero)
        #expect(await c.verdict(forHeavyWork: .xcodebuild).level == .hold)
    }

    @Test func criticalPressureAlwaysHolds() async {
        var snap = FakeMonitor.calm(usedGiB: 4)
        snap.memoryPressure = .critical
        let (c, _, _) = make(snap)
        #expect(await c.verdict(forHeavyWork: .xcodebuild).level == .hold)
    }

    @Test func warningWithGrowingSwapHolds() async {
        var snap = FakeMonitor.calm(usedGiB: 8, swapMB: 1000)
        snap.memoryPressure = .warning
        let (c, m, _) = make(snap)
        _ = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero)
        _ = await c.verdict(forHeavyWork: .xcodebuild)
        snap.swapUsedBytes += 100 * 1_048_576
        m.snap = snap
        #expect(await c.verdict(forHeavyWork: .xcodebuild).level == .hold)
    }

    @Test func swapGrowthHolds() async throws {
        let (c, m, _) = make(FakeMonitor.calm(swapMB: 100))
        _ = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero)
        _ = await c.verdict(forHeavyWork: nil)         // records baseline
        m.snap = FakeMonitor.calm(swapMB: 600)
        let v = await c.verdict(forHeavyWork: nil)
        #expect(v.level == .hold)
        #expect(v.reasons.contains { $0.hasPrefix("Swap grew") })
    }

    @Test func ramReasonText() async {
        let (c, _, _) = make(FakeMonitor.calm(usedGiB: 21.4))
        let alone = await c.verdict(forHeavyWork: .gradle)
        #expect(alone.level == .caution && alone.reasons.first == "RAM 21.4 of 24 GB used")
        _ = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build --target A", sessionID: "a", timeout: .zero)
        let v = await c.verdict(forHeavyWork: .gradle)
        #expect(v.level == .hold)
        #expect(v.reasons.contains("RAM 21.4 of 24 GB used"))
    }

    @Test func runningJobAppearsInVerdict() async throws {
        let (c, _, _) = make()
        _ = await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "android-app")
        let v = await c.verdictForNewAgentAndHeavy()
        #expect(v.level == .hold)
        #expect(v.reasons.contains("\"g\" (gradle) running 0 min for android-app"))
        #expect(await c.verdictForNewAgent().level == .go)
    }

    @Test func aWaitedForSlotIsKeptForTheWaiter() async throws {
        let (c, _, _) = make()
        await c.reserveSlot(for: "kernel", seconds: 60)
        // Someone else asking right away queues instead of taking the kept slot.
        #expect(await c.acquireHeavyJob(kind: .other, command: "steam UI run", sessionID: "steam", timeout: .zero) == nil)
        let mine = await c.acquireHeavyJob(kind: .other, command: "#172 build", sessionID: "kernel", announced: true,
                                           expectedMinutes: 20, timeout: .zero)
        #expect(mine?.expectedMinutes == 20)
    }

    @Test func aForgottenAnnouncedSlotIsOverdue() {
        var t = HeavyJobTicket(id: UUID(), kind: .other, command: "x", sessionID: "s", pid: nil, since: Date().addingTimeInterval(-3600))
        t.announced = true
        t.expectedMinutes = 20
        #expect(AdmissionController.overdue(t))
        t.expectedMinutes = 45
        #expect(!AdmissionController.overdue(t))
        t.expectedMinutes = nil
        #expect(!AdmissionController.overdue(t))
    }

    @Test func deadPidReleasesSlot() async throws {
        let (c, _, i) = make()
        _ = await c.acquireHeavyJob(kind: .gradle, command: "g", pid: 4242)
        i.dead = [4242]
        let t = await c.acquireHeavyJob(kind: .xcodebuild, command: "x", timeout: .seconds(1))
        #expect(t != nil)
    }

    @Test func goodSystemIsGo() async {
        let (c, _, _) = make()
        #expect(await c.verdict(forHeavyWork: nil).level == .go)
        #expect(await c.verdictForNewAgent().level == .go)
    }

    @Test func agentCapHolds() async {
        var p = AdmissionPolicy.default; p.maxConcurrentAgents = 3
        let (c, _, _) = make(policy: p)
        await c.setActiveAgentCount(3)
        #expect(await c.verdictForNewAgent().level == .hold)
    }

    // MARK: Devices

    @Test func deviceCapCountsExternalDevices() async throws {
        let (c, _, i) = make()
        i.devices = [DeviceLease(id: "EXT1", platform: .ios, name: "iPhone external")]
        let a = await c.acquireDevice(platform: .ios, id: "A", name: "A", sessionID: "s1", timeout: .seconds(1))
        #expect(a != nil)
        // external + A = 2 = cap
        #expect(await c.acquireDevice(platform: .android, id: "B", name: "B", sessionID: "s2", timeout: .milliseconds(100)) == nil)
        // The externally booted device itself can still be leased: it does not add a slot.
        #expect(await c.acquireDevice(platform: .ios, id: "EXT1", name: "x", sessionID: "s3", timeout: .milliseconds(100)) != nil)
        #expect(await c.leases.count == 2)
    }

    @Test func deviceWaiterGetsSlotOnRelease() async throws {
        let (c, _, _) = make()
        _ = await c.acquireDevice(platform: .ios, id: "A", name: "A", sessionID: "s1")
        _ = await c.acquireDevice(platform: .ios, id: "B", name: "B", sessionID: "s2")
        let w = Task { await c.acquireDevice(platform: .android, id: "C", name: "C", sessionID: "s3", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(80))
        await c.releaseDevice(id: "A")
        let lease = try #require(await w.value)
        #expect(lease.id == "C")
        #expect(await c.leases.map(\.id).sorted() == ["B", "C"])
    }

    @Test func externalDeviceShutdownFreesSlot() async throws {
        let (c, _, i) = make()
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .android, name: "e2")]
        let w = Task { await c.acquireDevice(platform: .ios, id: "N", name: "N", sessionID: "s", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1")]
        #expect(await w.value != nil)
    }

    @Test func snapshotFillsDevicesAndJobs() async throws {
        let (c, _, i) = make()
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1")]
        _ = await c.acquireDevice(platform: .android, id: "A", name: "A", sessionID: "s1")
        _ = await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s1")
        let q = Task { await c.acquireHeavyJob(kind: .ffmpeg, command: "f", sessionID: "s2", timeout: .milliseconds(300)) }
        try await Task.sleep(for: .milliseconds(100))
        let s = await c.currentSnapshot()
        #expect(s.devices.count == 2)
        #expect(s.heavyJobs.map(\.phase).sorted { $0.rawValue < $1.rawValue } == [.queued, .running])
        #expect(s.verdict.level == .hold)
        let text = AgentBriefing.text(for: s, policy: .default)
        #expect(text.contains("Devices: 2/2"))
        #expect(text.contains("wait_for_resources"))
        _ = await q.value
    }
}

extension AdmissionController {
    func verdictForNewAgentAndHeavy() async -> AdmissionVerdict { await verdict(forHeavyWork: nil) }
}
