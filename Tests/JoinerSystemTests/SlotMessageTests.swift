import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// Collects the slot notices the admission controller sends while no call waits.
final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [AdmissionController.SlotNotice] = []
    func add(_ n: AdmissionController.SlotNotice) { lock.lock(); _all.append(n); lock.unlock() }
    var all: [AdmissionController.SlotNotice] { lock.lock(); defer { lock.unlock() }; return _all }
    var grants: [HeavyJobTicket] { all.compactMap { if case .granted(let t, _, _, _) = $0 { t } else { nil } } }
    var released: [HeavyJobTicket] { all.compactMap { if case .unusedGrantReleased(let t) = $0 { t } else { nil } } }
    var passedOn: [HeavyJobTicket] { all.compactMap { if case .grantPassedOn(let t, _, _) = $0 { t } else { nil } } }
}

/// A queued heavy_job_begin returns at once and its session is told when the slot is granted, so an
/// agent never polls for the slot.
@Suite struct SlotMessageTests {
    func make(hold: TimeInterval = 5, contended: TimeInterval? = nil) async -> (AdmissionController, ScanInspector, NoticeLog) {
        let i = ScanInspector()
        let c = AdmissionController(policy: .default, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0, grantHold: hold,
                                    contendedGrantHold: contended ?? hold)
        let log = NoticeLog()
        await c.setSlotNoticeHandler { log.add($0) }
        return (c, i, log)
    }

    func begin(_ c: AdmissionController, _ s: SessionID, slice: Duration = .milliseconds(100), resume: UUID? = nil,
               timeout: Duration = .seconds(60)) async -> AdmissionController.SlicedAcquire {
        await c.acquireHeavyJobSliced(kind: .other, command: "job \(s)", sessionID: s, announced: true,
                                      timeout: timeout, slice: slice, resume: resume)
    }

    @Test func quickGrantSendsNoMessage() async throws {
        let (c, _, log) = await make()
        guard case .granted(let t) = await begin(c, "s1") else { Issue.record("not granted"); return }
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.all.isEmpty)
        await c.release(t)
        #expect(await c.runningTickets.isEmpty)
    }

    @Test func queuedThenGrantedSendsExactlyOneMessage() async throws {
        let (c, _, log) = await make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        #expect(log.all.isEmpty)
        await c.release(held)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.grants.count == 1)
        let granted = try #require(log.grants.first)
        #expect(granted.sessionID == "s2" && granted.announced && granted.command == "job s2")
        // The agent runs its job right away: its gated command runs inside the slot, no second message.
        let job = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild", sessionID: "s2", hook: true,
                                                       toolUseID: "t", timeout: .zero))
        #expect(job.nestedIn == granted.id)
        // A repeat begin gets the same slot, not a new place or a new message.
        guard case .granted(let again) = await begin(c, "s2") else { Issue.record("repeat begin not granted"); return }
        #expect(again.id == granted.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.all.count == 1)
    }

    @Test func repeatBeginWhileQueuedKeepsThePlace() async throws {
        let (c, _, log) = await make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued(let id, let ahead) = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        #expect(ahead == 0)
        guard case .stillQueued = await begin(c, "s3") else { Issue.record("s3 should be queued"); return }
        // s2 calls again without its waitId: same place, still first.
        guard case .stillQueued(let id2, let ahead2) = await begin(c, "s2") else { Issue.record("s2 again should be queued"); return }
        #expect(id2 == id && ahead2 == 0)
        #expect(await c.queuedJobCount == 2)
        await c.release(held)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.grants.map(\.sessionID) == ["s2"])
    }

    @Test func unusedGrantIsFreedAfterTheHoldWhenNobodyWaits() async throws {
        let (c, _, log) = await make(hold: 0.4, contended: 0.1)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.grants.map(\.sessionID) == ["s2"])
        // Nobody else waits: the short hold doesn't apply, the grant is kept the full hold.
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.passedOn.isEmpty && log.released.isEmpty)
        #expect(await c.runningTickets.map(\.sessionID) == ["s2"])
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.released.map(\.sessionID) == ["s2"])
        #expect(await c.runningTickets.isEmpty)
    }

    /// Nov 15, 14:22 to 14:32: an unused grant held the only slot for ten minutes while others waited.
    @Test func unusedGrantGoesOnSoonWhileOthersWaitAndThePlaceIsKept() async throws {
        let (c, _, log) = await make(hold: 5, contended: 0.3)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        guard case .stillQueued = await begin(c, "s3") else { Issue.record("s3 should be queued"); return }
        guard case .stillQueued = await begin(c, "s4") else { Issue.record("s4 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.grants.map(\.sessionID) == ["s2"])
        guard case .granted(_, _, _, let kept) = log.all.first else { Issue.record("no grant notice"); return }
        #expect(kept == 0.3)   // others wait: the message gives the short hold
        // s2 never takes it up: well before the long hold, s3 gets the slot and s2 is told its place is kept.
        try await Task.sleep(for: .milliseconds(400))
        #expect(log.passedOn.map(\.sessionID) == ["s2"])
        #expect(log.released.isEmpty)
        #expect(await c.runningTickets.map(\.sessionID) == ["s3"])
        guard case .granted(let t3) = await begin(c, "s3") else { Issue.record("s3 should take its grant"); return }
        // s2 comes back: it goes ahead of s4, not behind it.
        guard case .stillQueued(_, let ahead) = await begin(c, "s2") else { Issue.record("s2 should wait at the front"); return }
        #expect(ahead == 0)
        await c.release(t3)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.grants.map(\.sessionID) == ["s2", "s3", "s2"])
    }

    @Test func aWaiterJoiningLaterCutsTheHoldShort() async throws {
        let (c, _, log) = await make(hold: 5, contended: 0.15)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.grants.map(\.sessionID) == ["s2"] && log.passedOn.isEmpty)
        // s3 joins after the short hold has passed: s2's unused grant goes to s3 at once, inside s3's call.
        guard case .granted(let t3) = await begin(c, "s3", slice: .milliseconds(500)) else { Issue.record("s3 should get the slot"); return }
        #expect(t3.sessionID == "s3")
        #expect(log.passedOn.map(\.sessionID) == ["s2"])
        #expect(await c.runningTickets.map(\.sessionID) == ["s3"])
    }

    @Test func aBumpedHookPlaceComesBackFirst() async throws {
        let (c, _, log) = await make(hold: 5, contended: 0.2)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                        toolUseID: "a", timeout: .milliseconds(50)) == nil)
        guard case .stillQueued = await begin(c, "s3") else { Issue.record("s3 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(350))
        #expect(log.passedOn.map(\.sessionID) == ["s2"])
        guard case .granted(let s3) = await begin(c, "s3") else { Issue.record("s3 should take its grant"); return }
        guard case .stillQueued = await begin(c, "s4") else { Issue.record("s4 should be queued"); return }
        // The rerun waits at the front and gets the slot when s3 ends, before s4.
        async let rerun = c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                            toolUseID: "b", timeout: .seconds(3))
        try await Task.sleep(for: .milliseconds(100))
        await c.release(s3)
        let got = await rerun
        #expect(got?.sessionID == "s2" && got?.hook == true)
    }

    @Test func usedGrantOutlastsTheHold() async throws {
        let (c, _, log) = await make(hold: 0.3)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        _ = try #require(await c.acquireHeavyJob(kind: .gradle, command: "gradle", sessionID: "s2", hook: true,
                                                 toolUseID: "t", timeout: .zero))
        try await Task.sleep(for: .milliseconds(500))
        #expect(log.released.isEmpty)
        #expect(await c.runningTickets.contains { $0.sessionID == "s2" && $0.announced })
    }

    @Test func endReleasesAGrantedSlot() async throws {
        let (c, _, log) = await make(hold: 0.3)
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        let granted = try #require(log.grants.first)
        await c.release(granted)   // heavy_job_end with the jobId from the message
        #expect(await c.runningTickets.isEmpty)
        #expect(await c.parkedJobCount == 0)
        try await Task.sleep(for: .milliseconds(400))
        #expect(log.released.isEmpty)   // nothing left to time out
    }

    @Test func turnEndKeepsAGrantNotYetTakenUp() async throws {
        let (c, i, log) = await make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s2"], liveRoots: [100])
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2") else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.grants.count == 1)
        let later = Date().addingTimeInterval(AdmissionController.turnEndGrace + 5)
        #expect(await c.turnEnded(session: "s2", now: later).isEmpty)
        #expect(await c.runningTickets.count == 1)
    }

    @Test func expiredPlaceIsReported() async throws {
        let (c, _, log) = await make()
        guard case .granted = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await begin(c, "s2", timeout: .milliseconds(300)) else { Issue.record("s2 should be queued"); return }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await c.queuedJobCount == 0)
        #expect(log.all.contains { if case .placeExpired(_, let s) = $0 { s == "s2" } else { false } })
    }

    /// wait_for_resources: its grant is kept for the session, and heavy_job_begin takes it over.
    @Test func reservationGrantIsTakenOverByBegin() async throws {
        let (c, _, log) = await make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        guard case .stillQueued = await c.acquireHeavyJobSliced(kind: .other, command: "wait_for_resources", sessionID: "s2",
                                                              reserveOnly: true, timeout: .seconds(60), slice: .milliseconds(100))
        else { Issue.record("s2 should be queued"); return }
        await c.release(held)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.all.contains { if case .granted(_, _, let r, _) = $0 { r } else { false } })
        guard case .granted(let t) = await begin(c, "s2") else { Issue.record("begin did not take the kept slot"); return }
        #expect(t.announced && t.command == "job s2")
        #expect(await c.runningTickets.count == 1)
        #expect(await c.parkedJobCount == 0)
    }

    /// A gated shell command whose wait ran out is told when the slot is free; its rerun takes it.
    @Test func hookPlaceIsGrantedByMessage() async throws {
        let (c, _, log) = await make()
        guard case .granted(let held) = await begin(c, "s1") else { Issue.record("s1 not granted"); return }
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild build", sessionID: "s2", hook: true,
                                        toolUseID: "a", timeout: .milliseconds(100)) == nil)
        await c.release(held)
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.grants.count == 1 && log.grants.first?.hook == true)
        // Rerun, written a little differently: still gets the kept slot.
        let got = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild -scheme A build", sessionID: "s2",
                                                       hook: true, toolUseID: "b", timeout: .zero))
        #expect(got.id == log.grants.first?.id)
        #expect(log.all.count == 1)
    }
}
