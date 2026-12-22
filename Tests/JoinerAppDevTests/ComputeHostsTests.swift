import Foundation
import Testing
import JoinerProtocol
@testable import JoinerAppDev

/// Build computers beyond Macs: Windows paths, the tar sync plan, Windows and Linux probe parsing, job
/// logs, routing verdicts, and the Linux scripts with tar sync run over loopback (this Mac standing in).
@Suite(.timeLimit(.minutes(2))) struct ComputeHostsTests {
    // MARK: Paths

    @Test func windowsFoldersAreAcceptedOnWindowsHostsOnly() {
        #expect(BuildHost.isValidRemoteRoot(#"C:\JoinerBuilds"#, windows: true))
        #expect(BuildHost.isValidRemoteRoot("D:/work/builds", windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\JoinerBuilds"#, windows: false))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\a\..\b"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\a b;rm"#, windows: true))
        #expect(BuildHost.isValidRemoteRoot("~/JoinerBuilds", windows: true))
        var h = BuildHost(name: "pc", hostname: "winpc", remoteRoot: #"C:\JoinerBuilds"#)
        h.os = "windows"
        #expect(h.validationProblem == nil)
        h.os = "mac"
        #expect(h.validationProblem != nil)
    }

    // MARK: Tar sync plan

    @Test func tarPlanSendsOnlyWhatChanged() {
        let old = TarSync.parseManifest(["a\t1\t10", "b\t2\t20", "gone\t3\t30", "bare"])
        let new: [(path: String, entry: TarSync.Entry)] = [
            ("a", .init(size: 1, mtime: 10)), ("b", .init(size: 2, mtime: 21)), ("c", .init(size: 5, mtime: 1)), ("bare", .init(size: 4, mtime: 4))]
        let plan = TarSync.plan(old: old, new: new)
        #expect(plan.changed == ["b", "c", "bare"])
        #expect(plan.deleted == ["gone"])
        #expect(plan.bytes == 11)
        #expect(plan.unchangedCount == 1)
        #expect(plan.manifest == "a\t1\t10\nb\t2\t21\nc\t5\t1\nbare\t4\t4\n")
        #expect(!TarSync.isCarryable("a\tb") && TarSync.isCarryable("dir/a b.txt"))
    }

    // MARK: Probe parsing

    static let windowsProbe = """
    @@home
    C:\\Users\\kim
    @@lock
    @@os
    windows
    10.0.26100
    @@cpu
    count=16
    loadpct=12
    @@mem
    MemTotal: 33554432 kB
    MemAvailable: 16777216 kB
    @@df
    free_bytes=214748364800
    @@batt
    @@tools
    dotnet=8.0.404
    cargo=cargo 1.84.0 (abc 2025-01-01)
    node=v22.1.0
    @@shell
    pwsh
    @@end
    """

    @Test func parsesAWindowsProbe() {
        let h = BuildHostHealthParser.parse(name: "pc", output: Self.windowsProbe)
        #expect(h.reachable && h.os == "windows" && h.osVersion == "10.0.26100")
        #expect(h.cpuCount == 16 && h.cpuLoadPercent == 12)
        #expect(h.memoryFreePercent == 50 && h.memoryTotalBytes == 33_554_432 * 1024)
        #expect(h.freeDiskBytes == 214_748_364_800)
        #expect(h.tools?["dotnet"] == "8.0.404" && h.tools?["cargo"] == "1.84.0" && h.tools?["node"] == "22.1.0")
        #expect(h.xcodeVersion == nil && h.warnings.isEmpty)
        #expect(h.summary.contains("Windows 10.0.26100") && h.summary.contains("dotnet"))
        #expect(!h.summary.contains("Xcode"))
    }

    @Test func parsesALinuxProbe() {
        let out = """
        @@home
        /home/mike
        @@lock
        pid=4242
        since=1763500000
        label=cargo build
        @@os
        linux
        24.04
        @@cpu
        count=8
        load1=2.00
        @@mem
        MemTotal:       16000000 kB
        MemAvailable:    4000000 kB
        @@df
        Filesystem 1K-blocks Used Available Use% Mounted on
        /dev/sda1 100000000 40000000 60000000 40% /
        @@tools
        cargo=cargo 1.84.0
        @@mirror
        2048
        @@end
        """
        let h = BuildHostHealthParser.parse(name: "box", output: out)
        #expect(h.os == "linux" && h.cpuCount == 8 && h.cpuLoadPercent == 25)
        #expect(h.busyWith == "cargo build" && h.memoryFreePercent == 25)
        #expect(h.freeDiskBytes == 60_000_000 * 1024 && h.mirrorBytes == 2048 * 1024)
    }

    // MARK: Jobs and logs

    @Test func jobLogsChunkWithoutSplittingCharacters() throws {
        let dir = try BuildHostsTests.tempDir("jobs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = RemoteJobCenter(directory: dir)
        let j = c.begin(host: "pc", projectID: nil, sessionID: nil, sessionTitle: nil, label: "l", command: "c", cwd: ".")
        c.append(j.id, Data("one\n".utf8))
        c.append(j.id, Data("two ✅\n".utf8))
        let all = try #require(c.log(j.id, fromByte: 0))
        #expect(all.text == "one\ntwo ✅\n" && !all.done)
        let from = try #require(c.log(j.id, fromByte: all.nextByte))
        #expect(from.text.isEmpty && from.nextByte == all.nextByte)
        c.update(j.id) { $0.phase = .succeeded }
        #expect(c.log(j.id, fromByte: 0)?.done == true)
        #expect(c.job(j.id)?.tail?.contains("two") == true)
        #expect(c.log("nope", fromByte: 0) == nil)
        var cut = Data("a✅".utf8); cut.removeLast()
        RemoteJobCenter.trimPartialUTF8(&cut)
        #expect(String(decoding: cut, as: UTF8.self) == "a")
    }

    @Test func jobsSurviveARestartAndUnfinishedOnesFail() throws {
        let dir = try BuildHostsTests.tempDir("jobs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = RemoteJobCenter(directory: dir)
        let done = c.begin(host: "pc", projectID: nil, sessionID: nil, sessionTitle: nil, label: "a", command: "a", cwd: ".")
        c.update(done.id) { $0.phase = .succeeded }
        let live = c.begin(host: "pc", projectID: nil, sessionID: nil, sessionTitle: nil, label: "b", command: "b", cwd: ".")
        c.update(live.id) { $0.phase = .running }
        c.flush()
        let again = RemoteJobCenter(directory: dir)
        #expect(again.job(done.id)?.phase == .succeeded)
        #expect(again.job(live.id)?.phase == .failed)
        #expect(again.jobs().count == 2)
    }

    @Test func onlyTheLastHundredJobsAreKept() throws {
        let dir = try BuildHostsTests.tempDir("jobs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = RemoteJobCenter(directory: dir)
        for i in 0..<105 {
            let j = c.begin(host: "pc", projectID: nil, sessionID: nil, sessionTitle: nil, label: "\(i)", command: "c", cwd: ".")
            c.update(j.id) { $0.phase = .succeeded }
        }
        #expect(c.jobs().count == RemoteJobCenter.keep)
    }

    // MARK: Windows exit codes

    @Test func exitMarkerIsStrippedEvenWhenSplitAcrossChunks() {
        final class Sink: @unchecked Sendable { let lock = NSLock(); var out = Data(); var err = Data() }
        let all = Data("hello\n".utf8) + Data([1]) + Data("JC-EXIT:7".utf8) + Data([1, 10])
        for cut in 0...all.count {
            let m = ExitMarker(), sink = Sink()
            let w = m.wrap { d, isOut in sink.lock.lock(); if isOut { sink.out += d } else { sink.err += d }; sink.lock.unlock() }
            w(all.prefix(cut), true); w(all.dropFirst(cut), true)
            let code = m.finish { d, _ in sink.out += d }
            #expect(code == 7, "cut \(cut)")
            #expect(String(decoding: sink.out, as: UTF8.self) == "hello\n", "cut \(cut)")
        }
        // No marker: nothing is lost, even a lone control byte at the end.
        let m = ExitMarker(), sink = Sink()
        let w = m.wrap { d, _ in sink.out += d }
        w(Data("a".utf8) + Data([1]), true)
        #expect(m.finish { d, _ in sink.out += d } == nil)
        #expect(sink.out == Data("a".utf8) + Data([1]))
    }

    // MARK: Routing

    private static func candidate(_ name: String, os: String = "mac", idle: Bool = true, tools: [String: String] = [:]) -> (host: BuildHost, health: BuildHostHealth) {
        var host = BuildHost(name: name, hostname: name, remoteRoot: "~/JoinerBuilds")
        host.os = os
        var health = BuildHostHealth(name: name, reachable: true, xcodeVersion: os == "mac" ? "27.1" : nil, os: os, tools: tools)
        if !idle { health.busyWith = "other" }
        return (host, health)
    }

    @Test func routingModesPickHostsThatCanRunTheCommand() {
        let mac = Self.candidate("mini"), pc = Self.candidate("winpc", os: "windows", tools: ["dotnet": "8"])
        let xcode = "xcodebuild -scheme App build", dotnet = "dotnet build"
        func v(_ mode: BuildRouting.Mode, _ cmd: String, host: String? = nil, _ c: [(host: BuildHost, health: BuildHostHealth)]) -> BuildHostRouting.Verdict {
            BuildHostRouting.verdict(routing: BuildRouting(mode: mode, host: host), command: cmd, candidates: c)
        }
        #expect(v(.local, xcode, [mac, pc]) == .none)
        #expect(v(.offer, xcode, [mac, pc]) == .offerWhenBusy)
        #expect(v(.prefer, xcode, [mac, pc]) == .sendTo(host: "mini", waits: false))
        #expect(v(.prefer, dotnet, [mac, pc]) == .sendTo(host: "winpc", waits: false))
        #expect(v(.prefer, xcode, [pc]) == .none)                       // no Xcode on Windows
        #expect(v(.always, dotnet, host: "winpc", [mac, pc]) == .sendTo(host: "winpc", waits: false))
        #expect(v(.always, xcode, [Self.candidate("mini", idle: false)]) == .sendTo(host: "mini", waits: true))
        #expect(v(.always, "xcodebuild archive -scheme App", [mac]) == .none)                 // stays here
    }

    @Test func gradleGoesOnlyToHostsKnownToHaveJavaAndTheAndroidSDK() {
        let mac = Self.candidate("mini")
        let pc = Self.candidate("desktop", os: "windows", tools: ["java": "found", "android": "found"])
        let noSDK = Self.candidate("box", os: "linux", tools: ["java": "found"])
        var unread = Self.candidate("new", os: "windows")
        unread.health.tools = nil
        let build = "./gradlew :app:assembleDebug"
        func v(_ cmd: String, _ c: [(host: BuildHost, health: BuildHostHealth)]) -> BuildHostRouting.Verdict {
            BuildHostRouting.verdict(routing: BuildRouting(mode: .prefer), command: cmd, candidates: c)
        }
        #expect(v(build, [mac, noSDK, unread, pc]) == .sendTo(host: "desktop", waits: false))
        #expect(v(build, [mac, noSDK, unread]) == .none)
        #expect(BuildHostRouting.cannotRunReason(build, host: noSDK.host, health: noSDK.health) == "box has no Android SDK set up")
        // Installing on or testing against a device needs the device, which is here.
        #expect(BuildHostRouting.staysLocalReason("./gradlew :app:installDebug") != nil)
        #expect(BuildHostRouting.staysLocalReason("./gradlew connectedAndroidTest") != nil)
        #expect(v("./gradlew installDebug", [pc]) == .none)
    }

    @Test func localPropertiesIsNeverCopied() {
        let root = FileManager.default.temporaryDirectory.appending(path: "lp-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root.appending(path: "app"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for f in ["local.properties", "app/local.properties", "build.gradle.kts"] { FileManager.default.createFile(atPath: root.appending(path: f).path, contents: Data()) }
        let list = ProjectMirror.filter(["local.properties", "app/local.properties", "build.gradle.kts"], root: root, fromGit: true)
        #expect(list.paths == ["build.gradle.kts"])
    }

    // MARK: Linux scripts and tar sync, over loopback

    @Test func tarSyncOnALinuxHostSendsChangesAndDeletes() async throws {
        setenv("JOINER_REMOTE_FORCE_TAR", "1", 1)
        let project = try BuildHostsTests.tempDir("proj"), remote = try BuildHostsTests.tempDir("remote"), support = try BuildHostsTests.tempDir("support")
        defer { for d in [project, remote, support] { try? FileManager.default.removeItem(at: d) } }
        _ = try await RemoteCommand.run(["/usr/bin/git", "init", "-q", project.path])
        let fm = FileManager.default
        try fm.createDirectory(at: project.appending(path: "src"), withIntermediateDirectories: true)
        try "one\n".write(to: project.appending(path: "src/a.txt"), atomically: true, encoding: .utf8)
        try "keep\n".write(to: project.appending(path: "b.txt"), atomically: true, encoding: .utf8)
        try "old\n".write(to: project.appending(path: "c.txt"), atomically: true, encoding: .utf8)
        var host = BuildHost(name: "lin", hostname: "localhost", remoteRoot: remote.path)
        host.os = "linux"
        try BuildHostsFile(hosts: [host]).write(to: BuildHostsFile.url(supportRoot: support))
        let service = BuildHostService(supportRoot: support, transport: LoopbackTransport(), localXcode: { ("27.1", "27A9275") })
        let out = OutputBox()
        let first = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("cat src/a.txt b.txt; echo made > made.txt"), pull: ["made.txt"])) { d, _ in out.append(String(decoding: d, as: UTF8.self)) }
        #expect(first.exitCode == 0, "\(out.value)")
        #expect(out.value.contains("one") && out.value.contains("keep"))
        #expect(out.value.contains("over tar"))
        #expect(first.copiedFiles == 3)
        #expect((try? String(contentsOf: project.appending(path: "made.txt"), encoding: .utf8)) == "made\n")
        let mirror = remote.appending(path: ProjectMirror.slug(for: project))
        #expect(fm.fileExists(atPath: mirror.appending(path: ".joiner-sync/manifest.tsv").path))

        try "two, and longer\n".write(to: project.appending(path: "src/a.txt"), atomically: true, encoding: .utf8)
        try fm.removeItem(at: project.appending(path: "c.txt"))
        try? fm.removeItem(at: project.appending(path: "made.txt"))
        let second = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("cat src/a.txt; ls"))) { d, _ in out.append(String(decoding: d, as: UTF8.self)) }
        #expect(second.exitCode == 0)
        #expect(second.copiedFiles == 1)
        #expect(second.deletedFiles == 1)
        #expect(out.value.contains("two"))
        #expect(!fm.fileExists(atPath: mirror.appending(path: "c.txt").path))
        #expect(!fm.fileExists(atPath: remote.appending(path: ".joiner-lock").path))
        let ran = service.jobs.jobs()
        #expect(ran.count == 2)
        #expect(ran.allSatisfy { $0.phase == RemoteJob.Phase.succeeded })
    }

    // MARK: Disk cleanup

    @Test(arguments: [HostOS.mac, .linux]) func pruneDeletesOnlyBuildProducts(os: HostOS) async throws {
        let root = try BuildHostsTests.tempDir("prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func put(_ path: String) throws {
            let u = root.appending(path: path)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: 8192).write(to: u)
        }
        for m in ["old", "current"] {
            for f in ["build145/Build/Intermediates.noindex/x.o", "pkg/Package.swift", "pkg/.build/debug/x", "app/build.gradle.kts",
                      "app/build/out.apk", "tool/Cargo.toml", "tool/target/x", "results/asr.json", "build/notes.txt",
                      "vendored/build.gradle", "vendored/build/keep.txt"] { try put("\(m)/\(f)") }
            try fm.createDirectory(at: root.appending(path: "\(m)/.joiner-sync"), withIntermediateDirectories: true)
            for name in ["manifest", "manifest.tsv"] {
                try "pkg/Package.swift\nvendored/build/keep.txt\n".write(to: root.appending(path: "\(m)/.joiner-sync/\(name)"), atomically: true, encoding: .utf8)
            }
        }
        func has(_ p: String) -> Bool { fm.fileExists(atPath: root.appending(path: p).path) }
        func prune(want: UInt64) async throws -> UInt64 {
            let inv = HostScripts.invocation(os, .prune, [root.path, String(want), "current"])
            let r = try await RemoteCommand.run(["/bin/sh", "-c", inv.commandLine], timeout: .seconds(30))
            #expect(r.exitCode == 0, "\(r.stderrText)")
            return UInt64(r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .max
        }
        // Enough room already: nothing goes.
        #expect(try await prune(want: 0) == 0)
        #expect(has("old/build145"))
        // On macOS `stat -c` is missing, so the Linux script finds no mirrors here; its syntax is still checked.
        let freed = try await prune(want: 1 << 60)
        if os == .linux { return }
        #expect(freed > 0)
        for gone in ["build145", "pkg/.build", "app/build", "tool/target"] { #expect(!has("old/\(gone)"), "\(gone)") }
        // Results nobody pulled, plain folders, and folders with synced files stay; so does the current project.
        for kept in ["results/asr.json", "build/notes.txt", "vendored/build/keep.txt", "pkg/Package.swift"] { #expect(has("old/\(kept)"), "\(kept)") }
        #expect(has("current/build145/Build/Intermediates.noindex/x.o"))
    }

    @Test func aMissingDriveDoesNotFailTheWindowsProbe() {
        #expect(!WindowsScripts.script.contains("Join-Path $d 'platforms'"))
        #expect(!WindowsScripts.script.contains("Join-Path $env:JAVA_HOME"))
    }
}
