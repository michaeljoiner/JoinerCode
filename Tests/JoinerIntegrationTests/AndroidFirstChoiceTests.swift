import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

private struct IdleProcess: RunningCommand {
    let pid: Int32 = 6161
    func interrupt() {}
    func terminate() {}
    func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { true }
    func wait() async -> CommandResult { CommandResult() }
}

private let simUDID = "5C1B0A2E-0000-4000-8000-000000000001"

private func makeRouter(apkSim: Bool = true, idle: Duration = .seconds(15 * 60), claimWait: Duration = .seconds(200), avdUp: String? = nil,
                        adbLines: String = "", bootedSim: Bool = false) -> (JoinerToolRouter, ToolsFakeRunner, ApkSimRuns, AdmissionController) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner { s in
        if s.arguments.contains("devices"), s.executable == "adb" {
            return CommandResult(out: "List of devices attached\n" + (avdUp == nil ? "" : "emulator-5554\tdevice\n") + adbLines)
        }
        if s.arguments.contains("name") { return CommandResult(out: (avdUp ?? "") + "\nOK\n") }
        if s.arguments.contains("simctl"), s.arguments.contains("list") {
            let d = bootedSim ? #"{"udid":"\#(simUDID)","name":"iPhone","state":"Booted","isAvailable":true}"# : ""
            return CommandResult(out: #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\#(d)]},"runtimes":[],"devicetypes":[],"pairs":{}}"#)
        }
        return CommandResult(out: "")
    }
    let runs = ApkSimRuns()
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                  deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5), idleShutdownAfter: idle,
                                  apkSims: runs, apkSimAvailable: { apkSim }, claimWait: claimWait)
    return (router, runner, runs, admission)
}

@Suite struct AndroidFirstChoiceTests {
    @Test func theFirstEmulatorWithoutAReasonPointsToApkSimOnce() async {
        let (r, runner, _, _) = makeRouter()
        let first = await r.call(sessionID: "s1", name: "emu_boot", argumentsJSON: #"{"avd":"Nope_API36"}"#)
        #expect(!first.ok && first.contentJSON.contains("emu_run_apk"))
        #expect(!runner.calls.contains { $0.executable.hasSuffix("/emulator") })
        #expect(await r.apkSimAdvice(avd: "Nope_API36", need: nil, session: "s1") == nil)   // asked once
        #expect(await r.apkSimAdvice(avd: "Nope_API36", need: nil, session: "s2") != nil)   // each agent
    }

    @Test func aReasonOrNoChoiceBootsStraightAway() async {
        let (r, _, _, _) = makeRouter()
        #expect(await r.apkSimAdvice(avd: "X", need: "play_services", session: "s1") == nil)
        #expect(await r.apkSimAdvice(avd: "X", need: nil, session: nil) == nil)   // the Mac app's own start
        #expect(await r.apkSimAdvice(avd: "X", need: nil, session: "s1") != nil)  // neither used up the advice
        let (none, _, _, _) = makeRouter(apkSim: false)
        #expect(await none.apkSimAdvice(avd: "X", need: nil, session: "s1") == nil)
        let (up, _, _, _) = makeRouter(avdUp: "X")
        #expect(await up.apkSimAdvice(avd: "X", need: nil, session: "s1") == nil)  // already running: free to use
    }

    @Test func anAgentsOwnApkSimAppIsPickedBesideAnotherAgentsSimulator() async throws {
        let (r, _, runs, _) = makeRouter(adbLines: "apksim:com.x\tdevice\n", bootedSim: true)
        let none = ToolArgs([:])
        await #expect(throws: ToolError.self) { _ = try await r.appDevPlatform(none, "s1") }   // nobody's: ask
        await runs.add("apksim:com.x", process: IdleProcess(), owner: "s1")
        #expect(try await r.appDevPlatform(none, "s1") == .android)   // mine
        #expect(try await r.appDevPlatform(none, "s2") == .ios)       // another agent's doesn't count
    }

    @Test func anotherAgentsApkSimAppIsOffLimitsWithoutForce() async {
        let (r, _, runs, _) = makeRouter()
        await runs.add("apksim:com.x", process: IdleProcess(), owner: "s1")
        let theirs = await r.call(sessionID: "s2", name: "emu_key", argumentsJSON: #"{"serial":"apksim:com.x","key":"back"}"#)
        #expect(!theirs.ok && theirs.contentJSON.contains("another agent"))
        #expect(await r.call(sessionID: "s2", name: "emu_key", argumentsJSON: #"{"serial":"apksim:com.x","key":"back","force":true}"#).ok)
        #expect(await r.call(sessionID: "s1", name: "emu_key", argumentsJSON: #"{"serial":"apksim:com.x","key":"back"}"#).ok)
    }

    @Test(arguments: [("emu_snapshot", #""action":"list""#), ("emu_animations", #""mode":"off""#), ("emu_rotate", #""orientation":"portrait""#),
                      ("emu_record", #""action":"start""#)])
    func emulatorOnlyToolsSaySoOnApkSim(_ tool: String, _ arg: String) async {
        let (r, runner, runs, _) = makeRouter()
        await runs.add("apksim:com.x", process: IdleProcess(), owner: "s1")
        let out = await r.call(sessionID: "s1", name: tool, argumentsJSON: #"{"serial":"apksim:com.x",\#(arg)}"#)
        #expect(!out.ok && out.contentJSON.contains("emu_boot"), "\(tool): \(out.contentJSON)")
        #expect(!runner.calls.contains { $0.executable == "adb" && $0.arguments.contains("apksim:com.x") })
    }

    /// The sweep could sleep for hours on a viewed or adopted device; one armed meanwhile must wake it.
    @Test func aLongSleepIsWokenAndAShortOneIsLeftAlone() async {
        let state = ToolState()
        await state.armIdle(within: .seconds(1)) { Task {} }
        func sleeper(_ d: Duration) async -> Task<Duration, Never> {
            let arms = await state.idleArms
            return Task { let t = ContinuousClock.now; await state.idleSleep(for: d, since: arms); return ContinuousClock.now - t }
        }
        let long = await sleeper(.seconds(60))
        try? await Task.sleep(for: .milliseconds(200))
        await state.armIdle(within: .seconds(1)) { Task {} }
        #expect(await long.value < .seconds(10))

        let short = await sleeper(.seconds(1))
        try? await Task.sleep(for: .milliseconds(200))
        await state.armIdle(within: .seconds(1)) { Task {} }
        #expect(await short.value >= .milliseconds(900))
    }

    @Test func armingWhileTheSweepEndsKeepsItGoing() async {
        let state = ToolState()
        await state.armIdle(within: .seconds(1)) { Task {} }
        let arms = await state.idleArms
        await state.armIdle(within: .seconds(1)) { Task {} }
        #expect(await !state.endIdleSweep(since: arms))
        #expect(await state.endIdleSweep(since: state.idleArms))
    }

    /// A second change used to run anyway after the wait and then end the first one's claim.
    @Test func aBusySimulatorIsNotTakenFromWhoeverIsSettingItUp() async throws {
        let (r, _, _, _) = makeRouter(claimWait: .milliseconds(100))
        #expect(await r.simslim.begin("U"))
        await #expect(throws: ToolError.self) { try await r.claimingSimulator("U") { Issue.record("ran while claimed") } }
        #expect(await !r.simslim.begin("U"))   // still the first one's
        await r.simslim.end("U")
        try await r.claimingSimulator("U") {}
        #expect(await r.simslim.begin("U"))
    }
}
