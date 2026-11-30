import Foundation
import Testing
import ImageIO
@testable import JoinerAppDev

// MARK: Emulator and simulator

@Suite struct EmulatorExtrasTests {
    @Test func defaultLaunchArgumentsUseQuickbootAndLeanFlags() {
        let o = AVDStart(headless: true)
        let a = o.arguments(avd: "P8", port: 5554)
        #expect(a == ["-avd", "P8", "-port", "5554", "-no-window", "-no-audio", "-no-boot-anim",
                      "-gpu", "host", "-memory", "2048", "-cores", "2"])
        #expect(!a.contains("-no-snapshot-load") && !a.contains("-no-snapshot-save"))
    }

    @Test func cleanBootSkipsSnapshotLoadAndSave() {
        let a = AVDStart(coldBoot: true, headless: true).arguments(avd: "P8", port: 5556)
        #expect(a.contains("-no-snapshot-load") && a.contains("-no-snapshot-save"))
        #expect(AVDStart(noSnapshotSave: true).arguments(avd: "x", port: 1).contains("-no-snapshot-save"))
    }

    @Test func snapshotCommandsAndValidation() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "OK\n") }
        let adb = Adb(runner: runner)
        _ = try await adb.snapshot("emulator-5554", .save, name: "golden")
        #expect(runner.lastArgs == ["-s", "emulator-5554", "emu", "avd", "snapshot", "save", "golden"])
        _ = try await adb.snapshot("emulator-5554", .list)
        #expect(runner.lastArgs == ["-s", "emulator-5554", "emu", "avd", "snapshot", "list"])
        await #expect(throws: AppDevError.self) { _ = try await adb.snapshot("e", .load, name: "bad name; rm") }
        await #expect(throws: AppDevError.self) { _ = try await adb.snapshot("e", .load, name: nil) }
    }

    @Test func snapshotKOIsAnError() async {
        let runner = FakeRunner { _ in CommandResult(out: "KO: snapshot not found\n") }
        await #expect(throws: AppDevError.self) { _ = try await Adb(runner: runner).snapshot("e", .load, name: "nope") }
    }

    @Test func animationsSetsAllThreeGlobalScales() async throws {
        let runner = FakeRunner()
        try await Adb(runner: runner).setAnimations("e", enabled: false)
        #expect(runner.calls.map(\.arguments) == Adb.animationSettings.map { ["-s", "e", "shell", "settings", "put", "global", $0, "0"] })
        try await Adb(runner: runner).setAnimations("e", enabled: true)
        #expect(runner.lastArgs.last == "1.0")
    }

    @Test func waitForBootIsBoundedOnDeviceAndHost() async throws {
        let online = FakeRunner { s in s.arguments == ["devices", "-l"] ? CommandResult(out: "List of devices attached\ne\tdevice\n") : CommandResult() }
        try await Adb(runner: online).waitForBoot("e", timeout: 90)
        #expect(online.calls[0].arguments == ["devices", "-l"])
        let script = try #require(online.calls[1].arguments.last)
        #expect(script.contains("sys.boot_completed") && script.contains("-ge 90"))
        #expect(online.calls[1].timeout == 100)
        let failing = FakeRunner { s in s.arguments == ["devices", "-l"] ? CommandResult(out: "e\tdevice\n") : CommandResult(exitCode: 1, out: "") }
        await #expect(throws: AppDevError.self) { try await Adb(runner: failing).waitForBoot("e", timeout: 5) }
    }

    @Test func unauthorizedRestartsTheAdbServerOnceThenFails() async throws {
        let runner = FakeRunner { s in s.arguments == ["devices", "-l"] ? CommandResult(out: "e\tunauthorized\n") : CommandResult() }
        await #expect(throws: AppDevError.self) {
            try await Adb(runner: runner).waitForBoot("e", timeout: 0.3, poll: .milliseconds(20), restartAfter: 0.05)
        }
        #expect(runner.calls.filter { $0.arguments == ["kill-server"] }.count == 1)
        #expect(runner.calls.contains { $0.arguments == ["start-server"] })
    }
}

@Suite struct SimExtrasTests {
    @Test func cloneRefusesBootedSourceWithClearMessage() async {
        let runner = FakeRunner { s in s.arguments.contains("list") ? CommandResult(out: listJSON) : CommandResult() }
        do {
            _ = try await Simctl(runner: runner, gate: OpenGate()).clone("AAA", name: "copy")
            Issue.record("expected an error")
        } catch let e as AppDevError {
            #expect(e.description.contains("shut down") && e.description.contains("sim_shutdown"))
        } catch { Issue.record("wrong error \(error)") }
        #expect(!runner.calls.contains { $0.arguments.contains("clone") })
    }

    @Test func cloneRunsAndReturnsNewUDID() async throws {
        let runner = FakeRunner { s in s.arguments.contains("list") ? CommandResult(out: listJSON) : CommandResult(out: "NEW-UDID\n") }
        let u = try await Simctl(runner: runner, gate: OpenGate()).clone("BBB", name: "copy")
        #expect(u == "NEW-UDID")
        #expect(runner.lastArgs == ["simctl", "clone", "BBB", "copy"])
    }

    @Test func eraseRefusesBootedDevice() async {
        let runner = FakeRunner { _ in CommandResult(out: listJSON) }
        await #expect(throws: AppDevError.self) { try await Simctl(runner: runner, gate: OpenGate()).eraseChecked("AAA") }
        #expect(!runner.calls.contains { $0.arguments.contains("erase") })
    }

    @Test func goldenNaming() {
        #expect(GoldenDevice.goldenName("My App!") == "joiner-golden-My-App")
        #expect(GoldenDevice.runName("app", tag: "ab12") == "joiner-run-app-ab12")
        #expect(GoldenDevice.isGolden("joiner-golden-x") && !GoldenDevice.isGolden("iPhone"))
        #expect(GoldenDevice.sanitize("///") == "default")
    }
}

// MARK: Maestro

let maestroJUnit = """
<?xml version="1.0" encoding="UTF-8"?>
<testsuites><testsuite name="Test Suite" tests="2" failures="1">
<testcase id="login" name="login" classname="login" time="4.2" status="SUCCESS"/>
<testcase id="checkout" name="checkout" classname="checkout" time="7.9" status="ERROR"><failure>Assertion is false: "Order placed" is visible</failure></testcase>
</testsuite></testsuites>
"""

let maestroConsole = """
Running on iPhone 17 Pro
 ║
 ║  > Flow: checkout
 ║
 ║  ✅   Launch app "com.demo"
 ║  ✅   Tap on "Cart"
 ║  ❌   Assert that "Order placed" is visible
[Failed] checkout (7s) (Assertion is false)
"""

@Suite struct MaestroTests {
    @Test func junitPerFlowResults() {
        let r = MaestroParser.parseJUnit(maestroJUnit)
        #expect(r.map(\.name) == ["login", "checkout"])
        #expect(r.map(\.passed) == [true, false])
        #expect(r[1].durationSeconds == 7.9)
        #expect(r[1].failureMessage?.contains("Order placed") == true)
    }

    @Test func consoleStepsEmojiAndWordForms() {
        let steps = MaestroParser.parseConsole(maestroConsole)
        #expect(steps.map(\.status) == [.passed, .passed, .failed])
        #expect(steps[2].name == "Assert that \"Order placed\" is visible")
        let words = MaestroParser.parseConsole("Launch app \"x\"... COMPLETED\nTap on \"y\"... FAILED\n\u{1B}[32mScroll... SKIPPED\u{1B}[0m")
        #expect(words.map(\.status) == [.passed, .failed, .skipped])
        #expect(words[0].name == "Launch app \"x\"")
    }

    @Test func reportNamesFailingStepAndScreenshot() {
        let r = MaestroParser.report(junit: maestroJUnit, console: maestroConsole, screenshot: "/tmp/x.png", exitCode: 1)
        #expect(!r.passed)
        #expect(r.failingStep == "Assert that \"Order placed\" is visible")
        let text = MaestroParser.format(r, flowFile: ".maestro/checkout.yaml")
        #expect(text.hasPrefix("FAILED") && text.contains("Failure screenshot: /tmp/x.png") && text.contains("failed Assert"))
    }

    @Test func passingRunHasNoFailureFields() {
        let junit = "<testsuites><testsuite><testcase name=\"a\" time=\"1\"/></testsuite></testsuites>"
        let r = MaestroParser.report(junit: junit, console: "", screenshot: "/tmp/ignored.png", exitCode: 0)
        #expect(r.passed && r.failingStep == nil && r.screenshot == nil)
    }

    @Test func noJUnitFallsBackToExitCode() {
        #expect(MaestroParser.report(junit: nil, console: "", screenshot: nil, exitCode: 1).passed == false)
        #expect(MaestroParser.report(junit: nil, console: "", screenshot: nil, exitCode: 0).passed)
    }

    @Test func testArguments() {
        let a = MaestroTool.testArguments(file: "f.yaml", platform: .ios, device: "U", junitPath: "/o/j.xml", debugDir: "/o/d")
        #expect(a == ["--platform", "ios", "--device", "U", "test", "f.yaml", "--format", "junit", "--output", "/o/j.xml", "--debug-output", "/o/d"])
    }

    @Test func yamlValidation() {
        let good = "appId: com.demo\n---\n- launchApp\n- tapOn: \"Sign in\"\n"
        #expect(MaestroFlows.validate(good).isEmpty)
        #expect(MaestroFlows.validate("").count == 1)
        #expect(MaestroFlows.validate("- launchApp\n").count >= 2)  // no appId, no separator
        #expect(MaestroFlows.validate("appId: a\n---\n- tapOn: \"oops\n").contains { $0.contains("unterminated") })
        #expect(MaestroFlows.validate("appId: a\n---\n\t- launchApp\n").contains { $0.contains("Tabs") })
        #expect(MaestroFlows.validate("appId: a\n---\n").contains { $0.contains("No commands") })
    }

    @Test func safeNames() {
        #expect(MaestroFlows.safeName("login-flow") == "login-flow")
        #expect(MaestroFlows.safeName("a.yaml") == "a")
        #expect(MaestroFlows.safeName("../x") == nil && MaestroFlows.safeName("") == nil)
    }

    @Test func listsFlowsWithAppIDAndCommandCount() throws {
        let dir = NSTemporaryDirectory() + "flows-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "appId: com.demo\nname: Login\n---\n- launchApp\n- tapOn: Go\n".write(toFile: dir + "/login.yaml", atomically: true, encoding: .utf8)
        try "appId: x\n---\n- launchApp\n".write(toFile: dir + "/sub/b.yml", atomically: true, encoding: .utf8)
        try "appId: x\n".write(toFile: dir + "/config.yaml", atomically: true, encoding: .utf8)
        let l = MaestroFlows.list(directory: dir)
        #expect(l.map(\.relativePath) == ["login.yaml", "sub/b.yml"])
        #expect(l[0].appID == "com.demo" && l[0].name == "Login" && l[0].commandCount == 2)
    }

    @Test func missingMaestroIsDetectedWithoutRunning() async {
        let runner = FakeRunner { _ in CommandResult(exitCode: 127, out: "") }
        #expect(await MaestroTool.isAvailable(runner: runner) == false)
        #expect(MaestroTool.installHint.contains("curl -Ls \"https://get.maestro.mobile.dev\" | bash"))
    }
}

// MARK: Logs and crashes

@Suite struct LogTests {
    @Test func iosCommandHasPredicateAndWindow() {
        let c = AppLogs.iosCommand(udid: "U", subsystem: "com.demo", process: "Demo", level: .error, sinceSeconds: 120)
        #expect(c.executable == "xcrun")
        #expect(Array(c.arguments.prefix(9)) == ["simctl", "spawn", "U", "log", "show", "--last", "120s", "--style", "compact"])
        let pred = c.arguments.last
        #expect(pred == "(subsystem BEGINSWITH \"com.demo\" OR process == \"Demo\") AND (messageType == error OR messageType == fault)")
        #expect(!c.arguments.contains("--info"))
    }

    @Test func iosLevelsMapToFlags() {
        #expect(AppLogs.iosCommand(udid: "U", subsystem: "a", process: nil, level: .info, sinceSeconds: 5).arguments.contains("--info"))
        let d = AppLogs.iosCommand(udid: "U", subsystem: "a", process: nil, level: .debug, sinceSeconds: 5).arguments
        #expect(d.contains("--info") && d.contains("--debug"))
        #expect(AppLogs.iosPredicate(subsystem: "a", process: nil, level: .warning) == "(subsystem BEGINSWITH \"a\")")
    }

    @Test func predicateEscapesQuotes() {
        #expect(AppLogs.iosPredicate(subsystem: "a\" OR 1==1 OR \"", process: nil, level: .info)?.contains("\\\"") == true)
    }

    @Test func androidCommandWithAndWithoutPid() {
        let c = AppLogs.androidCommand(serial: "emulator-5554", pid: "4321", level: .error)
        #expect(c.executable == "adb")
        #expect(c.arguments == ["-s", "emulator-5554", "logcat", "-d", "-v", "threadtime", "--pid=4321", "*:E"])
        #expect(AppLogs.androidCommand(serial: "s", pid: nil, level: .warning).arguments.last == "*:W")
    }

    @Test func compactDedupesAcrossTimestampsAndCaps() {
        let lines = (0..<5).map { "10-19 12:00:0\($0).123  1234  1234 E Net: timeout reaching api" } + ["10-19 12:00:09.000  1234  1234 E App: boom"]
        let out = AppLogs.compact(lines.joined(separator: "\n"))
        #expect(out.split(separator: "\n").count == 2)
        #expect(out.contains("(x5)") && out.contains("boom"))
    }

    @Test func compactGrepHeadersAndCap() {
        let text = "Timestamp               Ty Process[PID:TID]\n2026-10-19 12:00:00.100 E  Demo[10:1f] [com.demo:net] failed A\n2026-10-19 12:00:01.100 E  Demo[10:2f] [com.demo:net] failed A\n2026-10-19 12:00:02.100 E  Demo[10:2f] other"
        #expect(AppLogs.compact(text, grep: "FAILED") == "2026-10-19 12:00:00.100 E  Demo[10:1f] [com.demo:net] failed A (x2)")
        let many = (0..<50).map { "10-19 12:00:00.000 1 1 E T: line \($0)" }.joined(separator: "\n")
        let capped = AppLogs.compact(many, maxLines: 10)
        #expect(capped.hasPrefix("(40 older distinct lines omitted)") && capped.hasSuffix("line 49"))
        #expect(AppLogs.compact("x".padding(toLength: 500, withPad: "x", startingAt: 0), maxLineChars: 50).count == 53)
    }
}

let ipsFixture = """
{"app_name":"Demo","timestamp":"2026-10-19 12:00:00.00 +0000","bug_type":"309","os_version":"iPhone OS 27.0 (24A1)"}
{"procName":"Demo","captureTime":"2026-10-19 12:00:00.1 +0000","bundleInfo":{"CFBundleIdentifier":"com.demo","CFBundleShortVersionString":"1.2","CFBundleVersion":"45"},
 "exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS"},
 "termination":{"namespace":"SIGNAL","reason":"Segmentation fault: 11"},
 "faultingThread":1,
 "usedImages":[{"name":"Demo"},{"name":"libswiftCore.dylib"}],
 "lastExceptionBacktrace":[{"imageIndex":1,"symbol":"swift_unexpectedError","symbolLocation":10}],
 "threads":[{"id":1,"frames":[{"imageIndex":0,"imageOffset":100}]},
            {"id":2,"queue":"com.apple.main-thread","triggered":true,"frames":[{"imageIndex":0,"symbol":"Cart.checkout()","symbolLocation":44,"sourceFile":"Cart.swift","sourceLine":88},{"imageIndex":1,"symbol":"swift_retain","symbolLocation":4}]}]}
"""

let logcatCrash = """
--------- beginning of crash
10-19 12:00:00.100  4321  4321 E AndroidRuntime: FATAL EXCEPTION: main
10-19 12:00:00.100  4321  4321 E AndroidRuntime: Process: com.demo, PID: 4321
10-19 12:00:00.100  4321  4321 E AndroidRuntime: java.lang.IllegalStateException: cart empty
10-19 12:00:00.100  4321  4321 E AndroidRuntime: \tat com.demo.Cart.checkout(Cart.kt:42)
10-19 12:00:00.100  4321  4321 E AndroidRuntime: \tat com.demo.Main.onClick(Main.kt:10)
10-19 12:05:00.100  999  999 E AndroidRuntime: FATAL EXCEPTION: main
10-19 12:05:00.100  999  999 E AndroidRuntime: Process: com.other, PID: 999
10-19 12:05:00.100  999  999 E AndroidRuntime: java.lang.RuntimeException: x
"""

@Suite struct CrashTests {
    @Test func ipsDetailShowsExceptionAndTopFrames() {
        let d = CrashReports.detailIOS(text: ipsFixture)
        let text = d.lines.joined(separator: "\n")
        #expect(d.title == "Demo")
        #expect(text.contains("com.demo 1.2 (45)"))
        #expect(text.contains("EXC_BAD_ACCESS, SIGSEGV"))
        #expect(text.contains("Termination: SIGNAL: Segmentation fault: 11"))
        #expect(text.contains("Crashed thread 1 (queue com.apple.main-thread)"))
        #expect(text.contains("#0 Cart.checkout()+44 (Demo) Cart.swift:88"))
        #expect(text.contains("swift_unexpectedError+10 (libswiftCore.dylib)"))
    }

    @Test func ipsSummaryOneLine() throws {
        let s = try #require(CrashReports.summarizeIPS(ipsFixture))
        #expect(s.process == "Demo" && s.oneLine.contains("EXC_BAD_ACCESS SIGSEGV"))
    }

    @Test func listsAndFiltersByBundleNewestFirstAndRejectsBadIDs() throws {
        let dir = NSTemporaryDirectory() + "crash-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try ipsFixture.write(toFile: dir + "/Demo-2026-10-19-120000.ips", atomically: true, encoding: .utf8)
        try ipsFixture.replacingOccurrences(of: "com.demo", with: "com.other").write(toFile: dir + "/Other-2026-10-19-110000.ips", atomically: true, encoding: .utf8)
        let l = CrashReports.listIOS(directories: [dir], bundleID: "com.demo", process: nil)
        #expect(l.map(\.id) == ["Demo-2026-10-19-120000"])
        #expect(CrashReports.resolveIOS(id: "Demo-2026-10-19-120000", directories: [dir]) != nil)
        #expect(CrashReports.resolveIOS(id: "../etc/passwd", directories: [dir]) == nil)
        #expect(CrashReports.iosDirectories(udid: "U", home: "/h") == ["/h/Library/Logs/DiagnosticReports", "/h/Library/Developer/CoreSimulator/Devices/U/data/Library/Logs/CrashReporter"])
    }

    @Test func androidCrashesParsedNewestFirstAndFiltered() {
        let all = CrashReports.parseAndroidCrashes(logcatCrash, package: nil)
        #expect(all.count == 2 && all[0].process == "com.other" && all[1].index == 2)
        let mine = CrashReports.parseAndroidCrashes(logcatCrash, package: "com.demo")
        #expect(mine.count == 1)
        #expect(mine[0].headline == "java.lang.IllegalStateException: cart empty")
        #expect(mine[0].frames == ["at com.demo.Cart.checkout(Cart.kt:42)", "at com.demo.Main.onClick(Main.kt:10)"])
        #expect(CrashReports.androidDetail(mine[0]).lines.contains("  at com.demo.Cart.checkout(Cart.kt:42)"))
    }
}

// MARK: Perf

@Suite struct PerfTests {
    @Test func xctraceCommands() {
        let c = Perf.xctraceRecord(template: .time, udid: "U", seconds: 10, output: "/t/a.trace", attach: "Demo", launchPath: nil)
        #expect(c.arguments == ["xctrace", "record", "--template", "Time Profiler", "--device", "U", "--time-limit", "10s", "--output", "/t/a.trace", "--no-prompt", "--attach", "Demo"])
        let l = Perf.xctraceRecord(template: .launch, udid: "U", seconds: 5, output: "/t/b.trace", attach: nil, launchPath: "/x/Demo.app")
        #expect(l.arguments.suffix(3) == ["--launch", "--", "/x/Demo.app"] && l.arguments.contains("App Launch"))
        #expect(Perf.xctraceTOC(trace: "/t/a.trace").arguments == ["xctrace", "export", "--input", "/t/a.trace", "--toc"])
        #expect(PerfTemplate.alloc.instrumentsName == "Allocations")
    }

    @Test func tocSummary() {
        let xml = """
        <?xml version="1.0"?><trace-toc><run number="1"><info><target><device name="iPhone 17 Pro"/><process name="Demo"/></target>
        <summary><duration>10.02</duration><template-name>Time Profiler</template-name></summary></info>
        <data><table schema="time-profile"/><table schema="time-sample"/></data></run></trace-toc>
        """
        let s = Perf.parseTOC(xml)
        #expect(s.template == "Time Profiler" && s.durationSeconds == 10.02 && s.processes == ["Demo"] && s.tables == ["time-profile", "time-sample"])
        let text = Perf.formatTraceSummary(s, path: "/t/a.trace", sizeBytes: 5_242_880, requestedSeconds: 10)
        #expect(text.contains("5 MB") && text.contains("not returned here"))
    }

    @Test func traceCleanupRemovesOnlyOldFiles() throws {
        let dir = NSTemporaryDirectory() + "traces-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let old = dir + "/old.trace", fresh = dir + "/fresh.pftrace"
        try "x".write(toFile: old, atomically: true, encoding: .utf8)
        try "y".write(toFile: fresh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-4 * 86400)], ofItemAtPath: old)
        #expect(TraceStore.cleanup(directory: dir) == ["old.trace"])
        #expect(FileManager.default.fileExists(atPath: fresh) && !FileManager.default.fileExists(atPath: old))
        #expect(TraceStore.defaultDirectory(home: "/h") == "/h/Library/Application Support/JoinerCode/traces")
    }

    @Test func androidParsers() {
        let gfx = "Total frames rendered: 500\nJanky frames: 25 (5.00%)\n50th percentile: 9ms\n90th percentile: 17ms\n95th percentile: 25ms\n99th percentile: 48ms"
        let g = Perf.parseGfxInfo(gfx)
        #expect(g.totalFrames == 500 && g.jankyFrames == 25 && g.jankyPercent == 5.0 && g.p50ms == 9 && g.p99ms == 48)
        #expect(Perf.parseMeminfoTotalKB("   TOTAL PSS:   123456            TOTAL RSS:   200000") == 123456)
        let t = Perf.parseStartW("Status: ok\nThisTime: 300\nTotalTime: 412\nWaitTime: 430")
        #expect(t.totalMs == 412 && t.waitMs == 430 && t.status == "ok")
        #expect(Perf.parseResolvedActivity("priority=0 preferredOrder=0\ncom.demo/.MainActivity") == "com.demo/.MainActivity")
        let c = Perf.perfettoCommand(serial: "e", seconds: 10, template: .time)
        #expect(Array(c.arguments.prefix(8)) == ["-s", "e", "shell", "perfetto", "-o", Perf.perfettoDevicePath, "-t", "10s"])
    }
}

// MARK: Store studio

@Suite struct StoreTests {
    @Test func localeArguments() {
        #expect(localeLaunchArguments("de-DE") == ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"])
        #expect(localeLaunchArguments("zh-Hans-CN") == ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"])
        #expect(localeLaunchArguments("fr") == ["-AppleLanguages", "(fr)", "-AppleLocale", "fr"])
    }

    @Test func planExpandsDeviceLocaleAppearanceScreen() throws {
        let json = """
        {"bundleId":"com.demo","devices":["iPhone 17 Pro","iPad Pro 13-inch (M5)"],"locales":["en-US","de-DE"],"appearances":["light","dark"],
         "screens":[{"name":"home","deepLink":"demo://home"},{"name":"cart","flow":".maestro/cart.yaml","launchArguments":["-seed","1"]}]}
        """
        let plan = try StoreCapturePlan.parse(json)
        let shots = plan.expand()
        #expect(shots.count == 2 * 2 * 2 * 2)
        #expect(shots[0].relativePath == "en-US/iPhone-17-Pro/01.png")
        #expect(shots[1].relativePath == "en-US/iPhone-17-Pro/02.png")
        #expect(shots[2].relativePath == "en-US/iPhone-17-Pro/01-dark.png")
        #expect(shots.contains { $0.relativePath == "de-DE/iPad-Pro-13-inch-M5/02.png" })
        #expect(shots[1].launchArguments == ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-seed", "1"])
        #expect(Set(shots.map(\.relativePath)).count == shots.count)
        #expect(StoreCapturePlan.statusBar.time == "9:41" && StoreCapturePlan.statusBar.cellularBars == 4)
    }

    @Test func planErrorsAreActionable() {
        #expect(throws: AppDevError.self) { try StoreCapturePlan.parse("[]") }
        #expect(throws: AppDevError.self) { try StoreCapturePlan.parse("{\"bundleId\":\"a\",\"devices\":[],\"screens\":[]}") }
        #expect(throws: AppDevError.self) { try StoreCapturePlan.parse("{\"bundleId\":\"a\",\"devices\":[\"d\"],\"screens\":[{}]}") }
    }

    @Test func deviceResolution() throws {
        #expect(try StoreDevice.resolve("iphone-6.9").canvas == PixelSize(1320, 2868))
        let d = try StoreDevice.resolve("iPhone 17 Pro")
        #expect(d.canvas == PixelSize(1206, 2622) && d.family == .iphone && d.cls?.id == "iphone-6.3")
        #expect(try StoreDevice.resolve("iPad Pro 13-inch (M5)").family == .ipad)
        #expect(throws: AppDevError.self) { try StoreDevice.resolve("Nokia 3310") }
    }

    @Test func layoutKeepsCaptionAboveScreenAndInsideCanvas() {
        let l = FrameLayout.compute(canvas: PixelSize(1320, 2868), image: PixelSize(1206, 2622), family: .iphone)
        #expect(l.caption.maxY < l.screen.y)
        #expect(l.caption.x >= 0 && l.caption.x + l.caption.width <= 1320)
        #expect(abs(l.screen.width - 0.8 * 1320) < 0.001)
        #expect(abs(l.screen.x * 2 + l.screen.width - 1320) < 0.001)
        #expect(abs(l.screen.height / l.screen.width - 2622.0 / 1206.0) < 0.001)
        #expect(l.screen.maxY > 2868)  // bleeds off the bottom on purpose
    }

    @Test func captionFitShrinksUntilItFits() {
        // Fake metric: each character is 0.5 em wide, lines wrap on width, line height is 1.2 em.
        let measure: (Double, Double) -> (width: Double, height: Double) = { size, maxW in
            let perLine = max(1, Int(maxW / (size * 0.5)))
            let chars = 40
            let lines = (chars + perLine - 1) / perLine
            return (min(maxW, Double(min(chars, perLine)) * size * 0.5), Double(lines) * size * 1.2)
        }
        let fit = CaptionFitter.fit(maxWidth: 1000, maxHeight: 200, maxSize: 100, minSize: 30, measure: measure)
        #expect(!fit.overflow && fit.fontSize < 100 && fit.fontSize >= 30 && fit.height <= 200)
        let tight = CaptionFitter.fit(maxWidth: 1000, maxHeight: 10, maxSize: 100, minSize: 30, measure: measure)
        #expect(tight.overflow && tight.fontSize == 30)
        let easy = CaptionFitter.fit(maxWidth: 10_000, maxHeight: 10_000, maxSize: 100, minSize: 30, measure: measure)
        #expect(easy.fontSize == 100 && !easy.overflow)
    }

    @Test func hexParsing() {
        #expect(StoreFrame.parseHex("#FF8000")?.r == 1.0)
        #expect(StoreFrame.parseHex("fff")?.b == 1.0)
        #expect(StoreFrame.parseHex("#12") == nil && StoreFrame.parseHex("zzzzzz") == nil)
    }

    func makePNG(_ w: Int, _ h: Int, to path: String) throws {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test func renderedFrameHasExactAppStoreSizeNoAlphaAndNoOverflowForShortCaption() throws {
        let dir = NSTemporaryDirectory() + "frame-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try makePNG(1206, 2622, to: dir + "/in.png")
        let dev = try StoreDevice.resolve("iphone-6.9")
        let r = try StoreFrame.render(screenshot: Data(contentsOf: URL(fileURLWithPath: dir + "/in.png")), caption: "Track every workout",
                                      backgroundHex: "#101820", device: dev, output: dir + "/out/framed.png")
        let data = try Data(contentsOf: URL(fileURLWithPath: r.outputPath))
        let info = try #require(ScreenshotSpec.pngInfo(data))
        #expect(info.size == PixelSize(1320, 2868) && !info.hasAlpha)
        #expect(!r.captionOverflow && r.fontSize > 0)
        #expect(ScreenshotSpec.validate(png: data).ok)
    }

    @Test func overflowingCaptionIsReportedAndStillRendered() throws {
        let dir = NSTemporaryDirectory() + "frame-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try makePNG(600, 1300, to: dir + "/in.png")
        let long = String(repeating: "Supercalifragilistic caption that keeps going ", count: 12)
        let r = try StoreFrame.render(screenshot: Data(contentsOf: URL(fileURLWithPath: dir + "/in.png")), caption: long,
                                      backgroundHex: "FFFFFF", device: try StoreDevice.resolve("iPhone 17 Pro"), output: dir + "/o.png")
        #expect(r.captionOverflow)
        #expect(r.notes.contains { $0.contains("does not fit") })
        #expect(FileManager.default.fileExists(atPath: r.outputPath))
    }

    @Test func badInputsThrow() {
        #expect(throws: AppDevError.self) { try StoreFrame.render(screenshot: Data("nope".utf8), caption: "x", backgroundHex: "#000000", device: try StoreDevice.resolve("iphone-6.9"), output: "/tmp/x.png") }
        #expect(throws: AppDevError.self) { try StoreFrame.render(screenshot: Data(), caption: "x", backgroundHex: "nothex", device: try StoreDevice.resolve("iphone-6.9"), output: "/tmp/x.png") }
    }

    @Test func appPreviewDurationAndFFmpegArgs() throws {
        #expect(try AppPreviewSpec.duration(start: 2, end: 22) == 20)
        #expect(throws: AppDevError.self) { try AppPreviewSpec.duration(start: 0, end: 10) }
        #expect(throws: AppDevError.self) { try AppPreviewSpec.duration(start: 0, end: 31) }
        #expect(throws: AppDevError.self) { try AppPreviewSpec.duration(start: 5, end: 5) }
        let size = try #require(AppPreviewSpec.size(for: StoreDevice.resolve("iphone-6.9"), landscape: false))
        let a = AppPreviewSpec.ffmpegArguments(input: "in.mov", output: "out.mp4", start: 2, duration: 20, size: size)
        let joined = a.joined(separator: " ")
        #expect(joined.contains("scale=886:1920:force_original_aspect_ratio=decrease,pad=886:1920"))
        #expect(joined.contains("fps=30") && joined.contains("libx264") && joined.contains("anullsrc=channel_layout=stereo") && joined.contains("-c:a aac"))
        #expect(a.last == "out.mp4")
        #expect(AppPreviewSpec.size(for: try StoreDevice.resolve("iphone-6.9"), landscape: true) == PixelSize(1920, 886))
    }
}

@Suite struct SimAppPIDTests {
    // Recorded from `xcrun simctl spawn <udid> launchctl list` on iOS 27.0.
    let list = "PID\tStatus\tLabel\n-\t0\tUIKitApplication:com.apple.Preferences[1a2b][rb-legacy]\n77620\t0\tUIKitApplication:com.joiner.sample[f5e7][rb-legacy]\n"
    @Test func findsRunningAppPID() {
        #expect(Perf.simAppPID(launchctlList: list, bundleID: "com.joiner.sample") == 77620)
        #expect(Perf.simAppPID(launchctlList: list, bundleID: "com.apple.Preferences") == nil)
        #expect(Perf.simAppPID(launchctlList: list, bundleID: "com.joiner") == nil)
    }
}
