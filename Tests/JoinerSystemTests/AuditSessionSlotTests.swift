import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// One session's announced slot covers one running heavy job at a time, and one booted device is one lease.
@Suite struct AuditSessionSlotTests {
    func make(policy: AdmissionPolicy = .default) -> (AdmissionController, ScanInspector) {
        let i = ScanInspector()
        let c = AdmissionController(policy: policy, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        return (c, i)
    }

    @Test func announcedSlotRunsOneNestedJobAtATime() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "screenshots", sessionID: "s1", announced: true, timeout: .zero))
        // Two of the session's own jobs asked for together: one runs, the other waits for it.
        async let a = c.acquireHeavyJob(kind: .xcodebuild, command: "job a", sessionID: "s1", timeout: .milliseconds(300))
        async let b = c.acquireHeavyJob(kind: .xcodebuild, command: "job b", sessionID: "s1", timeout: .milliseconds(300))
        let got = [await a, await b].compactMap { $0 }
        #expect(got.count == 1)
    }

    @Test func secondNestedJobStartsWhenTheFirstEnds() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "screenshots", sessionID: "s1", announced: true, timeout: .zero))
        let first = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "job a", sessionID: "s1", timeout: .zero))
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "job b", sessionID: "s1", timeout: .zero) == nil)
        let second = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "job b", sessionID: "s1", timeout: .seconds(3)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await c.verdict(forHeavyWork: .xcodebuild, session: "s1").level == .hold)
        await c.release(first)
        #expect(await second.value != nil)
    }

    @Test func foregroundCommandAfterAnnounceRunsAtOnce() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "archive", sessionID: "s1", announced: true, timeout: .zero))
        // The hook for its own foreground build: nothing else of the session runs, so no wait.
        let t = try #require(await c.acquireHeavyJob(kind: .archive, command: "xcodebuild archive", sessionID: "s1",
                                                    hook: true, toolUseID: "b1", timeout: .zero))
        #expect(await c.verdict(forHeavyWork: .archive, session: "s1").level == .hold)
        // The call ends with no process left: the next one is let through at once.
        await c.hookCallEnded(session: "s1", toolUseID: "b1")
        #expect(await c.runningTickets.contains { $0.id == t.id } == false)
        #expect(await c.acquireHeavyJob(kind: .archive, command: "xcodebuild -exportArchive", sessionID: "s1",
                                        hook: true, toolUseID: "b2", timeout: .zero) != nil)
    }

    @Test func nestedJobWhoseProcessExitedDoesNotBlock() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "render", sessionID: "s1", announced: true, timeout: .zero))
        _ = try #require(await c.acquireHeavyJob(kind: .ffmpeg, command: "ffmpeg &", sessionID: "s1", hook: true, toolUseID: "f1", timeout: .zero))
        // A background encode keeps the session's slot busy after its call returns.
        i.current = ProcessScan(managed: [100: [HeavyProcess(pid: 500, name: "ffmpeg", kind: .ffmpeg)]],
                                rootSessions: [100: "s1"], liveRoots: [100])
        await c.hookCallEnded(session: "s1", toolUseID: "f1")
        let waiting = Task { await c.acquireHeavyJob(kind: .ffmpeg, command: "ffmpeg 2", sessionID: "s1", hook: true, toolUseID: "f2", timeout: .seconds(3)) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await c.queuedJobCount == 1)
        i.dead = [500]
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        #expect(await waiting.value != nil)
    }

    /// `./gradlew test` starts a Gradle daemon in the agent's tree; the daemon detaches (its parent becomes
    /// launchd) and idles for hours after the call returns. It must not hold the slot (seen Nov 19: 1h49m,
    /// nine jobs queued behind it).
    @Test func detachedBuildDaemonDoesNotKeepTheSlot() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        let t = try #require(await c.acquireHeavyJob(kind: .gradle, command: "./gradlew test", sessionID: "s1",
                                                    hook: true, toolUseID: "g1", timeout: .zero))
        let daemon = HeavyProcess(pid: 600, name: "java", kind: .gradle)
        i.current = ProcessScan(managed: [100: [daemon]], rootSessions: [100: "s1"], liveRoots: [100])
        await c.hookCallEnded(session: "s1", toolUseID: "g1")
        // Still in the tree right after the call: held, like a background job.
        #expect(await c.runningTickets.contains { $0.id == t.id })
        // Detached: alive, outside every agent tree.
        i.current = ProcessScan(external: [], rootSessions: [100: "s1"], liveRoots: [100])
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "./gradlew build", sessionID: "s2",
                                        hook: true, toolUseID: "g2", timeout: .seconds(2)) != nil)
        #expect(await c.runningTickets.contains { $0.id == t.id } == false)
    }

    @Test func secondAnnounceReturnsTheSameSlot() async throws {
        let (c, _) = make()
        let a = try #require(await c.acquireHeavyJob(kind: .other, command: "one", sessionID: "s1", announced: true, timeout: .zero))
        let b = try #require(await c.acquireHeavyJob(kind: .other, command: "two", sessionID: "s1", announced: true, timeout: .zero))
        #expect(a.id == b.id)
        let sliced = await c.acquireHeavyJobSliced(kind: .other, command: "three", sessionID: "s1", announced: true,
                                                   timeout: .seconds(1), slice: .milliseconds(100))
        guard case .granted(let t) = sliced else { Issue.record("expected the held slot"); return }
        #expect(t.id == a.id)
        #expect(await c.runningTickets.count == 1)
    }

    @Test func slicedNestedJobsAlsoWaitForEachOther() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireHeavyJob(kind: .other, command: "studio", sessionID: "s1", announced: true, timeout: .zero))
        async let a = c.acquireHeavyJobSliced(kind: .other, command: "capture a", sessionID: "s1", timeout: .seconds(1), slice: .milliseconds(200))
        async let b = c.acquireHeavyJobSliced(kind: .other, command: "capture b", sessionID: "s1", timeout: .seconds(1), slice: .milliseconds(200))
        let results = [await a, await b]
        let granted = results.filter { if case .granted = $0 { return true }; return false }
        #expect(granted.count == 1)
    }

    @Test func otherSessionsStillQueueBehindTheAnnouncedSlot() async throws {
        let (c, _) = make()
        let held = try #require(await c.acquireHeavyJob(kind: .other, command: "x", sessionID: "s1", announced: true, timeout: .zero))
        _ = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "inner", sessionID: "s1", timeout: .zero))
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s2", timeout: .zero) == nil)
        await c.release(held)
        // The nested job outlives the slot it ran in: it still counts.
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s2", timeout: .zero) == nil)
    }

    @Test func queuedHookOfASessionThatThenAnnouncesIsServed() async throws {
        let (c, _) = make()
        let other = try #require(await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s2", timeout: .zero))
        let begin = Task { await c.acquireHeavyJob(kind: .other, command: "begin", sessionID: "s1", announced: true, timeout: .seconds(3)) }
        try await Task.sleep(for: .milliseconds(40))
        let inner = Task { await c.acquireHeavyJob(kind: .xcodebuild, command: "build", sessionID: "s1", timeout: .seconds(3)) }
        try await Task.sleep(for: .milliseconds(40))
        await c.release(other)
        #expect(await begin.value != nil)
        // Queued before the slot was granted, it runs inside it instead of waiting for it to end.
        #expect(await inner.value != nil)
    }

    // MARK: Devices

    @Test func sameSessionTwoDevicesTogetherNeverPassTheCap() async throws {
        let (c, i) = make()
        i.devices = [DeviceLease(id: "OUT", platform: .ios, name: "Outside")]
        async let a = c.acquireDevice(platform: .ios, id: "A", name: "A", sessionID: "s1", timeout: .zero)
        async let b = c.acquireDevice(platform: .ios, id: "B", name: "B", sessionID: "s1", timeout: .zero)
        #expect([await a, await b].compactMap { $0 }.count == 1)
    }

    @Test func nameAndUdidOfOneSimulatorAreOneLease() async throws {
        let (c, i) = make()
        // A shell boot took the lease by name; the simulator is now booted under its udid.
        _ = try #require(await c.acquireDevice(platform: .ios, id: "iPhone 16", name: "iPhone 16", sessionID: "s1", viaHook: true, timeout: .zero))
        i.devices = [DeviceLease(id: "UDID-1", platform: .ios, name: "iPhone 16")]
        // Another session can't lease it again by udid.
        #expect(await c.acquireDevice(platform: .ios, id: "UDID-1", name: "iPhone 16", sessionID: "s2", timeout: .zero) == nil)
        // The holder asking by udid gets the lease it has.
        let same = try #require(await c.acquireDevice(platform: .ios, id: "UDID-1", name: "iPhone 16", sessionID: "s1", timeout: .zero))
        #expect(same.id == "iPhone 16")
        #expect(await c.leases.count == 1)
        // Released by udid, it is gone.
        await c.releaseDevice(id: "UDID-1")
        #expect(await c.leases.isEmpty)
    }

    @Test func udidLeaseThenNameRequestIsTheSameDevice() async throws {
        let (c, i) = make()
        _ = try #require(await c.acquireDevice(platform: .ios, id: "UDID-2", name: "iPad", sessionID: "s1", timeout: .zero))
        i.devices = [DeviceLease(id: "UDID-2", platform: .ios, name: "iPad")]
        #expect(await c.acquireDevice(platform: .ios, id: "iPad", name: "iPad", sessionID: "s2", viaHook: true, timeout: .zero) == nil)
        #expect(await c.leases.count == 1)
    }

    @Test func unleasedBootsCountAndShowOverTheLimit() async throws {
        let (c, i) = make()
        // Three simulators booted by scripts with no hook: nothing could stop them, but they count and show.
        i.devices = ["X", "Y", "Z"].map { DeviceLease(id: $0, platform: .ios, name: $0) }
        #expect(await c.acquireDevice(platform: .ios, id: "NEW", name: "NEW", sessionID: "s1", timeout: .zero) == nil)
        let reasons = await c.currentSnapshot().verdict.reasons.joined(separator: " ")
        #expect(reasons.contains("3/2"))
        #expect(reasons.contains("over the limit"))
    }
}
