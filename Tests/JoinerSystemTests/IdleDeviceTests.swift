import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

@Suite struct IdleDeviceTests {
    func make() -> AdmissionController {
        AdmissionController(policy: AdmissionPolicy(maxBootedDevices: 2, maxConcurrentHeavyJobs: 4, holdAtMemoryUsedFraction: 0.97,
                                                    minFreeDiskBytes: 0, maxConcurrentAgents: nil),
                            monitor: FakeMonitor(FakeMonitor.calm()), inspector: FakeInspector(),
                            recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
    }

    @Test func expiresAfterIdleAndTouchResets() async throws {
        let c = make()
        let t0 = Date()
        _ = await c.acquireDevice(platform: .ios, id: "A", name: "Sim A", sessionID: "s1")
        await c.touchDevice(id: "A", at: t0)
        var r = await c.idleDevices(among: ["A"], idleFor: .seconds(600), now: t0.addingTimeInterval(100))
        #expect(r.expired.isEmpty)
        #expect(r.next == .seconds(500))
        r = await c.idleDevices(among: ["A"], idleFor: .seconds(600), now: t0.addingTimeInterval(601))
        #expect(r.expired.map(\.id) == ["A"])
        await c.touchDevices(heldBy: "s1", at: t0.addingTimeInterval(600))
        r = await c.idleDevices(among: ["A"], idleFor: .seconds(600), now: t0.addingTimeInterval(601))
        #expect(r.expired.isEmpty)
    }

    @Test func viewerAndCandidatesAreRespected() async throws {
        let c = make()
        _ = await c.acquireDevice(platform: .ios, id: "A", name: "A", sessionID: "s1")
        _ = await c.acquireDevice(platform: .ios, id: "B", name: "B", sessionID: "s1")
        let later = Date().addingTimeInterval(10_000)
        await c.setDeviceViewer(id: "A", attached: true)
        let r = await c.idleDevices(among: ["A"], idleFor: .seconds(60), now: later)
        #expect(r.expired.isEmpty && r.next == nil)
        // B is not in the candidate set (not booted by an agent), so it is never touched.
        #expect((await c.idleDevices(among: ["B"], idleFor: .seconds(60), now: later)).expired.map(\.id) == ["B"])
        await c.setDeviceViewer(id: "A", attached: false, at: later)
        #expect((await c.idleDevices(among: ["A"], idleFor: .seconds(60), now: later.addingTimeInterval(30))).expired.isEmpty)
    }
}
