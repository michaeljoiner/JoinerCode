import Foundation
import Synchronization
import Testing
import JoinerProtocol
@testable import JoinerAppDev

/// Another Mac, played by a folder: commands run here with `HOME` in it and made-up `xcrun`, `simslim`, `axe`,
/// `sysctl`, `memory_pressure` and `claude` first on PATH. No real simulator is ever touched.
struct FakeMac: BuildHostTransport {
    let home: URL
    var bin: URL { home.appending(path: "bin") }
    var state: URL { home.appending(path: "state") }
    static let phone = "11111111-2222-3333-4444-555555555555"
    static let tablet = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

    init(memoryGB: Int, slim: Bool = true) throws {
        home = URL(fileURLWithPath: "/private/tmp/jc-fakemac-\(UUID().uuidString.prefix(8))")
        for d in ["bin", "state", "support"] {
            try FileManager.default.createDirectory(at: home.appending(path: d), withIntermediateDirectories: true)
        }
        try tool("sysctl", "echo \(memoryGB * 1_073_741_824)")
        try tool("memory_pressure", "echo 'System-wide memory free percentage: 60%'")
        try tool("claude", "echo '2.1.354 (Claude Code)'")
        try tool("axe", #"echo "axe $*" >> "$S/calls"; [ "$1" = describe-ui ] && echo '[{"type":"Button","AXLabel":"Go","frame":{"x":1,"y":2,"width":30,"height":40}}]'; exit 0"#)
        if slim { try tool("simslim", #"echo "simslim $*" >> "$S/calls"; [ "$1" = on ] && touch "$S/booted-$2"; exit 0"#) }
        try tool("xcrun", #"""
        shift
        echo "simctl $*" >> "$S/calls"
        st() { if [ -e "$S/booted-$1" ]; then echo Booted; else echo Shutdown; fi; }
        P=\#(Self.phone); T=\#(Self.tablet)
        case "$1 $2" in
          "list -j") printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"udid":"%s","name":"iPhone 17","state":"%s","isAvailable":true},{"udid":"%s","name":"iPad (A16)","state":"%s","isAvailable":true}]},"runtimes":[],"devicetypes":[],"pairs":{}}' $P $(st $P) $T $(st $T);;
          "list devices") for d in "iPhone 17:$P" "iPad (A16):$T"; do s=$(st ${d##*:}); if [ "$3" = available ] || [ $s = Booted ]; then echo "    ${d%:*} (${d##*:}) ($s) "; fi; done;;
          "bootstatus "*) touch "$S/booted-$2";;
          "shutdown "*) rm -f "$S/booted-${2:?}";;
          "io "*) for f; do :; done
            case "$*" in
              *enumerate*) ;;
              *jpeg*) n=$(cat "$S/screen" 2>/dev/null || echo 0); printf 'JPEG%s\377\331' "$n" > "$f";;
              *) echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg== | /usr/bin/base64 -d > "$f";;
            esac;;
          "install "*) ls "$3" >> "$S/installed";;
        esac
        exit 0
        """#)
    }

    func tool(_ name: String, _ body: String) throws {
        let f = bin.appending(path: name)
        try Data("#!/bin/bash\nS='\(state.path)'\n\(body)\n".utf8).write(to: f)
        chmod(f.path, 0o755)
    }
    func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String] {
        ["/usr/bin/env", "HOME=" + home.path, "ZDOTDIR=" + home.path, "CLAUDE_CONFIG_DIR=", "JOINER_PLAIN_PATH=1", "PATH=" + bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin", "/bin/sh", "-c", commandLine]
    }
    func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String) { ([], absolutePath) }

    func service() throws -> BuildHostService {
        var f = BuildHostsFile()
        f.upsert(BuildHost(name: "mini", hostname: "mini.local"))
        let support = home.appending(path: "support")
        try f.write(to: BuildHostsFile.url(supportRoot: support))
        return BuildHostService(supportRoot: support, transport: self, localXcode: { ("27.1", "27A9275") })
    }
    func isBooted(_ udid: String) -> Bool { FileManager.default.fileExists(atPath: state.appending(path: "booted-" + udid).path) }
    func put(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: state.appending(path: name)) }
    func read(_ name: String) -> String { (try? String(contentsOf: state.appending(path: name), encoding: .utf8)) ?? "" }
    func remove() { try? FileManager.default.removeItem(at: home) }
}

@Suite struct RemoteSimsTests {
    private func ref(_ udid: String) throws -> RemoteSimRef { try #require(RemoteSimRef("mini/" + udid)) }

    @Test func refsNeedAHostAndAUdid() {
        #expect(RemoteSimRef(FakeMac.phone) == nil)
        #expect(RemoteSimRef("mini/../../x") == nil)
        #expect(RemoteSimRef("/" + FakeMac.phone) == nil)
        #expect(RemoteSimRef("mini/" + FakeMac.phone.lowercased())?.description == "mini/" + FakeMac.phone)
    }

    @Test func anEightGigabyteMacTakesOneSlimSimulator() async throws {
        let mac = try FakeMac(memoryGB: 8)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service())
        let phone = try ref(FakeMac.phone), tablet = try ref(FakeMac.tablet)

        let i = try await sims.boot(phone, session: "s1", label: "worker", keep: ["push"])
        #expect(i.name == "iPhone 17" && i.mode == "slim")
        #expect(mac.isBooted(FakeMac.phone))
        #expect(mac.read("calls").contains("simslim on \(FakeMac.phone) --except push"))
        let second = await #expect(throws: BuildHostError.self) { try await sims.boot(tablet, session: "s2", label: "other") }
        #expect(second?.message.contains("already has 1 simulator") == true, "\(second?.message ?? "")")
        let stock = await #expect(throws: BuildHostError.self) { try await sims.boot(tablet, session: "s2", label: "other", mode: "stock") }
        #expect(stock?.message.contains("only a slim simulator fits") == true)
        // Another agent can't act on it, and its end leaves it alone.
        await #expect(throws: BuildHostError.self) { try await sims.use(phone, session: "s2") }
        await sims.sessionEnded("s2")
        #expect(mac.isBooted(FakeMac.phone))
        await sims.sessionEnded("s1")
        #expect(!mac.isBooted(FakeMac.phone))
        #expect(await sims.running().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mac.home.appending(path: "JoinerBuilds/.joiner-sims/\(FakeMac.phone)").path))
    }

    @Test func aSmallMacWithoutSimslimOrDuringABuildIsRefused() async throws {
        let mac = try FakeMac(memoryGB: 8, slim: false)
        defer { mac.remove() }
        let e = await #expect(throws: BuildHostError.self) { try await RemoteSims(service: mac.service()).boot(self.ref(FakeMac.phone), session: nil, label: "x") }
        #expect(e?.message.contains("install simslim") == true)

        let busy = try FakeMac(memoryGB: 8)
        defer { busy.remove() }
        let service = try busy.service()
        let host = try #require(service.hosts().first)
        let lock = try await service.acquireLock(host, os: .mac, root: host.resolvedRemoteRoot, label: "xcodebuild App", say: { _ in })
        defer { lock.cancel(grace: .seconds(2)) }
        let b = await #expect(throws: BuildHostError.self) { try await RemoteSims(service: service).boot(self.ref(FakeMac.phone), session: nil, label: "x") }
        #expect(b?.message.contains("is running xcodebuild App") == true, "\(b?.message ?? "")")
    }

    @Test func aSimulatorThePersonThereBootedIsLeftAlone() async throws {
        let mac = try FakeMac(memoryGB: 24)
        defer { mac.remove() }
        try mac.put("booted-" + FakeMac.phone, "")
        let sims = RemoteSims(service: try mac.service())
        let e = await #expect(throws: BuildHostError.self) { try await sims.boot(self.ref(FakeMac.phone), session: nil, label: "x") }
        #expect(e?.message.contains("already booted") == true)
        #expect(mac.isBooted(FakeMac.phone))
        // Commands need a holder too.
        let r = try await sims.runner(for: try ref(FakeMac.phone)).run(CommandSpec("xcrun", ["simctl", "shutdown", FakeMac.phone]))
        #expect(r.exitCode == RemoteSimScripts.notHeldExit)
        #expect(mac.isBooted(FakeMac.phone))
    }

    @Test func toolsWorkThroughTheRunner() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service())
        let list = try await sims.list(host: nil)
        #expect(list.first?.memoryGB == 16 && list.first?.hasAXe == true && list.first?.sims?.devices.count == 2, "\(list.first?.problem ?? "")")
        _ = try await sims.boot(try ref(FakeMac.phone), session: nil, label: "app")
        let runner = try sims.runner(for: try ref(FakeMac.phone))
        let simctl = Simctl(runner: runner, gate: OpenGate())
        #expect(try await simctl.screenshot(FakeMac.phone).starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let tree = try await SimulatorUI(runner: runner).describeUI(FakeMac.phone)
        #expect(tree.first?.label == "Go")
        try await SimulatorUI(runner: runner).type(FakeMac.phone, text: "it's $HOME `x`")
        #expect(mac.read("calls").contains("axe type -- it's $HOME `x` --udid"))
        let app = mac.home.appending(path: "My App.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: app.appending(path: "Info.plist"))
        try await simctl.install(FakeMac.phone, appPath: app.path)
        #expect(mac.read("installed").contains("Info.plist"))
        await #expect(throws: AppDevError.self) { try await runner.run(CommandSpec("xcodebuild", ["-version"])) }
        try await sims.shutdown(try ref(FakeMac.phone), session: nil)
        #expect(!mac.isBooted(FakeMac.phone))
    }

    @Test func framesAreTheNewestAndOnlyOnDemand() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service())
        _ = try await sims.boot(try ref(FakeMac.phone), session: nil, label: "app")
        func shots() -> Int { mac.read("calls").components(separatedBy: "type=jpeg").count - 1 }
        try mac.put("screen", "1")
        let frames = try await sims.frames(try ref(FakeMac.phone), session: nil)
        try await Task.sleep(for: .milliseconds(400))
        #expect(shots() == 0, "nothing is captured before a viewer asks")
        let first = await frames.next()
        #expect(first?.starts(with: Data("JPEG1".utf8)) == true)
        try mac.put("screen", "2")
        #expect(await frames.next()?.starts(with: Data("JPEG2".utf8)) == true)
        frames.close()
        #expect(await frames.next() == nil)
        try await Task.sleep(for: .seconds(1.5))
        let n = shots()
        try await Task.sleep(for: .seconds(1.5))
        #expect(shots() == n, "a closed view stops capturing")
        await sims.sessionEnded("none")
        try await sims.shutdown(try ref(FakeMac.phone), session: nil)
    }

    @Test func framesSplitAcrossChunksAreJoined() {
        var b = Data("F 3\nab".utf8)
        #expect(RemoteSimFrames.takeFrame(&b) == nil)
        b.append(Data("cF 2\nxy".utf8))
        #expect(RemoteSimFrames.takeFrame(&b) == Data("abc".utf8))
        #expect(RemoteSimFrames.takeFrame(&b) == Data("xy".utf8))
        #expect(b.isEmpty)
    }

    @Test func anUnusedSimulatorShutsDown() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service(), idleAfter: 0.5)
        _ = try await sims.boot(try ref(FakeMac.phone), session: nil, label: "app")
        for _ in 0..<80 where mac.isBooted(FakeMac.phone) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!mac.isBooted(FakeMac.phone))
    }
}

@Suite struct RemoteSimViewerTests {
    @Test func aWatchedSimulatorIsNotUnused() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service(), idleAfter: 1)
        let ref = try #require(RemoteSimRef("mini/" + FakeMac.phone))
        let lists = Mutex<[Int]>([])
        await sims.observe { l in lists.withLock { $0.append(l.count) } }
        _ = try await sims.boot(ref, session: nil, label: "app")
        let frames = try await sims.frames(ref, session: nil)
        #expect(await frames.next() != nil)
        try await Task.sleep(for: .seconds(3))
        #expect(mac.isBooted(FakeMac.phone), "someone is looking at it")
        frames.close()
        for _ in 0..<100 where mac.isBooted(FakeMac.phone) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!mac.isBooted(FakeMac.phone))
        #expect(lists.withLock { $0 } == [0, 1, 0])
    }

    @Test func shuttingDownEndsTheView() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let sims = RemoteSims(service: try mac.service())
        let ref = try #require(RemoteSimRef("mini/" + FakeMac.phone))
        _ = try await sims.boot(ref, session: nil, label: "app")
        let frames = try await sims.frames(ref, session: nil)
        #expect(await frames.next() != nil)
        try await sims.shutdown(ref, session: nil)
        #expect(await frames.next() == nil)
    }
}

@Suite struct CompilationCacheTests {
    private func folder() throws -> URL {
        let u = URL(fileURLWithPath: "/private/tmp/jc-cc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: u.appending(path: ".joiner"), withIntermediateDirectories: true)
        return u
    }

    @Test func addedOnlyWhenNobodyDecided() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let roomy: UInt64 = 100 << 30
        func args(_ config: String? = "Debug", _ existing: [String] = [], free: UInt64? = nil, env: [String: String] = [:]) -> [String] {
            CompilationCache.localArguments(configuration: config, existing: existing, projectFolders: [dir.path], folder: dir,
                                            freeBytes: free ?? roomy, environment: env)
        }
        #expect(args().contains("COMPILATION_CACHE_ENABLE_CACHING_DEFAULT=YES"))
        #expect(args().contains("COMPILATION_CACHE_LIMIT_SIZE=5G"))
        #expect(args("Release").isEmpty)
        #expect(args("Debug", ["COMPILATION_CACHE_ENABLE_CACHING=NO"]).isEmpty)
        #expect(args(free: 1 << 30).isEmpty)
        #expect(args(env: ["XCODE_XCCONFIG_FILE": "/x"]).isEmpty)
        try Data().write(to: dir.appending(path: CompilationCache.optOutFile))
        #expect(args().isEmpty)
        #expect(CompilationCache.remoteMode("shell", os: .mac, command: "xcodebuild", projectRoot: dir) == "shell")
    }

    @Test func aBuildMacGetsTheSettingsThroughTheEnvironment() async throws {
        let mac = try FakeMac(memoryGB: 16)
        defer { mac.remove() }
        let mirror = mac.home.appending(path: "JoinerBuilds/app")
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        let host = BuildHost(name: "mini", hostname: "mini.local")
        func run(_ mode: String, _ words: [String]) async throws -> String {
            let inv = HostScripts.invocation(.mac, .run, ["~/JoinerBuilds", "app", ".", mode] + words)
            let r = try await RemoteCommand.run(try mac.shellArgv(host, commandLine: inv.commandLine), input: .holdOpen, timeout: .seconds(20))
            #expect(r.exitCode == 0, "\(r.stderrText)")
            return r.stdoutText
        }
        let text = try await run("shell-cc", ["cat \"$XCODE_XCCONFIG_FILE\""])
        #expect(text.contains("COMPILATION_CACHE_ENABLE_CACHING_DEFAULT[config=Debug] = YES\n"))
        #expect(text.contains("COMPILATION_CACHE_CAS_PATH = \(mac.home.path)/JoinerBuilds/.joiner-cache/CompilationCache\n"))
        #expect(try await run("argv-cc", ["printenv", "XCODE_XCCONFIG_FILE"]).contains(".joiner-cache/xcode.xcconfig"))
        #expect(try await run("shell", ["echo \"[$XCODE_XCCONFIG_FILE]\""]) == "[]\n")
    }
}
