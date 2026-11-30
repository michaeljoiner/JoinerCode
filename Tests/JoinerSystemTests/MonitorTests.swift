import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerSystem

@Suite struct MonitorTests {
    @Test func snapshotIsSane() async {
        let m = ResourceMonitor()
        let s = await m.snapshot()
        #expect(s.memoryTotalBytes > 0)
        #expect(s.memoryUsedBytes > 0 && s.memoryUsedBytes <= s.memoryTotalBytes)
        #expect((0...1).contains(s.cpuUsage))
        #expect(s.loadAverage1m >= 0)
        #expect(s.diskFreeBytes > 0)
    }

    @Test func samplingIsCheap() async {
        let m = ResourceMonitor()
        _ = await m.snapshot()
        let n = 200
        let start = ContinuousClock.now
        for _ in 0..<n { _ = await m.snapshot() }
        let perSample = (ContinuousClock.now - start) / n
        print("sampling cost: \(perSample)")
        #expect(perSample < .milliseconds(1))
    }

    @Test func updatesStreamYieldsAndStops() async {
        let m = ResourceMonitor()
        var count = 0
        for await s in m.updates(interval: .milliseconds(20)) {
            #expect(s.memoryTotalBytes > 0)
            count += 1
            if count == 3 { break }
        }
        #expect(count == 3)
    }

    @Test func processInspector() async throws {
        let p = ProcessInspector()
        let mine = try #require(p.residentBytes(pid: getpid()))
        #expect(mine > 1_000_000)
        // Two readings a moment apart; parallel tests can free memory in between.
        #expect(p.residentBytes(ofTree: getpid()) >= mine * 9 / 10)
        #expect(p.residentBytes(pid: 99_999_999) == nil)
        #expect(p.allPIDs().contains(getpid()))
        // The whole table, oldest included: launchd (pid 1) comes last in the kernel's list, and
        // a buffer sized as bytes instead of a count cut the list to about a third.
        #expect(p.allPIDs().contains(1))
        _ = p.runningHeavyProcesses()
        let sims = await p.bootedSimulatorCount()
        #expect(sims >= 0)
    }

    @Test func treeIncludesChildren() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer { child.terminate() }
        let p = ProcessInspector()
        #expect(p.children(of: getpid()).contains(child.processIdentifier))
        // Our own footprint moves between samples, so allow 8 MB of drift: the tree must still
        // cover this process plus the child.
        let tree = p.residentBytes(ofTree: getpid())
        let me = p.residentBytes(pid: getpid()) ?? 0
        let kid = p.residentBytes(pid: child.processIdentifier) ?? 0
        #expect(kid > 0)
        #expect(tree + 8 * 1_048_576 >= me + kid)
    }

    @Test func briefingAndJSON() throws {
        let s = FakeMonitor.calm(usedGiB: 20)
        let text = AgentBriefing.text(for: s, policy: .default)
        #expect(text.contains("Memory: 20.0 of 24 GB"))
        let json = AgentBriefing.json(for: s)
        #expect(json.contains("memoryTotalBytes"))
    }

    @Test func briefingTellsScriptsHowToOpenADuo() {
        var s = FakeMonitor.calm(usedGiB: 10)
        s.simslimInstalled = true
        #expect(AgentBriefing.text(for: s, policy: .default).contains("`joiner sim fold <udid> open` to open an iPhone Duo"))
    }

    @Test func processNameMapping() {
        #expect(ProcessInspector.kind(forProcessName: "xcodebuild") == .xcodebuild)
        #expect(ProcessInspector.kind(forProcessName: "swift-frontend") == .swiftBuild)
        #expect(ProcessInspector.kind(forProcessName: "qemu-system-aarch64") == .other)
        #expect(ProcessInspector.kind(forProcessName: "bash") == nil)
    }
}

@Suite struct DeviceCacheTests {
    @Test func reusesTheAnswerWhileTheSameDeviceProcessesRun() {
        let cache = Mutex<ProcessInspector.DeviceCache?>(nil)
        let t0 = Date(timeIntervalSince1970: 1000)
        let lease = DeviceLease(id: "A", platform: .ios, name: "iPhone")
        cache.withLock { $0 = .init(pids: [10], at: t0, leases: [lease]) }
        #expect(ProcessInspector.cached(cache, [10], now: t0 + 30) == [lease])
        #expect(ProcessInspector.cached(cache, [10], now: t0 + 61) == nil)        // refreshed now and then
        #expect(ProcessInspector.cached(cache, [10, 11], now: t0 + 1) == nil)     // a new device process
        // Process up but not listed yet (still booting): asked again sooner.
        cache.withLock { $0 = .init(pids: [12], at: t0, leases: []) }
        #expect(ProcessInspector.cached(cache, [12], now: t0 + 10) == [])
        #expect(ProcessInspector.cached(cache, [12], now: t0 + 16) == nil)
    }
}

@Suite struct DiskEstimateTests {
    @Test func followsPlainFreeSpaceBetweenFullReadings() {
        #expect(ResourceMonitor.adjusted(50, then: 30, now: 35) == 55)
        #expect(ResourceMonitor.adjusted(50, then: 30, now: 20) == 40)
        #expect(ResourceMonitor.adjusted(5, then: 30, now: 10) == 0)
    }
}

@Suite struct CPUWindowTests {
    /// Back-to-back snapshots must not measure CPU over a few microseconds (that read as 0% or 100%).
    @Test func backToBackSamplesShareTheLastReading() async throws {
        let m = ResourceMonitor()
        try await Task.sleep(for: ResourceMonitor.minCPUWindow + .milliseconds(50))
        let first = await m.snapshot().cpuUsage
        let second = await m.snapshot().cpuUsage
        #expect(first == second)
        #expect((0...1).contains(first))
    }
}
