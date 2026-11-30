import Foundation
import Testing
import JoinerAppDev
import JoinerDaemonKit
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

/// Two booted simulators: AAAA (iPhone A) and EEEE (iPhone E).
private let twoBootedJSON = """
{"devicetypes":[],"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-0","name":"iOS 26.0","version":"26.0","isAvailable":true,"supportedDeviceTypes":[]}],
 "devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[
  {"udid":"AAAA","name":"iPhone A","state":"Booted","isAvailable":true},
  {"udid":"EEEE","name":"iPhone E","state":"Booted","isAvailable":true}]}}
"""

/// Records every command; answers simctl list with two booted simulators and xcodebuild with success.
private func twoSimRouter(idle: Duration = .seconds(15 * 60), waitSlice: Duration = .seconds(95),
                          xcodebuildDelay: Duration = .zero)
    -> (JoinerToolRouter, AdmissionController, ToolsFakeRunner) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner { spec in
        if spec.arguments.contains("list") { return CommandResult(out: twoBootedJSON) }
        if spec.executable == "xcodebuild" {
            if xcodebuildDelay > .zero { try? await Task.sleep(for: xcodebuildDelay) }
            return CommandResult(out: "** BUILD SUCCEEDED **\n** TEST SUCCEEDED **")
        }
        return CommandResult(out: "")
    }
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil),
                                  http: ToolsFakeHTTP(), deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5),
                                  waitSlice: waitSlice, idleShutdownAfter: idle)
    return (router, admission, runner)
}

private func shutdowns(_ runner: ToolsFakeRunner) -> [String] {
    runner.calls.filter { $0.arguments.contains("shutdown") }.compactMap { $0.arguments.last }
}

@Suite struct AuditToolRouterTests {
    @Test func xcodeTestRunsOnTheCallersOwnSimulator() async {
        let (router, _, runner) = twoSimRouter()
        _ = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"EEEE"}"#)
        _ = await router.call(sessionID: "s1", name: "xcode_test", argumentsJSON: #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo"}"#)
        let test = runner.calls.first { $0.executable == "xcodebuild" && $0.arguments.contains("test") }
        let args = test?.arguments.joined(separator: " ") ?? ""
        #expect(args.contains("id=EEEE"), "\(args)")
        #expect(!args.contains("id=AAAA"))
    }

    @Test func xcodeTestWithoutAnOwnSimulatorRefuses() async {
        let (router, _, runner) = twoSimRouter()
        _ = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        let r = await router.call(sessionID: "s3", name: "xcode_test", argumentsJSON: #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo"}"#)
        #expect(!r.ok)
        #expect(text(r).contains("No booted simulator is yours"), "\(text(r))")
        #expect(!runner.calls.contains { $0.executable == "xcodebuild" })
    }

    @Test func defaultDeviceSkipsAnotherAgentsSimulator() async {
        let (router, _, _) = twoSimRouter()
        _ = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        // EEEE is booted and nobody holds it; AAAA is s2's.
        let r = await router.call(sessionID: "s1", name: "sim_launch", argumentsJSON: #"{"bundleId":"com.x.app"}"#)
        #expect(r.ok, "\(text(r))")
        #expect(text(r).contains("EEEE"))
        let named = await router.call(sessionID: "s1", name: "sim_launch", argumentsJSON: #"{"bundleId":"com.x.app","udid":"AAAA"}"#)
        #expect(!named.ok)
        #expect(text(named).contains("held by another agent"))
        let forced = await router.call(sessionID: "s1", name: "sim_launch", argumentsJSON: #"{"bundleId":"com.x.app","udid":"AAAA","force":true}"#)
        #expect(forced.ok)
    }

    @Test func agentCannotShutDownAnotherAgentsSimulator() async {
        let (router, admission, runner) = twoSimRouter()
        _ = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"EEEE"}"#)
        let r = await router.call(sessionID: "s1", name: "sim_shutdown", argumentsJSON: #"{"udid":"AAAA"}"#)
        #expect(!r.ok)
        #expect(text(r).contains("held by another agent"))
        #expect(await admission.lease(forDevice: "AAAA")?.holderSessionID == "s2")
        let all = await router.call(sessionID: "s1", name: "sim_shutdown", argumentsJSON: #"{"udid":"all"}"#)
        #expect(all.ok)
        #expect(text(all).contains("iPhone E") && !text(all).contains("iPhone A"), "\(text(all))")
        #expect(shutdowns(runner) == ["EEEE"])
        #expect(await admission.lease(forDevice: "AAAA") != nil)
    }

    @Test func heavyJobEndRefusesAnotherAgentsJob() async throws {
        let (router, admission, _) = makeRouter()
        let b = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"ffmpeg"}"#)
        let jobID = String(try #require(text(b).split(separator: "\n").first).dropFirst("jobId: ".count))
        let other = await router.call(sessionID: "s2", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        #expect(!other.ok)
        #expect(await admission.runningTickets.count == 1)
        let own = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        #expect(own.ok)
        #expect(await admission.runningTickets.isEmpty)
    }

    @Test func appOnlyToolsRefuseAgents() async {
        let (router, admission, _) = makeRouter()
        let r = await router.call(sessionID: "s1", name: "device_viewing", argumentsJSON: #"{"device":"AAAA","viewing":true}"#)
        #expect(!r.ok)
        #expect(text(r).contains("only be used from the JoinerCode app"))
        #expect(await admission.nextViewerExpiry() == nil)
        let creds = await router.call(sessionID: "s1", name: "store_credentials", argumentsJSON: #"{"action":"delete_asc"}"#)
        #expect(!creds.ok)
    }

    @Test func xcodeBuildReturnsStillQueuedAndResumesWithWaitId() async throws {
        let (router, admission, _) = twoSimRouter(waitSlice: .milliseconds(150))
        let held = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"archive"}"#)
        let jobID = String(try #require(text(held).split(separator: "\n").first).dropFirst("jobId: ".count))
        let build = #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo"}"#
        let start = ContinuousClock.now
        let q = await router.call(sessionID: "s2", name: "xcode_build", argumentsJSON: build)
        #expect(ContinuousClock.now - start < .seconds(2))   // returned after one slice, not the 5 s wait
        #expect(q.ok && text(q).hasPrefix("queued: position 1"), "\(text(q))")
        #expect(text(q).contains("call xcode_build once more") && text(q).contains("You will get a message"))
        let waitID = try #require(text(q).split(separator: "\n").last.map { String($0.dropFirst("waitId: ".count)) })
        _ = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        try await Task.sleep(for: .milliseconds(200))
        let got = await router.call(sessionID: "s2", name: "xcode_build",
                                    argumentsJSON: #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo","waitId":"\#(waitID)"}"#)
        #expect(got.ok, "\(text(got))")
        #expect(text(got).contains("BUILD SUCCEEDED"))
        #expect(await admission.runningTickets.isEmpty)
    }

    @Test func deviceWithACallInFlightIsNotSweptAsIdle() async throws {
        // Idle after 1 s; xcode_build (no sim_ prefix) runs for 2.5 s on the session that holds EEEE.
        let (router, _, runner) = twoSimRouter(idle: .seconds(1), xcodebuildDelay: .milliseconds(2500))
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"EEEE"}"#)
        _ = await router.call(sessionID: "s1", name: "xcode_build", argumentsJSON: #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo"}"#)
        #expect(shutdowns(runner).isEmpty, "shut down while the build ran")
        // Once the call is over the idle clock runs again and the sweep picks the device up.
        try await Task.sleep(for: .milliseconds(3500))
        #expect(shutdowns(runner) == ["EEEE"])
    }

    @Test func androidPackageIsValidatedBeforeAdbShell() async {
        let (router, _, runner) = makeRouter()
        let r = await router.call(sessionID: "s1", name: "app_logs",
                                  argumentsJSON: #"{"platform":"android","device":"emulator-5554","bundle_or_package":"com.x; rm -rf /sdcard"}"#)
        #expect(!r.ok)
        #expect(text(r).contains("not a valid Android package name"), "\(text(r))")
        #expect(!runner.calls.contains { $0.executable == "adb" })
        let tag = await router.call(sessionID: "s1", name: "app_logs",
                                    argumentsJSON: #"{"platform":"android","device":"emulator-5554","raw":true,"bundle_or_package":"com.x$(id)"}"#)
        #expect(!tag.ok)
        #expect(!runner.calls.contains { $0.executable == "adb" })
    }

    @Test func destinationIDIsParsed() {
        #expect(JoinerToolRouter.destinationID("platform=iOS Simulator,id=ABCD-1") == "ABCD-1")
        #expect(JoinerToolRouter.destinationID("platform=iOS Simulator, id = X ,OS=26.0") == "X")
        #expect(JoinerToolRouter.destinationID("generic/platform=iOS Simulator") == nil)
    }

    @Test func storePreflightRejectsAMissingAppPath() async {
        let (router, _, _) = makeRouter()
        let r = await router.call(sessionID: nil, name: "store_preflight",
                                  argumentsJSON: #"{"project":"/tmp","appPath":"/nonexistent/Demo.app"}"#)
        #expect(!r.ok)
        #expect(text(r).contains("No app at /nonexistent/Demo.app"))
    }
}

@Suite struct AuditGovernorTests {
    private func admission() -> AdmissionController {
        AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    }

    /// A second heavy command from the same session (a parallel tool call) used to free the first one's
    /// slot while that build still ran.
    /// Seen Nov 15: four gated commands each held their agent for the whole 10 minute hold and were then
    /// denied. Behind a job known to run longer than the hold, the deny comes at once, with the estimate.
    @Test func gateDeniesAtOnceBehindALongJob() async {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .seconds(30))
        guard case .granted = await adm.acquireHeavyJobSliced(kind: .other, command: "archive", sessionID: "s1", announced: true,
                                                              expectedMinutes: 45, timeout: .seconds(60), slice: .seconds(1)) else {
            Issue.record("s1 not granted"); return
        }
        let start = ContinuousClock.now
        let r = await gov.acquireHeavySlot(sessionID: "s2", command: "swift build", onWait: { _ in })
        #expect(ContinuousClock.now - start < .seconds(5))
        guard case .deny(let why) = r else { Issue.record("should be denied"); return }
        #expect(why.contains("You are number 1 in line; estimated wait: about 45 min."))
    }

    @Test func secondHeavyCommandDoesNotFreeTheFirst() async {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        let first = await gov.acquireHeavySlot(sessionID: "s1", command: "xcodebuild -scheme App build", onWait: { _ in })
        #expect(first == .allow)
        let firstID = await adm.runningTickets.first?.id
        let second = await gov.acquireHeavySlot(sessionID: "s1", command: "xcodebuild -scheme App test", onWait: { _ in })
        // Fails closed, never runs beside the first; the text adds the place in line and the estimate.
        guard case .deny(let why) = second else { Issue.record("second should be denied"); return }
        #expect(why.hasPrefix(SystemGovernor.queueBusyReason))
        #expect(why.contains("You are number 1 in line"))
        #expect(await adm.runningTickets.map(\.id) == [firstID].compactMap { $0 })
        #expect(await adm.runningTickets.first?.hook == true)
    }

    @Test func callEndFreesATicketWithNoProcess() async {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: "xcodebuild -scheme App build", onWait: { _ in }) == .allow)
        #expect(await adm.runningTickets.count == 1)
        await gov.releaseHeavySlot(sessionID: "s1")
        #expect(await adm.runningTickets.isEmpty)
    }

    /// `xcrun simctl boot` from the shell takes a device lease, so it counts against the two-device cap.
    @Test func shellBootTakesADeviceLease() async {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: "xcrun simctl boot AAAA", onWait: { _ in }) == .allow)
        #expect(await gov.acquireHeavySlot(sessionID: "s2", command: "xcrun simctl boot BBBB", onWait: { _ in }) == .allow)
        #expect(await adm.leases.count == 2)
        #expect(await adm.lease(forDevice: "AAAA")?.holderSessionID == "s1")
        let third = await gov.acquireHeavySlot(sessionID: "s3", command: "xcrun simctl boot CCCC", onWait: { _ in })
        if case .deny(let why) = third { #expect(why.contains("No device lease")) } else { Issue.record("expected deny, got \(third)") }
        #expect(await adm.leases.count == 2)
        #expect(await adm.runningTickets.isEmpty)   // a boot alone takes no heavy-job slot
    }

    @Test func lightCommandsAreNotGated() async {
        let adm = admission()
        let gov = SystemGovernor(admission: adm)
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: "ls -la", onWait: { _ in }) == .allow)
        #expect(await adm.runningTickets.isEmpty)
    }
}
