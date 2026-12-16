import Foundation
import JoinerProtocol

/// A slash command the Reader's composer can offer.
struct ReaderSlashCommand: Identifiable, Hashable, Sendable {
    enum Source: String, Sendable {
        case builtIn = "Built in", project = "Project", user = "Personal", skill = "Skill", plugin = "Plugin"
    }
    /// Without the slash: "compact", "frontend:review", "skill:pdf".
    var name: String
    var summary: String
    var source: Source
    /// Takes text after it ("/compact keep the API notes").
    var takesArguments: Bool = false
    var id: String { name }
}

/// Finds the slash commands a harness offers, from its built-ins and the files it loads them from.
/// Everything is read from disk on the Mac; nothing goes through the daemon.
enum ReaderCommandCatalog {
    /// Commands for a session, built-ins first then custom ones, each list sorted. Reads small files
    /// only (front matter of each command), so it is fine to run off the main actor on open.
    static func commands(harnessID: HarnessID, configDir: String?, cwd: String) -> [ReaderSlashCommand] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var custom: [ReaderSlashCommand] = []
        let builtIns: [ReaderSlashCommand]
        switch harnessID {
        case "claude":
            // The installed CLI's own list wins; the hand-kept one fills in what the headless list leaves out.
            let live: [ReaderSlashCommand] = []
            let liveNames = Set(live.map(\.name))
            builtIns = live + claudeBuiltIns.filter { !liveNames.contains($0.name) }
            let inherited = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            let config = configDir ?? inherited ?? home + "/.claude"
            custom += markdownCommands(in: cwd + "/.claude/commands", source: .project)
            custom += markdownCommands(in: config + "/commands", source: .user)
            custom += skills(in: cwd + "/.claude/skills", prefix: "")
            custom += skills(in: config + "/skills", prefix: "")
            custom += pluginCommands(configDir: config, cwd: cwd)
        case let h where h == "codex" || h.hasPrefix("codex-"):
            builtIns = codexBuiltIns
            let config = configDir ?? home + "/.codex"
            custom += markdownCommands(in: config + "/prompts", source: .user, prefix: "prompts:", recursive: false)
        case let h where h.hasPrefix("opencode"):
            builtIns = openCodeBuiltIns
            for dir in ["command", "commands"] {
                custom += markdownCommands(in: cwd + "/.opencode/" + dir, source: .project)
                custom += markdownCommands(in: home + "/.config/opencode/" + dir, source: .user)
            }
        case "pi":
            builtIns = piBuiltIns
            let config = configDir ?? home + "/.pi/agent"
            custom += markdownCommands(in: cwd + "/.pi/prompts", source: .project, recursive: false)
            custom += markdownCommands(in: config + "/prompts", source: .user, recursive: false)
            custom += skills(in: cwd + "/.pi/skills", prefix: "skill:")
            custom += skills(in: config + "/skills", prefix: "skill:")
        default:
            builtIns = []
        }
        var seen = Set(builtIns.map(\.name))
        let unique = custom.filter { seen.insert($0.name).inserted }.sorted { $0.name < $1.name }
        return builtIns.sorted { $0.name < $1.name } + unique
    }

    /// Ranks commands for what was typed after "/": name prefix first, then name contains, then summary.
    static func filter(_ all: [ReaderSlashCommand], query: String) -> [ReaderSlashCommand] {
        let q = query.lowercased()
        guard !q.isEmpty else { return all }
        var prefix: [ReaderSlashCommand] = [], inside: [ReaderSlashCommand] = [], described: [ReaderSlashCommand] = []
        for c in all {
            let n = c.name.lowercased()
            if n.hasPrefix(q) || n.split(separator: ":").last.map({ $0.hasPrefix(q) }) == true { prefix.append(c) }
            else if n.contains(q) { inside.append(c) }
            else if c.summary.lowercased().contains(q) { described.append(c) }
        }
        return prefix + inside + described
    }

    // MARK: Files

    /// `<dir>/**/*.md`; a file in a subfolder is "<folder>:<name>" (Claude Code's namespacing).
    static func markdownCommands(in dir: String, source: ReaderSlashCommand.Source, prefix: String = "",
                                 recursive: Bool = true) -> [ReaderSlashCommand] {
        let fm = FileManager.default
        guard let e = fm.enumerator(atPath: dir) else { return [] }
        var out: [ReaderSlashCommand] = []
        while let rel = e.nextObject() as? String {
            if out.count >= 300 { break }
            guard rel.hasSuffix(".md") else { continue }
            let parts = rel.split(separator: "/").map(String.init)
            if !recursive && parts.count > 1 { continue }
            guard let file = parts.last, parts.count <= 3, !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
            let name = (parts.dropLast() + [String(file.dropLast(3))]).joined(separator: ":")
            let meta = frontMatter(dir + "/" + rel)
            out.append(ReaderSlashCommand(name: prefix + name, summary: meta.description ?? "", source: source,
                                          takesArguments: meta.takesArguments))
        }
        return out
    }

    /// `<dir>/<name>/SKILL.md`.
    static func skills(in dir: String, prefix: String, source: ReaderSlashCommand.Source = .skill) -> [ReaderSlashCommand] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted().prefix(300).compactMap { name in
            let file = dir + "/" + name + "/SKILL.md"
            guard !name.hasPrefix("."), fm.fileExists(atPath: file) else { return nil }
            let meta = frontMatter(file)
            return ReaderSlashCommand(name: prefix + (meta.name ?? name), summary: meta.description ?? "", source: source,
                                      takesArguments: true)
        }
    }

    // MARK: Claude Code plugins

    /// Commands and skills of the Claude Code plugins that are on, named the way Claude Code names
    /// them: `/<plugin>:<command>` and `/<plugin>:<skill>` (code.claude.com/docs/en/plugins-reference).
    /// Installed plugins are listed in `<config>/plugins/installed_plugins.json`. A plugin is on unless
    /// `enabledPlugins` (user settings, then the project's `.claude/settings.json` and
    /// `.claude/settings.local.json`) turns it off, or it isn't set there and its manifest says
    /// `defaultEnabled: false`.
    static func pluginCommands(configDir: String, cwd: String) -> [ReaderSlashCommand] {
        let installed = installedPlugins(configDir + "/plugins/installed_plugins.json", cwd: cwd)
        guard !installed.isEmpty else { return [] }
        let settings = pluginSettings(files: [configDir + "/settings.json", cwd + "/.claude/settings.json",
                                              cwd + "/.claude/settings.local.json"])
        var out: [ReaderSlashCommand] = []
        for key in installed.keys.sorted() {
            guard let dir = installed[key] else { continue }
            let manifest = jsonObject(dir + "/.claude-plugin/plugin.json")
            guard settings[key] ?? (manifest?["defaultEnabled"] as? Bool ?? true) else { continue }
            out += pluginComponents(dir: dir, key: key, manifest: manifest)
            if out.count >= 600 { break }
        }
        return out
    }

    /// One plugin's commands and skills. `commands` in the manifest replaces the `commands/` folder
    /// (paths to files or folders, or a map of name to `source` or `content`); `skills` adds folders.
    static func pluginComponents(dir: String, key: String, manifest: [String: Any]?) -> [ReaderSlashCommand] {
        let name = (manifest?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? String(key.split(separator: "@").first ?? Substring(key))
        let prefix = name + ":"
        let fm = FileManager.default
        let root = URL(fileURLWithPath: dir).standardizedFileURL.path
        /// A manifest path ("./extra"), kept only when it stays inside the plugin.
        func resolve(_ rel: String) -> String? {
            let p = URL(fileURLWithPath: root).appending(path: rel).standardizedFileURL.path
            return p == root || p.hasPrefix(root + "/") ? p : nil
        }
        func paths(_ v: Any?) -> [String] {
            ((v as? [String]) ?? (v as? String).map { [$0] } ?? []).compactMap(resolve)
        }
        func command(file: String, name: String, description: String? = nil) -> ReaderSlashCommand {
            let meta = frontMatter(file)
            return ReaderSlashCommand(name: prefix + name, summary: description ?? meta.description ?? "", source: .plugin,
                                      takesArguments: meta.takesArguments)
        }
        var out: [ReaderSlashCommand] = []
        if let map = manifest?["commands"] as? [String: Any] {
            for (cmd, v) in map.sorted(by: { $0.key < $1.key }) {
                let entry = v as? [String: Any]
                let desc = entry?["description"] as? String
                if let src = (entry?["source"] as? String).flatMap(resolve), fm.fileExists(atPath: src) {
                    out.append(command(file: src, name: cmd, description: desc))
                } else if entry?["content"] is String {
                    out.append(ReaderSlashCommand(name: prefix + cmd, summary: desc ?? "", source: .plugin,
                                                  takesArguments: entry?["argumentHint"] != nil))
                }
            }
        } else {
            let listed = manifest?["commands"] == nil ? [root + "/commands"] : paths(manifest?["commands"])
            for p in listed {
                if p.hasSuffix(".md") {
                    if fm.fileExists(atPath: p) { out.append(command(file: p, name: ((p as NSString).lastPathComponent as NSString).deletingPathExtension)) }
                } else {
                    out += markdownCommands(in: p, source: .plugin, prefix: prefix, recursive: false)
                }
            }
        }
        var skillDirs = [root + "/skills"] + paths(manifest?["skills"])
        if manifest?["skills"] == nil, !fm.fileExists(atPath: root + "/skills"), fm.fileExists(atPath: root + "/SKILL.md") {
            skillDirs = [root]   // a plugin that is one skill
        }
        for d in Array(Set(skillDirs)).sorted() {
            if fm.fileExists(atPath: d + "/SKILL.md") {
                let meta = frontMatter(d + "/SKILL.md")
                out.append(ReaderSlashCommand(name: prefix + (meta.name ?? (d == root ? name : (d as NSString).lastPathComponent)),
                                              summary: meta.description ?? "", source: .plugin, takesArguments: true))
            } else {
                out += skills(in: d, prefix: prefix, source: .plugin)
            }
        }
        return out
    }

    /// `enabledPlugins` per plugin key ("name@marketplace"); a later settings file overrides an earlier one.
    static func pluginSettings(files: [String]) -> [String: Bool] {
        var state: [String: Bool] = [:]
        for f in files {
            guard let map = jsonObject(f)?["enabledPlugins"] as? [String: Any] else { continue }
            for (k, v) in map { if let on = v as? Bool { state[k] = on } }
        }
        return state
    }

    /// Install folder per plugin key. Version 2 lists installs per scope; a project install whose
    /// folder contains `cwd` wins over the user install.
    static func installedPlugins(_ file: String, cwd: String) -> [String: String] {
        guard let plugins = jsonObject(file)?["plugins"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in plugins {
            let entries = (value as? [[String: Any]]) ?? (value as? [String: Any]).map { [$0] } ?? []
            var best: (rank: Int, path: String)?
            for e in entries {
                guard let path = e["installPath"] as? String, FileManager.default.fileExists(atPath: path) else { continue }
                let rank: Int
                if let project = e["projectPath"] as? String {
                    guard cwd == project || cwd.hasPrefix(project.hasSuffix("/") ? project : project + "/") else { continue }
                    rank = 2
                } else {
                    rank = 1
                }
                if rank > (best?.rank ?? 0) { best = (rank, path) }
            }
            if let best { out[key] = best.path.hasSuffix("/") ? String(best.path.dropLast()) : best.path }
        }
        return out
    }

    private static func jsonObject(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path), data.count < 4 << 20 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `name`, `description` and `argument-hint` from YAML front matter, else the first text line.
    static func frontMatter(_ path: String) -> (name: String?, description: String?, takesArguments: Bool) {
        guard let h = FileHandle(forReadingAtPath: path) else { return (nil, nil, false) }
        defer { try? h.close() }
        let head = String(decoding: (try? h.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        let lines = head.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        var name: String?, description: String?, args = head.contains("$ARGUMENTS") || head.contains("$1")
        var body = lines[...]
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") {
            for l in lines[1..<end] {
                func value(_ key: String) -> String? {
                    guard l.hasPrefix(key + ":") else { return nil }
                    let v = l.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
                    return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                }
                if let v = value("name"), !v.isEmpty { name = v }
                if let v = value("description"), !v.isEmpty { description = v }
                if value("argument-hint") != nil { args = true }
            }
            body = lines[(end + 1)...]
        }
        if description == nil, let first = body.first(where: { !$0.isEmpty }) {
            description = first.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        }
        return (name, description.map { $0.count > 140 ? String($0.prefix(140)) + "…" : $0 }, args)
    }

    // MARK: Built-ins

    private static func b(_ name: String, _ summary: String, args: Bool = false) -> ReaderSlashCommand {
        ReaderSlashCommand(name: name, summary: summary, source: .builtIn, takesArguments: args)
    }

    /// Claude Code's built-in commands and bundled skills (claude 2.1.314). Terminal-only ones (theme,
    /// scroll speed, IDE, login) are left out since the Reader can't show their pickers.
    static let claudeBuiltIns: [ReaderSlashCommand] = [
        b("add-dir", "Add a working directory", args: true), b("advisor", "Let Claude consult a stronger model at key moments"),
        b("autocompact", "Set how full the context gets before summarizing"), b("branch", "Branch the conversation at this point"),
        b("btw", "Ask a side question without interrupting", args: true), b("clear", "Start a new session with empty context"),
        b("code-review", "Review the current diff for bugs", args: true), b("compact", "Summarize the conversation to free context", args: true),
        b("config", "Open settings"), b("context", "Show context usage"), b("copy", "Copy Claude's last response"),
        b("diff", "View uncommitted changes"), b("doctor", "Check the installation"),
        b("effort", "Set the effort level", args: true), b("export", "Export the conversation", args: true),
        b("fast", "Toggle fast mode"), b("fork", "Copy this conversation into a background session"),
        b("goal", "Keep working until a condition is met", args: true), b("help", "Show help"), b("hooks", "View hooks"),
        b("init", "Write a CLAUDE.md for this project"), b("login", "Sign in to this agent's account"),
        b("logout", "Sign out of this agent's account"), b("loop", "Run a prompt on a repeating interval", args: true),
        b("mcp", "Manage MCP servers"), b("memory", "Edit CLAUDE.md files and memory"), b("model", "Choose the model", args: true),
        b("permissions", "Manage permission rules"), b("plan", "Enter plan mode or view the plan"), b("plugin", "Manage plugins"),
        b("recap", "Write a one-line session recap"), b("release-notes", "Show release notes"),
        b("reload-plugins", "Activate pending plugin changes"), b("reload-skills", "Pick up skills changed on disk"),
        b("rename", "Rename the conversation", args: true), b("resume", "Resume a previous conversation"),
        b("rewind", "Go back to an earlier point"), b("schedule", "Create and manage scheduled agents", args: true),
        b("security-review", "Review pending changes for security issues"), b("simplify", "Clean up the changed code"),
        b("skills", "List available skills"), b("status", "Show version, model and account"),
        b("subtask", "Send a subagent off with your full context", args: true), b("tasks", "Manage background work"),
        b("todos", "Show the todo list"), b("usage", "Show session cost and plan usage"), b("workflows", "Browse workflows"),
    ]

    /// Codex CLI's built-in commands (codex-cli 0.15x).
    static let codexBuiltIns: [ReaderSlashCommand] = [
        b("approvals", "Choose what Codex may do without asking"), b("compact", "Summarize the conversation"),
        b("diff", "Show the git diff"), b("init", "Write an AGENTS.md for this project"), b("mcp", "List MCP tools"),
        b("mention", "Mention a file", args: true), b("model", "Choose the model and reasoning effort"),
        b("new", "Start a new conversation"), b("review", "Review the current changes"), b("status", "Show session settings and usage"),
    ]

    /// OpenCode's built-in commands (opencode 1.x).
    static let openCodeBuiltIns: [ReaderSlashCommand] = [
        b("compact", "Summarize the session"), b("editor", "Open an external editor"), b("export", "Export the conversation"),
        b("help", "Show help"), b("init", "Write an AGENTS.md for this project"), b("models", "List models"),
        b("new", "Start a new session"), b("redo", "Redo an undone message"), b("sessions", "List sessions"),
        b("share", "Share the session"), b("themes", "List themes"), b("undo", "Undo the last message"),
    ]

    /// Pi's built-in commands (pi-mono docs/slash-commands.md, 2026-10).
    static let piBuiltIns: [ReaderSlashCommand] = [
        b("changelog", "Show changelog entries"), b("clone", "Duplicate the session here"),
        b("compact", "Compact the context", args: true), b("copy", "Copy the last answer"), b("export", "Export the session", args: true),
        b("fork", "Start a new session from an earlier message"), b("hotkeys", "Show keyboard shortcuts"),
        b("mcp", "Manage MCP servers"), b("model", "Choose the model", args: true), b("name", "Name the session", args: true),
        b("new", "Start a new session"), b("reload", "Reload extensions, skills and templates"), b("resume", "Switch to another session"),
        b("session", "Show session information"), b("settings", "Open settings"), b("thinking", "Set the thinking level", args: true),
        b("tree", "Navigate the session tree"),
    ]
}

extension ReaderCommandCatalog {
    /// Catalogs read in the last five minutes, per (harness, config folder, working folder), so
    /// reopening a Reader doesn't read every command file again.
    @MainActor private static var recent: [String: (at: Date, commands: [ReaderSlashCommand])] = [:]
    static let cacheLifetime: TimeInterval = 300

    @MainActor
    static func cached(harnessID: HarnessID, configDir: String?, cwd: String) async -> [ReaderSlashCommand] {
        let key = "\(harnessID)|\(configDir ?? "")|\(cwd)"
        if let hit = recent[key], Date().timeIntervalSince(hit.at) < cacheLifetime { return hit.commands }
        let list = await Task.detached(priority: .utility) {
            commands(harnessID: harnessID, configDir: configDir, cwd: cwd)
        }.value
        if recent.count >= 32 { recent = recent.filter { Date().timeIntervalSince($0.value.at) < cacheLifetime } }
        recent[key] = (Date(), list)
        return list
    }
}

/// Where a slash command typed into a chat session's message box goes. A chat session runs Claude in
/// print mode, which has none of the commands that live in Claude's own terminal screen (`/usage`,
/// `/login`, `/config`); sent as a message they would do nothing.
enum ReaderChatRoute: Equatable, Sendable {
    /// Sent to the agent as before: `/compact`, prompt commands, custom commands and skills.
    case agent
    /// Run in a small terminal on the agent's account, beside the chat: these are about the account
    /// or the project, not this conversation. `arguments` follow `claude`.
    case panel(arguments: [String])
    /// About this conversation and only in its own terminal (`/rewind`, `/resume`): Open in Terminal.
    case agentTerminal
    /// Set with the menus under the message box.
    case pickers

    /// The route for `/name args` in a chat session of `harnessID`. Only Claude has terminal-only
    /// commands here; other harnesses send everything to the agent.
    static func route(_ name: String, arguments: String = "", harnessID: HarnessID) -> ReaderChatRoute {
        guard harnessID == "claude" else { return .agent }
        let args = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "login": return .panel(arguments: ["auth", "login"])
        case "logout": return .panel(arguments: ["auth", "logout"])
        case _ where panelCommands.contains(name):
            return .panel(arguments: ["/" + name + (args.isEmpty ? "" : " " + args)])
        case _ where agentTerminalCommands.contains(name): return .agentTerminal
        case "model", "effort", "fast": return .pickers
        default: return .agent
        }
    }

    /// Account and project commands that need Claude's terminal screen.
    static let panelCommands: Set<String> = [
        "usage", "status", "config", "doctor", "mcp", "permissions", "hooks", "plugin", "memory", "help",
        "release-notes", "skills", "agents", "statusline", "terminal-setup", "privacy-settings", "upgrade",
    ]
    /// Commands about this conversation that need its own terminal.
    static let agentTerminalCommands: Set<String> = [
        "resume", "rewind", "diff", "copy", "export", "tasks", "branch", "fork", "clear", "todos", "workflows",
    ]

    /// The palette's note for a command that doesn't go to the agent, nil for one that does.
    var paletteNote: String? {
        switch self {
        case .agent: nil
        case .panel: "Opens a terminal"
        case .agentTerminal: "Needs Open in Terminal"
        case .pickers: "Use the menus below"
        }
    }
}
