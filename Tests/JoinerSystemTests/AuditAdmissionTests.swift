import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

/// An inspector whose shared scan the test sets (agent trees, sessions, outside jobs).
final class ScanInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _scan = ProcessScan()
    private var _dead: Set<Int32> = []
    private var _devices: [DeviceLease] = []
    var current: ProcessScan {
        get { lock.lock(); defer { lock.unlock() }; return _scan }
        set { lock.lock(); defer { lock.unlock() }; _scan = newValue }
    }
    var dead: Set<Int32> {
        get { lock.lock(); defer { lock.unlock() }; return _dead }
        set { lock.lock(); defer { lock.unlock() }; _dead = newValue }
    }
    var devices: [DeviceLease] {
        get { lock.lock(); defer { lock.unlock() }; return _devices }
        set { lock.lock(); defer { lock.unlock() }; _devices = newValue }
    }
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { devices }
    func isAlive(pid: Int32) -> Bool { !dead.contains(pid) }
    func scan(managedRoots roots: Set<Int32>) async -> ProcessScan { current }
    private var _jobs: [HeavyProcess] = []
    /// Any process of a session's own (heavy or not) started after the grant, as `sessionJobs` reports it.
    var jobs: [HeavyProcess] {
        get { lock.lock(); defer { lock.unlock() }; return _jobs }
        set { lock.lock(); defer { lock.unlock() }; _jobs = newValue }
    }
    func sessionJobs(roots: Set<Int32>, startedAfter date: Date) -> [HeavyProcess]? { roots.isEmpty ? nil : jobs }
}

@Suite struct AuditAdmissionTests {
    func make() -> (AdmissionController, ScanInspector) {
        let i = ScanInspector()
        let c = AdmissionController(policy: .default, monitor: FakeMonitor(), inspector: i,
                                    recheckInterval: .milliseconds(30), deviceCacheSeconds: 0)
        return (c, i)
    }

    // MARK: Devices

    @Test func twoBootsTogetherNeverPassTheCap() async throws {
        let (c, i) = make()
        // One device is already booted outside JoinerCode: one place left under the cap of two.
        i.devices = [DeviceLease(id: "OUTSIDE", platform: .ios, name: "iPhone 15")]
        async let a = c.acquireDevice(platform: .ios, id: "A", name: "A", sessionID: "s1", timeout: .zero)
        async let b = c.acquireDevice(platform: .ios, id: "B", name: "B", sessionID: "s2", timeout: .zero)
        let granted = [await a, await b].compactMap { $0 }
        #expect(granted.count == 1)
        #expect(await c.leases.count == 1)
    }

    @Test func manyConcurrentBootsStayUnderTheCap() async throws {
        let (c, _) = make()
        let results = await withTaskGroup(of: DeviceLease?.self) { group in
            for n in 0..<8 {
                group.addTask { await c.acquireDevice(platform: .ios, id: "D\(n)", name: "D\(n)", sessionID: "s\(n)", timeout: .zero) }
            }
            var out: [DeviceLease?] = []
            for await r in group { out.append(r) }
            return out
        }
        #expect(results.compactMap { $0 }.count == 2)
        #expect(await c.leases.count == 2)
    }

    @Test func aRunningEmulatorCountsOnce() async throws {
        let (c, i) = make()
        _ = try #require(await c.acquireDevice(platform: .android, id: "avd:Pixel", name: "Pixel", sessionID: "s1", timeout: .zero))
        // adb reports it by serial, named after its AVD.
        i.devices = [DeviceLease(id: "emulator-5554", platform: .android, name: "Pixel")]
        let sim = await c.acquireDevice(platform: .ios, id: "SIM", name: "iPhone", sessionID: "s2", timeout: .zero)
        #expect(sim != nil)
        #expect(await c.currentSnapshot().devices.count == 2)
    }

    @Test func emulatorSerialAliasCountsOnce() async throws {
        let (c, i) = make()
        _ = try #require(await c.acquireDevice(platform: .android, id: "avd:Pixel", name: "Pixel", sessionID: "s1", timeout: .zero))
        await c.noteDeviceSerial("emulator-5556", for: "avd:Pixel")
        // Name unknown to adb (no qemu argv): the serial alias still ties it to the lease.
        i.devices = [DeviceLease(id: "emulator-5556", platform: .android, name: "emulator-5556")]
        #expect(await c.acquireDevice(platform: .ios, id: "SIM", name: "iPhone", sessionID: "s2", timeout: .zero) != nil)
    }

    @Test func waiterForAHeldDeviceDoesNotBlockOthers() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireDevice(platform: .ios, id: "D1", name: "D1", sessionID: "s1", timeout: .zero))
        let blocked = Task { await c.acquireDevice(platform: .ios, id: "D1", name: "D1", sessionID: "s2", timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        // D2 fits (two devices) even though the waiter ahead of it can't be served.
        #expect(await c.acquireDevice(platform: .ios, id: "D2", name: "D2", sessionID: "s3", timeout: .zero) != nil)
        await c.releaseDevice(id: "D1")
        let late = await blocked.value
        #expect(late?.holderSessionID == "s2")
    }

    @Test func releaseByAnotherSessionIsRefused() async throws {
        let (c, _) = make()
        _ = try #require(await c.acquireDevice(platform: .ios, id: "D1", name: "D1", sessionID: "s1", timeout: .zero))
        #expect(await c.releaseDevice(id: "D1", by: "s2") == false)
        #expect(await c.leases.count == 1)
        #expect(await c.releaseDevice(id: "D1", by: "s1"))
        #expect(await c.leases.isEmpty)
    }

    // MARK: Hook tickets

    @Test func anotherToolCallEndingLeavesTheBuildTicket() async throws {
        let (c, _) = make()
        let t = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild", sessionID: "s1",
                                                    hook: true, toolUseID: "bash-1", timeout: .zero))
        // A Read call beside the build finishes first.
        await c.hookCallEnded(session: "s1", toolUseID: "read-2")
        #expect(await c.runningTickets.map(\.id) == [t.id])
        await c.hookCallEnded(session: "s1", toolUseID: "bash-1")
        // No build process found: the slot is free again.
        #expect(await c.runningTickets.isEmpty)
    }

    @Test func backgroundBuildKeepsTheSlotUntilItExits() async throws {
        let (c, i) = make()
        await c.setManagedRoots([100])
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        let t = try #require(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild &", sessionID: "s1",
                                                    hook: true, toolUseID: "bash-1", timeout: .zero))
        // The call returns at once; the build keeps running in the agent's tree.
        i.current = ProcessScan(managed: [100: [HeavyProcess(pid: 200, name: "xcodebuild", kind: .xcodebuild)]],
                                rootSessions: [100: "s1"], liveRoots: [100])
        await c.hookCallEnded(session: "s1", toolUseID: "bash-1")
        let held = try #require(await c.runningTickets.first)
        #expect(held.id == t.id && held.pid == 200 && !held.callOpen)
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "gradle", sessionID: "s2", timeout: .zero) == nil)
        // The build exits: the slot goes to the next agent.
        i.dead = [200]
        i.current = ProcessScan(rootSessions: [100: "s1"], liveRoots: [100])
        #expect(await c.acquireHeavyJob(kind: .gradle, command: "gradle", sessionID: "s2", timeout: .seconds(2)) != nil)
    }

    @Test func ungatedAgentBuildOccupiesTheSlot() async throws {
        let (c, i) = make()
        await c.setManagedRoots([300])
        // A harness without hooks runs gradle: no ticket, but it is counted.
        i.current = ProcessScan(managed: [300: [HeavyProcess(pid: 301, name: "java", kind: .gradle)]],
                                rootSessions: [300: "codex"], liveRoots: [300])
        #expect(await c.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild", sessionID: "s1", timeout: .zero) == nil)
        #expect(await c.ungatedAgentJobs.map { $0.process.pid } == [301])
    }

    @Test func releaseAndReserveKeepsTheSlotFromTheQueue() async throws {
        let (c, _) = make()
        let held = try #require(await c.acquireHeavyJob(kind: .other, command: "wait", sessionID: "s1", timeout: .zero))
        let other = Task { await c.acquireHeavyJob(kind: .gradle, command: "g", sessionID: "s2", timeout: .milliseconds(300)) }
        try await Task.sleep(for: .milliseconds(50))
        await c.releaseAndReserve(held, for: "s1", seconds: 5)
        #expect(await other.value == nil)
        #expect(await c.acquireHeavyJob(kind: .other, command: "begin", sessionID: "s1", announced: true, timeout: .zero) != nil)
    }

    // MARK: Swap counter

    @Test func swapCounterGrowthWorksAcrossSparseLooks() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        // Two looks ten minutes apart, 1 GB swapped out in between: scaled to a two-minute rate.
        let g = AdmissionController.counterGrowth([(t0, 0), (t0.addingTimeInterval(600), 1_000_000_000)])
        #expect(g == 200_000_000)
        #expect(AdmissionController.counterGrowth([(t0, 5), (t0.addingTimeInterval(60), 5)]) == 0)
    }
}

@Suite struct AuditInspectorTests {
    @Test func idleServersAreNotBusy() {
        #expect(ProcessInspector.isBusy(cpu: 1_000_000, wall: 1_000_000_000) == false)     // 0.1% of a core
        #expect(ProcessInspector.isBusy(cpu: 500_000_000, wall: 1_000_000_000))
        #expect(ProcessInspector.isBusy(cpu: 10, wall: 0) == false)
    }

    @Test func argvMatchesWholeComponents() {
        #expect(ProcessInspector.ambiguousKind(name: "node", args: ["node", "/Users/me/whisper-app/server.js"]) == nil)
        #expect(ProcessInspector.ambiguousKind(name: "node", args: ["node", "/x/node_modules/whisper/cli.js"]) == .mlInference)
        #expect(ProcessInspector.ambiguousKind(name: "node", args: ["node", "/x/node_modules/@remotion/cli/remotion-cli.js", "render"]) == .ffmpeg)
        #expect(ProcessInspector.ambiguousKind(name: "node", args: ["node", "/x/node_modules/@remotion/cli/remotion-cli.js", "studio"]) == nil)
        #expect(ProcessInspector.ambiguousKind(name: "python3", args: ["python3", "-m", "mlx_lm.generate"]) == .mlInference)
        #expect(ProcessInspector.ambiguousKind(name: "python3", args: ["python3", "/srv/torchlight/app.py"]) == nil)
        #expect(ProcessInspector.ambiguousKind(name: "java", args: ["java", "-cp", "/g/gradle-launcher-8.5.jar",
                                                                    "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "8.5"]) == .gradle)
        #expect(ProcessInspector.ambiguousKind(name: "java", args: ["java", "-jar", "/apps/gradle-notes.jar"]) == nil)
    }

    @Test func emulatorIdentityFromQemuArgv() {
        let id = ProcessInspector.emulatorIdentity(["qemu-system-aarch64", "-avd", "Pixel_8", "-port", "5556"])
        #expect(id.avd == "Pixel_8" && id.port == 5556)
        #expect(ProcessInspector.emulatorIdentity(["emulator", "@Tablet"]).avd == "Tablet")
    }
}
