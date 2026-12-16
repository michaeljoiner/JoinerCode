import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

private final class FakeApkSimProcess: RunningCommand, @unchecked Sendable {
    let pid: Int32 = 5151
    private let lock = NSLock()
    private var _terminated = false
    var terminated: Bool { lock.withLock { _terminated } }
    func interrupt() {}
    func terminate() { lock.withLock { _terminated = true } }
    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { true }
    func wait() async -> CommandResult { CommandResult() }
}

private func apkSimRouter(idle: Duration = .seconds(15 * 60),
                          handler: @escaping ToolsFakeRunner.Handler)
    -> (JoinerToolRouter, ToolsFakeRunner, ApkSimRuns) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner(handler)
    let runs = ApkSimRuns()   // its own: another suite's router would sweep the shared one
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil),
                                  http: ToolsFakeHTTP(), deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5),
                                  idleShutdownAfter: idle, apkSims: runs)
    return (router, runner, runs)
}

private func quitInstances(_ runner: ToolsFakeRunner) -> [String] {
    runner.calls
        .filter { $0.executable == "android" && $0.arguments.contains("ctl") && $0.arguments.last == "quit" }
        .compactMap { $0.arguments.dropLast().last }
}

private func waitUntil(timeout: Duration = .seconds(5), _ check: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await check() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await check()
}

@Suite(.serialized) struct ApkSimIdleTests {
    @Test func idleSweepQuitsForgottenApkSim() async {
        let inst = "idle-quit-\(UUID().uuidString.prefix(8))"
        let serial = ApkSim.serial(instance: inst)
        let proc = FakeApkSimProcess()
        let (router, runner, runs) = apkSimRouter(idle: .seconds(1)) { _ in CommandResult(out: "") }

        await runs.add(serial, process: proc, owner: "s1")
        await router.armIdleSweep()

        let gone = await waitUntil(timeout: .seconds(5)) { await runs.lastUsed(serial) == nil }
        #expect(gone)
        #expect(quitInstances(runner) == [inst])
        #expect(!proc.terminated)
    }

    @Test func idleSweepFallsBackToTerminateWhenQuitFails() async {
        let inst = "idle-term-\(UUID().uuidString.prefix(8))"
        let serial = ApkSim.serial(instance: inst)
        let proc = FakeApkSimProcess()
        let (router, runner, runs) = apkSimRouter(idle: .seconds(1)) { spec in
            if spec.arguments.last == "quit" { return CommandResult(exitCode: 1, out: "", err: "stuck") }
            return CommandResult(out: "")
        }

        await runs.add(serial, process: proc, owner: "s1")
        await router.armIdleSweep()

        let gone = await waitUntil(timeout: .seconds(5)) {
            let removed = await runs.lastUsed(serial) == nil
            return proc.terminated && removed
        }
        #expect(gone)
        #expect(quitInstances(runner) == [inst])
        #expect(proc.terminated)
    }

    @Test func toolCallsAgainstSerialKeepApkSimAlive() async throws {
        let inst = "keep-alive-\(UUID().uuidString.prefix(8))"
        let serial = ApkSim.serial(instance: inst)
        let proc = FakeApkSimProcess()
        let (router, runner, runs) = apkSimRouter(idle: .seconds(2)) { _ in CommandResult(out: "") }

        await runs.add(serial, process: proc, owner: "s1")
        await router.armIdleSweep()

        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(900))
            let r = await router.call(sessionID: "s1", name: "emu_key",
                                      argumentsJSON: #"{"serial":"\#(serial)","key":"back"}"#)
            #expect(r.ok)
        }
        #expect(quitInstances(runner).isEmpty)
        #expect(await runs.owner(serial) == "s1")
        #expect(!proc.terminated)

        await router.sessionEnded("s1")
        #expect(quitInstances(runner) == [inst])
        #expect(await runs.lastUsed(serial) == nil)
    }

    @Test func sessionEndedQuitsOwnedApkSimsAndLeavesOthersRunning() async {
        let tag = String(UUID().uuidString.prefix(8))
        let inst1 = "own-ok-\(tag)", inst2 = "own-fail-\(tag)", inst3 = "other-\(tag)"
        let s1 = ApkSim.serial(instance: inst1), s2 = ApkSim.serial(instance: inst2), s3 = ApkSim.serial(instance: inst3)
        let p1 = FakeApkSimProcess(), p2 = FakeApkSimProcess(), p3 = FakeApkSimProcess()
        let (router, runner, runs) = apkSimRouter { spec in
            if spec.arguments.contains(inst2) && spec.arguments.last == "quit" {
                return CommandResult(exitCode: 1, out: "", err: "unresponsive")
            }
            return CommandResult(out: "")
        }

        await runs.add(s1, process: p1, owner: "sess-a")
        await runs.add(s2, process: p2, owner: "sess-a")
        await runs.add(s3, process: p3, owner: "sess-b")

        await router.sessionEnded("sess-a")

        #expect(Set(quitInstances(runner)) == [inst1, inst2])
        #expect(!p1.terminated)
        #expect(p2.terminated)
        #expect(!p3.terminated)
        #expect(await runs.lastUsed(s1) == nil)
        #expect(await runs.lastUsed(s2) == nil)
        #expect(await runs.owner(s3) == "sess-b")

        await router.sessionEnded("sess-b")
        #expect(await runs.lastUsed(s3) == nil)
    }
}
