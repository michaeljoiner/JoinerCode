import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct ClaudeLeanStartTests {
    private func folders() throws -> (config: URL, project: URL, root: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "lean-\(UUID().uuidString.prefix(8))")
        let c = root.appending(path: "claude"), p = root.appending(path: "app")
        for d in [c, p] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        return (c, p, root)
    }

    @Test func aPlainProjectGetsShortListings() throws {
        let f = try folders()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try "Track work in ledger. NEVER use Claude Artifacts. See docs/setup.md.".write(to: f.config.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
        let lean = ClaudeLeanStart.plan(configDir: f.config, projectRoot: f.project)
        #expect(lean.dropsConnectors && lean.dropsArtifacts)
        #expect(lean.nameOnlySkills.contains("anthropic-skills:pptx") && lean.nameOnlySkills.contains("anthropic-skills:docs"))
        #expect(lean.nameOnlySkills.contains("claude-api"))
        // Everyday coding skills keep their descriptions.
        for s in ["code-review", "simplify", "verify", "run", "debug", "loop"] { #expect(!lean.nameOnlySkills.contains(s)) }
        var settings: [String: Any] = ["hooks": [String: Any]()]
        lean.apply(to: &settings)
        #expect(settings["disableClaudeAiConnectors"] as? Bool == true && settings["enableArtifact"] as? Bool == false)
        #expect((settings["skillOverrides"] as? [String: String])?["anthropic-skills:xlsx"] == "name-only")
        // Nothing blocks an MCP server the owner added (ledger).
        #expect(settings["deniedMcpServers"] == nil && settings["hooks"] != nil)
        #expect(lean.note.contains("connectors") && lean.note.contains("Skills and connectors > Everything"))
    }

    @Test func whatTheInstructionsNameStays() throws {
        let f = try folders()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try "Write reports with the docs skill, schedules with `schedule`. Check Gmail for receipts. Use /pdf.".write(to: f.project.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: f.project.appending(path: ".claude/skills/dataviz"), withIntermediateDirectories: true)
        try #"{"dependencies":{"@anthropic-ai/sdk":"1"}}"#.write(to: f.project.appending(path: "package.json"), atomically: true, encoding: .utf8)
        let lean = ClaudeLeanStart.plan(configDir: f.config, projectRoot: f.project)
        #expect(!lean.dropsConnectors && lean.note.isEmpty)
        for s in ["anthropic-skills:docs", "anthropic-skills:pdf", "schedule", "dataviz", "claude-api"] { #expect(!lean.nameOnlySkills.contains(s), "\(s)") }
        #expect(lean.nameOnlySkills.contains("anthropic-skills:docx"))
    }

    @Test func plainWordsAreNotMentions() {
        #expect(!ClaudeLeanStart.mentions("read docs/compute-hosts.md and the docs folder", skill: "docs"))
        #expect(ClaudeLeanStart.mentions("run /docs first", skill: "docs"))
        #expect(!ClaudeLeanStart.mentionsConnector("notes from our meetings", known: ["claude.ai Meetings"]))
        #expect(ClaudeLeanStart.mentionsConnector("use the claude.ai meetings server", known: ["claude.ai Meetings"]))
    }

    @Test func theProjectsChoiceBeatsTheGlobalOne() throws {
        typealias D = HarnessLaunchDefaults
        #expect(LaunchDefaultsResolver.leanListings(project: nil, global: nil))
        #expect(!LaunchDefaultsResolver.leanListings(project: nil, global: D(listings: "full")))
        #expect(LaunchDefaultsResolver.leanListings(project: D(listings: "lean"), global: D(listings: "full")))
        #expect(!LaunchDefaultsResolver.leanListings(project: D(listings: "full"), global: nil))
        #expect(!D(listings: "full").isEmpty && D(listings: "some").problem(effortLevels: []) != nil && D(listings: "full").problem(effortLevels: []) == nil)
        // Files written before the field existed still load.
        let old = try JSONDecoder().decode(D.self, from: Data(#"{"scoutModel":"sonnet"}"#.utf8))
        #expect(old.listings == nil && old.scoutModel == "sonnet")
    }
}
