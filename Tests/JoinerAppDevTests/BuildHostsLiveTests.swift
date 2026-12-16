import Foundation
import Testing
import JoinerProtocol
@testable import JoinerAppDev

/// Runs the real pipeline over ssh against a build Mac. Off unless `JOINER_LIVE_BUILD_HOST=user@host` is set
/// (key: `JOINER_LIVE_BUILD_KEY`, default `~/.ssh/joinercode_buildhost`). Uses a throwaway support folder.
@Suite(.serialized) struct BuildHostsLiveTests {
    static let target = ProcessInfo.processInfo.environment["JOINER_LIVE_BUILD_HOST"]

    static func service() throws -> (BuildHostService, URL) {
        let parts = (target ?? "").split(separator: "@", maxSplits: 1).map(String.init)
        let (user, hostname) = parts.count == 2 ? (parts[0], parts[1]) : (nil, parts.first ?? "")
        let key = ProcessInfo.processInfo.environment["JOINER_LIVE_BUILD_KEY"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/joinercode_buildhost").path
        let support = FileManager.default.temporaryDirectory.appending(path: "joiner-live-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try BuildHostsFile(hosts: [BuildHost(name: "live", hostname: hostname, user: user, keyPath: key)])
            .write(to: BuildHostsFile.url(supportRoot: support))
        return (BuildHostService(supportRoot: support, transport: SSHTransport(supportRoot: support)), support)
    }

    /// The repo this test file lives in.
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var text = ""
        func add(_ d: Data) { lock.lock(); text += String(decoding: d, as: UTF8.self); lock.unlock() }
        var value: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    @Test(.enabled(if: target != nil)) func healthBuildPullExitCodeCancelAndLock() async throws {
        let (svc, support) = try Self.service()
        defer { try? FileManager.default.removeItem(at: support) }
        let host = try #require(svc.hosts().first)

        let h = await svc.health(of: host, maxAge: 0)
        print("health:", h)
        #expect(h.reachable, "\(h.error ?? "")")

        // Real build of one module, with live output and a pull back.
        let log = Log()
        let marker = "build/live-check-\(UUID().uuidString.prefix(6)).txt"
        let r = try await svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo,
            command: .shell("xcrun swift build --target JoinerProtocol 2>&1 | tail -3 && mkdir -p build && sw_vers -productVersion > \(marker)"),
            pull: [marker])) { d, _ in log.add(d) }
        print("build:", r, "\n", log.value)
        #expect(r.exitCode == 0)
        #expect(log.value.contains("Build complete"))
        let pulled = Self.repo.appending(path: marker)
        #expect(FileManager.default.fileExists(atPath: pulled.path))
        try? FileManager.default.removeItem(at: pulled)

        // Exit codes pass through.
        let seven = try await svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo, command: .argv(["/bin/sh", "-c", "exit 7"]))) { _, _ in }
        #expect(seven.exitCode == 7)

        // Two at once: the second waits for the lock and says so.
        let waitLog = Log()
        async let a = svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo, command: .shell("sleep 8"), label: "first")) { _, _ in }
        try await Task.sleep(for: .seconds(3))
        async let b = svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo, command: .shell("true"), label: "second")) { d, _ in waitLog.add(d) }
        let (ra, rb) = try await (a, b)
        print("lock:", ra.exitCode, rb.exitCode, waitLog.value)
        #expect(ra.exitCode == 0 && rb.exitCode == 0)
        #expect(waitLog.value.localizedCaseInsensitiveContains("wait"))

        // Cancelling the caller kills the remote job.
        let tag = "joinerlive\(Int.random(in: 100000...999999))"
        let job = Task { try await svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo, command: .shell("sleep 300 # \(tag)"))) { _, _ in } }
        try await Task.sleep(for: .seconds(8))
        job.cancel()
        let cancelled = try? await job.value
        print("cancel:", cancelled.map { "\($0.exitCode)" } ?? "threw")
        try await Task.sleep(for: .seconds(2))
        // Bracket trick so pgrep doesn't match this checking shell's own command line.
        let check = Log()
        _ = try await svc.run(RemoteRunRequest(host: "live", projectRoot: Self.repo,
            command: .shell("pgrep -fl 'slee[p] 300' || echo none"))) { d, _ in check.add(d) }
        print("after cancel:", check.value)
        #expect(check.value.contains("none"))
    }
}

/// The Windows path over real ssh: OS detection, probe, tar sync, run, pull, exit codes, cancel and clean.
/// Off unless `JOINER_LIVE_WINDOWS_HOST=user@host` is set (key: `JOINER_LIVE_BUILD_KEY`). Uses a tiny
/// throwaway project and removes its mirror at the end.
@Suite(.serialized) struct WindowsLiveTests {
    static let target = ProcessInfo.processInfo.environment["JOINER_LIVE_WINDOWS_HOST"]

    static func note(_ items: Any...) { fputs("LIVE " + items.map { "\($0)" }.joined(separator: " ") + "\n", stderr) }

    @Test(.enabled(if: target != nil), .timeLimit(.minutes(3))) func windowsHostEndToEnd() async throws {
        let parts = (Self.target ?? "").split(separator: "@", maxSplits: 1).map(String.init)
        let (user, hostname) = parts.count == 2 ? (parts[0], parts[1]) : (nil, parts.first ?? "")
        let key = ProcessInfo.processInfo.environment["JOINER_LIVE_BUILD_KEY"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/joinercode_buildhost").path
        let support = try BuildHostsTests.tempDir("live-win-support")
        let project = try BuildHostsTests.tempDir("live-win-proj")
        defer { for d in [support, project] { try? FileManager.default.removeItem(at: d) } }
        _ = try await RemoteCommand.run(["/usr/bin/git", "init", "-q", project.path])
        try "hello from the mac\n".write(to: project.appending(path: "hello.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appending(path: "sub dir"), withIntermediateDirectories: true)
        try "spaced\n".write(to: project.appending(path: "sub dir/it's.txt"), atomically: true, encoding: .utf8)
        try BuildHostsFile(hosts: [BuildHost(name: "pc", hostname: hostname, user: user, keyPath: key)])
            .write(to: BuildHostsFile.url(supportRoot: support))
        let svc = BuildHostService(supportRoot: support, transport: SSHTransport(supportRoot: support))
        let compute = BuildCompute(service: svc)

        let steps = await compute.test(name: "pc")
        Self.note("test steps:", steps)
        #expect(steps.allSatisfy { $0.ok }, "\(steps)")
        let host = try #require(svc.hosts().first)
        let h = await svc.health(of: host, maxAge: 0)
        Self.note("health:", h)
        #expect(h.reachable && h.os == "windows", "\(h.error ?? "")")
        #expect(svc.hosts().first?.os == "windows")

        let log = BuildHostsLiveTests.Log()
        let marker = "made-\(UUID().uuidString.prefix(6)).txt"
        let r = try await svc.run(RemoteRunRequest(host: "pc", projectRoot: project,
            command: .shell("Get-Content hello.txt; Get-Content \"sub dir/it's.txt\"; 'built' | Set-Content \(marker); [Console]::Error.WriteLine('to-stderr')"), pull: [marker])) { d, _ in log.add(d) }
        Self.note("run:", r, "\n", log.value)
        #expect(r.exitCode == 0, "\(log.value)")
        #expect(log.value.contains("hello from the mac") && log.value.contains("spaced"))
        #expect(r.pulled == [marker])
        let pulled = try String(contentsOf: project.appending(path: marker), encoding: .utf8)
        #expect(pulled.contains("built"))

        let seven = try await svc.run(RemoteRunRequest(host: "pc", projectRoot: project, command: .shell("exit 7"))) { _, _ in }
        #expect(seven.exitCode == 7)
        let again = try await svc.run(RemoteRunRequest(host: "pc", projectRoot: project, command: .shell("Write-Output again"))) { _, _ in }
        #expect(again.copiedFiles == 0, "the second sync should send nothing; sent \(again.copiedFiles)")

        // Cancel: the job and its children go away.
        let run = Task { try await svc.run(RemoteRunRequest(host: "pc", projectRoot: project, command: .shell("Start-Sleep -Seconds 60"))) { _, _ in } }
        try await Task.sleep(for: .seconds(8))
        let active = svc.jobs.jobs().first { !$0.phase.isFinished }
        #expect(active != nil)
        if let active { #expect(svc.jobs.cancel(active.id)) }
        let cancelled = try await run.value
        #expect(cancelled.exitCode != 0)
        let after = await svc.health(of: host, maxAge: 0)
        #expect(after.busyWith == nil, "lock still held: \(after.busyWith ?? "")")

        Self.note("clean:", try await compute.cleanMirrors(name: "pc"))
    }

    /// The probe's java and android, and `gradlew` running gradlew.bat in both command forms. Leaves its small
    /// mirror behind: cleaning would remove every project's mirror on a host that is in use.
    @Test(.enabled(if: target != nil), .timeLimit(.minutes(5))) func gradlewRunsTheBatFile() async throws {
        let parts = (Self.target ?? "").split(separator: "@", maxSplits: 1).map(String.init)
        let (user, hostname) = parts.count == 2 ? (parts[0], parts[1]) : (nil, parts.first ?? "")
        let key = ProcessInfo.processInfo.environment["JOINER_LIVE_BUILD_KEY"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/joinercode_buildhost").path
        let support = try BuildHostsTests.tempDir("live-gradle-support"), project = try BuildHostsTests.tempDir("live-gradle-proj")
        defer { for d in [support, project] { try? FileManager.default.removeItem(at: d) } }
        _ = try await RemoteCommand.run(["/usr/bin/git", "init", "-q", project.path])
        try "#!/bin/sh\necho unix\n".write(to: project.appending(path: "gradlew"), atomically: true, encoding: .utf8)
        try "@echo off\r\necho bat %*\r\nexit /b 3\r\n".write(to: project.appending(path: "gradlew.bat"), atomically: true, encoding: .utf8)
        try "sdk.dir=/Users/nobody/sdk\n".write(to: project.appending(path: "local.properties"), atomically: true, encoding: .utf8)
        try BuildHostsFile(hosts: [BuildHost(name: "pc", hostname: hostname, user: user, keyPath: key)])
            .write(to: BuildHostsFile.url(supportRoot: support))
        let svc = BuildHostService(supportRoot: support, transport: SSHTransport(supportRoot: support))
        let h = await svc.health(of: try #require(svc.hosts().first), maxAge: 0)
        Self.note("tools:", h.tools ?? [:])
        #expect(h.tools?["java"] != nil && h.tools?["android"] != nil)

        for command in [RemoteRunRequest.Command.shell("Test-Path local.properties; ./gradlew :app:assembleDebug"),
                        .argv(["./gradlew", ":app:assembleDebug"])] {
            let log = BuildHostsLiveTests.Log()
            let r = try await svc.run(RemoteRunRequest(host: "pc", projectRoot: project, command: command)) { d, _ in log.add(d) }
            Self.note("run:", r.exitCode, log.value)
            #expect(r.exitCode != 0, "gradlew.bat's failure must come through")
            #expect(log.value.contains("bat :app:assembleDebug"), "\(log.value)")
            #expect(!log.value.contains("True"), "local.properties was copied")
        }
    }
}
