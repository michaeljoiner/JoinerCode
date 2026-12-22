import Testing
import Foundation
import Darwin
import JoinerProtocol
@testable import JoinerDaemonKit
@testable import JoinerHarness
@testable import JoinerIntegration

/// Coordinators on Codex, OpenCode 2 and Pi launch with what keeps them read-only, in the terminal and in
/// chat, and a worker's launch has none of it. The flags themselves were checked against the real programs
/// (`CoordinatorFence`); these pin that every launch carries them.
struct OtherCoordinatorLaunchTests {
    private func launch(_ harness: HarnessID, role: SessionRole?, chat: Bool = false,
                        script: String = "echo '[{\"name\":\"joiner\"},{\"name\":\"computer-use\"},{\"name\":\"node_repl\"}]'") throws -> JoinerDaemonKit.LaunchSpec {
        let root = try tempDir("joc")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: harness == "generic" ? "zsh" : harness)
        try "#!/bin/sh\n\(script)\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: root.appending(path: "support")),
                                       searchDirs: [bin.path], loadUserManifests: false)
        let launcher = HarnessSessionLauncher(registry: registry, daemon: DaemonHandle(),
                                              joinerCLIPath: "/opt/joiner/joiner", userStatusLine: { nil })
        let project = Project(name: "P", kind: .other, rootPath: root.path)
        var session = Session(id: "sess-o", projectID: project.id, harnessID: harness, title: "t", cwd: root.path, role: role)
        session.chatMode = chat ? true : nil
        return try launcher.launchSpec(session: session, project: project, account: nil, initialPrompt: "plan it")
    }

    private func overrides(_ args: [String]) -> [String] {
        args.indices.filter { args[$0] == "-c" && $0 + 1 < args.count }.map { args[$0 + 1] }
    }

    @Test func codexRunsInItsReadOnlySandboxWithOnlyJoinerCodesServer() throws {
        for chat in [false, true] {
            let args = try launch("codex", role: .coordinator, chat: chat).arguments
            // What `codex app-server` is given in chat: only the `-c` overrides survive.
            let c = overrides(chat ? Daemon.codexServerArguments(args) : args)
            #expect(c.contains(#"sandbox_mode="read-only""#) && c.contains(#"approval_policy="never""#))
            // Without this Codex refuses JoinerCode's own tools in the sandbox.
            #expect(c.contains(#"mcp_servers.joiner.default_tools_approval_mode="approve""#))
            #expect(c.contains("mcp_servers.computer-use.enabled=false") && c.contains("mcp_servers.node_repl.enabled=false"))
            #expect(!c.contains("mcp_servers.joiner.enabled=false"))
            #expect(c.contains("agents.enabled=false") && c.contains("features.computer_use=false"))
            let text = try #require(c.first { $0.hasPrefix("developer_instructions=") })
            #expect(text.contains("Project Coordinator") && text.contains("read-only sandbox") && !text.contains("CronCreate"))
        }
    }

    /// A server that can't be listed can't be switched off, so nothing starts.
    @Test func codexDoesNotStartWhenItsServersCantBeRead() {
        for script in ["exit 1", "echo not json", "echo '[{\"name\":\"a.b\"}]'"] {
            #expect(throws: HarnessError.self) { try launch("codex", role: .coordinator, script: script) }
        }
        #expect(throws: Never.self) { try launch("codex", role: .worker, script: "exit 1") }
    }

    @Test func openCodeDeniesEverythingButReadingAndJoinerCodesTools() throws {
        for chat in [false, true] {
            let spec = try launch("opencode2", role: .coordinator, chat: chat)
            let json = try #require(spec.environment["OPENCODE_CONFIG_CONTENT"])
            let cfg = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let agents = try #require(cfg["agents"] as? [String: [String: Any]])
            for rules in [cfg["permissions"], agents["build"]?["permissions"], agents["plan"]?["permissions"]] {
                let r = try #require(rules as? [[String: String]])
                #expect(r.first == ["action": "*", "resource": "*", "effect": "deny"])   // the last match wins
                let allowed = Set(r.dropFirst().compactMap { $0["action"] })
                #expect(allowed.isSuperset(of: ["read", "grep", "joiner_*", "execute"]))
                #expect(allowed.isDisjoint(with: ["*", "shell", "edit", "subagent", "skill", "browser"]))
            }
            #expect(cfg["default_agent"] as? String == "build")
            #expect(cfg["mcp"] != nil)
        }
    }

    @Test func piGetsAnAllowlistOfReadingTools() throws {
        for chat in [false, true] {
            let args = try launch("pi", role: .coordinator, chat: chat).arguments
            #expect(args.filter { $0 == "--tools" }.count == 1)
            let tools = try #require(args.firstIndex(of: "--tools").map { args[$0 + 1].split(separator: ",").map(String.init) })
            #expect(tools == ["read", "grep", "find", "ls", "codemode", "tool_search", "mcp__joiner__*"])
            let text = try #require(args.firstIndex(of: "--append-system-prompt").map { args[$0 + 1] })
            #expect(text.contains("Project Coordinator") && text.contains("no shell"))
        }
    }

    @Test func workersAreUntouched() throws {
        let codex = overrides(try launch("codex", role: .worker).arguments)
        #expect(!codex.contains { $0.hasPrefix("sandbox_mode") || $0.hasPrefix("approval_policy") || $0.hasSuffix("enabled=false") })
        let oc = try #require(try launch("opencode2", role: .worker).environment["OPENCODE_CONFIG_CONTENT"])
        #expect(!oc.contains("permissions"))
        let pi = try launch("pi", role: .worker).arguments
        #expect(pi.contains("+codemode,+tool_search") && !pi.contains("--append-system-prompt"))
    }

    @Test func anAgentWithoutAFenceNeverStartsAsCoordinator() {
        for h in ["agy", "gemini", "generic"] {
            #expect(throws: HarnessError.self) { try launch(h, role: .coordinator) }
        }
    }

    @Test func theTextMatchesWhatEachAgentCanDo() {
        let claude = CoordinationPrompts.coordinator(for: "claude")
        #expect(claude == CoordinationPrompts.coordinator && claude.contains("CronCreate") && claude.contains("no $ or backticks"))
        for h in ["codex", "opencode2", "pi"] {
            let t = CoordinationPrompts.coordinator(for: h)
            #expect(!t.contains("Cron") && !t.contains("backticks") && t.contains("- Start with peers_list"))
        }
    }

    @Test func theListOffersClaudeFirstAndOldDaemonsOnlyClaude() {
        func h(_ id: HarnessID, _ can: Bool?, installed: Bool = true) -> HarnessInfo {
            var i = HarnessInfo(id: id, displayName: id, glyph: "x", colorHex: "#000000", installed: installed,
                                statusStrategy: .heuristic, supportsAccounts: false)
            i.canCoordinate = can
            return i
        }
        #expect(CoordinatorHarness.choices([h("pi", true), h("agy", false), h("codex", true), h("claude", true),
                                            h("opencode2", true, installed: false)]).map(\.id) == ["claude", "codex", "pi"])
        #expect(CoordinatorHarness.choices([h("codex", nil), h("claude", nil)]).map(\.id) == ["claude"])
        #expect(CoordinatorHarness.supports("opencode"))   // retired id, now OpenCode 2
        #expect(CoordinatorHarness.refusal("agy", name: "Antigravity")?.hasPrefix("Antigravity can't be the project coordinator") == true)
    }
}
