import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

// The boot watch: simulators booted by any route (scripts, xcodebuild, Xcode) get slimmed in place,
// stock-pinned ones stay stock, and the Devices panel's Reclaim space plan and clean.

private let bwProfiles = #"""
[{"id":"widgets","name":"Widgets & Wallpaper","approxMemoryMB":675,"labels":["com.apple.PosterBoard","com.apple.chronod"]},
 {"id":"store","name":"App Store, Push & Media","approxMemoryMB":80,"labels":["com.apple.apsd","com.apple.storekitd"]},
 {"id":"siri","name":"Siri & Intelligence","approxMemoryMB":265,"labels":["com.apple.corespeechd"]}]
"""#
private let bwFeatures = #"[{"id":"push","name":"Push notifications","labels":["com.apple.apsd"]}]"#
/// AAAA is booted and stock (nothing disabled).
private let bwListBooted = #"""
[{"udid":"AAAA","name":"iPhone A","state":"Booted","managedDisabled":0,"managedTotal":12,"memory":{"processes":220,"bytes":2700000000}}]
"""#
private let bwStatusStock = #"{"managedDisabled":0,"managedTotal":12,"booted":true,"persistent":true,"verdict":"stock","dropped":[]}"#
private func bwPlan(_ udid: String, caches: Int64) -> String {
    #"{"udid":"\#(udid)","totalBytes":\#(caches * 3),"cleanableBytes":\#(caches * 2),"categories":["#
        + #"{"id":"caches","name":"System & App Caches","canClean":true,"bytes":\#(caches)},"#
        + #"{"id":"logs","name":"Logs","canClean":true,"bytes":\#(caches)},"#
        + #"{"id":"required-siri-assets","name":"Siri","canClean":false,"bytes":999}],"storage":[]}"#
}

private let bwSimslim = "/fake/bin/simslim"

private func bwHandler(_ spec: CommandSpec) -> CommandResult {
    guard spec.executable == bwSimslim else {
        if spec.arguments.contains("list") { return CommandResult(out: simListJSON) }
        return CommandResult(out: "")
    }
    let a = spec.arguments
    switch a.first {
    case "profiles": return CommandResult(out: bwProfiles)
    case "doctor" where a.contains("--list"): return CommandResult(out: bwFeatures)
    case "list": return CommandResult(out: bwListBooted)
    case "status": return CommandResult(out: bwStatusStock)
    case "disk-plan": return CommandResult(out: bwPlan(a[1], caches: a[1] == "BBBB" ? 2_000_000_000 : 300_000_000))
    case "disk-clean":
        let udid = a.last ?? ""
        return CommandResult(out: #"{"udid":"\#(udid)","categoryIds":["caches","logs","temporary"],"reclaimedBytes":1500000000}"#)
    default: return CommandResult(out: "Done.")
    }
}

private func bwRouter(root: String? = nil) -> (JoinerToolRouter, AdmissionController, ToolsFakeRunner) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner { bwHandler($0) }
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                  deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5),
                                  projectRoot: { _ in root }, simslim: SimSlim(runner: runner, executable: bwSimslim))
    return (router, admission, runner)
}

private func bwCalls(_ r: ToolsFakeRunner) -> [[String]] { r.calls.filter { $0.executable == bwSimslim }.map(\.arguments) }

private func tempProjects(_ names: [String]) throws -> String {
    let parent = FileManager.default.temporaryDirectory.appending(path: "simslim-owners-\(UUID().uuidString)").path
    for n in names { try FileManager.default.createDirectory(atPath: parent + "/" + n, withIntermediateDirectories: true) }
    return parent
}

@Suite struct SimSlimBootWatchTests {
    @Test func aStockSimulatorBootedByAScriptIsSlimmedInPlace() async throws {
        let (router, _, runner) = bwRouter()
        await router.slimAfterBoot(SimBootSighting(udid: "AAAA", name: "iPhone A"))
        #expect(bwCalls(runner).contains(["on", "AAAA", "--no-reboot"]))
        #expect(await router.simslim.recent.last?.contains("slimmed it in place") == true)
    }

    @Test func aBootSeenDuringHeavyWorkWaitsForTheSlotToFree() async throws {
        let (router, admission, runner) = bwRouter()
        let ticket = try #require(await admission.acquireHeavyJob(kind: .xcodebuild, command: "xcodebuild test", sessionID: "s1", timeout: .seconds(1)))
        await router.recheckSimulators()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!bwCalls(runner).contains { $0.first == "on" })
        #expect(await router.simslim.hasWaitingBoots)
        await admission.release(ticket)
        await router.heavyWorkEnded()
        #expect(bwCalls(runner).contains(["on", "AAAA", "--no-reboot"]))
    }

    @Test func theFirstLookSlimsWhatIsAlreadyBootedAndOnlyOnce() async throws {
        let (router, _, runner) = bwRouter()
        await router.recheckSimulators()
        try await Task.sleep(for: .milliseconds(300))
        await router.recheckSimulators()
        try await Task.sleep(for: .milliseconds(300))
        #expect(bwCalls(runner).filter { $0.first == "on" }.count == 1)
    }

    @Test func stockOnPurposeStaysStock() async throws {
        let (router, _, runner) = bwRouter()
        // An explicit stock switch pins it: a later boot by any route is not slimmed.
        _ = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"udid":"AAAA","mode":"stock"}"#)
        await router.slimAfterBoot(SimBootSighting(udid: "AAAA", name: "iPhone A"))
        #expect(!bwCalls(runner).contains(["on", "AAAA", "--no-reboot"]))
        // A shut-down one is set up for its next boot, offline.
        let r = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"udid":"BBBB","mode":"stock"}"#)
        #expect(bwCalls(runner).contains(["off", "BBBB", "--preserve-boot-state"]))
        #expect(text(r).contains("next boot, by any route, comes up stock"))
        #expect(await router.simslim.stockPin("BBBB") != nil)
        // Asking for slim again ends the pin.
        _ = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"udid":"BBBB","mode":"slim"}"#)
        #expect(await router.simslim.stockPin("BBBB") == nil)
    }

    @Test func aProjectSetToStockIsLeftStock() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simslim-stock-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try SimProjectSettings(mode: .stock).write(root: root)
        let (router, admission, runner) = bwRouter(root: root)
        _ = await admission.acquireDevice(platform: .ios, id: "AAAA", name: "iPhone A", sessionID: "s1", timeout: .seconds(1))
        await router.slimAfterBoot(SimBootSighting(udid: "AAAA", name: "iPhone A"))
        #expect(!bwCalls(runner).contains { $0.first == "on" })
    }

    @Test func ownersComeFromTheLeaseThenTheNameThenTheSlotThenLastUse() async throws {
        let parent = try tempProjects(["Mow", "Mow-cinematic", "tennis", "Other"])
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let (router, admission, _) = bwRouter(root: parent + "/Other")
        // Named after a project next to one an agent works in.
        await router.simslim.noteRoot(parent + "/Other")
        #expect(await router.owningRoot(udid: "X1", name: "Mow-iPadPro13") == parent + "/Mow")
        #expect(await router.owningRoot(udid: "X2", name: "Tennis-Sim") == parent + "/tennis")
        // A device word names nobody; the agent holding the slot at boot owns it, and is remembered.
        #expect(await router.owningRoot(udid: "X3", name: "iPhone 18 Pro", slotSessions: ["s9"]) == parent + "/Other")
        #expect(await router.owningRoot(udid: "X3", name: "iPhone 18 Pro") == parent + "/Other")
        #expect(await router.owningRoot(udid: "X4", name: "iPhone 17 Pro") == nil)
        // The lease holder's project wins over the name.
        _ = await admission.acquireDevice(platform: .ios, id: "AAAA", name: "Mow-Duo", sessionID: "s1", timeout: .seconds(1))
        #expect(await router.owningRoot(udid: "AAAA", name: "Mow-Duo") == parent + "/Other")
    }

    @Test func reclaimSpacePlansAndCleansOnlyShutDownSimulatorsForTheOwner() async throws {
        let (router, _, runner) = bwRouter()
        let plan = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"disk":"plan","json":true}"#)
        #expect(plan.ok)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(text(plan).utf8)) as? [String: Any])
        let sims = try #require(obj["simulators"] as? [[String: Any]])
        // Booted AAAA is not measured; BBBB (4 GB of caches and logs) comes first. Siri assets don't count.
        #expect(sims.first?["udid"] as? String == "BBBB" && (sims.first?["safeBytes"] as? NSNumber)?.int64Value == 4_000_000_000)
        #expect(!sims.contains { $0["udid"] as? String == "AAAA" })
        #expect(!bwCalls(runner).contains { $0.first == "disk-plan" && $0.contains("AAAA") })

        let agent = await router.call(sessionID: "s1", name: "sim_mode", argumentsJSON: #"{"disk":"clean","udids":["BBBB"]}"#)
        #expect(!agent.ok && !bwCalls(runner).contains { $0.first == "disk-clean" })

        let r = await router.call(sessionID: nil, name: "sim_mode", argumentsJSON: #"{"disk":"clean","udids":["BBBB","AAAA"]}"#)
        #expect(r.ok)
        #expect(bwCalls(runner).contains(["disk-clean", "--categories", "caches,logs,temporary", "--confirm", "BBBB", "--json"]))
        #expect(!bwCalls(runner).contains { $0.first == "disk-clean" && $0.contains("AAAA") })
        #expect(text(r).contains("AAAA") == false && text(r).contains("iPhone A: skipped"))
    }
}
