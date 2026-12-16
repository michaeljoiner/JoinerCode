import Foundation
import Testing
import JoinerProtocol
@testable import JoinerAppDev

/// Build Macs: quoting, the remote scripts (lock, run, cancel), sync file lists, health parsing, routing
/// offers and the SSH config. The pipeline tests run over `LoopbackTransport` (this Mac, `/bin/sh -c`
/// standing in for the build Mac's login shell), so they need no network and no SSH.
@Suite(.timeLimit(.minutes(1))) struct BuildHostsTests {
    // MARK: Helpers

    static func tempDir(_ name: String = "bh") throws -> URL {
        let d = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.resolvingSymlinksInPath()
    }

    /// Runs a command line the way sshd would: one string through a POSIX shell.
    static func remote(_ line: String, input: RemoteCommand.Input = .holdOpen, closeAfter: Duration? = nil) async throws -> RemoteCommand.Result {
        let c = try RemoteCommand(["/bin/sh", "-c", line], input: input)
        if let closeAfter { Task { try? await Task.sleep(for: closeAfter); c.closeInput() } }
        return await c.wait()
    }

    static let nasty = ["a b", "it's", "say \"hi\"", "$HOME", "${PATH}", "`id`", "$(touch /tmp/joiner-pwned)", "; rm -rf /tmp/x",
                        "a && b", "x | y", "back\\slash", "*", "~", "-n", "", "tab\tnew\nline", "=ls", "émoji ✅", "'", "\"", "!!"]

    // MARK: Quoting

    @Test func quotedArgumentsSurviveAShellIntact() async throws {
        let line = ShellQuote.join(["/usr/bin/printf", "%s\\0"] + Self.nasty)
        let r = try await Self.remote(line, input: .none)
        let got = r.stdoutTail.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        #expect(r.exitCode == 0)
        #expect(got == Self.nasty)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/joiner-pwned"))
    }

    @Test func plainWordsStayUnquotedAndTheRestAreSingleQuoted() {
        #expect(ShellQuote.quote("swift") == "swift")
        #expect(ShellQuote.quote("--target=X") == "'--target=X'")
        #expect(ShellQuote.quote("it's") == #"'it'\''s'"#)
        #expect(ShellQuote.quote("") == "''")
        #expect(ShellQuote.unsendable(["a", "b\0c"]) == "b\0c")
    }

    @Test func runScriptPassesArgvExactlyThroughTwoShells() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "proj/sub"), withIntermediateDirectories: true)
        let line = RemoteScripts.commandLine(RemoteScripts.run, role: "run",
                                             [root.path, "proj", "sub", "argv", "/usr/bin/printf", "%s\\0"] + Self.nasty)
        let r = try await Self.remote(line)
        let got = r.stdoutTail.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        #expect(r.exitCode == 0, "\(r.stderrText)")
        #expect(got == Self.nasty)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/joiner-pwned"))
    }

    @Test func runScriptShellModeRunsTheLineInTheSubfolderAndKeepsTheExitCode() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "proj/sub dir"), withIntermediateDirectories: true)
        let line = RemoteScripts.commandLine(RemoteScripts.run, role: "run",
                                             [root.path, "proj", "sub dir", "shell", "basename \"$PWD\"; echo oops >&2; exit 7"])
        let r = try await Self.remote(line)
        #expect(r.exitCode == 7)
        #expect(r.stdoutText == "sub dir\n")
        #expect(r.stderrText == "oops\n")
    }

    @Test func runScriptReportsAMissingFolder() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let r = try await Self.remote(RemoteScripts.commandLine(RemoteScripts.run, role: "run", [root.path, "nope", ".", "shell", "true"]))
        #expect(r.exitCode == RemoteScripts.missingFolderExit)
    }

    @Test func closingStdinKillsTheRemoteJobAndItsChildren() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "p"), withIntermediateDirectories: true)
        let marker = "43.\(Int.random(in: 100...999))"
        let line = RemoteScripts.commandLine(RemoteScripts.run, role: "run", [root.path, "p", ".", "shell", "sleep \(marker) & sleep \(marker); echo never"])
        let started = Date()
        let r = try await Self.remote(line, closeAfter: .milliseconds(800))
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(r.exitCode != 0)
        #expect(!r.stdoutText.contains("never"))
        try await Task.sleep(for: .milliseconds(300))
        let left = try await RemoteCommand.run(["/usr/bin/pgrep", "-f", "^sleep \(marker)$"])
        #expect(left.stdoutText.isEmpty, "left running: \(left.stdoutText)")
    }

    // MARK: Lock

    @Test func secondLockWaitsForTheFirstAndSaysWhy() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let gateA = LockGate()
        let a = try RemoteCommand(["/bin/sh", "-c", RemoteScripts.commandLine(RemoteScripts.lock, role: "lock", [root.path, "build A", "mini"])],
                                  input: .holdOpen) { d, out in if out { gateA.feed(d) } }
        guard case .locked? = await Self.withTimeout(10, { await gateA.wait() }) else { Issue.record("A never locked"); a.cancel(); return }
        #expect(FileManager.default.fileExists(atPath: root.appending(path: ".joiner-lock/pid").path))

        let gateB = LockGate()
        let said = OutputBox()
        let b = try RemoteCommand(["/bin/sh", "-c", RemoteScripts.commandLine(RemoteScripts.lock, role: "lock", [root.path, "build B", "mini"])],
                                  input: .holdOpen) { d, out in if out { gateB.feed(d) } else { said.append(String(decoding: d, as: UTF8.self)) } }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(said.value.contains("busy with \"build A\""))
        // B holds nothing yet.
        #expect((try? String(contentsOf: root.appending(path: ".joiner-lock/label"), encoding: .utf8)) == "build A\n")
        a.closeInput()
        let got = await Self.withTimeout(10) { await gateB.wait() }
        guard case .locked? = got else { Issue.record("B never locked after A let go"); b.cancel(); return }
        #expect((try? String(contentsOf: root.appending(path: ".joiner-lock/label"), encoding: .utf8)) == "build B\n")
        b.closeInput()
        _ = await b.wait()
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: ".joiner-lock").path))
    }

    @Test func aLockWhoseHolderDiedIsBroken() async throws {
        let root = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // A live pid that isn't a lock holder (this test process), as after a crash and pid reuse.
        let lock = root.appending(path: ".joiner-lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        try "\(getpid())\n".write(to: lock.appending(path: "pid"), atomically: true, encoding: .utf8)
        try "old\n".write(to: lock.appending(path: "label"), atomically: true, encoding: .utf8)
        let gate = LockGate()
        let c = try RemoteCommand(["/bin/sh", "-c", RemoteScripts.commandLine(RemoteScripts.lock, role: "lock", [root.path, "new", "mini"])],
                                  input: .holdOpen) { d, out in if out { gate.feed(d) } }
        let got = await Self.withTimeout(10) { await gate.wait() }
        guard case .locked? = got else { Issue.record("stale lock not broken"); c.cancel(); return }
        #expect((try? String(contentsOf: lock.appending(path: "label"), encoding: .utf8)) == "new\n")
        c.closeInput()
        _ = await c.wait()
    }

    /// The value, or nil after `seconds` (without waiting for `f`, which may never return).
    static func withTimeout<T: Sendable>(_ seconds: Double, _ f: @escaping @Sendable () async -> T) async -> T? {
        let once = Once<T?>()
        return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            once.arm(c)
            Task { once.resume(await f()) }
            Task { try? await Task.sleep(for: .seconds(seconds)); once.resume(nil) }
        }
    }

    // MARK: Pipeline over loopback

    static func makeProject() async throws -> (project: URL, remote: URL, service: BuildHostService) {
        let project = try tempDir("proj")
        let remote = try tempDir("remote")
        let support = try tempDir("support")
        _ = try await RemoteCommand.run(["/usr/bin/git", "init", "-q", project.path])
        try "*.log\nignored/\n".write(to: project.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: project.appending(path: "src.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appending(path: "Sources/App"), withIntermediateDirectories: true)
        try "let x = 1\n".write(to: project.appending(path: "Sources/App/main.swift"), atomically: true, encoding: .utf8)
        try "noise\n".write(to: project.appending(path: "debug.log"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appending(path: "ignored"), withIntermediateDirectories: true)
        try "x\n".write(to: project.appending(path: "ignored/big.bin"), atomically: true, encoding: .utf8)
        try BuildHostsFile(hosts: [BuildHost(name: "loop", hostname: "localhost", remoteRoot: remote.path)])
            .write(to: BuildHostsFile.url(supportRoot: support))
        let service = BuildHostService(supportRoot: support, transport: LoopbackTransport(), localXcode: { ("27.1", "27A9275") })
        return (project, remote, service)
    }

    @Test func runSyncsRunsAndPullsBack() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let out = OutputBox()
        let req = RemoteRunRequest(projectRoot: project, command: .shell("cat src.txt; mkdir -p build; echo built > build/result.txt; echo warn >&2"),
                                   pull: ["./build/result.txt"])
        let r = try await service.run(req) { d, isOut in out.append((isOut ? "O:" : "E:") + String(decoding: d, as: UTF8.self)) }
        #expect(r.exitCode == 0, "\(out.value)")
        #expect(r.host == "loop")
        #expect(r.pulled == ["build/result.txt"])
        #expect(out.value.contains("O:hello"))
        #expect(out.value.contains("warn"))
        #expect((try? String(contentsOf: project.appending(path: "build/result.txt"), encoding: .utf8)) == "built\n")
        let mirror = remote.appending(path: ProjectMirror.slug(for: project))
        #expect(FileManager.default.fileExists(atPath: mirror.appending(path: "Sources/App/main.swift").path))
        #expect(!FileManager.default.fileExists(atPath: mirror.appending(path: "debug.log").path))       // ignored
        #expect(!FileManager.default.fileExists(atPath: mirror.appending(path: "ignored/big.bin").path))
        #expect(!FileManager.default.fileExists(atPath: remote.appending(path: ".joiner-lock").path))     // released
    }

    @Test func deletedFilesLeaveTheMirrorButBuildOutputThereStays() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let first = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("mkdir -p .build && touch .build/cache"))) { _, _ in }
        #expect(first.exitCode == 0)
        try FileManager.default.removeItem(at: project.appending(path: "src.txt"))
        let second = try await service.run(RemoteRunRequest(projectRoot: project, command: .argv(["/bin/ls", "-a"]))) { _, _ in }
        #expect(second.exitCode == 0)
        #expect(second.deletedFiles == 1)
        let mirror = remote.appending(path: ProjectMirror.slug(for: project))
        #expect(!FileManager.default.fileExists(atPath: mirror.appending(path: "src.txt").path))
        #expect(FileManager.default.fileExists(atPath: mirror.appending(path: ".build/cache").path))
    }

    @Test func exitCodesComeBackAndBadPullsAreRefusedBeforeAnythingRuns() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let r = try await service.run(RemoteRunRequest(projectRoot: project, command: .argv(["/bin/sh", "-c", "exit 42"]))) { _, _ in }
        #expect(r.exitCode == 42)
        for bad in ["../etc/passwd", "/etc/passwd", "a/../../b", "-rf", ".git/config"] {
            await #expect(throws: BuildHostError.self) {
                _ = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("true"), pull: [bad])) { _, _ in }
            }
        }
        await #expect(throws: BuildHostError.self) {
            _ = try await service.run(RemoteRunRequest(host: "nope", projectRoot: project, command: .shell("true"))) { _, _ in }
        }
    }

    @Test func aMissingPullFailsTheRunButKeepsTheCommandsOwnFailure() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let ok = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("true"), pull: ["nothing/here"])) { _, _ in }
        #expect(ok.exitCode == 1)
        #expect(!ok.problems.isEmpty)
        let failed = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("exit 3"), pull: ["nothing/here"])) { _, _ in }
        #expect(failed.exitCode == 3)
    }

    @Test func cancellingARunStopsTheRemoteJob() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let marker = "44.\(Int.random(in: 100...999))"
        let task = Task { try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("sleep \(marker)"))) { _, _ in } }
        // Wait until the job is running.
        for _ in 0..<100 {
            let p = try await RemoteCommand.run(["/usr/bin/pgrep", "-f", "^sleep \(marker)$"])
            if !p.stdoutText.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        task.cancel()
        let r = try await task.value
        #expect(r.exitCode == 130)
        try await Task.sleep(for: .milliseconds(500))
        let left = try await RemoteCommand.run(["/usr/bin/pgrep", "-f", "^sleep \(marker)$"])
        #expect(left.stdoutText.isEmpty)
        // The lock is let go too.
        for _ in 0..<50 where FileManager.default.fileExists(atPath: remote.appending(path: ".joiner-lock").path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!FileManager.default.fileExists(atPath: remote.appending(path: ".joiner-lock").path))
    }

    @Test func probeOverLoopbackReadsThisMac() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        guard let host = service.hosts().first else { Issue.record("no host"); return }
        let h = await service.health(of: host, maxAge: 0)
        #expect(h.reachable, "\(h.error ?? "")")
        #expect(h.home == NSHomeDirectory())
        #expect(h.freeDiskBytes != nil && h.memoryFreePercent != nil && h.onACPower != nil)
        #expect(h.busyWith == nil)
    }

    // MARK: Sync lists

    @Test func fileListUsesGitAndSkipsIgnoredAndMissing() async throws {
        let (project, remote, _) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let list = try await ProjectMirror.fileList(root: project)
        #expect(list.fromGit)
        #expect(Set(list.paths) == [".gitignore", "src.txt", "Sources/App/main.swift"])
    }

    @Test func includeFileParsing() {
        let (entries, problems) = ProjectMirror.parseIncludes("""
        # prebuilt binaries
        Vendor/A.xcframework/
        ./Vendor/B.xcframework   # trailing comment
        Vendor/A.xcframework

        ../outside
        /etc
        .git/config
        """)
        #expect(entries == ["Vendor/A.xcframework", "Vendor/B.xcframework"])
        #expect(problems.count == 3)
    }

    @Test func includeFileAddsIgnoredFoldersButNothingOutside() async throws {
        let (project, remote, _) = try await Self.makeProject()
        let outside = try Self.tempDir("outside")
        defer { for d in [project, remote, outside] { try? FileManager.default.removeItem(at: d) } }
        let fm = FileManager.default
        try "*.xcframework/\n".write(to: project.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
        let fw = project.appending(path: "Vendor/K.xcframework/macos-arm64/K.framework/Versions/A")
        try fm.createDirectory(at: fw, withIntermediateDirectories: true)
        try "bin".write(to: fw.appending(path: "K"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: project.appending(path: "Vendor/K.xcframework/macos-arm64/K.framework/K").path,
                                  withDestinationPath: "Versions/A/K")
        try "secret".write(to: outside.appending(path: "s.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: project.appending(path: "escape").path, withDestinationPath: outside.path)
        try fm.createDirectory(at: project.appending(path: ".joiner"), withIntermediateDirectories: true)
        try "Vendor/K.xcframework\nescape/s.txt\nmissing/thing\n".write(to: project.appending(path: ".joiner/remote-sync"), atomically: true, encoding: .utf8)
        let list = try await ProjectMirror.fileList(root: project)
        #expect(list.paths.contains("Vendor/K.xcframework/macos-arm64/K.framework/Versions/A/K"))
        #expect(list.paths.contains("Vendor/K.xcframework/macos-arm64/K.framework/K"))   // the link itself
        #expect(list.paths.contains(".joiner/remote-sync"))
        #expect(!list.paths.contains { $0.hasPrefix("escape/") })   // the link itself is an untracked file; nothing through it
        #expect(list.included == 2)
        #expect(list.notes.contains { $0.contains("escape/s.txt") && $0.contains("outside") })
        #expect(list.notes.contains { $0.contains("missing/thing") })
    }

    @Test func includedFilesSyncAndLeaveWhenTheEntryGoes() async throws {
        let (project, remote, service) = try await Self.makeProject()
        defer { for d in [project, remote] { try? FileManager.default.removeItem(at: d) } }
        let fm = FileManager.default
        // `ignored/` is gitignored by makeProject.
        try fm.createDirectory(at: project.appending(path: ".joiner"), withIntermediateDirectories: true)
        try "ignored\n".write(to: project.appending(path: ".joiner/remote-sync"), atomically: true, encoding: .utf8)
        let r = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("cat ignored/big.bin"))) { _, _ in }
        #expect(r.exitCode == 0)
        let mirror = remote.appending(path: ProjectMirror.slug(for: project))
        #expect(fm.fileExists(atPath: mirror.appending(path: "ignored/big.bin").path))
        try "# nothing\n".write(to: project.appending(path: ".joiner/remote-sync"), atomically: true, encoding: .utf8)
        let again = try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("true"))) { _, _ in }
        #expect(again.exitCode == 0)
        #expect(!fm.fileExists(atPath: mirror.appending(path: "ignored/big.bin").path))
    }

    @Test func fileListWithoutGitLeavesBuildFoldersOut() async throws {
        let dir = try Self.tempDir("plain")
        defer { try? FileManager.default.removeItem(at: dir) }
        for p in ["a.swift", "Sources/b.swift", ".build/x.o", "node_modules/m/i.js", "build/out", "DerivedData/d", "sub/build/z"] {
            let u = dir.appending(path: p)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: u, atomically: true, encoding: .utf8)
        }
        let list = try await ProjectMirror.fileList(root: dir)
        #expect(!list.fromGit)
        #expect(Set(list.paths) == ["a.swift", "Sources/b.swift"])
    }

    @Test func pathChecks() throws {
        #expect(ProjectMirror.isSafeRelative("a/b.txt"))
        for bad in ["", "/a", "a/../b", "..", "a//b", "./a", "a\nb"] { #expect(!ProjectMirror.isSafeRelative(bad), "\(bad)") }
        #expect(try ProjectMirror.cleanPull("./build/My App.app/").get() == "build/My App.app")
        #expect((try? ProjectMirror.cleanPull("../x").get()) == nil)
        #expect(ProjectMirror.deletions(old: ["a", "b", "../evil", "c", "b"], new: ["a", "c"]) == ["b"])
        #expect(ProjectMirror.chunks(Array(repeating: String(repeating: "x", count: 96), count: 10), maxBytes: 250).count == 5)
        #expect(ProjectMirror.refusal(root: URL(fileURLWithPath: NSHomeDirectory())) != nil)
        #expect(ProjectMirror.refusal(root: URL(fileURLWithPath: "/")) != nil)
        #expect(ProjectMirror.subfolder(of: URL(fileURLWithPath: "/p/q/r"), in: URL(fileURLWithPath: "/p/q")) == "r")
        #expect(ProjectMirror.subfolder(of: URL(fileURLWithPath: "/elsewhere"), in: URL(fileURLWithPath: "/p/q")) == nil)
    }

    @Test func slugIsStableReadableAndDiffersPerCheckout() {
        let a = ProjectMirror.slug(for: URL(fileURLWithPath: "/Users/me/Websites/JoinerCode"))
        #expect(a == ProjectMirror.slug(for: URL(fileURLWithPath: "/Users/me/Websites/JoinerCode/")))
        #expect(a.hasPrefix("joinercode-"))
        #expect(a != ProjectMirror.slug(for: URL(fileURLWithPath: "/Users/me/wt/JoinerCode")))
        #expect(ProjectMirror.slug(for: URL(fileURLWithPath: "/x/My App (old)")).hasPrefix("my-app-old-"))
    }

    // MARK: Health parsing

    static let probeSample = """
    @@home
    /Users/dev
    @@lock
    pid=812
    since=1763500000
    label=swift test --filter Foo
    @@xcode
    Xcode 27.1
    Build version 27A9275
    @@batt
    Now drawing from 'AC Power'
     -InternalBattery-0 (id=21823587)\t100%; charged; 0:00 remaining present: true
    @@therm
    Note: No thermal warning level has been recorded
    Note: No performance warning level has been recorded
    Note: No CPU power status has been recorded
    @@mem
    The system has 8589934592 (524288 pages with a page size of 16384).
    System-wide memory free percentage: 63%
    @@df
    Filesystem    1024-blocks     Used Available Capacity iused     ifree %iused  Mounted on
    /dev/disk3s5    239362496 98765432 120000000    46% 1234567 1200000000    0%   /System/Volumes/Data
    @@end
    """

    @Test func parsesAFullProbe() {
        let h = BuildHostHealthParser.parse(name: "mini", output: Self.probeSample, localXcode: ("27.1", "27A9275"))
        #expect(h.reachable && h.home == "/Users/dev")
        #expect(h.xcodeVersion == "27.1" && h.xcodeBuild == "27A9275")
        #expect(h.onACPower == true && h.batteryPercent == 100)
        #expect(h.thermal == "nominal")
        #expect(h.memoryFreePercent == 63 && h.memoryTotalBytes == 8_589_934_592)
        #expect(h.freeDiskBytes == 120_000_000 * 1024)
        #expect(h.busyWith == "swift test --filter Foo")
        #expect(h.busySince == Date(timeIntervalSince1970: 1_763_500_000))
        #expect(h.warnings.isEmpty)
        #expect(h.healthy && !h.idle)
    }

    @Test func xcodeMismatchAndCutOffAnswers() {
        let h = BuildHostHealthParser.parse(name: "mini", output: Self.probeSample, localXcode: ("27.2", "27B1"))
        #expect(h.warnings.contains { $0.contains("Xcode 27.1") && $0.contains("27.2") && $0.contains("usually fine") })
        #expect(h.healthy)   // a note, never a blocker
        let major = BuildHostHealthParser.parse(name: "mini", output: Self.probeSample, localXcode: ("28.0", "28A1"))
        #expect(major.warnings.contains { $0.contains("different major version") })
        #expect(major.healthy)
        let cut = BuildHostHealthParser.parse(name: "mini", output: "@@home\n/Users/x\n@@xcode\n")
        #expect(!cut.reachable)
    }

    @Test func batteryLines() {
        let ac = BuildHostHealthParser.battery("Now drawing from 'AC Power'")
        #expect(ac?.onAC == true && ac?.percent == nil)
        let onBattery = BuildHostHealthParser.battery("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=4653155)\t84%; discharging; 4:31 remaining present: true")
        #expect(onBattery?.onAC == false && onBattery?.percent == 84)
        #expect(BuildHostHealthParser.battery("garbage") == nil)
    }

    @Test func thermalLines() {
        #expect(BuildHostHealthParser.thermal("Note: No thermal warning level has been recorded\nNote: No performance warning level has been recorded") == "nominal")
        #expect(BuildHostHealthParser.thermal("CPU_Scheduler_Limit \t= 100\nCPU_Available_CPUs \t= 8\nCPU_Speed_Limit \t= 70") == "throttled")
        #expect(BuildHostHealthParser.thermal("Thermal warning level set to 2.") == "warning")
        #expect(BuildHostHealthParser.thermal("Thermal warning level set to 0.") == "nominal")
    }

    @Test func memoryDiskAndXcodeLines() {
        let m = BuildHostHealthParser.memory("The system has 25769803776 (1572864 pages with a page size of 16384).\nSystem-wide memory free percentage: 47%")
        #expect(m?.freePercent == 47 && m?.totalBytes == 25_769_803_776)
        #expect(BuildHostHealthParser.freeDisk("Filesystem   1024-blocks      Used Available Capacity iused     ifree %iused  Mounted on\n/dev/disk5s1   976557744 855510688  83085956    92% 5158978 830859560    1%   /System/Volumes/Data") == 83_085_956 * 1024)
        #expect(BuildHostHealthParser.freeDisk("df: /nope: No such file or directory") == nil)
        let x = BuildHostHealthParser.xcode("Xcode 27.1\nBuild version 27A9275")
        #expect(x?.version == "27.1" && x?.build == "27A9275")
        #expect(BuildHostHealthParser.xcode("xcode-select: error: tool 'xcodebuild' requires Xcode") == nil)
    }

    @Test func blockersRuleAHostOut() {
        var h = BuildHostHealthParser.parse(name: "mini", output: Self.probeSample.replacingOccurrences(of: "'AC Power'", with: "'Battery Power'"))
        #expect(h.blockers == ["on battery"])
        h.onACPower = true
        h.memoryFreePercent = 5
        #expect(!h.healthy)
    }

    // MARK: Routing

    @Test func whatStaysOnThisMac() {
        #expect(BuildHostRouting.staysLocalReason("swift build --target JoinerAppDev") == nil)
        #expect(BuildHostRouting.staysLocalReason("cd app && xcodebuild -scheme App -destination 'platform=iOS Simulator,name=iPhone 17' test") == nil)
        #expect(BuildHostRouting.staysLocalReason("xcodebuild -scheme App archive -archivePath x") != nil)
        #expect(BuildHostRouting.staysLocalReason("xcodebuild -exportArchive -archivePath a") != nil)
        #expect(BuildHostRouting.staysLocalReason("xcodebuild -scheme App -destination 'platform=iOS,id=00008110' build") != nil)
        #expect(BuildHostRouting.staysLocalReason("xcodebuild -allowProvisioningUpdates build") != nil)
        #expect(BuildHostRouting.staysLocalReason("xcrun simctl boot X") != nil)
        #expect(BuildHostRouting.staysLocalReason("xcrun notarytool submit a.zip") != nil)
        #expect(BuildHostRouting.staysLocalReason("./gradlew installDebug") != nil)
        #expect(BuildHostRouting.staysLocalReason("adb install app.apk") != nil)
    }

    static func healthy(_ name: String, free: Int = 60, busy: String? = nil) -> BuildHostHealth {
        BuildHostHealth(name: name, reachable: true, xcodeVersion: "27.1", freeDiskBytes: 100 * 1_073_741_824, memoryFreePercent: free,
                        onACPower: true, thermal: "nominal", busyWith: busy)
    }

    @Test func offerQuotesTheCommandAndSkipsLocalOnlyWork() throws {
        let host = BuildHost(name: "mini", hostname: "Sams-Mac-mini.local")
        let cmd = "cd app && swift test --filter 'Foo Bar'"
        let text = try #require(BuildHostRouting.offer(command: cmd, host: host, health: Self.healthy("mini"), why: "The build slot is busy."))
        #expect(text.contains(#""$JOINER_CLI" remote run --host mini -- 'cd app && swift test --filter '\''Foo Bar'\'''"#))
        #expect(text.contains("stay on this Mac"))
        #expect(BuildHostRouting.offer(command: "xcodebuild archive", host: host, health: Self.healthy("mini"), why: "") == nil)
    }

    @Test func pickWantsEnabledIdleAndHealthy() {
        let a = BuildHost(name: "a", hostname: "a.local"), b = BuildHost(name: "b", hostname: "b.local")
        var off = BuildHost(name: "c", hostname: "c.local"); off.enabled = false
        #expect(BuildHostRouting.pick([(a, Self.healthy("a", busy: "x")), (off, Self.healthy("c"))]) == nil)
        #expect(BuildHostRouting.pick([(a, Self.healthy("a", free: 30)), (b, Self.healthy("b", free: 70))])?.host.name == "b")
        #expect(BuildHostRouting.choose([(a, Self.healthy("a", busy: "x"))])?.host.name == "a")   // waits for its lock
        var down = Self.healthy("b"); down.reachable = false
        #expect(BuildHostRouting.choose([(b, down)]) == nil)
    }

    /// Two Macs with the same memory, where the second has more cores and more disk. Being first in the
    /// list must not win the job, not even when both are busy.
    @Test func theStrongerMacWinsFreeOrBusy() {
        let gb: UInt64 = 1_073_741_824
        let mini = BuildHost(name: "mini", hostname: "mini.local"), air = BuildHost(name: "15", hostname: "air.local")
        func health(_ name: String, cores: Int, memory: UInt64 = 8, free: Int, disk: UInt64, busy: String? = nil, thermal: String = "nominal") -> BuildHostHealth {
            BuildHostHealth(name: name, reachable: true, xcodeVersion: "27.2", freeDiskBytes: disk * gb, memoryFreePercent: free,
                            memoryTotalBytes: memory * gb, onACPower: true, thermal: thermal, busyWith: busy, cpuCount: cores)
        }
        let small = health("mini", cores: 6, free: 80, disk: 9)
        #expect(BuildHostRouting.pick([(mini, small), (air, health("15", cores: 8, free: 60, disk: 11))])?.host.name == "15")
        #expect(BuildHostRouting.choose([(mini, health("mini", cores: 6, free: 80, disk: 9, busy: "x")),
                                         (air, health("15", cores: 8, free: 60, disk: 11, busy: "y"))])?.host.name == "15")
        // A free one still beats a stronger busy one, and so does one with memory to work in or at full speed.
        #expect(BuildHostRouting.choose([(mini, small), (air, health("15", cores: 8, free: 60, disk: 11, busy: "y"))])?.host.name == "mini")
        #expect(BuildHostRouting.pick([(mini, small), (air, health("15", cores: 8, free: 15, disk: 11))])?.host.name == "mini")
        #expect(BuildHostRouting.pick([(mini, small), (air, health("15", cores: 8, free: 60, disk: 11, thermal: "throttled"))])?.host.name == "mini")
    }

    /// Two computers, both busy. The job waits for one, the other finishes first, and the job runs there.
    @Test func aWaitingJobMovesToTheComputerThatFreesUpFirst() async throws {
        let (project, first, service) = try await Self.makeProject()
        let second = try Self.tempDir("remote2")
        defer { for d in [project, first, second] { try? FileManager.default.removeItem(at: d) } }
        let a = BuildHost(name: "a", hostname: "localhost", remoteRoot: first.path), b = BuildHost(name: "b", hostname: "localhost", remoteRoot: second.path)
        try BuildHostsFile(hosts: [a, b]).write(to: service.fileURL)
        await service.setMoveCheck(.milliseconds(200))
        var locks: [String: RemoteCommand] = [:]
        for h in [a, b] { locks[h.name] = try await service.acquireLock(h, os: .mac, root: h.resolvedRemoteRoot, label: "other job", say: { _ in }) }
        defer { for l in locks.values { l.cancel(grace: .seconds(1)) } }

        let out = OutputBox()
        let job = Task { try await service.run(RemoteRunRequest(projectRoot: project, command: .shell("cat src.txt"))) { d, _ in out.append(String(decoding: d, as: UTF8.self)) } }
        for _ in 0..<200 where !out.value.contains("is busy with") { try await Task.sleep(for: .milliseconds(50)) }
        #expect(out.value.contains("is busy with"))
        let waitingFor = try #require(service.jobs.jobs().first { $0.phase == .queued }?.host)
        let other = waitingFor == "a" ? "b" : "a"
        locks[other]?.closeInput()

        let r = try await job.value
        #expect(r.host == other, "\(out.value)")
        #expect(r.exitCode == 0)
        #expect(out.value.contains("\(other) is free now"))
        #expect(await service.health(of: waitingFor == "a" ? a : b, maxAge: 0).busyWith == "other job")   // its lock is untouched
    }

    // MARK: SSH config

    @Test func sshConfigIsPrivateAndCarriesTheSafetyOptions() throws {
        let support = try Self.tempDir("sup")
        // Short like the real one: socket paths stop at 104 bytes.
        let runtime = URL(fileURLWithPath: "/private/tmp/jc-test-\(UUID().uuidString.prefix(6))")
        defer { for d in [support, runtime] { try? FileManager.default.removeItem(at: d) } }
        let t = SSHTransport(supportRoot: support, runtimeDir: runtime, localUser: "me", home: "/Users/me")
        let host = BuildHost(name: "mini", hostname: "Sams-Mac-mini.local", user: "dev")
        let text = t.configText(host)
        for line in ["Host jc-mini", "HostName Sams-Mac-mini.local", "User dev", "BatchMode yes",
                     "StrictHostKeyChecking accept-new", "IdentitiesOnly yes", "ControlMaster auto", "ControlPersist 600",
                     "IdentityFile \"/Users/me/.ssh/joinercode_buildhost\"", "UserKnownHostsFile \"\(t.knownHostsURL.path)\""] {
            #expect(text.contains(line), "\(line)")
        }
        let argv = try t.shellArgv(host, commandLine: "/bin/zsh -c true")
        #expect(argv.first == "/usr/bin/ssh" && argv.suffix(2) == ["jc-mini", "/bin/zsh -c true"])
        var st = stat()
        #expect(lstat(runtime.path, &st) == 0 && st.st_mode & 0o077 == 0)
        let rs = try t.rsyncTarget(host, absolutePath: "/Users/dev/JoinerBuilds/x-1")
        #expect(rs.spec == "jc-mini:/Users/dev/JoinerBuilds/x-1")
        #expect(throws: BuildHostError.self) { _ = try t.rsyncTarget(host, absolutePath: "/Users/a b/x") }
    }

    @Test func hostsThatCouldInjectConfigAreRefused() throws {
        let t = SSHTransport(supportRoot: try Self.tempDir("sup"), runtimeDir: URL(fileURLWithPath: "/private/tmp/jc-test-\(UUID().uuidString.prefix(6))"))
        for bad in [BuildHost(name: "mini", hostname: "x\n  ProxyCommand evil"), BuildHost(name: "mini", hostname: "-oProxyCommand=x"),
                    BuildHost(name: "n e o", hostname: "x"), BuildHost(name: "mini", hostname: "x", user: "a b"),
                    BuildHost(name: "mini", hostname: "x", keyPath: "~/.ssh/k\"\nProxyCommand x"),
                    BuildHost(name: "mini", hostname: "x", remoteRoot: "~/a;rm"), BuildHost(name: "mini", hostname: "x", remoteRoot: "~/../x")] {
            #expect(bad.validationProblem != nil, "\(bad)")
            #expect(throws: BuildHostError.self) { _ = try t.shellArgv(bad, commandLine: "true") }
        }
    }

    @Test func sshErrorsReadAsFixes() {
        #expect(BuildHostService.sshProblem("ssh: connect to host mini.local port 22: Connection refused", exit: 255).contains("Remote Login"))
        #expect(BuildHostService.sshProblem("dev@mini.local: Permission denied (publickey,password,keyboard-interactive).", exit: 255).contains("authorized_keys"))
        #expect(BuildHostService.sshProblem("ssh: connect to host 192.168.1.20 port 22: Operation timed out", exit: 255).contains("not reachable"))
    }
}

/// A string appended from output callbacks on other threads.
final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var s = ""
    func append(_ t: String) { lock.lock(); s += t; lock.unlock() }
    var value: String { lock.lock(); defer { lock.unlock() }; return s }
}
