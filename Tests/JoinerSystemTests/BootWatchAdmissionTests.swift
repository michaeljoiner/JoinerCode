import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// simslim's boot watch hooks in the admission controller: fresh looks at booted simulators, and the
/// moment heavy work ends.
@Suite struct BootWatchAdmissionTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _looks: [[String]] = []
        private var _idles = 0
        var looks: [[String]] { lock.lock(); defer { lock.unlock() }; return _looks }
        var idles: Int { lock.lock(); defer { lock.unlock() }; return _idles }
        func look(_ ids: [String]) { lock.lock(); _looks.append(ids); lock.unlock() }
        func idle() { lock.lock(); _idles += 1; lock.unlock() }
    }

    @Test func freshLooksReachTheWatchAndHeavyWorkEndingIsAnnounced() async throws {
        let m = FakeMonitor(), i = FakeInspector()
        i.devices = [DeviceLease(id: "SIM1", platform: .ios, name: "Mow-Duo"), DeviceLease(id: "emulator-5554", platform: .android, name: "Pixel")]
        let c = AdmissionController(policy: .default, monitor: m, inspector: i, recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        let seen = Seen()
        await c.setBootWatch(booted: { seen.look($0.map(\.id)) }, idle: { seen.idle() })

        await c.refreshBootedDevices()
        try await Task.sleep(for: .milliseconds(100))
        #expect(seen.looks.last == ["SIM1"])   // simulators only

        let t = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild test", sessionID: "mow", timeout: .seconds(1)))
        let busy = await c.heavyWorkState()
        #expect(busy.busy && busy.sessions == ["mow"])
        await c.release(t)
        try await Task.sleep(for: .milliseconds(100))
        #expect(seen.idles == 1)
        #expect(await c.heavyWorkState().busy == false)
    }
}
