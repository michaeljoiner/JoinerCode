import Foundation
import JoinerProtocol

/// What a Claude agent JoinerCode starts leaves out of its first request to save tokens: claude.ai
/// connectors, the Artifact tool, and the descriptions of skills that don't fit a coding project (their
/// names stay listed, so the agent and the owner can still use them). Only settings in the session's own
/// file change; the owner's `~/.claude` is read, never written. Turned off with `listings: full`
/// (`HarnessLaunchDefaults.listings`), globally or for one project.
///
/// Every key was checked against claude 2.1.354 and code.claude.com/docs (settings reference) on 2026-12-21.
/// A one-line `-p` prompt on the owner's setup went from 29,778 input tokens to 22,164.
public struct ClaudeLeanStart: Sendable, Equatable {
    /// Skills listed by name only (`skillOverrides`).
    public var nameOnlySkills: [String] = []
    /// `disableClaudeAiConnectors`. Servers the owner added with `claude mcp add` are not affected.
    public var dropsConnectors = false
    /// `enableArtifact: false`; agents use `page_save` (the Showcase) instead.
    public var dropsArtifacts = false

    /// Skills that come with a claude.ai account (`anthropic-skills:` prefix): documents, mail and browsers.
    static let accountSkills = ["built-in-browser", "chrome-browser", "computer-use", "deep-research", "docs", "docx",
                                "google-workspace", "import-memory", "morning", "pdf", "pptx", "skill-creator", "xlsx"]
    /// Skills bundled with Claude Code about Claude Code itself or claude.ai, not about the project's code.
    static let bundledSkills = ["batch", "claude-approvals", "dataviz", "deep-research", "design-sync", "eval-builder",
                                "fewer-permission-prompts", "keybindings-help", "plugin-authoring", "run-skill-generator",
                                "schedule", "update-config", "workflow-authoring"]
    /// Kept in full when the project uses the Claude API.
    static let claudeAPISkill = "claude-api"

    /// - Parameters:
    ///   - configDir: the account's Claude folder (its CLAUDE.md, skills and list of connectors).
    ///   - projectRoot: the project (or worktree) folder.
    public static func plan(configDir: URL, projectRoot: URL) -> ClaudeLeanStart {
        let rules = instructionText(configDir: configDir, projectRoot: projectRoot)
        let roots = [configDir.appending(path: "skills"), projectRoot.appending(path: ".claude/skills")]
        // A skill of the owner's with a bundled skill's name replaces it: that one stays as it is.
        func ownersOwn(_ name: String) -> Bool {
            roots.contains { FileManager.default.fileExists(atPath: $0.appending(path: name).path) }
        }
        var names = accountSkills.filter { !mentions(rules, skill: $0) }.map { "anthropic-skills:" + $0 }
        names += bundledSkills.filter { !mentions(rules, skill: $0) && !ownersOwn($0) }
        if !mentions(rules, skill: claudeAPISkill), !ownersOwn(claudeAPISkill), !usesClaudeAPI(projectRoot) { names.append(claudeAPISkill) }
        return ClaudeLeanStart(nameOnlySkills: names.sorted(),
                               dropsConnectors: !mentionsConnector(rules, known: knownConnectors(configDir)),
                               dropsArtifacts: true)
    }

    /// Adds this to a session's settings.
    public func apply(to settings: inout [String: Any]) {
        if !nameOnlySkills.isEmpty {
            settings["skillOverrides"] = Dictionary(uniqueKeysWithValues: nameOnlySkills.map { ($0, "name-only") })
        }
        if dropsConnectors { settings["disableClaudeAiConnectors"] = true }
        if dropsArtifacts { settings["enableArtifact"] = false }
    }

    /// Tells the agent what is missing, so it says so instead of working around it. Empty when nothing it
    /// could need was left out.
    public var note: String {
        dropsConnectors
            ? " claude.ai connectors (Gmail, Drive, Calendar and others) are off for this agent to save tokens. If the task needs one, "
                + "tell the owner: Agent defaults > Claude Code > Skills and connectors > Everything, in the project's menu, brings them back."
            : ""
    }

    // MARK: What the owner's instructions ask for

    static let maxInstructionBytes = 256 * 1024

    /// The CLAUDE.md files this session will read.
    static func instructionText(configDir: URL, projectRoot: URL) -> String {
        let files = [configDir.appending(path: "CLAUDE.md")]
            + ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md", "AGENTS.md"].map { projectRoot.appending(path: $0) }
        return files.compactMap { u -> String? in
            guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
            defer { try? h.close() }
            return (try? h.read(upToCount: maxInstructionBytes)).flatMap { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n").lowercased()
    }

    /// A hyphenated name counts wherever it stands alone. One plain word ("docs", "schedule") has to look
    /// like a skill: `/docs`, `docs skill`, `anthropic-skills:docs` or in backticks.
    static func mentions(_ text: String, skill: String) -> Bool {
        let n = NSRegularExpression.escapedPattern(for: skill)
        let pattern = skill.contains("-")
            ? "(?<![a-z0-9-])\(n)(?![a-z0-9-])"
            : "(?<![a-z0-9./-])/\(n)(?![a-z0-9/-])|anthropic-skills:\(n)|`\(n)`|(?<![a-z0-9-])\(n) skill"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    static func mentionsConnector(_ text: String, known: [String]) -> Bool {
        let names = ["claude.ai connector", "mcp__claude_ai", "gmail", "google drive", "google calendar"]
            + known.map { $0.lowercased() } + known.map { $0.lowercased().replacingOccurrences(of: "claude.ai ", with: "") + " connector" }
        return names.contains { !$0.isEmpty && text.contains($0) }
    }

    /// Names of connectors this account has used (`claudeAiMcpEverConnected` in `.claude.json`).
    static func knownConnectors(_ configDir: URL) -> [String] {
        let inside = configDir.appending(path: ".claude.json")
        let url = FileManager.default.fileExists(atPath: inside.path) ? inside
            : configDir.deletingLastPathComponent().appending(path: ".claude.json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return (obj["claudeAiMcpEverConnected"] as? [String]) ?? []
    }

    /// The project's own dependency files name Anthropic's SDK.
    static func usesClaudeAPI(_ root: URL) -> Bool {
        ["package.json", "requirements.txt", "pyproject.toml", "Package.swift", "go.mod", "Gemfile", "Cargo.toml", "composer.json"].contains {
            guard let data = try? Data(contentsOf: root.appending(path: $0)), data.count < 1 << 20 else { return false }
            return String(decoding: data, as: UTF8.self).lowercased().contains("anthropic")
        }
    }
}
