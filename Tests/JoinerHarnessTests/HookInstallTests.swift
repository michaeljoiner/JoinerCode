import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

/// Hooks keep working when the app bundle's `joiner` is deleted: the daemon's own copy, and hook commands
/// that block gated tools (exit 2) instead of failing open with "not found" (127).
@Suite struct HookInstallTests {
    private func sh(_ command: String, env: [String: String] = [:]) throws -> (status: Int32, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        p.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        let err = Pipe()
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func script(_ body: String, at url: URL) throws {
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func handlers(_ settings: [String: Any], _ event: String) -> [[String: Any]] {
        ((settings["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []).flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
    }

    @Test func onlyTheGatedHookFailsClosed() throws {
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/x/j oiner", sessionID: "S")
        let pre = handlers(s, "PreToolUse")
        let gated = try #require(pre.first { $0["async"] == nil }?["command"] as? String)
        #expect(gated == "[ -x '/x/j oiner' ] || { echo \"\(HarnessRegistry.missingCLIMessage)\" >&2; exit 2; }; exec '/x/j oiner' hook PreToolUse --session 'S'")
        let reported = try #require(pre.first { $0["async"] as? Bool == true }?["command"] as? String)
        #expect(reported == "[ -x '/x/j oiner' ] || exit 0; exec '/x/j oiner' hook PreToolUse --session 'S'")
        for e in ["Stop", "UserPromptSubmit", "PostToolUse", "SessionStart", "SessionEnd"] {
            let c = try #require(handlers(s, e).first?["command"] as? String)
            #expect(c.hasPrefix("[ -x '/x/j oiner' ] || exit 0; exec "), "\(e)")
        }
        let sl = try #require((s["statusLine"] as? [String: Any])?["command"] as? String)
        #expect(sl == "[ -x '/x/j oiner' ] || exit 0; exec '/x/j oiner' statusline --session 'S'")
    }

    @Test func aMissingBinaryBlocksGatedToolsAndPassesTheRest() throws {
        let missing = tempDir("hk").appending(path: "gone/joiner").path
        let gated = HarnessRegistry.guardedCommand(joinerCLIPath: missing, arguments: "hook PreToolUse --session 'S'", failClosed: true)
        let r = try sh(gated)
        #expect(r.status == 2)
        #expect(r.stderr.contains("JoinerCode hook program is missing"))
        let open = HarnessRegistry.guardedCommand(joinerCLIPath: missing, arguments: "hook Stop --session 'S'", failClosed: false)
        #expect(try sh(open).status == 0)
    }

    @Test func aPresentBinaryKeepsItsExitCode() throws {
        let dir = tempDir("hk")
        let cli = dir.appending(path: "it's joiner")
        try script(#"[ "$1" = hook ] || exit 9; exit "$CODE""#, at: cli)
        let gated = HarnessRegistry.guardedCommand(joinerCLIPath: cli.path, arguments: "hook PreToolUse --session 'S'", failClosed: true)
        #expect(try sh(gated, env: ["CODE": "0"]).status == 0)
        #expect(try sh(gated, env: ["CODE": "2"]).status == 2)   // a real deny still blocks
        #expect(try sh(gated + " --coordinator", env: ["CODE": "0"]).status == 0)   // the coordinator flag appends cleanly
    }

    // MARK: Installer

    @Test func installsUpdatesAndSurvivesADeletedSource() throws {
        let root = tempDir("hki")
        let bundle = root.appending(path: "build/App.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let source = bundle.appending(path: "joiner")
        try script("echo v1", at: source)
        let installer = JoinerCLIInstaller(source: source.path, binDir: root.appending(path: "support/bin"))
        let dest = installer.destination.path

        #expect(installer.refresh() == dest)
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: dest))
        #expect(FileManager.default.isExecutableFile(atPath: dest))
        let firstInode = try FileManager.default.attributesOfItem(atPath: dest)[.systemFileNumber] as? Int
        #expect(installer.refresh() == dest)   // unchanged: not copied again
        #expect(try FileManager.default.attributesOfItem(atPath: dest)[.systemFileNumber] as? Int == firstInode)

        try script("echo v2", at: source)   // the bundle was rebuilt
        #expect(installer.refresh() == dest)
        #expect(try String(contentsOfFile: dest, encoding: .utf8).contains("v2"))

        try FileManager.default.removeItem(at: root.appending(path: "build"))   // rm -rf build
        #expect(installer.refresh() == dest)
        #expect(FileManager.default.isExecutableFile(atPath: dest))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: installer.destination.deletingLastPathComponent().path)
        #expect(leftovers == ["joiner"])   // no temporary copies left behind
    }

    @Test func aCopyThatDoesNotRunNeverReplacesTheWorkingOne() throws {
        let root = tempDir("hkb")
        let source = root.appending(path: "joiner")
        try script("echo good", at: source)
        let installer = JoinerCLIInstaller(source: source.path, binDir: root.appending(path: "bin"))
        #expect(installer.refresh() == installer.destination.path)
        try script("exit 3", at: source)   // a broken build
        #expect(installer.refresh() == installer.destination.path)   // still the old, working copy
        #expect(try String(contentsOf: installer.destination, encoding: .utf8).contains("good"))
        #expect(throws: (any Error).self) { try installer.install(from: source.path) }
    }

    @Test func withoutAnInstallTheSourceIsUsed() throws {
        let root = tempDir("hkn")
        let installer = JoinerCLIInstaller(source: nil, binDir: root.appending(path: "bin"))
        #expect(installer.refresh() == nil)
    }

    // MARK: Update method detection

    @Test func updateMethodFollowsTheResolvedPath() {
        func pick(_ m: HarnessManifest, _ exe: String, _ real: String) -> String? {
            UpdateMethod.pick(m.updateMethods, executable: exe, resolved: real)?.id
        }
        let codex = BuiltinManifests.codex, opencode = BuiltinManifests.opencode
        let pi = BuiltinManifests.pi, claude = BuiltinManifests.claude
        // npm under Homebrew's prefix: the symlink lives in /opt/homebrew/bin.
        #expect(pick(codex, "/opt/homebrew/bin/codex", "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js") == "npm")
        #expect(pick(codex, "/opt/homebrew/bin/codex", "/opt/homebrew/Caskroom/codex/0.160.0/codex-aarch64-apple-darwin") == "brew")
        #expect(pick(codex, "/opt/homebrew/bin/codex", "/opt/homebrew/Cellar/codex/0.160.0/bin/codex") == "brew")
        #expect(pick(codex, "/Users/me/.local/bin/codex", "/Users/me/.local/bin/codex") == "self")
        #expect(pick(codex, "/opt/homebrew/bin/codex", "/opt/homebrew/bin/codex") == "self")   // not brew-managed
        #expect(pick(opencode, "/opt/homebrew/bin/opencode", "/opt/homebrew/lib/node_modules/opencode-ai/bin/opencode") == "npm")
        #expect(pick(opencode, "/opt/homebrew/bin/opencode", "/opt/homebrew/Cellar/opencode/1.2.0/bin/opencode") == "brew")
        #expect(pick(opencode, "/Users/me/.opencode/bin/opencode", "/Users/me/.opencode/bin/opencode") == "self")
        #expect(pick(pi, "/opt/homebrew/bin/pi", "/opt/homebrew/lib/node_modules/@mariozechner/pi-coding-agent/dist/cli.js") == "moved")
        #expect(pick(pi, "/opt/homebrew/bin/pi", "/opt/homebrew/lib/node_modules/@earendil-works/pi-coding-agent/dist/cli.js") == "npm")
        #expect(pick(claude, "/Users/me/.local/bin/claude", "/Users/me/.local/share/claude/versions/2.1.325") == "native")
        #expect(pick(claude, "/opt/homebrew/bin/claude", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js") == "npm")
        #expect(pi.latest?.value == "@earendil-works/pi-coding-agent")
        let npm = pi.updateMethods.first { $0.id == "npm" }
        #expect(npm?.command == ["npm", "install", "-g", "@earendil-works/pi-coding-agent@latest"])
    }

    @Test func theOldPiPackageIsReportedNotUpdated() async throws {
        let root = tempDir("hkp")
        let pkg = root.appending(path: "lib/node_modules/@mariozechner/pi-coding-agent/dist")
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try script("echo 0.73.1", at: pkg.appending(path: "cli.js"))
        try FileManager.default.createSymbolicLink(atPath: bin.appending(path: "pi").path, withDestinationPath: "../lib/node_modules/@mariozechner/pi-coding-agent/dist/cli.js")
        let reg = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")), searchDirs: [bin.path])
        let up = HarnessUpdater(registry: reg) { _ in Data() }
        #expect(up.detectMethod("pi")?.id == "moved")
        let info = try #require(reg.infos().first { $0.id == "pi" })
        #expect(info.installed && info.updateMethod == nil)   // automatic updates skip it
        do {
            _ = try await up.update(id: "pi")
            Issue.record("the update should be refused")
        } catch let e as HarnessError {
            #expect("\(e)".contains("@earendil-works/pi-coding-agent"))
            #expect("\(e)".contains("npm uninstall -g @mariozechner/pi-coding-agent"))
        }
    }
}
