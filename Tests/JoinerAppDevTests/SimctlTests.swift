import Foundation
import Testing
@testable import JoinerAppDev

let listJSON = """
{"devicetypes":[{"name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone","modelIdentifier":"iPhone19,2"}],
 "runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","name":"iOS 27.0","version":"27.0","isAvailable":true,"platform":"iOS",
   "supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","name":"iPhone 18 Pro","productFamily":"iPhone"}]}],
 "devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
   {"udid":"AAA","name":"iPhone 18 Pro","state":"Booted","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"},
   {"udid":"BBB","name":"Other","state":"Shutdown","isAvailable":true}]}}
"""

@Suite struct SimctlTests {
    @Test func parsesList() throws {
        let l = try SimctlList.parse(Data(listJSON.utf8))
        #expect(l.devices.count == 2)
        #expect(l.devices(booted: true).map(\.udid) == ["AAA"])
        #expect(l.runtime(for: l.devices[0])?.version == "27.0")
        #expect(l.deviceType(for: l.devices[0])?.name == "iPhone 18 Pro")
    }

    @Test func bootGoesThroughGateAndWaits() async throws {
        let runner = FakeRunner()
        let gate = RecordingGate()
        try await Simctl(runner: runner, gate: gate).boot("AAA", name: "iPhone")
        #expect(await gate.acquired == ["AAA"])
        #expect(runner.calls.map(\.arguments) == [["simctl", "boot", "AAA"], ["simctl", "bootstatus", "AAA", "-b"]])
    }

    @Test func bootDeniedNeverRuns() async {
        let runner = FakeRunner()
        let gate = RecordingGate(allow: false)
        await #expect(throws: AppDevError.leaseDenied(id: "AAA")) { try await Simctl(runner: runner, gate: gate).boot("AAA", name: "x") }
        #expect(runner.calls.isEmpty)
    }

    @Test func bootFailureReleasesLease() async {
        let runner = FakeRunner { _ in CommandResult(exitCode: 1, out: "", err: "boom") }
        let gate = RecordingGate()
        await #expect(throws: (any Error).self) { try await Simctl(runner: runner, gate: gate).boot("AAA", name: "x") }
        #expect(await gate.released == ["AAA"])
    }

    @Test func shutdownReleases() async throws {
        let gate = RecordingGate()
        try await Simctl(runner: FakeRunner(), gate: gate).shutdown("AAA")
        #expect(await gate.released == ["AAA"])
    }

    @Test func statusBarCleanArgs() async throws {
        let runner = FakeRunner()
        try await Simctl(runner: runner, gate: OpenGate()).overrideStatusBar("AAA")
        let a = runner.lastArgs
        #expect(a.starts(with: ["simctl", "status_bar", "AAA", "override"]))
        #expect(a.contains("9:41") && a.contains("100") && a.contains("--operatorName"))
        #expect(a[a.firstIndex(of: "--operatorName")! + 1] == "")
    }

    @Test func launchSetsChildEnvAndParsesPid() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "com.x.app: 1234\n") }
        let r = try await Simctl(runner: runner, gate: OpenGate()).launch("AAA", bundleID: "com.x.app", args: ["-foo", "1"], env: ["MODE": "demo"])
        #expect(r.pid == 1234)
        #expect(runner.calls[0].environment["SIMCTL_CHILD_MODE"] == "demo")
        #expect(runner.lastArgs == ["simctl", "launch", "--terminate-running-process", "AAA", "com.x.app", "-foo", "1"])
    }

    @Test func screenshotRequiresPNG() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0, 0])
        let ok = FakeRunner { _ in CommandResult(stdout: png) }
        #expect(try await Simctl(runner: ok, gate: OpenGate()).screenshot("A", mask: .black) == png)
        #expect(ok.lastArgs.dropLast() == ["simctl", "io", "A", "screenshot", "--type=png", "--mask=black"])
        #expect(ok.lastArgs.last?.hasSuffix(".png") == true)
        let bad = FakeRunner { _ in CommandResult(out: "oops") }
        await #expect(throws: (any Error).self) { _ = try await Simctl(runner: bad, gate: OpenGate()).screenshot("A") }
    }

    @Test func pushValidatesPayload() async throws {
        let s = Simctl(runner: FakeRunner(), gate: OpenGate())
        await #expect(throws: (any Error).self) { try await s.push("A", bundleID: "b", payloadJSON: Data("{\"x\":1}".utf8)) }
        let payload = Simctl.pushPayload(title: "Hi", body: "There", badge: 2)
        try await s.push("A", bundleID: "b", payloadJSON: payload)
        #expect(String(decoding: payload, as: UTF8.self).contains("\"aps\""))
    }

    @Test func privacyNeedsBundleForGrant() async {
        let s = Simctl(runner: FakeRunner(), gate: OpenGate())
        await #expect(throws: (any Error).self) { try await s.privacy("A", .grant, .photos) }
    }

    @Test func recordingStopsWithSigint() async throws {
        let runner = FakeRunner()
        let s = Simctl(runner: runner, gate: OpenGate())
        let path = NSTemporaryDirectory() + "rec-\(UUID().uuidString).mov"
        FileManager.default.createFile(atPath: path, contents: Data([1]))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let rec = try await s.startRecording("A", path: path)
        #expect(runner.lastArgs.contains("recordVideo"))
        _ = try await s.stopRecording(rec)
        #expect(runner.running.interrupted)
    }

    @Test func logsPredicate() {
        let runner = FakeRunner()
        _ = Simctl(runner: runner, gate: OpenGate()).logs("A", process: "MyApp")
        #expect(runner.lastArgs.contains("process == \"MyApp\""))
    }

    @Test func listAppsParsesPlist() {
        let plist = """
        {
            "com.x.app" = {
                ApplicationType = User;
                CFBundleDisplayName = "X";
                CFBundleIdentifier = "com.x.app";
                Path = "/tmp/X.app";
            };
        }
        """
        let apps = Simctl.parseListApps(Data(plist.utf8))
        #expect(apps.first?.bundleID == "com.x.app" && apps.first?.name == "X" && apps.first?.type == "User")
    }

    @Test func axeMissingGivesInstallHint() async {
        let runner = FakeRunner { _ in CommandResult() }
        runner.handler = { _ in CommandResult() }
        struct Missing: CommandRunner {
            func run(_ spec: CommandSpec) async throws -> CommandResult { throw AppDevError.toolMissing(tool: "axe", installHint: "") }
            func start(_ spec: CommandSpec) async throws -> any RunningCommand { throw AppDevError.toolMissing(tool: "axe", installHint: "") }
            func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
        }
        do { try await SimulatorUI(runner: Missing()).tap("A", x: 1, y: 2); Issue.record("expected throw") }
        catch { #expect("\(error)".contains("brew install cameroncooke/axe/axe")) }
    }

    @Test func axeTapAndParse() async throws {
        let json = #"[{"type":"Application","AXLabel":"App","frame":{"x":0,"y":0,"width":400,"height":800},"children":[{"type":"Button","AXLabel":"Continue","AXUniqueId":"cont","frame":{"x":10,"y":700,"width":100,"height":40},"children":[]}]}]"#
        let runner = FakeRunner { _ in CommandResult(out: json) }
        let ui = SimulatorUI(runner: runner)
        let tree = try await ui.describeUI("U")
        #expect(tree[0].flattened.count == 2)
        #expect(tree[0].children[0].frame?.center.x == 60)
        try await ui.tap("U", label: "Continue")
        #expect(runner.lastArgs == ["tap", "--label", "Continue", "--wait-timeout", "5", "--udid", "U"])
    }
}
