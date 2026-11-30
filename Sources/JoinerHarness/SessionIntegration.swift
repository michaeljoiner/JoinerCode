import Foundation
import JoinerProtocol

/// One skill in the Agent Skills format: `<name>/SKILL.md`. The content comes from the JoinerMCP
/// skill pack; this module only places the files.
public struct SkillFile: Sendable, Hashable {
    public var name: String
    public var markdown: String
    public init(name: String, markdown: String) { self.name = name; self.markdown = markdown }
}

/// Files and flags that tell a harness about JoinerCode for one session. Everything goes under the
/// session folder or onto the command line; the user's own harness config is never written.
public enum SessionIntegration {
    /// Name of the per-session Claude plugin. Skills show up as `joinercode:<skill>`.
    public static let claudePluginName = "joinercode"

    /// Writes `<root>/<name>/SKILL.md` for each skill, removing skills from an earlier launch that are
    /// no longer in the list. Names that are not plain folder names are skipped.
    public static func writeSkills(_ skills: [SkillFile], into root: URL) throws {
        let fm = FileManager.default
        do { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { throw HarnessError.io("Cannot create \(root.path): \(error.localizedDescription)") }
        let wanted = Set(skills.map(\.name))
        for old in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !wanted.contains(old) {
            try? fm.removeItem(at: root.appending(path: old))
        }
        for s in skills where isPlainName(s.name) {
            let dir = root.appending(path: s.name)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(s.markdown.utf8).write(to: dir.appending(path: "SKILL.md"), options: .atomic)
            } catch { throw HarnessError.io("Cannot write skill \(s.name): \(error.localizedDescription)") }
        }
    }

    static func isPlainName(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.hasPrefix(".")
    }

    /// A Claude Code plugin folder for `--plugin-dir`: `.claude-plugin/plugin.json`, `skills/`,
    /// `themes/<slug>.json` (picked with `theme: custom:joinercode:<slug>`) and, when
    /// `imagePaneAttachmentsDir` is set, the image pane mod in `hooks/`. A relaunch removes what the
    /// new call leaves out.
    public static func writeClaudePlugin(at dir: URL, skills: [SkillFile], themes: [ClaudeTheme] = [],
                                         imagePaneAttachmentsDir: String? = nil, version: String = "1.0.0") throws {
        let manifest: [String: Any] = [
            "name": claudePluginName, "version": version,
            "description": "JoinerCode workflows: simulators, emulators, browser, App Store, coordination.",
        ]
        let metaDir = dir.appending(path: ".claude-plugin")
        do {
            try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: metaDir.appending(path: "plugin.json"), options: .atomic)
        } catch { throw HarnessError.io("Cannot write \(metaDir.path): \(error.localizedDescription)") }
        try writeSkills(skills, into: dir.appending(path: "skills"))
        try writeThemes(themes, into: dir.appending(path: "themes"))
        try writeImagePane(attachmentsDir: imagePaneAttachmentsDir, into: dir.appending(path: "hooks"))
    }

    /// `<slug>.json` per theme; files of themes no longer listed are removed, and so is the folder
    /// when the list is empty.
    static func writeThemes(_ themes: [ClaudeTheme], into root: URL) throws {
        let fm = FileManager.default
        let wanted = themes.filter { isPlainName($0.slug) }
        guard !wanted.isEmpty else { try? fm.removeItem(at: root); return }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let names = Set(wanted.map { $0.slug + ".json" })
            for old in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !names.contains(old) {
                try? fm.removeItem(at: root.appending(path: old))
            }
            for t in wanted { try t.json.write(to: root.appending(path: t.slug + ".json"), options: .atomic) }
        } catch { throw HarnessError.io("Cannot write themes in \(root.path): \(error.localizedDescription)") }
    }

    /// The image pane mod (`hooks.json` plus its module), or no `hooks/` folder when it is off.
    static func writeImagePane(attachmentsDir: String?, into root: URL) throws {
        let fm = FileManager.default
        guard let attachmentsDir else { try? fm.removeItem(at: root); return }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(ClaudeImagePane.hooksJSON.utf8).write(to: root.appending(path: "hooks.json"), options: .atomic)
            try Data(ClaudeImagePane.module(attachmentsDir: attachmentsDir).utf8)
                .write(to: root.appending(path: ClaudeImagePane.moduleFile), options: .atomic)
        } catch { throw HarnessError.io("Cannot write the image pane in \(root.path): \(error.localizedDescription)") }
    }

    // MARK: Codex

    /// A TOML basic string, for `codex -c key=<value>` (the value is parsed as TOML).
    public static func tomlString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\u%04X", u.value) }
                else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    public static func tomlArray(_ items: [String]) -> String {
        "[" + items.map(tomlString).joined(separator: ", ") + "]"
    }

    /// Variables Codex passes through to the MCP server (it starts servers with a filtered environment).
    static let codexPassThroughEnv = ["JOINER_SOCKET", "JOINER_SESSION_ID", "JOINER_PROJECT_ID", "JOINER_CLI"]

    /// `-c` overrides that register the JoinerCode MCP server for one Codex run. The tool timeout is long
    /// because builds, test runs and `ask_user` can take many minutes (Codex's default is 60 s).
    public static func codexMCPArgs(command: [String], server: String = "joiner") -> [String] {
        guard let exe = command.first else { return [] }
        let key = "mcp_servers.\(server)"
        return [
            "-c", "\(key).command=\(tomlString(exe))",
            "-c", "\(key).args=\(tomlArray(Array(command.dropFirst())))",
            "-c", "\(key).env_vars=\(tomlArray(codexPassThroughEnv))",
            "-c", "\(key).startup_timeout_sec=20",
            "-c", "\(key).tool_timeout_sec=3700",
        ]
    }

    /// A Pi extension that registers the JoinerCode MCP server for one session. Pi starts stdio servers with
    /// its own environment (`inheritEnv` defaults on in pi-mcp 1.5.2), so `JOINER_*` reach the bridge. The
    /// tool timeout is long for the same reason as Codex's (builds, `ask_user`); Pi counts it in seconds.
    public static func piMCPExtension(command: [String], server: String = "joiner") -> String {
        let config: [String: Any] = ["command": command.first ?? "", "args": Array(command.dropFirst()), "timeout": 3700]
        let json = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let name = (try? JSONSerialization.data(withJSONObject: [server], options: []))
            .map { String(decoding: $0.dropFirst().dropLast(), as: UTF8.self) } ?? "\"joiner\""
        return "export default function (pi) {\n  pi.registerMcpServer(\(name), \(json));\n}\n"
    }

    public static func codexInstructionArgs(_ text: String) -> [String] {
        ["-c", "developer_instructions=\(tomlString(text))"]
    }

    // MARK: Scout subagent (Claude workers)

    /// Name of the read-only search subagent Claude workers get. Not `Explore`, which stays Claude's own.
    public static let scoutName = "scout"
    /// Read-only built-in tools only: it searches and reads, never runs or writes.
    public static let scoutTools = ["Glob", "Grep", "Read"]
    static let scoutDescription = "Read-only search helper. Give it a question that needs a broad search or reading several files; it returns a short conclusion with file paths and line numbers, not file contents."
    static let scoutPrompt = """
    You search and read code to answer one question for another agent. Use Glob, Grep and Read; you cannot \
    edit or run anything. Read only the parts of files you need. Reply with the conclusion first, then the \
    evidence as file paths with line numbers and at most a few short quoted lines. Do not paste whole files. \
    If the answer is not in the code, say so and say where you looked.
    """

    /// The `--agents` value for a Claude worker: one `scout` agent on `model` at low effort. Sorted keys
    /// and no session details, so it is byte for byte the same on every launch and resume.
    public static func scoutAgentsJSON(model: String) -> String? {
        let agent: [String: Any] = ["description": scoutDescription, "prompt": scoutPrompt, "tools": scoutTools,
                                    "model": model, "effort": "low"]
        guard let data = try? JSONSerialization.data(withJSONObject: [scoutName: agent],
                                                     options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `["--agents", json]` for a Claude worker with a scout model, else nothing.
    public static func scoutArgs(model: String?) -> [String] {
        guard let model, ModelChoice.isValidID(model), let json = scoutAgentsJSON(model: model) else { return [] }
        return ["--agents", json]
    }
}
