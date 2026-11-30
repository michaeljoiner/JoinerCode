import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// The build slot line: quick jobs go ahead of long ones (with aging), a wait the jobs ahead can't fit
/// in ends at once instead of holding the agent, and the queued reply carries an honest estimate.
@Suite struct SlotOrderTests {
    func make() -> AdmissionController {
        AdmissionController(policy: .default, monitor: FakeMonitor(), inspector: ScanInspector(),
                            recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
    }

    func begin(_ c: AdmissionController, _ s: SessionID, minutes: Int?, slice: Duration = .milliseconds(50),
               timeout: Duration = .seconds(60)) async -> AdmissionController.SlicedAcquire {
        await c.acquireHeavyJobSliced(kind: .other, command: "job \(s)", sessionID: s, announced: true,
                                      expectedMinutes: minutes, timeout: timeout, slice: slice)
    }

    func ahead(_ r: AdmissionController.SlicedAcquire) -> Int? {
        if case .stillQueued(_, let a) = r { return a }
        return nil
    }

    @Test func quickJobGoesAheadOfLongOnes() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: nil) else { Issue.record("holder not granted"); return }
        #expect(ahead(await begin(c, "long1", minutes: 40)) == 0)
        #expect(ahead(await begin(c, "long2", minutes: 30)) == 1)
        // Seen Nov 15: a 6 minute compile check waited 39 min behind longer jobs.
        #expect(ahead(await begin(c, "quick", minutes: 2)) == 0)
        // Quick jobs keep their own arrival order.
        #expect(ahead(await begin(c, "quick2", minutes: 1)) == 1)
    }

    @Test func longJobLetsOnlyAFewQuickOnesPass() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: nil) else { Issue.record("holder not granted"); return }
        #expect(ahead(await begin(c, "long", minutes: 60)) == 0)
        for i in 0..<AdmissionController.maxQuickPasses {
            #expect(ahead(await begin(c, "q\(i)", minutes: 1)) == i)
        }
        // The long job has been passed enough: the next quick one goes behind it.
        #expect(ahead(await begin(c, "late", minutes: 1)) == AdmissionController.maxQuickPasses + 1)
    }

    @Test func unestimatedJobsCountAsLong() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: nil) else { Issue.record("holder not granted"); return }
        #expect(ahead(await begin(c, "unknown", minutes: nil)) == 0)
        #expect(ahead(await begin(c, "quick", minutes: 3)) == 0)
    }

    @Test func hopelessWaitReturnsAtOnce() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: 60) else { Issue.record("holder not granted"); return }
        let start = ContinuousClock.now
        // A 30 s slice can't outlast an hour-long job: "queued" comes now, not after 30 s.
        let r = await begin(c, "s2", minutes: 10, slice: .seconds(30))
        #expect(ahead(r) == 0)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await c.queuedJobCount == 1)
    }

    @Test func unknownHolderStillWaitsTheSlice() async throws {
        let c = make()
        guard case .granted(let held) = await begin(c, "holder", minutes: nil) else { Issue.record("holder not granted"); return }
        let waiter = Task { await begin(c, "s2", minutes: 10, slice: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await c.release(held)
        guard case .granted = await waiter.value else { Issue.record("s2 should be granted in its call"); return }
    }

    @Test func blockingCallIsNotCutShort() async throws {
        let c = make()
        guard case .granted(let held) = await begin(c, "holder", minutes: 60) else { Issue.record("holder not granted"); return }
        // `joiner heavy`: the slice is the whole wait, so it keeps waiting (an early return would loop).
        let waiter = Task { await begin(c, "s2", minutes: 5, slice: .seconds(5), timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(150))
        await c.release(held)
        guard case .granted = await waiter.value else { Issue.record("blocking call should wait for the grant"); return }
    }

    @Test func estimateAddsWhatIsAhead() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: 10) else { Issue.record("holder not granted"); return }
        _ = await begin(c, "a", minutes: 20)
        _ = await begin(c, "b", minutes: nil)
        guard case .stillQueued(let id, _) = await begin(c, "me", minutes: 30) else { Issue.record("not queued"); return }
        guard let e = await c.waitEstimate(for: id) else { Issue.record("no estimate"); return }
        #expect(e.unknownJobs == 1)
        #expect(e.seconds > 29 * 60 && e.seconds <= 30 * 60)
        #expect(e.phrase == "at least 30 min (1 job gives no estimate)")
    }

    @Test func estimatePhrases() {
        #expect(AdmissionController.WaitEstimate(seconds: 0, unknownJobs: 0).phrase == "under a minute")
        #expect(AdmissionController.WaitEstimate(seconds: 125, unknownJobs: 0).phrase == "about 3 min")
        #expect(AdmissionController.WaitEstimate(seconds: 0, unknownJobs: 2).phrase == "unknown (2 jobs give no estimate)")
    }

    @Test func hookGateDeniesAtOnceWhenTheWaitCantFit() async throws {
        let c = make()
        guard case .granted = await begin(c, "holder", minutes: 45) else { Issue.record("holder not granted"); return }
        let start = ContinuousClock.now
        let t = await c.acquireHeavyJob(kind: .swiftBuild, command: "swift build", sessionID: "hooked", hook: true,
                                        timeout: .seconds(30))
        #expect(t == nil)
        #expect(ContinuousClock.now - start < .seconds(5))
        // The place is kept, with an estimate the deny text can carry.
        guard let place = await c.hookPlace(session: "hooked") else { Issue.record("place not kept"); return }
        #expect(place.position == 1)
        #expect(place.estimate.seconds > 44 * 60)
    }

    @Test func durationKeySeparatesKindsOfRuns() {
        let filter = AdmissionController.durationKey(kind: .swiftBuild, command: "cd x && swift test --filter Foo")
        let full = AdmissionController.durationKey(kind: .swiftBuild, command: "swift test")
        let target = AdmissionController.durationKey(kind: .swiftBuild, command: "FOO=1 swift build --target JoinerSystem")
        #expect(filter != full)
        #expect(full != target)
        #expect(filter == AdmissionController.durationKey(kind: .swiftBuild, command: "swift test --filter Bar"))
        #expect(target.contains("swift"))
    }
}
