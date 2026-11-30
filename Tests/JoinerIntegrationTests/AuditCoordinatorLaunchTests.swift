import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
@testable import JoinerIntegration

/// A coordinator launches with only JoinerCode's MCP config, an allowlist of read-only built-ins and a
/// fail-closed sync hook; a worker's launch is untouched by any of it.
struct AuditCoordinatorLaunchTests {
    private struct Launched {
        let args: [String]
        let env: [String: String]
        let preToolUse: [[String: Any]]
    }

    private func launch(role: SessionRole?) throws -> Launched {
        let root = try tempDir("jcl")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "claude")
        try "#!/bin/sh\nexit 0\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")),
                                       searchDirs: [bin.path], loadUserManifests: false)
        let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(),
                                              joinerCLIPath: "/opt/joiner/joiner", userStatusLine: { nil })
        let project = Project(name: "P", kind: .other, rootPath: root.path)
        let session = Session(id: "sess-c", projectID: project.id, harnessID: "claude", title: "t",
                              cwd: root.path, role: role)
        let spec = try launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: "plan it")
        let settingsPath = try #require(spec.arguments.firstIndex(of: "--settings").map { spec.arguments[$0 + 1] })
        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any])
        let pre = try #require((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        return Launched(args: spec.arguments, env: spec.environment, preToolUse: pre)
    }

    private func value(after flag: String, in args: [String]) -> [String]? {
        args.firstIndex(of: flag).map { args[$0 + 1].split(separator: ",").map(String.init) }
    }

    private func commands(_ pre: [[String: Any]], async: Bool) -> [String] {
        pre.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
            .filter { (($0["async"] as? Bool) == true) == async }
            .compactMap { $0["command"] as? String }
    }

    @Test func aCoordinatorLoadsOnlyJoinerCodesMCPConfigAndReadOnlyBuiltins() throws {
        let c = try launch(role: .coordinator)
        #expect(c.args.contains("--strict-mcp-config"))
        #expect(c.args.contains("--mcp-config"))   // JoinerCode's own server still comes in through it
        let tools = try #require(value(after: "--tools", in: c.args))
        #expect(Set(tools) == Set(CoordinatorLaunch.allowedBuiltinTools))
        #expect(tools.contains("Bash") && tools.contains("Read") && tools.contains("Grep") && tools.contains("Glob"))
        for t in ["Edit", "Write", "MultiEdit", "NotebookEdit", "Agent", "Task", "Skill", "Monitor", "PowerShell",
                  "WebFetch", "WebSearch", "EnterWorktree", "TaskOutput", "TaskStop"] {
            #expect(!tools.contains(t), "\(t)")
        }
        let denied = try #require(value(after: "--disallowedTools", in: c.args))
        for t in ["Edit", "Write", "NotebookEdit", "Agent", "Task", "mcp__xcode"] { #expect(denied.contains(t), "\(t)") }
        #expect(c.env["JOINER_ROLE"] == "coordinator")
        // The sync hook fails closed; the async one is left alone.
        #expect(commands(c.preToolUse, async: false) == ["[ -x '/opt/joiner/joiner' ] || { echo \"JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode.\" >&2; exit 2; }; exec '/opt/joiner/joiner' hook PreToolUse --session 'sess-c' --coordinator"])
        #expect(commands(c.preToolUse, async: true).allSatisfy { !$0.contains("--coordinator") })
    }

    @Test func aWorkersLaunchIsUnchanged() throws {
        for role in [SessionRole?.none, .worker] {
            let w = try launch(role: role)
            for flag in ["--strict-mcp-config", "--tools", "--disallowedTools"] { #expect(!w.args.contains(flag), "\(flag)") }
            #expect(w.args.contains("--mcp-config"))
            #expect(commands(w.preToolUse, async: false) == ["[ -x '/opt/joiner/joiner' ] || { echo \"JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode.\" >&2; exit 2; }; exec '/opt/joiner/joiner' hook PreToolUse --session 'sess-c'"])
            #expect(w.env["JOINER_ROLE"] == "worker")
        }
    }

    @Test func thePatchAddsTheFlagOnce() throws {
        let dir = try tempDir("jcp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "claude-settings.json")
        try JSONSerialization.data(withJSONObject: HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "s")).write(to: url)
        CoordinatorLaunch.patchClaimHook(settingsPath: url.path, coordinator: true)
        CoordinatorLaunch.patchClaimHook(settingsPath: url.path, coordinator: true)
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let pre = try #require((root["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        #expect(commands(pre, async: false) == ["[ -x '/j' ] || { echo \"JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode.\" >&2; exit 2; }; exec '/j' hook PreToolUse --session 's' --coordinator"])
    }
}
