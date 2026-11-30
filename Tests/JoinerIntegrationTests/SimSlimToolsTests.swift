import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

// simslim output in the shapes simslim 0.14 prints (see JoinerAppDevTests/SimSlimFixtures.swift for the
// full captures); trimmed to what these tests need.
private let profilesJSON = #"""
[{"id":"widgets","name":"Widgets & Wallpaper","approxMemoryMB":675,"labels":["com.apple.PosterBoard","com.apple.chronod","com.apple.liveactivitiesd","com.apple.navd"]},
 {"id":"store","name":"App Store, Push & Media","approxMemoryMB":80,"labels":["com.apple.apsd","com.apple.storekitd","com.apple.itunesstored","com.apple.passd"]},
 {"id":"web","name":"Safari Sync & Web Services","approxMemoryMB":50,"labels":["com.apple.swcd","com.apple.webprivacyd"]},
 {"id":"siri","name":"Siri & Intelligence","approxMemoryMB":265,"labels":["com.apple.corespeechd","com.apple.siriactionsd"]}]
"""#
private let featuresJSON = #"""
[{"id":"push","name":"Push notifications","labels":["com.apple.apsd"]},
 {"id":"universal-links","name":"Universal links / associated domains","labels":["com.apple.swcd"]},
 {"id":"widgets","name":"Widgets & Live Activities","labels":["com.apple.chronod","com.apple.liveactivitiesd","com.apple.navd"]}]
"""#
private let listBootedJSON = #"""
[{"udid":"AAAA","name":"iPhone A","state":"Booted","platform":"iOS","osVersion":"26.0","set":"default","managedDisabled":8,"managedTotal":12,"memory":{"processes":77,"bytes":791698432,"cpu":0.4}}]
"""#
/// AAAA is slim with web kept: store (push) is off.
private let statusJSON = #"""
{"managedDisabled":8,"managedTotal":12,"booted":true,"persistent":true,"verdict":"partially slim","dropped":[
 {"id":"widgets","name":"Widgets & Wallpaper","downside":"","labels":["com.apple.PosterBoard"]},
 {"id":"store","name":"App Store, Push & Media","downside":"","labels":["com.apple.apsd"]},
 {"id":"siri","name":"Siri & Intelligence","downside":"","labels":["com.apple.corespeechd"]}]}
"""#
private let doctorPushBrokenJSON = #"""
{"udid":"AAAA","ok":false,"features":[{"id":"push","name":"Push notifications","ok":false,"disabled":["com.apple.apsd"]}]}
"""#

private let fakeSimslim = "/fake/bin/simslim"

private func simslimHandler(_ spec: CommandSpec) -> CommandResult {
    guard spec.executable == fakeSimslim else {
        if spec.arguments.contains("list") { return CommandResult(out: simListJSON) }
        return CommandResult(out: "")
    }
    let a = spec.arguments
    switch a.first {
    case "profiles": return CommandResult(out: profilesJSON)
    case "doctor" where a.contains("--list"): return CommandResult(out: featuresJSON)
    case "doctor": return CommandResult(exitCode: 1, out: doctorPushBrokenJSON)
    case "list": return CommandResult(out: listBootedJSON)
    case "status": return CommandResult(out: statusJSON)
    case "enable": return CommandResult(out: #"{"action":"enable","udid":"AAAA","live":true,"labels":["com.apple.apsd"]}"#)
    default: return CommandResult(out: "Done.")
    }
}

private func projectWithPush() throws -> String {
    let root = FileManager.default.temporaryDirectory.appending(path: "simslim-tools-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: root + "/App", withIntermediateDirectories: true)
    let ent = try PropertyListSerialization.data(fromPropertyList: ["aps-environment": "development"], format: .xml, options: 0)
    try ent.write(to: URL(fileURLWithPath: root + "/App/App.entitlements"))
    return root
}

private func makeSlimRouter(root: String?, simslim: Bool = true) -> (JoinerToolRouter, AdmissionController, ToolsFakeRunner) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner { simslimHandler($0) }
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                  deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5),
                                  projectRoot: { _ in root }, simslim: simslim ? SimSlim(runner: runner, executable: fakeSimslim) : nil)
    return (router, admission, runner)
}

private func simslimCalls(_ r: ToolsFakeRunner) -> [[String]] { r.calls.filter { $0.executable == fakeSimslim }.map(\.arguments) }

@Suite struct SimSlimToolsTests {
    @Test func simBootSlimsAShutDownSimulatorKeepingWhatTheProjectNeeds() async throws {
        let root = try projectWithPush()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, admission, runner) = makeSlimRouter(root: root)
        let r = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB"}"#)
        #expect(r.ok)
        #expect(text(r).contains("Booted slim (keeps store)"))
        #expect(simslimCalls(runner).contains(["on", "BBBB", "--except", "store"]))
        // simslim booted it under the lease; simctl then confirms the boot.
        let on = try #require(runner.calls.firstIndex { $0.arguments.first == "on" })
        let bootstatus = try #require(runner.calls.firstIndex { $0.arguments.contains("bootstatus") })
        #expect(on < bootstatus)
        #expect(await admission.lease(forDevice: "BBBB")?.holderSessionID == "s1")
    }

    @Test func modeStockOnTheCallWins() async throws {
        let (router, _, runner) = makeSlimRouter(root: nil)
        let r = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB","mode":"stock"}"#)
        #expect(r.ok)
        #expect(!simslimCalls(runner).contains { $0.first == "on" })
        // Its next-boot state can't be read for a fake udid, so it is reset to stock to be sure.
        #expect(simslimCalls(runner).contains(["off", "BBBB"]))
    }

    @Test func withoutSimslimNothingChanges() async throws {
        let root = try projectWithPush()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, admission, runner) = makeSlimRouter(root: root, simslim: false)
        let r = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB","mode":"slim"}"#)
        #expect(r.ok && !text(r).contains("slim"))
        #expect(simslimCalls(runner).isEmpty)
        await router.startSimSlim()
        let snap = await admission.currentSnapshot()
        #expect(snap.simslimInstalled == false && snap.maxDevices == 2)
        let report = await router.call(sessionID: "s1", name: "sim_mode", argumentsJSON: "{}")
        #expect(text(report).contains("brew install mobai-app/tap/simslim"))
    }

    @Test func installOnASlimSimulatorTurnsOnWhatTheAppNeeds() async throws {
        let root = try projectWithPush()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, _, runner) = makeSlimRouter(root: root)
        let app = root + "/App.app"
        try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
        let r = await router.call(sessionID: nil, name: "sim_install", argumentsJSON: #"{"udid":"AAAA","appPath":"\#(app)"}"#)
        #expect(r.ok)
        #expect(text(r).contains("turned on push (store)"))
        let calls = simslimCalls(runner)
        #expect(calls.contains(["doctor", "AAAA", "--requires", "push", "--json"]))
        #expect(calls.contains(["enable", "AAAA", "store", "--json"]))
        // A second install within the cache time doesn't ask doctor again.
        let before = simslimCalls(runner).filter { $0.first == "doctor" && !$0.contains("--list") }.count
        _ = await router.call(sessionID: nil, name: "sim_install", argumentsJSON: #"{"udid":"AAAA","appPath":"\#(app)"}"#)
        #expect(simslimCalls(runner).filter { $0.first == "doctor" && !$0.contains("--list") }.count == before)
    }

    @Test func simModeReportsAndSavesTheProjectSetting() async throws {
        let root = try projectWithPush()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (router, admission, _) = makeSlimRouter(root: root)
        await router.startSimSlim()
        #expect(await admission.currentSnapshot().simslimInstalled == true)

        let r = await router.call(sessionID: nil, name: "sim_mode",
                                  argumentsJSON: #"{"project":"\#(root)","setting":"stock","needs":["push","siri"],"json":true}"#)
        #expect(r.ok)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(text(r).utf8)) as? [String: Any])
        #expect(obj["setting"] as? String == "stock")
        #expect(obj["needs"] as? [String] == ["push", "siri"])
        #expect((obj["plan"] as? [String: Any])?["mode"] as? String == "stock")
        let sims = obj["simulators"] as? [[String: Any]] ?? []
        #expect(sims.first?["mode"] as? String == "slim" && sims.first?["memoryMB"] as? Int == 755)
        let saved = SimProjectSettings.read(root: root)
        #expect(saved.mode == .stock && saved.add == ["siri"] && saved.remove.isEmpty)
    }

    @Test func switchingABootedSimulatorToStockReboots() async throws {
        let (router, _, runner) = makeSlimRouter(root: nil)
        let r = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"udid":"AAAA","mode":"stock"}"#)
        #expect(r.ok)
        #expect(text(r).contains("Switched to stock; it rebooted."))
        #expect(simslimCalls(runner).contains(["off", "AAAA"]))
        // Asking for slim with a kept category on a slim one turns it on live.
        let k = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"udid":"AAAA","mode":"slim","keep":["push"]}"#)
        #expect(text(k).contains("Turned on store, no reboot."))
    }
}
