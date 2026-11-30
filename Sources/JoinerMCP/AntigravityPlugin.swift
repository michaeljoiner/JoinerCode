import Foundation

extension SkillPack {
    /// Writes `<root>/<name>/SKILL.md` for each skill and removes skill folders a previous export wrote
    /// that are no longer in the list (only ones named like a pack skill). Returns the files written.
    @discardableResult
    public static func export(_ skills: [Skill] = all, to root: URL) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let wanted = Set(skills.map(\.name))
        for old in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where old.hasPrefix("joiner-") && !wanted.contains(old) {
            try? fm.removeItem(at: root.appending(path: old))
        }
        var written: [URL] = []
        for s in skills where Skill.isValidName(s.name) {
            let dir = root.appending(path: s.name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appending(path: "SKILL.md")
            try Data(s.markdown.utf8).write(to: file, options: .atomic)
            written.append(file)
        }
        return written
    }
}

/// The opt-in JoinerCode plugin for Antigravity CLI (agy). agy has no per-run MCP, skills or settings
/// option for MCP (`agy --settings` rejects `mcpServers`, cli 1.4.10), so the user installs this once from
/// Settings. Checked live on agy 1.4.10 (2026-10-29) with a workspace copy of the same plugin: agy starts
/// the server as `joinercode_joiner`, passes its own environment through (so `JOINER_SESSION_ID`,
/// `JOINER_TOOLS` and `JOINER_ROLE` from the JoinerCode launch reach `joiner mcp`), runs tools and lists
/// the skills. Outside JoinerCode the bridge has no session id and shows every tool.
public enum AntigravityPlugin {
    public static let name = "joinercode"

    /// `~/.gemini/config/plugins`, where agy loads user plugins.
    public static var defaultPluginsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gemini/config/plugins")
    }

    public static func directory(pluginsRoot: URL = defaultPluginsRoot) -> URL { pluginsRoot.appending(path: name) }

    /// True when our plugin (by its `plugin.json` name) is in the folder.
    public static func isInstalled(pluginsRoot: URL = defaultPluginsRoot) -> Bool {
        isOurs(directory(pluginsRoot: pluginsRoot))
    }

    /// Writes `plugin.json`, `mcp_config.json` (server `joiner` running `<joinerCLI> mcp`) and `skills/`.
    /// Re-running updates it in place, for example after the app moves.
    @discardableResult
    public static func install(joinerCLIPath: String, pluginsRoot: URL = defaultPluginsRoot,
                               skills: [Skill] = SkillPack.all) throws -> URL {
        let dir = directory(pluginsRoot: pluginsRoot)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) && !isOurs(dir) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: dir.path,
                NSLocalizedDescriptionKey: "\(dir.path) holds another plugin named \(name). Remove it first."])
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let plugin: [String: Any] = [
            "name": name,
            "description": "JoinerCode tools and workflows: simulators, emulators, browser, App Store, coordination.",
        ]
        let mcp: [String: Any] = ["mcpServers": ["joiner": ["command": joinerCLIPath, "args": ["mcp"]]]]
        try write(plugin, to: dir.appending(path: "plugin.json"))
        try write(mcp, to: dir.appending(path: "mcp_config.json"))
        try SkillPack.export(skills, to: dir.appending(path: "skills"))
        return dir
    }

    /// Deletes the plugin folder, only when it is ours.
    public static func remove(pluginsRoot: URL = defaultPluginsRoot) throws {
        let dir = directory(pluginsRoot: pluginsRoot)
        guard isOurs(dir) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    static func isOurs(_ dir: URL) -> Bool {
        guard let data = FileManager.default.contents(atPath: dir.appending(path: "plugin.json").path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return obj["name"] as? String == name
    }

    private static func write(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }
}
