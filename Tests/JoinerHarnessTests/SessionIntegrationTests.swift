import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct SessionIntegrationTests {
    let skills = [SkillFile(name: "joiner-basics", markdown: "---\nname: joiner-basics\ndescription: \"x\"\n---\n\nBody\n"),
                  SkillFile(name: "joiner-browser", markdown: "---\nname: joiner-browser\ndescription: \"y\"\n---\n\nB\n")]
    let hint = "Shared Mac. Say \"hi\" {not a placeholder}\nsecond line"

    func registry(_ root: URL, bins: [String]) -> HarnessRegistry {
        HarnessRegistry(paths: HarnessPaths(supportRoot: root), searchDirs: [fakeBin(bins)], loadUserManifests: false)
    }

    @Test func claudeGetsPluginDirAndAppendedPrompt() throws {
        let root = tempDir("si")
        let r = registry(root, bins: ["claude"])
        let s = makeSession()
        let spec = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: "go", joinerCLIPath: "/j",
                                    sessionInstructions: hint, skills: skills)
        let a = spec.arguments
        let plugin = try #require(a.firstIndex(of: "--plugin-dir").map { a[$0 + 1] })
        #expect(plugin == r.paths.sessionDir(s.id).appending(path: "claude-plugin").path)
        let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: plugin + "/.claude-plugin/plugin.json"))) as? [String: Any])
        #expect(manifest["name"] as? String == "joinercode")
        #expect(try String(contentsOfFile: plugin + "/skills/joiner-browser/SKILL.md", encoding: .utf8).contains("name: joiner-browser"))
        // The prompt keeps its braces: it is appended literally, not template-expanded.
        #expect(a.firstIndex(of: "--append-system-prompt").map { a[$0 + 1] } == hint)
        #expect(a.first == "go")
        // --mcp-config is variadic; the plugin dir must come before it.
        #expect(try #require(a.firstIndex(of: "--plugin-dir")) < (try #require(a.firstIndex(of: "--mcp-config"))))
    }

    @Test func claudeWithoutSkillsStillGetsThePluginForItsThemes() throws {
        let r = registry(tempDir("si"), bins: ["claude"])
        let spec = try r.launchSpec(session: makeSession(), project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        let plugin = try #require(spec.arguments.firstIndex(of: "--plugin-dir").map { spec.arguments[$0 + 1] })
        #expect(!FileManager.default.fileExists(atPath: plugin + "/skills/joiner-basics"))
        #expect(FileManager.default.fileExists(atPath: plugin + "/themes/oled-dark.json"))
        #expect(!spec.arguments.contains("--append-system-prompt"))
    }

    @Test func relaunchRemovesStaleSkills() throws {
        let dir = tempDir("sk")
        try SessionIntegration.writeSkills(skills, into: dir)
        try SessionIntegration.writeSkills([skills[0]], into: dir)
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "joiner-basics/SKILL.md").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "joiner-browser").path))
        try SessionIntegration.writeSkills([SkillFile(name: "../escape", markdown: "x")], into: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.deletingLastPathComponent().appending(path: "escape").path))
    }

    @Test func codexUsesConfigOverridesOnly() throws {
        let root = tempDir("si")
        let r = registry(root, bins: ["codex"])
        let m = try #require(r.manifest("codex"))
        #expect(m.toolProfile == "full")
        let spec = try r.launchSpec(session: makeSession(harness: "codex"), project: makeProject(), account: nil,
                                    initialPrompt: "fix it", joinerCLIPath: "/j",
                                    mcpServerCommand: ["/opt/J oiner/joiner", "mcp", "--session", "s1"],
                                    sessionInstructions: hint, skills: skills)
        let a = spec.arguments
        // The prompt follows the -c overrides (capability flags such as --search may follow it).
        #expect(try #require(a.firstIndex(of: "fix it")) > (try #require(a.lastIndex(of: "-c"))))
        #expect(a.contains(#"mcp_servers.joiner.command="/opt/J oiner/joiner""#))
        #expect(a.contains(#"mcp_servers.joiner.args=["mcp", "--session", "s1"]"#))
        #expect(a.contains("mcp_servers.joiner.tool_timeout_sec=3700"))
        #expect(a.contains(#"developer_instructions="Shared Mac. Say \"hi\" {not a placeholder}\nsecond line""#))
        for (i, x) in a.enumerated() where x.contains("=") && i < a.count - 1 { #expect(a[i - 1] == "-c", "\(x)") }
        #expect(spec.environment["CODEX_HOME"] == nil)   // no account: the user's own ~/.codex
        // Nothing written for Codex: no skills folder, no config file.
        #expect(!FileManager.default.fileExists(atPath: r.paths.sessionDir(makeSession().id).path))
        let acct = try r.launchSpec(session: makeSession(harness: "codex"), project: makeProject(),
                                    account: Account(id: "a", harnessID: "codex", label: "Pro", configDir: "/acct/a/codex"),
                                    initialPrompt: nil, joinerCLIPath: "/j")
        #expect(acct.environment["CODEX_HOME"] == "/acct/a/codex")
    }

    @Test func opencode2GetsMCPSkillsAndInstructionFile() throws {
        let root = tempDir("si")
        let r = registry(root, bins: ["opencode2"])
        let s = makeSession(harness: "opencode2")
        let spec = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j",
                                    sessionInstructions: hint, skills: skills)
        let content = try #require(spec.environment["OPENCODE_CONFIG_CONTENT"])
        let cfg = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let files = try #require(cfg["instructions"] as? [String])
        #expect(try String(contentsOfFile: files[0], encoding: .utf8) == hint)
        #expect(((cfg["mcp"] as? [String: Any])?["servers"] as? [String: Any])?["joiner"] != nil)
        #expect(cfg["skills"] != nil)
    }

    @Test func tomlEscaping() {
        #expect(SessionIntegration.tomlString("a\"b\\c\n\u{01}") == #""a\"b\\c\n\u0001""#)
        #expect(SessionIntegration.tomlArray(["x", "y z"]) == #"["x", "y z"]"#)
    }

    @Test func codexResumeAndForkAreSubcommands() throws {
        let root = tempDir("si")
        let r = registry(root, bins: ["codex"])
        let s = makeSession(harness: "codex")
        let resume = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: "next", joinerCLIPath: "/j",
                                      resumeConversationID: "019a-thread", sessionInstructions: hint)
        // `codex resume <id>` first, then the -c overrides (the subcommand takes them too), then the prompt.
        #expect(Array(resume.arguments.prefix(3)) == ["resume", "019a-thread", "-c"])
        #expect(try #require(resume.arguments.firstIndex(of: "next")) > (try #require(resume.arguments.lastIndex(of: "-c"))))
        #expect(resume.arguments.contains { $0.hasPrefix("mcp_servers.joiner.command=") })
        let fork = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j",
                                    resumeConversationID: "019a-thread", fork: true)
        #expect(Array(fork.arguments.prefix(2)) == ["fork", "019a-thread"])
        #expect(!fork.arguments.contains("resume"))
        let fresh = try r.launchSpec(session: s, project: makeProject(), account: nil, initialPrompt: nil, joinerCLIPath: "/j")
        #expect(fresh.arguments.first == "-c")
    }

    @Test func conversationSpecDecodesWithoutNewFields() throws {
        let c = try JSONDecoder().decode(ConversationSpec.self, from: Data(#"{"resumeArgs":["--resume","{conversationID}"]}"#.utf8))
        #expect(c.resumeCommand.isEmpty && c.forkCommand.isEmpty && c.resumeArgs == ["--resume", "{conversationID}"])
        let d = try JSONDecoder().decode(ConversationSpec.self, from: Data(#"{"resumeCommand":["resume","{conversationID}"]}"#.utf8))
        #expect(d.resumeCommand == ["resume", "{conversationID}"] && d.resumeArgs.isEmpty)
    }

    @Test func opencode2GetsServersSchemaSkillsArrayAndStandalone() throws {
        let root = tempDir("si")
        let r = registry(root, bins: ["opencode2"])
        let spec = try r.launchSpec(session: makeSession(harness: "opencode2"), project: makeProject(), account: nil,
                                    initialPrompt: "go", joinerCLIPath: "/j", mcpServerCommand: ["/j", "mcp"],
                                    sessionInstructions: hint, skills: skills)
        #expect(spec.arguments == ["--standalone", "--prompt", "go"])
        // OPENCODE_CONFIG_DIR replaces the user's config folder in OpenCode 2, so it is never set.
        #expect(spec.environment["OPENCODE_CONFIG_DIR"] == nil)
        let content = try #require(spec.environment["OPENCODE_CONFIG_CONTENT"])
        let cfg = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let server = try #require(((cfg["mcp"] as? [String: Any])?["servers"] as? [String: Any])?["joiner"] as? [String: Any])
        #expect(server["command"] as? [String] == ["/j", "mcp"])
        let skillDirs = try #require(cfg["skills"] as? [String])
        #expect(FileManager.default.fileExists(atPath: skillDirs[0] + "/joiner-basics/SKILL.md"))
        #expect((cfg["instructions"] as? [String])?.count == 1)
    }

    @Test func userManifestDecodesNewFields() throws {
        let m = try JSONDecoder().decode(HarnessManifest.self, from: Data(#"{"id":"x","skills":"opencodeConfigDir","instructions":"claudeAppendSystemPrompt","toolProfile":"full"}"#.utf8))
        #expect(m.skills == .opencodeConfigDir && m.instructions == .claudeAppendSystemPrompt && m.toolProfile == "full")
        let d = try JSONDecoder().decode(HarnessManifest.self, from: Data(#"{"id":"y"}"#.utf8))
        #expect(d.skills == SkillInjection.none && d.instructions == InstructionInjection.none && d.toolProfile == "core")
    }
}
