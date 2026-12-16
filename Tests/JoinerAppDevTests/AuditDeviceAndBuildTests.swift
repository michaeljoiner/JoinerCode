import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct AuditDeviceTests {
    @Test func bootFailureLeavesASimulatorThatWasAlreadyBooted() async {
        let runner = FakeRunner { s in
            if s.arguments.contains("boot") { return CommandResult(exitCode: 149, out: "", err: "Unable to boot device in current state: Booted") }
            if s.arguments.contains("bootstatus") { return CommandResult(exitCode: 1, out: "", err: "timed out") }
            return CommandResult()
        }
        let gate = RecordingGate()
        await #expect(throws: (any Error).self) { try await Simctl(runner: runner, gate: gate).boot("AAA", name: "x") }
        #expect(!runner.calls.contains { $0.arguments.contains("shutdown") })
        #expect(await gate.released == ["AAA"])
    }

    @Test func bootFailureShutsDownASimulatorThisCallBooted() async {
        let runner = FakeRunner { s in s.arguments.contains("bootstatus") ? CommandResult(exitCode: 1, out: "", err: "boom") : CommandResult() }
        await #expect(throws: (any Error).self) { try await Simctl(runner: runner, gate: RecordingGate()).boot("AAA", name: "x") }
        #expect(runner.calls.contains { $0.arguments.contains("shutdown") })
    }

    @Test func twoStartsInFlightGetDifferentPorts() async throws {
        final class Holder: @unchecked Sendable { var runner: FakeRunner? }
        let h = Holder()
        let runner = FakeRunner { s in
            guard s.arguments.contains("devices") else { return CommandResult() }
            // Nothing is listed until both emulators have been launched, like the real race window.
            let launched = h.runner?.calls.filter { $0.executable.hasSuffix("/emulator") }.count ?? 0
            return CommandResult(out: "List of devices attached\n" + (launched >= 2 ? "emulator-5554\tdevice\nemulator-5556\tdevice\n" : ""))
        }
        h.runner = runner
        let emu = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: "/sdk")
        async let a = emu.start(avd: "A", options: AVDStart(bootTimeout: 20))
        async let b = emu.start(avd: "B", options: AVDStart(bootTimeout: 20))
        let (ra, rb) = try await (a, b)
        #expect(ra.port != rb.port)
    }

    /// Each agent session has its own AndroidEmulator: they share the ports, or both would take 5554.
    @Test func twoSessionsBootingAtOnceTakeDifferentPorts() async throws {
        final class Holder: @unchecked Sendable { var runner: FakeRunner? }
        let h = Holder()
        let runner = FakeRunner { s in
            guard s.arguments.contains("devices") else { return CommandResult() }
            let launched = h.runner?.calls.filter { $0.executable.hasSuffix("/emulator") }.count ?? 0
            return CommandResult(out: "List of devices attached\n" + (launched >= 2 ? "emulator-5554\tdevice\nemulator-5556\tdevice\n" : ""))
        }
        h.runner = runner
        let ports = EmulatorPorts()
        let one = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: "/sdk", ports: ports)
        let two = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: "/sdk", ports: ports)
        async let a = one.start(avd: "A", options: AVDStart(bootTimeout: 20))
        async let b = two.start(avd: "B", options: AVDStart(bootTimeout: 20))
        let (ra, rb) = try await (a, b)
        #expect(ra.port != rb.port)
    }

    @Test func anEmulatorThatDiedIsStartedAgain() async throws {
        final class Flag: @unchecked Sendable { var gone = false; var runner: FakeRunner? }
        let f = Flag()
        let runner = FakeRunner { s in
            guard s.arguments.contains("devices") else { return CommandResult() }
            let launched = f.runner?.calls.filter { $0.executable.hasSuffix("/emulator") }.count ?? 0
            let up = launched > (f.gone ? 1 : 0)
            return CommandResult(out: "List of devices attached\n" + (up ? "emulator-5554\tdevice\n" : ""))
        }
        f.runner = runner
        let emu = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: "/sdk")
        func launches() -> Int { runner.calls.filter { $0.executable.hasSuffix("/emulator") }.count }
        _ = try await emu.start(avd: "A", options: AVDStart(bootTimeout: 20))
        _ = try await emu.start(avd: "A", options: AVDStart(bootTimeout: 20))
        #expect(launches() == 1)   // still up: the same one
        f.gone = true
        _ = try await emu.start(avd: "A", options: AVDStart(bootTimeout: 20))
        #expect(launches() == 2)
    }

    @Test func apiLevelComesFromTheSystemImage() {
        #expect(AndroidEmulator.apiLevel(config: "hw.ramSize=2048\nimage.sysdir.1=system-images/android-26/default/arm64-v8a/\n") == 26)
        #expect(AndroidEmulator.apiLevel(config: "image.sysdir.1 = system-images/android-36/google_apis_playstore/arm64-v8a/") == 36)
        #expect(AndroidEmulator.apiLevel(config: "hw.ramSize=2048") == nil)
        #expect(AndroidEmulator.apiLevel(avd: "none", home: "/nonexistent") == nil)
    }

    @Test func aRunningEmulatorForTheSameAVDIsAdopted() async throws {
        let runner = FakeRunner { s in
            if s.arguments.contains("devices") { return CommandResult(out: "List of devices attached\nemulator-5556\tdevice\n") }
            if s.arguments.contains("name") { return CommandResult(out: "Pixel_8\nOK\n") }
            return CommandResult()
        }
        let emu = AndroidEmulator(runner: runner, gate: OpenGate(), sdkPath: "/sdk")
        let r = try await emu.start(avd: "Pixel_8")
        #expect(r.serial == "emulator-5556" && r.port == 5556)
        #expect(!runner.calls.contains { $0.executable == "/sdk/emulator/emulator" })
    }

    @Test func killWaitsForTheProcessBeforeTerminating() async throws {
        let order = LockedList<String>()
        final class SlowExit: RunningCommand, @unchecked Sendable {
            let pid: Int32 = 1; let log: LockedList<String>
            init(_ l: LockedList<String>) { log = l }
            func interrupt() {}
            func terminate() { log.append("terminate") }
            func waitForOutput(containing needle: String, timeout: TimeInterval) async -> Bool { true }
            func wait() async -> CommandResult { try? await Task.sleep(for: .milliseconds(150)); log.append("exited"); return CommandResult() }
        }
        #expect(await AndroidEmulator.exits(SlowExit(order), within: 5))
        #expect(order.all == ["exited"])
        #expect(await AndroidEmulator.exits(SlowExit(order), within: 0.01) == false)
    }

    @Test func waitForBootUsesOneBlockingWaitInsteadOfPolling() async throws {
        let n = LockedList<Int>()
        let runner = FakeRunner { s in
            if s.arguments == ["devices", "-l"] { n.append(1); return CommandResult(out: n.all.count >= 2 ? "e\tdevice\n" : "") }
            return CommandResult()
        }
        try await Adb(runner: runner).waitForBoot("e", timeout: 30)
        #expect(runner.calls.filter { $0.arguments.contains("wait-for-device") }.count == 1)
        #expect(n.all.count == 2)
    }
}

@Suite struct AuditBuildTests {
    @Test func buildAndTestAlwaysPassAResultBundle() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "** BUILD SUCCEEDED **") }
        let o = XcodeBuild.Options(ref: .project("/p/App.xcodeproj"), scheme: "App", destination: "UDID1")
        _ = try await XcodeBuild(runner: runner).build(o)
        let a = runner.lastArgs
        let i = try #require(a.firstIndex(of: "-resultBundlePath"))
        #expect(a[i + 1].hasSuffix(".xcresult"))
        _ = try await XcodeBuild(runner: runner).test(o)
        #expect(runner.lastArgs.contains("-resultBundlePath"))
    }

    @Test func parsesBuildResultsDefensively() throws {
        let j = #"{"errorCount":1,"warningCount":1,"errors":[{"issueType":"Swift Compiler Error","message":"cannot find 'Foo'","sourceURL":"file:///p/A.swift#StartingLineNumber=3&EndingLineNumber=3"},{"message":""},"junk"],"warnings":[{"message":"unused"}]}"#
        let b = try #require(XCResult.parseBuildResults(Data(j.utf8)))
        #expect(b.errors.count == 1 && b.errors[0].file == "/p/A.swift" && b.warnings.count == 1 && b.errorCount == 1)
        #expect(XCResult.parseBuildResults(Data("not json".utf8)) == nil)
        #expect(XCResult.parseBuildResults(Data("{}".utf8)) == nil)
    }

    @Test func parsesTestSummary() throws {
        let j = #"{"totalTestCount":12,"passedTests":10,"failedTests":2,"skippedTests":0,"testFailures":[{"testName":"testLogin()","failureText":"expected 1"}]}"#
        let t = try #require(XCResult.parseTestSummary(Data(j.utf8)))
        #expect(t.total == 12 && t.failed == 2 && t.failures.first?.message == "testLogin(): expected 1")
        #expect(XCResult.parseTestSummary(Data("[]".utf8)) == nil)
        var p = XcodeOutputParser.parse(sampleTestLog)
        XcodeBuild.merge(&p, build: nil, tests: t)
        #expect(p.testsExecuted == 12 && p.testsFailed == 2)
    }

    @Test func swiftTestingSummaryLinesAreCounted() {
        let log = """
        ✔ Test a() passed after 0.001 seconds.
        ✘ Test b() failed after 0.002 seconds with 1 issue.
        ✘ Test run with 5 tests in 2 suites failed after 0.01 seconds with 1 issue.
        """
        let p = XcodeOutputParser.parse(log)
        #expect(p.testsExecuted == 5 && p.testsFailed == 1)
    }

    @Test func appPathComesFromBuildSettings() {
        let j = #"[{"target":"Widget","buildSettings":{"TARGET_BUILD_DIR":"/d/Debug-iphoneos","FULL_PRODUCT_NAME":"Widget.appex","PRODUCT_TYPE":"com.apple.product-type.app-extension"}},{"target":"App","buildSettings":{"TARGET_BUILD_DIR":"/d/Debug-maccatalyst","FULL_PRODUCT_NAME":"App.app","PRODUCT_NAME":"App","PRODUCT_TYPE":"com.apple.product-type.application"}}]"#
        #expect(XCResult.appPath(fromBuildSettings: Data(j.utf8), scheme: "App") == "/d/Debug-maccatalyst/App.app")
        #expect(XCResult.appPath(fromBuildSettings: Data("x".utf8), scheme: "App") == nil)
    }

    @Test func findAppLooksInOtherPlatformFolders() throws {
        let dd = FileManager.default.temporaryDirectory.appending(path: "dd-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dd) }
        try FileManager.default.createDirectory(atPath: dd + "/Build/Products/Debug-watchos/W.app", withIntermediateDirectories: true)
        #expect(XcodeBuild.findApp(derivedData: dd, configuration: "Debug", scheme: "W") == dd + "/Build/Products/Debug-watchos/W.app")
    }

    @Test func childEnvironmentSetsPathOnceAndJavaHomeForMaestro() {
        let r = ProcessRunner(extraSearchPaths: ["/x/bin", "/x/bin"])
        let env = r.childEnvironment(for: CommandSpec("maestro", []), java: "/jdk")
        let parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(parts.first == "/x/bin" && Set(parts).count == parts.count && parts.contains("/opt/homebrew/bin"))
        #expect(env["JAVA_HOME"] == "/jdk" || ProcessInfo.processInfo.environment["JAVA_HOME"] != nil)
        #expect(r.childEnvironment(for: CommandSpec("adb", []), java: "/jdk")["JAVA_HOME"] == nil)
        #expect(r.childEnvironment(for: CommandSpec("adb", [], environment: ["PATH": "/mine"]), java: nil)["PATH"] == "/mine")
    }

    @Test func iosInteractiveRolesMatchExactly() {
        for r in ["button", "textfield", "cell", "tab"] { #expect(UITreeBuilder.iosInteractive.contains(r)) }
        for r in ["table", "tabbar", "tabgroup", "keyboard", "radiogroup", "other"] { #expect(!UITreeBuilder.iosInteractive.contains(r)) }
    }

    @Test func privacyManifestsAreChecked() throws {
        let fm = FileManager.default
        let app = fm.temporaryDirectory.appending(path: "pm-\(UUID().uuidString)/A.app").path
        defer { try? fm.removeItem(atPath: (app as NSString).deletingLastPathComponent) }
        try fm.createDirectory(atPath: app + "/Frameworks/Good.framework", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: app + "/Frameworks/Bad.framework", withIntermediateDirectories: true)
        fm.createFile(atPath: app + "/Frameworks/Good.framework/PrivacyInfo.xcprivacy", contents: Data())
        try (["CFBundleExecutable": "A"] as NSDictionary).write(to: URL(fileURLWithPath: app + "/Info.plist"))
        fm.createFile(atPath: app + "/A", contents: Data("xx NSUserDefaults yy".utf8))
        var issues = StorePreflight.privacyManifestIssues(appPath: app)
        #expect(issues.contains { $0.scope.contains("A.app") && $0.message.contains("No PrivacyInfo") })
        #expect(issues.contains { $0.scope.contains("Bad.framework") } && !issues.contains { $0.scope.contains("Good.framework") })
        #expect(issues.contains { $0.message.contains("UserDefaults") })
        let manifest: NSDictionary = ["NSPrivacyAccessedAPITypes": [["NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults"]]]
        try manifest.write(to: URL(fileURLWithPath: app + "/PrivacyInfo.xcprivacy"))
        issues = StorePreflight.privacyManifestIssues(appPath: app)
        #expect(!issues.contains { $0.message.contains("UserDefaults") || $0.message.contains("No PrivacyInfo in the app") })
    }
}

@Suite struct AuditProcessTests {
    @Test func returnsEvenWhenAGrandchildHoldsThePipes() async throws {
        let start = Date()
        let r = try await ProcessRunner().run(CommandSpec("/bin/sh", ["-c", "sleep 20 & echo hi"], timeout: 15))
        #expect(r.out == "hi\n" && Date().timeIntervalSince(start) < 10)
    }

    @Test func outputIsCapped() async throws {
        let r = try await ProcessRunner().run(CommandSpec("/bin/sh", ["-c", "yes x | head -c 3000000"], timeout: 30, outputLimit: 100_000))
        #expect(r.stdout.count < 200_000 && r.exitCode == 0)
    }

    @Test func timeoutKillsTheWholeGroup() async throws {
        let r = try await ProcessRunner().run(CommandSpec("/bin/sh", ["-c", "sleep 30 & wait"], timeout: 0.3))
        #expect(r.timedOut)
    }

    @Test func streamDeliversStderrToo() async throws {
        var lines: [String] = []
        for try await l in ProcessRunner().stream(CommandSpec("/bin/sh", ["-c", "echo out; echo err 1>&2"])) { lines.append(l) }
        #expect(Set(lines) == ["out", "err"])
    }

    @Test func waitForOutputFindsANeedleSplitAcrossChunks() async throws {
        let h = try await ProcessRunner().start(CommandSpec("/bin/sh", ["-c", "printf 'Recor'; sleep 0.3; printf 'ding started\\n'; sleep 5"], timeout: nil))
        defer { h.terminate() }
        #expect(await h.waitForOutput(containing: "Recording started", timeout: 4))
        #expect(await h.waitForOutput(containing: "never appears", timeout: 0.2) == false)
    }

    @Test func lineBufferCapsALongLineAndKeepsOrder() {
        let b = LineBuffer()
        #expect(b.append(Data("a\nb\nc".utf8)) == ["a", "b"])
        #expect(b.append(Data("d\n".utf8)) == ["cd"])
        let long = b.append(Data(repeating: 0x78, count: LineBuffer.maxLine + 10))
        #expect(long.count == 1 && b.flush() == nil)
    }
}
