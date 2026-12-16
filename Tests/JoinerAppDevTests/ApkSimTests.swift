import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct ApkSimTests {
    /// Trimmed from `ctl <instance> dump-views` on JoinerCode's own Android app with its pairing dialog open.
    static let views = #"""
    {"display":{"width":1080,"height":2400,"densityDpi":420,"rotation":0},
     "windows":[
      {"title":"com.joinercode.android/com.joinercode.android.MainActivity","frame":[0,0,1080,2400],
       "root":{"class":"com.android.internal.policy.DecorView","id":null,"resourceId":null,"bounds":[0,0,1080,2400],
               "visibility":"VISIBLE","shown":true,"clickable":false,"enabled":true,"children":[
         {"class":"android.widget.TextView","bounds":[147,126,933,212],"visibility":"VISIBLE","shown":true,
          "text":"Pair with your computer","virtual":true},
         {"class":"android.view.View","bounds":[332,596,749,722],"visibility":"VISIBLE","shown":true,"children":[
           {"class":"android.widget.TextView","bounds":[364,634,717,683],"visibility":"VISIBLE","shown":true,"text":"Paste pairing code"},
           {"class":"android.widget.Button","bounds":[332,606,749,711],"visibility":"VISIBLE","shown":true,"clickable":true}]},
         {"class":"android.view.ViewStub","bounds":[0,0,0,0],"visibility":"GONE","shown":false}]}},
      {"title":"com.joinercode.android/android.app.Dialog","frame":[120,822,960,1578],
       "root":{"class":"android.widget.FrameLayout","bounds":[120,822,960,1578],"visibility":"VISIBLE","shown":true,"children":[
         {"class":"android.widget.EditText","resourceId":"pairing_field","bounds":[183,1032,897,1178],"visibility":"VISIBLE",
          "shown":true,"clickable":true,"contentDescription":"Pairing code"},
         {"class":"android.widget.Button","bounds":[560,1400,720,1500],"visibility":"VISIBLE","shown":true,"clickable":true,
          "enabled":false,"text":"Pair"}]}}]}
    """#

    @Test func viewsBecomeAndroidNodesPerWindow() throws {
        let roots = try ApkSimViews.parse(Data(Self.views.utf8))
        #expect(roots.count == 2)
        let all = roots.flatMap(\.flattened)
        #expect(all.allSatisfy { $0.package == "com.joinercode.android" })
        #expect(!all.contains { $0.className.hasSuffix("ViewStub") })   // GONE views are dropped
        let title = try #require(all.first { $0.text == "Pair with your computer" })
        #expect(title.bounds == UIFrame(x: 147, y: 126, width: 786, height: 86))
        let field = try #require(all.first { $0.resourceID == "pairing_field" })
        #expect(field.contentDescription == "Pairing code" && field.clickable)
        let pair = try #require(all.first { $0.text == "Pair" })
        #expect(!pair.enabled)
    }

    @Test func viewsFeedTheSharedUITree() throws {
        let roots = try ApkSimViews.parse(Data(Self.views.utf8))
        let snap = UITreeBuilder.build(android: roots, device: "apksim:com.joinercode.android", interactiveOnly: false)
        #expect(snap.elements.contains { $0.label == "Paste pairing code" })
    }

    @Test func badJSONIsAParseError() {
        #expect(throws: AppDevError.self) { try ApkSimViews.parse(Data("not json".utf8)) }
    }

    @Test func serialsAndInstances() {
        #expect(ApkSim.isApkSim("apksim:com.example.app"))
        #expect(!ApkSim.isApkSim("emulator-5554"))
        #expect(ApkSim.instance(of: "apksim:com.example.app") == "com.example.app")
        #expect(ApkSim.isValidInstance("com.example.app_2"))
        for bad in ["", "-x", ".hidden", "a/b", "a b", "$(x)", String(repeating: "a", count: 200)] {
            #expect(!ApkSim.isValidInstance(bad), "\(bad)")
        }
        #expect(AdbDevice(serial: "apksim:com.x", state: "device").isEmulator)
        #expect(AdbDevice(serial: "apksim:com.x", state: "device").isApkSim)
    }

    @Test func keyNamesDropTheKeycodePrefix() {
        #expect(ApkSim.keyName("KEYCODE_BACK") == "BACK")
        #expect(ApkSim.keyName("enter") == "ENTER")
        #expect(ApkSim.keyName("67") == "67")
    }

    @Test func adbRoutesApkSimSerialsToDroidsim() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "ok") }
        let adb = Adb(runner: runner)
        try await adb.tap("apksim:com.x", x: 10, y: 20)
        try await adb.keyEvent("apksim:com.x", "KEYCODE_BACK")
        try await adb.text("apksim:com.x", "héllo world")
        try await adb.tap("emulator-5554", x: 1, y: 2)
        let calls = runner.calls
        #expect(calls[0].executable == "android")
        #expect(calls[0].arguments == ["apksim", "--", "input", "--instance", "com.x", "tap", "10", "20"])
        #expect(calls[0].environment["ANDROID_CLI_APKSIM"] == "1")
        #expect(calls[1].arguments.suffix(2) == ["key", "BACK"])
        #expect(calls[2].arguments.suffix(2) == ["text", "héllo world"])   // no adb %s escaping
        #expect(calls[3].executable == "adb")
    }

    @Test func notRunningIsAClearError() async {
        let runner = FakeRunner { _ in CommandResult(exitCode: 3, out: "", err: "not running") }
        await #expect(throws: AppDevError.self) { try await ApkSim(runner: runner).tap("apksim:com.x", x: 1, y: 1) }
    }

    @Test func runningInstancesNeedALiveSocket() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apksim-\(UUID().uuidString.prefix(8))").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        // A stale socket file (droidsim leaves one when the app exits) and a live listener.
        for name in ["stale", "live"] { try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: root + "/stale/control.sock", contents: nil)
        let fd = try Self.listen(at: root + "/live/control.sock")
        defer { close(fd) }
        #expect(ApkSim.runningInstances(root: root) == ["live"])
        #expect(ApkSim.devices(root: root).map(\.serial) == ["apksim:live"])
    }

    @Test func aRunningPackageIsRefusedAtOnceInsteadOfWaitedFor() async throws {
        let root = "/tmp/jc-as-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/com.x.app", withIntermediateDirectories: true)
        let fd = try Self.listen(at: root + "/com.x.app/control.sock")
        let apk = root + "/app.apk"
        FileManager.default.createFile(atPath: apk, contents: Data())
        let runner = FakeRunner { _ in CommandResult() }
        await #expect(throws: AppDevError.self) {
            _ = try await ApkSim(runner: runner).start(apkPath: apk, package: "com.x.app", root: root)
        }
        #expect(runner.calls.isEmpty)
        #expect(await !ApkSim.waitUntilGone("com.x.app", within: 0.3, root: root))
        close(fd)
        #expect(await ApkSim.waitUntilGone("com.x.app", within: 2, root: root))
    }

    @Test func packageNameUsesTheNewestBuildTools() async throws {
        let sdk = NSTemporaryDirectory() + "jc-sdk-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: sdk) }
        for v in ["9.0.0", "36.0.0"] {
            try FileManager.default.createDirectory(atPath: sdk + "/build-tools/" + v, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: sdk + "/build-tools/\(v)/aapt2", contents: Data(), attributes: [.posixPermissions: 0o755])
        }
        let runner = FakeRunner { _ in CommandResult(out: "com.x.app\n") }
        #expect(await ApkSim(runner: runner).packageName(apkPath: "/a.apk", sdkPath: sdk) == "com.x.app")
        #expect(runner.calls.first?.executable == sdk + "/build-tools/36.0.0/aapt2")
        #expect(await ApkSim(runner: runner).packageName(apkPath: "/a.apk", sdkPath: "/none") == nil)
        let bad = FakeRunner { _ in CommandResult(out: "not a package; rm\n") }
        #expect(await ApkSim(runner: bad).packageName(apkPath: "/a.apk", sdkPath: sdk) == nil)
    }

    @Test func anEndedRunIsForgottenUnlessStartedAgain() async {
        let runs = ApkSimRuns()
        let p = FakeRunning()
        await runs.add("apksim:a", process: p, owner: "s1")
        await runs.ended("apksim:a", pid: p.pid &+ 1)
        #expect(await runs.owner("apksim:a") == "s1")
        await runs.ended("apksim:a", pid: p.pid)
        #expect(await runs.isEmpty)
    }

    @Test func apkSimRunsTracksLastUseAndIdle() async throws {
        let runs = ApkSimRuns()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        #expect(await runs.isEmpty)
        await runs.add("apksim:a", process: FakeRunning(), owner: "s1", at: t0)
        await runs.add("apksim:b", process: FakeRunning(), owner: "s2", at: t0)
        #expect(await !runs.isEmpty)
        #expect(await runs.lastUsed("apksim:a") == t0)

        let early = await runs.idle(for: .seconds(600), now: t0.addingTimeInterval(100))
        #expect(early.expired.isEmpty)
        let earlyNext = try #require(early.next)
        #expect(earlyNext >= .seconds(499) && earlyNext <= .seconds(501))

        await runs.touch("apksim:a", at: t0.addingTimeInterval(300))
        await runs.touch("apksim:unknown", at: t0.addingTimeInterval(300))
        #expect(await runs.lastUsed("apksim:unknown") == nil)

        let mid = await runs.idle(for: .seconds(600), now: t0.addingTimeInterval(601))
        #expect(mid.expired == ["apksim:b"])
        let midNext = try #require(mid.next)
        #expect(midNext >= .seconds(298) && midNext <= .seconds(300))

        let late = await runs.idle(for: .seconds(600), now: t0.addingTimeInterval(901))
        #expect(late.expired == ["apksim:a", "apksim:b"])
        #expect(late.next == nil)
    }

    @Test func apkSimRunsTakeOwnedRemovesOnlyMatchingSession() async {
        let runs = ApkSimRuns()
        let p1 = FakeRunning(), p2 = FakeRunning(), p3 = FakeRunning(), p4 = FakeRunning()
        await runs.add("apksim:one", process: p1, owner: "s1")
        await runs.add("apksim:two", process: p2, owner: "s1")
        await runs.add("apksim:other", process: p3, owner: "s2")
        await runs.add("apksim:unowned", process: p4, owner: nil)

        let taken = await runs.takeOwned(by: "s1")
        #expect(taken.map(\.serial) == ["apksim:one", "apksim:two"])
        #expect(await runs.owner("apksim:one") == nil)
        #expect(await runs.owner("apksim:two") == nil)
        #expect(await runs.owner("apksim:other") == "s2")
        #expect(await runs.takeOwned(by: "s1").isEmpty)
        #expect(await runs.remove("apksim:unowned") != nil)
    }

    @Test func adbApkSimCallTouchesLastUsed() async throws {
        let serial = "apksim:touch-\(UUID().uuidString.prefix(8))"
        let old = Date(timeIntervalSince1970: 1_000)
        await ApkSimRuns.shared.add(serial, process: FakeRunning(), owner: "s1", at: old)
        let runner = FakeRunner { _ in CommandResult(out: "ok") }
        do {
            try await Adb(runner: runner).tap(serial, x: 5, y: 6)
            let updated = try #require(await ApkSimRuns.shared.lastUsed(serial))
            #expect(updated > old)
        } catch {
            _ = await ApkSimRuns.shared.remove(serial)
            throw error
        }
        _ = await ApkSimRuns.shared.remove(serial)
    }

    static func listen(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
        guard ok, Darwin.listen(fd, 16) == 0 else { close(fd); throw AppDevError.invalid("could not listen at \(path)") }
        return fd
    }
}

/// Runs a real APK under apksim through `Adb`, as the emu and ui tools do. Needs the Android CLI.
/// JOINER_LIVE_APKSIM=/path/to/app.apk swift test --filter ApkSimLiveTests
@Suite(.serialized) struct ApkSimLiveTests {
    static let apk = ProcessInfo.processInfo.environment["JOINER_LIVE_APKSIM"]

    @Test(.enabled(if: apk != nil)) func startDriveAndStop() async throws {
        let runner = ProcessRunner()
        let sim = ApkSim(runner: runner), adb = Adb(runner: runner)
        let (serial, process) = try await sim.start(apkPath: try #require(Self.apk), options: .init(instance: "joiner-live-test", fresh: true))
        do {
            #expect(try await adb.devices().contains { $0.serial == serial && $0.isEmulator })
            var nodes: [AndroidNode] = []
            for _ in 0..<40 {   // the first frame takes a moment after the socket opens
                nodes = try await adb.dumpUI(serial).flatMap(\.flattened)
                if nodes.contains(where: { !$0.text.isEmpty }) { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            #expect(nodes.contains { !$0.text.isEmpty })
            let png = try await adb.screenshot(serial)
            #expect(png.count > 1000)
            if let target = nodes.first(where: { $0.text == "Paste pairing code" }), let c = target.bounds?.center {
                try await adb.tap(serial, x: Int(c.x), y: Int(c.y))
                try await Task.sleep(for: .seconds(1))
                #expect(try await adb.dumpUI(serial).count >= 2)   // the dialog is a second window
                try await adb.keyEvent(serial, "KEYCODE_BACK")
            }
        } catch { try? await sim.quit(serial); process.terminate(); throw error }
        try await sim.quit(serial)
        _ = await process.wait()
        #expect(!ApkSim.runningInstances().contains("joiner-live-test"))
    }
}
