import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// heavy_job_begin waits in one call until the slot is granted, keeps its place across a call that returns
/// early, and a forgotten end is freed at the end of the turn.
@Suite struct SlotWaitTests {
    func make(policy: AdmissionPolicy = .default, grace: TimeInterval = 60) -> (AdmissionController, ScanInspector) {
        let i = ScanInspector()
        let c = AdmissionController(policy: policy, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0, cancelledWaitGrace: grace)
        return (c, i)
    }

    func begin(_ c: AdmissionController, _ s: SessionID, slice: Duration = .seconds(30), resume: UUID? = nil) async -> AdmissionController.SlicedAcquire {
        await c.acquireHeavyJobSliced(kind: .other, command: "job \(s)", sessionID: s, announced: true,
                                      timeout: .seconds(60), slice: slice, resume: resume)
    }

    @Test func oneCallWaitsUntilGranted() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        let waiter = Task { await begin(c, "s2") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await c.queuedJobCount == 1)
        await c.release(held)
        guard case .granted(let t) = await waiter.value else { Issue.record("s2 not granted in its one call"); return }
        #expect(t.sessionID == "s2")
    }

    @Test func placeIsKeptAcrossAnEarlyReturn() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued(let id, let ahead) = await begin(c, "s2", slice: .milliseconds(100)) else {
            Issue.record("s2 should return early"); return
        }
        #expect(ahead == 0)
        // A third agent queues while s2 is between calls; s2 stays ahead of it.
        let third = Task { await begin(c, "s3", slice: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        let again = Task { await begin(c, "s2", resume: id) }
        try await Task.sleep(for: .milliseconds(50))
        await c.release(held)
        guard case .granted(let t) = await again.value else { Issue.record("s2 lost its place"); return }
        #expect(t.sessionID == "s2")
        await c.release(t)
        if case .granted(let t3) = await third.value { await c.release(t3) } else { Issue.record("s3 not served after s2") }
    }

    @Test func callWithoutTheWaitIdTakesTheSessionsPlace() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2", slice: .milliseconds(100)) else { Issue.record("s2 should return early"); return }
        let third = Task { await begin(c, "s3", slice: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        // The agent lost the waitId (or passed a garbled one): its place is still found.
        let again = Task { await begin(c, "s2", resume: UUID()) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await c.queuedJobCount == 2)
        await c.release(held)
        guard case .granted(let t) = await again.value else { Issue.record("s2 lost its place"); return }
        #expect(t.sessionID == "s2")
        await c.release(t)
        if case .granted(let t3) = await third.value { await c.release(t3) }
    }

    @Test func newerCallSupersedesTheOneStillAttached() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        // A call the harness moved to the background is still attached when the agent calls again.
        let old = Task { await begin(c, "s2") }
        try await Task.sleep(for: .milliseconds(50))
        let new = Task { await begin(c, "s2") }
        guard case .superseded = await old.value else { Issue.record("old call not superseded"); return }
        #expect(await c.queuedJobCount == 1)
        await c.release(held)
        guard case .granted = await new.value else { Issue.record("new call not granted"); return }
    }

    @Test func cancelledCallerLeavesTheLine() async throws {
        let (c, _) = make(grace: 0.2)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        let waiter = Task { await begin(c, "s2") }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        guard case .gone = await waiter.value else { Issue.record("cancelled call should end without the slot"); return }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await c.queuedJobCount == 0)
        // Nobody waits, so the freed slot is not handed to the cancelled caller.
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await c.runningTickets.isEmpty)
        #expect(await c.parkedJobCount == 0)
    }

    @Test func cancelledCallerThatComesStraightBackKeepsItsPlace() async throws {
        let (c, _) = make(grace: 5)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued(let id, _) = await begin(c, "s2", slice: .milliseconds(80)) else { Issue.record("early return"); return }
        // The client cut the next call at its own limit; the agent calls again at once.
        let cut = Task { await begin(c, "s2", resume: id) }
        try await Task.sleep(for: .milliseconds(50))
        cut.cancel()
        _ = await cut.value
        let third = Task { await begin(c, "s3", slice: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        let back = Task { await begin(c, "s2", resume: id) }
        try await Task.sleep(for: .milliseconds(50))
        await c.release(held)
        guard case .granted(let t) = await back.value else { Issue.record("s2 lost its place"); return }
        #expect(t.sessionID == "s2")
        await c.release(t)
        if case .granted(let t3) = await third.value { await c.release(t3) }
    }

    @Test func turnEndFreesAForgottenSlot() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        guard case .granted = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        // Just granted: the agent may not have seen it yet.
        #expect(await c.turnEnded(session: "s1").isEmpty)
        let later = Date().addingTimeInterval(AdmissionController.turnEndGrace + 5)
        #expect(await c.turnEnded(session: "s1", now: later).count == 1)
        #expect(await c.runningTickets.isEmpty)
    }

    /// heavy_job_begin covers work the classifier doesn't know: a background job of any name keeps the slot.
    @Test func turnEndKeepsASlotWhoseUnrecognisedJobRuns() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        guard case .granted(let t) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        i.jobs = [HeavyProcess(pid: 800, name: "render-tool", kind: .other)]
        let later = Date().addingTimeInterval(AdmissionController.turnEndGrace + 5)
        #expect(await c.turnEnded(session: "s1", now: later).isEmpty)
        #expect(await c.runningTickets.first { $0.id == t.id }?.pid == 800)
        // A second heavy job can't start beside it.
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild", sessionID: "s2", timeout: .zero) == nil)
        i.dead = [800]
        i.jobs = []
        #expect(await c.verdict(forHeavyWork: .other).level != .hold)
        #expect(await c.runningTickets.isEmpty)
    }

    /// When the session's process tree can't be read, the slot is kept (the overdue backstop frees it).
    @Test func turnEndKeepsTheSlotWhenTheTreeIsUnknown() async throws {
        let (c, _) = make()
        guard case .granted = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        let later = Date().addingTimeInterval(AdmissionController.turnEndGrace + 5)
        #expect(await c.turnEnded(session: "s1", now: later).isEmpty)
        #expect(await c.runningTickets.count == 1)
    }

    /// A hook wait that runs out keeps its place: the retry of the same command is served first.
    @Test func hookRetryKeepsItsPlace() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                        toolUseID: "a", timeout: .milliseconds(100)) == nil)
        #expect(await c.queuedJobCount == 1)   // the place is still in line
        let third = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild test", sessionID: "s3", hook: true,
                                                   toolUseID: "c", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        let retry = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                                   toolUseID: "b", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        await c.release(held)
        let got = try #require(await retry.value)
        #expect(got.sessionID == "s2" && got.toolUseID == "b")
        await c.release(got)
        if let t3 = await third.value { await c.release(t3) } else { Issue.record("s3 not served after s2") }
    }

    /// Granted while nobody waited (between the deny and the retry): the retry gets that slot.
    @Test func hookRetryClaimsASlotGrantedMeanwhile() async throws {
        let (c, _) = make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                        toolUseID: "a", timeout: .milliseconds(100)) == nil)
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await c.parkedJobCount == 1)
        let got = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2",
                                                       hook: true, toolUseID: "b", timeout: .zero))
        #expect(got.toolUseID == "b" && got.callOpen)
        #expect(await c.runningTickets.count == 1)
    }

    @Test func turnEndKeepsASlotWhoseBackgroundJobRuns() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        guard case .granted(let t) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        i.current = ProcessScan(managed: [100: [HeavyProcess(pid: 700, name: "gradle", kind: .gradle)]],
                                rootSessions: [100: "s1"], liveRoots: [100])
        let later = Date().addingTimeInterval(AdmissionController.turnEndGrace + 5)
        #expect(await c.turnEnded(session: "s1", now: later).isEmpty)
        #expect(await c.runningTickets.first { $0.id == t.id }?.pid == 700)
        // The build exits: the slot goes with it.
        i.dead = [700]
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        #expect(await c.verdict(forHeavyWork: .other).level != .hold)
        #expect(await c.runningTickets.isEmpty)
    }
}

/// Xcode's device sessions and runs take a device lease, so a simulator Xcode boots counts against the cap.
@Suite struct XcodeDeviceLeaseTests {
    func make() -> (AdmissionController, ScanInspector) {
        let i = ScanInspector()
        var p = AdmissionPolicy.default
        p.maxBootedDevices = 2
        let c = AdmissionController(policy: p, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        return (c, i)
    }

    let a = DeviceLease(id: "AAAA", platform: .ios, name: "iPhone A")
    let b = DeviceLease(id: "BBBB", platform: .ios, name: "iPhone B")

    @Test func deviceXcodeBootsMidSessionCountsAgainstTheCap() async throws {
        let (c, i) = make()
        i.devices = [a]
        _ = try #require(await c.acquireDevice(platform: .ios, id: "AAAA", name: "iPhone A", sessionID: "other", timeout: .zero))
        // Xcode's current destination: leased before anything boots, so the cap is already counted.
        _ = try #require(await c.acquireXcodeDevice(sessionID: "s1", device: "", timeout: .zero))
        #expect(await c.acquireDevice(platform: .ios, id: "CCCC", name: "iPhone C", sessionID: "s3", timeout: .zero) == nil)
        #expect(await c.currentSnapshot().devices.map(\.id) == ["AAAA"])   // the placeholder is not listed
        // Xcode boots B: the lease moves to it, still one device.
        i.devices = [a, b]
        #expect(await c.acquireDevice(platform: .ios, id: "CCCC", name: "iPhone C", sessionID: "s3", timeout: .zero) == nil)
        #expect(await c.xcodeDeviceLeases(session: "s1").map(\.id) == ["BBBB"])
        #expect(await c.currentSnapshot().devices.count == 2)
        // The session ends: B is still booted, so it still counts.
        await c.releaseXcodeDevices(session: "s1")
        #expect(await c.xcodeDeviceLeases(session: "s1").isEmpty)
        #expect(await c.acquireDevice(platform: .ios, id: "CCCC", name: "iPhone C", sessionID: "s3", timeout: .zero) == nil)
        // B shut down: room again.
        i.devices = [a]
        #expect(await c.acquireDevice(platform: .ios, id: "CCCC", name: "iPhone C", sessionID: "s3", timeout: .zero) != nil)
    }

    @Test func namedDeviceSessionWaitsForTheCap() async throws {
        let (c, i) = make()
        i.devices = [a, b]
        _ = try #require(await c.acquireDevice(platform: .ios, id: "AAAA", name: "iPhone A", sessionID: "x", timeout: .zero))
        _ = try #require(await c.acquireDevice(platform: .ios, id: "BBBB", name: "iPhone B", sessionID: "y", timeout: .zero))
        #expect(await c.acquireXcodeDevice(sessionID: "s1", device: "CCCC", timeout: .zero) == nil)
        // A device already booted that nobody else holds fits.
        i.devices = [a]
        await c.releaseDevice(id: "BBBB")
        #expect(await c.acquireXcodeDevice(sessionID: "s1", device: "AAAA", timeout: .zero) == nil)   // held by x
        _ = try #require(await c.acquireXcodeDevice(sessionID: "s1", device: "CCCC", timeout: .zero))
    }

    @Test func turnEndWithoutEndSessionReleasesTheLease() async throws {
        let (c, i) = make()
        i.devices = []
        _ = try #require(await c.acquireXcodeDevice(sessionID: "s1", device: "", timeout: .zero))
        i.devices = [b]
        #expect(await c.currentSnapshot().devices.map(\.id) == ["BBBB"])
        // Stop with no DeviceInteractionEndSession: the lease goes, the booted device still counts.
        await c.releaseXcodeDevices(session: "s1", keepPending: true)
        #expect(await c.leases.isEmpty)
        #expect(await c.currentSnapshot().devices.map(\.id) == ["BBBB"])
    }

    @Test func turnEndKeepsALeaseStillWaitingForXcodesBoot() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireXcodeDevice(sessionID: "s1", device: "", timeout: .zero))
        await c.releaseXcodeDevices(session: "s1", keepPending: true)
        #expect(await c.leases.count == 1)
        await c.releaseXcodeDevices(session: "s1")
        #expect(await c.leases.isEmpty)
    }

    @Test func sessionEndDropsXcodeLeases() async throws {
        let (c, i) = make()
        _ = try #require(await c.acquireXcodeDevice(sessionID: "s1", device: "", timeout: .zero))
        await c.sessionEnded("s1")
        #expect(await c.leases.isEmpty)
        #expect(await c.xcodeDeviceLeases(session: "s1").isEmpty)
        i.devices = [a]
        #expect(await c.currentSnapshot().devices.map(\.id) == ["AAAA"])
    }
}
