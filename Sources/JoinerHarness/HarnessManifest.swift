import Foundation
import JoinerProtocol

/// How a harness gets status hooks injected at launch.
public enum HookInjection: String, Codable, Sendable {
    /// Per-session settings JSON passed with `--settings` (Claude Code).
    case claudeSettings
    case none
}

/// How the JoinerCode MCP server is registered with a harness at launch.
public enum MCPInjection: String, Codable, Sendable {
    /// `--mcp-config <file>` (Claude Code).
    case claudeMcpConfig
    /// Inline JSON config in the `OPENCODE_CONFIG_CONTENT` environment variable.
    case opencodeConfigContent
    /// OpenCode 2: the same variable with the `mcp.servers` schema. Needs `--standalone` in `args` so the
    /// variable reaches a private server instead of the shared background service.
    case opencode2ConfigContent
    /// Antigravity has no per-run MCP option (`agy --settings` rejects `mcpServers`, cli 1.4.10). The server
    /// comes from the opt-in JoinerCode plugin (`AntigravityPlugin`), which reads the session from
    /// `JOINER_SESSION_ID`; nothing is injected at launch.
    case agyMcpAdd
    /// Pi has no MCP flag, but an extension loaded with `--extension <file>` can register a server for the
    /// session (`pi.registerMcpServer`, docs/extensions.md, pi 1.5.2). The file goes in the session folder,
    /// so neither the project's `.pi/mcp.json` nor the user's `~/.pi/agent/mcp.json` is written.
    case piExtension
    /// `-c mcp_servers.joiner.*=...` config overrides on the command line (Codex). Nothing is written.
    case codexConfigOverrides
    case none
}

/// How the JoinerCode skill pack reaches a harness for one session. Every harness can also read the
/// skills through the MCP server (`joiner_help {skill}`, resources and prompts).
public enum SkillInjection: String, Codable, Sendable {
    /// A per-session plugin folder passed with `--plugin-dir` (Claude Code). Skills appear as `joinercode:<name>`.
    case claudePluginDir
    /// `OPENCODE_CONFIG_DIR=<sessionDir>/opencode` holding `skills/<name>/SKILL.md` (OpenCode 1.x).
    case opencodeConfigDir
    /// `<sessionDir>/skills` listed in the `skills` array of `OPENCODE_CONFIG_CONTENT` (OpenCode 2, where
    /// `OPENCODE_CONFIG_DIR` replaces the user's config folder instead of adding to it).
    case opencodeSkillsConfig
    case none
}

/// How the session's JoinerCode instructions (shared-Mac rules, coordination role) are added to the
/// harness's own system prompt without touching instruction files.
public enum InstructionInjection: String, Codable, Sendable {
    /// `--append-system-prompt <text>` (Claude Code).
    case claudeAppendSystemPrompt
    /// `-c developer_instructions="<text>"` (Codex).
    case codexDeveloperInstructions
    /// A session file listed in `instructions` inside `OPENCODE_CONFIG_CONTENT` (OpenCode 1.x and 2).
    case opencodeInstructionsFile
    case none
}

public struct VersionSpec: Codable, Sendable, Hashable {
    public var args: [String]
    /// First capture group is the version. Falls back to the first `\d+(\.\d+)+` match.
    public var regex: String?
    public init(args: [String] = ["--version"], regex: String? = nil) { self.args = args; self.regex = regex }
}

public struct LatestSource: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case npm, github, brew, url, command }
    public var kind: Kind
    /// npm package, "owner/repo", brew formula (prefix "cask:" for casks), URL, or shell command.
    public var value: String
    /// For `url` and `command`: first capture group is the version.
    public var regex: String?
    public init(kind: Kind, value: String, regex: String? = nil) { self.kind = kind; self.value = value; self.regex = regex }
}

public struct UpdateMethod: Codable, Sendable, Hashable {
    public var id: String
    /// The method applies when the resolved executable path (or its realpath) contains any of these.
    /// An empty list matches everything (use it last as the fallback).
    public var detectPathContains: [String]
    /// argv. "{exe}" is replaced by the resolved executable path; other names are resolved on PATH.
    public var command: [String]
    /// Set when this install can't be updated in place (the package moved to a new name): the update
    /// is refused with this text and automatic updates skip it. Nil for a normal method.
    public var refusal: String?
    public init(id: String, detectPathContains: [String] = [], command: [String], refusal: String? = nil) {
        self.id = id; self.detectPathContains = detectPathContains; self.command = command; self.refusal = refusal
    }

    /// Picks the method for an install from its executable path and that path with symlinks resolved.
    /// Package-manager folders in the resolved path win: `/opt/homebrew/bin/codex` is only Homebrew's
    /// bin folder holding npm's symlink (`../lib/node_modules/@openai/codex/...`), so methods that look for
    /// `node_modules` are tried before the rest, and the resolved path before the one on PATH.
    public static func pick(_ methods: [UpdateMethod], executable: String, resolved: String) -> UpdateMethod? {
        let detecting = methods.filter { !$0.detectPathContains.isEmpty }
        let isNPM: (UpdateMethod) -> Bool = { $0.detectPathContains.contains { $0.contains("node_modules") } }
        let ordered = detecting.filter(isNPM) + detecting.filter { !isNPM($0) }
        for path in [resolved, executable] {
            if let m = ordered.first(where: { $0.detectPathContains.contains(where: path.contains) }) { return m }
        }
        return methods.first { $0.detectPathContains.isEmpty }
    }
}

/// Describes one agent CLI. Built-ins live in `BuiltinManifests`; users add or override
/// them with JSON files in `~/Library/Application Support/JoinerCode/harnesses/*.json`.
///
/// Placeholders usable in `args` and `env`:
/// `{initialPrompt}`, `{mcpConfigPath}`, `{settingsPath}`, `{port}`, `{accountDir}`,
/// `{sessionDir}`, `{sessionID}`, `{cwd}`, `{joinerCLI}`.
/// An `args` element with an unresolved placeholder is dropped, together with the flag before it
/// when that flag starts with "-". An `env` entry with an unresolved placeholder is dropped.
public struct HarnessManifest: Codable, Sendable, Hashable, Identifiable {
    public var id: HarnessID
    public var displayName: String
    public var glyph: String
    public var colorHex: String
    /// Executable names tried in order on the search path.
    public var executables: [String]
    public var args: [String]
    public var env: [String: String]
    public var statusStrategy: StatusStrategy
    public var supportsAccounts: Bool
    /// Where the harness keeps its config by default; the source for shared account items.
    public var defaultConfigDir: String?
    /// Items (relative to the config dir) symlinked from the default config dir into each account dir.
    public var accountSharedItems: [String]
    /// Copy user-scope MCP servers from this JSON file (key `mcpServers`) into the account config.
    public var accountSeedMCPFrom: String?
    /// Name of the JSON file inside the account dir that receives the seeded MCP servers.
    public var accountMCPFileName: String?
    /// The account dir stands in for the home folder (`HOME={accountDir}`), so it links every item of the
    /// real home except the ones `accountSharedItems` reach into. The agent's shell, git and tools then
    /// see the usual home while the harness keeps its own login there.
    public var accountMirrorsHome: Bool
    public var version: VersionSpec
    public var latest: LatestSource?
    public var updateMethods: [UpdateMethod]
    public var hooks: HookInjection
    public var mcp: MCPInjection
    /// Extra regexes (case-insensitive) that mean "waiting for the user" on screen.
    public var promptPatterns: [String]
    /// Seconds of quiet before the heuristics may call the session done/idle.
    public var quietSeconds: Double
    /// How a session's conversation is found again after the process ends. Nil: it can't be resumed.
    public var conversation: ConversationSpec?
    /// Model and effort choices (`Session.model`, `Session.effort`). Nil: the harness has no such option.
    public var modelOptions: ModelOptions?
    public var skills: SkillInjection
    public var instructions: InstructionInjection
    /// `full` or `core`, passed to `joiner mcp --profile`. Full suits harnesses that defer MCP tools behind
    /// their own tool search (Claude Code, Codex); core keeps the up-front tool list small for the rest.
    public var toolProfile: String

    public init(id: HarnessID, displayName: String, glyph: String, colorHex: String,
                executables: [String], args: [String] = [], env: [String: String] = [:],
                statusStrategy: StatusStrategy, supportsAccounts: Bool = false,
                defaultConfigDir: String? = nil, accountSharedItems: [String] = [],
                accountSeedMCPFrom: String? = nil, accountMCPFileName: String? = nil, accountMirrorsHome: Bool = false,
                version: VersionSpec = VersionSpec(), latest: LatestSource? = nil,
                updateMethods: [UpdateMethod] = [], hooks: HookInjection = .none,
                mcp: MCPInjection = .none, promptPatterns: [String] = [], quietSeconds: Double = 3,
                conversation: ConversationSpec? = nil, modelOptions: ModelOptions? = nil,
                skills: SkillInjection = .none, instructions: InstructionInjection = .none, toolProfile: String = "core") {
        self.id = id; self.displayName = displayName; self.glyph = glyph; self.colorHex = colorHex
        self.executables = executables; self.args = args; self.env = env
        self.statusStrategy = statusStrategy; self.supportsAccounts = supportsAccounts
        self.defaultConfigDir = defaultConfigDir; self.accountSharedItems = accountSharedItems
        self.accountSeedMCPFrom = accountSeedMCPFrom; self.accountMCPFileName = accountMCPFileName
        self.accountMirrorsHome = accountMirrorsHome
        self.version = version; self.latest = latest; self.updateMethods = updateMethods
        self.hooks = hooks; self.mcp = mcp; self.promptPatterns = promptPatterns
        self.quietSeconds = quietSeconds; self.conversation = conversation; self.modelOptions = modelOptions
        self.skills = skills; self.instructions = instructions; self.toolProfile = toolProfile
    }

    /// Lenient decoding so a user manifest only needs the fields it cares about.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        self.init(
            id: id,
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName) ?? id,
            glyph: try c.decodeIfPresent(String.self, forKey: .glyph) ?? "terminal",
            colorHex: try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#8E8E93",
            executables: try c.decodeIfPresent([String].self, forKey: .executables) ?? [id],
            args: try c.decodeIfPresent([String].self, forKey: .args) ?? [],
            env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:],
            statusStrategy: try c.decodeIfPresent(StatusStrategy.self, forKey: .statusStrategy) ?? .heuristic,
            supportsAccounts: try c.decodeIfPresent(Bool.self, forKey: .supportsAccounts) ?? false,
            defaultConfigDir: try c.decodeIfPresent(String.self, forKey: .defaultConfigDir),
            accountSharedItems: try c.decodeIfPresent([String].self, forKey: .accountSharedItems) ?? [],
            accountSeedMCPFrom: try c.decodeIfPresent(String.self, forKey: .accountSeedMCPFrom),
            accountMCPFileName: try c.decodeIfPresent(String.self, forKey: .accountMCPFileName),
            accountMirrorsHome: try c.decodeIfPresent(Bool.self, forKey: .accountMirrorsHome) ?? false,
            version: try c.decodeIfPresent(VersionSpec.self, forKey: .version) ?? VersionSpec(),
            latest: try c.decodeIfPresent(LatestSource.self, forKey: .latest),
            updateMethods: try c.decodeIfPresent([UpdateMethod].self, forKey: .updateMethods) ?? [],
            hooks: try c.decodeIfPresent(HookInjection.self, forKey: .hooks) ?? .none,
            mcp: try c.decodeIfPresent(MCPInjection.self, forKey: .mcp) ?? .none,
            promptPatterns: try c.decodeIfPresent([String].self, forKey: .promptPatterns) ?? [],
            quietSeconds: try c.decodeIfPresent(Double.self, forKey: .quietSeconds) ?? 3,
            conversation: try c.decodeIfPresent(ConversationSpec.self, forKey: .conversation),
            modelOptions: try c.decodeIfPresent(ModelOptions.self, forKey: .modelOptions),
            skills: try c.decodeIfPresent(SkillInjection.self, forKey: .skills) ?? .none,
            instructions: try c.decodeIfPresent(InstructionInjection.self, forKey: .instructions) ?? .none,
            toolProfile: try c.decodeIfPresent(String.self, forKey: .toolProfile) ?? "core"
        )
    }
}

/// Resuming a harness's conversation in the same tab. Placeholders are the manifest's, plus
/// `{conversationID}` in `resumeArgs` and `forkArgs`.
public struct ConversationSpec: Codable, Sendable, Hashable {
    /// Added on every launch, so the harness writes something that names the conversation.
    public var launchArgs: [String]
    /// Added when resuming.
    public var resumeArgs: [String]
    /// Added after `resumeArgs` to branch the conversation instead of continuing it.
    public var forkArgs: [String]
    /// A subcommand put in front of every other argument when resuming, for harnesses where resume is
    /// not a flag (`codex resume {conversationID}`). Empty: resume is expressed by `resumeArgs` alone.
    public var resumeCommand: [String]
    /// Like `resumeCommand`, used instead of it when forking (`codex fork {conversationID}`). Empty: a fork
    /// uses `resumeCommand` plus `forkArgs`.
    public var forkCommand: [String]
    /// A file the harness writes. With `idPattern` the id is the first capture of its last match;
    /// without it, the file itself is the conversation and its path is the id. Nil: the id arrives
    /// through hooks or the event stream (Claude, OpenCode).
    public var locatorFile: String?
    public var idPattern: String?

    public init(launchArgs: [String] = [], resumeArgs: [String], forkArgs: [String] = [],
                resumeCommand: [String] = [], forkCommand: [String] = [],
                locatorFile: String? = nil, idPattern: String? = nil) {
        self.launchArgs = launchArgs; self.resumeArgs = resumeArgs; self.forkArgs = forkArgs
        self.resumeCommand = resumeCommand; self.forkCommand = forkCommand
        self.locatorFile = locatorFile; self.idPattern = idPattern
    }

    enum CodingKeys: String, CodingKey {
        case launchArgs, resumeArgs, forkArgs, resumeCommand, forkCommand, locatorFile, idPattern
    }

    /// Lenient decoding: user manifests written before `resumeCommand` existed still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(launchArgs: try c.decodeIfPresent([String].self, forKey: .launchArgs) ?? [],
                  resumeArgs: try c.decodeIfPresent([String].self, forKey: .resumeArgs) ?? [],
                  forkArgs: try c.decodeIfPresent([String].self, forKey: .forkArgs) ?? [],
                  resumeCommand: try c.decodeIfPresent([String].self, forKey: .resumeCommand) ?? [],
                  forkCommand: try c.decodeIfPresent([String].self, forKey: .forkCommand) ?? [],
                  locatorFile: try c.decodeIfPresent(String.self, forKey: .locatorFile),
                  idPattern: try c.decodeIfPresent(String.self, forKey: .idPattern))
    }

    /// The conversation id from `locatorFile`, or nil when the harness reports it some other way
    /// or hasn't written anything yet. Reads at most the last 2 MB of a log.
    public func locate(_ vars: [String: String]) -> String? {
        guard let file = locatorFile, let path = Template.substitute(file, vars) else { return nil }
        guard let idPattern else {
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            return size > 0 ? path : nil
        }
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 2 << 20 ? end - (2 << 20) : 0)
        guard let data = try? h.readToEnd(), let re = try? NSRegularExpression(pattern: idPattern) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let m = re.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

/// Manifests for the harnesses JoinerCode ships with. Values verified against the installed CLIs
/// (claude 2.1.303, opencode 1.18.26, agy 1.4.2) and the pi README (0.73.1) on 2026-10-18.
public enum BuiltinManifests {
    /// What JoinerCode offers. OpenCode 1.x (`opencode`) is retired in favour of OpenCode 2; its manifest
    /// stays for tests and old transcripts, and `HarnessRetirement` moves its accounts over.
    public static let all: [HarnessManifest] = [claude, codex, opencode2, agy, pi, gemini, generic]

    public static let claude = HarnessManifest(
        id: "claude", displayName: "Claude Code", glyph: "sparkle", colorHex: "#D97757",
        executables: ["claude"],
        // Prompt first: --mcp-config is variadic and would swallow a trailing positional.
        // Pasted pictures live outside the project (AttachmentFolder). They're granted through
        // `permissions.additionalDirectories` in the per-session settings, not `--add-dir`: since 2.1.3xx
        // Claude Code stops at startup to ask whether to trust every `--add-dir` folder it has no trust
        // record for ("Adding a new directory: ... No, exit"), and settings entries never ask.
        args: ["{initialPrompt}", "--settings", "{settingsPath}", "--plugin-dir", "{pluginDir}",
               "--mcp-config", "{mcpConfigPath}"],
        env: ["CLAUDE_CONFIG_DIR": "{accountDir}"],
        statusStrategy: .hooks, supportsAccounts: true,
        defaultConfigDir: "~/.claude",
        accountSharedItems: ["CLAUDE.md", "settings.json", "keybindings.json", "skills", "agents", "commands",
                             "output-styles", "plugins", "hooks"],
        accountSeedMCPFrom: "~/.claude.json", accountMCPFileName: ".claude.json",
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        latest: LatestSource(kind: .npm, value: "@anthropic-ai/claude-code"),
        updateMethods: [
            UpdateMethod(id: "brew", detectPathContains: ["/Caskroom/", "/Cellar/"],
                         command: ["brew", "upgrade", "--cask", "claude-code"]),
            UpdateMethod(id: "npm", detectPathContains: ["node_modules"],
                         command: ["npm", "install", "-g", "@anthropic-ai/claude-code@latest"]),
            UpdateMethod(id: "native", command: ["{exe}", "update"]),
        ],
        hooks: .claudeSettings, mcp: .claudeMcpConfig,
        // The id comes from hooks and the status line (`session_id`).
        conversation: ConversationSpec(resumeArgs: ["--resume", "{conversationID}"], forkArgs: ["--fork-session"]),
        // Aliases always mean the newest of each family (claude --help, 2026-10-20).
        modelOptions: ModelOptions(
            modelArgs: ["--model", "{model}"], effortArgs: ["--effort", "{effort}"],
            models: [ModelChoice(id: "fable", label: "Fable"), ModelChoice(id: "opus", label: "Opus"),
                     ModelChoice(id: "sonnet", label: "Sonnet"), ModelChoice(id: "haiku", label: "Haiku")],
            effortLevels: ["low", "medium", "high", "xhigh", "max"],
            // `--autocompact <auto|tokens>`, 100k to 1M; plain digits parse (claude 2.1.322 argument parser).
            compactArgs: ["--autocompact", "{compactWindow}"]),
        // Claude Code defers MCP tools behind tool search, so the full catalog costs little up front.
        skills: .claudePluginDir, instructions: .claudeAppendSystemPrompt, toolProfile: "full"
    )

    /// OpenAI Codex CLI (codex-cli 0.157.1 checked 2026-10-29). Everything is injected with `-c` overrides,
    /// so ~/.codex is never written. Codex defers MCP tools behind its tool_search, so it gets the full
    /// catalog. Skills reach it through the MCP server (Codex has no per-run skills folder). Resume and fork
    /// use `ConversationSpec.resumeCommand` and `forkCommand` (`codex resume <id>`, `codex fork <id>`).
    public static let codex = HarnessManifest(
        id: "codex", displayName: "Codex", glyph: "circle.hexagongrid", colorHex: "#10A37F",
        executables: ["codex"],
        args: ["{initialPrompt}"],
        env: ["CODEX_HOME": "{accountDir}"],
        statusStrategy: .heuristic, supportsAccounts: true,
        defaultConfigDir: "~/.codex",
        accountSharedItems: ["config.toml", "AGENTS.md", "skills", "agents", "rules", "hooks.json"],
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        latest: LatestSource(kind: .npm, value: "@openai/codex"),
        updateMethods: [
            // Homebrew installs resolve into Caskroom or Cellar. A bare /opt/homebrew/bin path is npm's symlink.
            UpdateMethod(id: "brew", detectPathContains: ["/Caskroom/", "/Cellar/"], command: ["brew", "upgrade", "codex"]),
            UpdateMethod(id: "npm", detectPathContains: ["node_modules"], command: ["npm", "install", "-g", "@openai/codex@latest"]),
            UpdateMethod(id: "self", command: ["{exe}", "update"]),
        ],
        hooks: .none, mcp: .codexConfigOverrides,
        // Resume and fork are subcommands that take the same -c overrides (codex resume --help, 0.157.1).
        // The thread id comes from Codex's state database (CodexState), not from a file we name.
        conversation: ConversationSpec(resumeArgs: [], resumeCommand: ["resume", "{conversationID}"],
                                       forkCommand: ["fork", "{conversationID}"]),
        // `model_reasoning_effort` is a config.toml key (codex-cli on this Mac; the levels are its
        // ReasoningEffort values). A -c value that parses as TOML is used as TOML, so the string is quoted.
        // `codex debug models` prints the model catalog as JSON (codex-cli 0.177.3, 2026-12-11).
        modelOptions: ModelOptions(modelArgs: ["-m", "{model}"], effortArgs: ["-c", "model_reasoning_effort=\"{effort}\""],
                                   modelsCommand: ["debug", "models"],
                                   effortLevels: ["minimal", "low", "medium", "high", "xhigh"]),
        instructions: .codexDeveloperInstructions, toolProfile: "full"
    )

    public static let opencode = HarnessManifest(
        id: "opencode", displayName: "OpenCode", glyph: "chevron.left.forwardslash.chevron.right",
        colorHex: "#4A9EFF",
        executables: ["opencode"],
        args: ["--port", "{port}", "--prompt", "{initialPrompt}"],
        // auth.json lives in $XDG_DATA_HOME/opencode, so a per-account data dir isolates the Go login.
        env: ["XDG_DATA_HOME": "{accountDir}/data"],
        statusStrategy: .eventStream, supportsAccounts: true,
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        latest: LatestSource(kind: .npm, value: "opencode-ai"),
        updateMethods: [
            UpdateMethod(id: "brew", detectPathContains: ["/Cellar/", "/Caskroom/"], command: ["brew", "upgrade", "opencode"]),
            UpdateMethod(id: "npm", detectPathContains: ["node_modules"], command: ["npm", "install", "-g", "opencode-ai@latest"]),
            // The CLI picks its own install method (curl, npm, brew, ...) when none is given.
            UpdateMethod(id: "self", command: ["{exe}", "upgrade"]),
        ],
        hooks: .none, mcp: .opencodeConfigContent,
        // The id (`ses_…`) comes from the event stream.
        conversation: ConversationSpec(resumeArgs: ["--session", "{conversationID}"], forkArgs: ["--fork"]),
        // The TUI takes --model only; --variant (effort) exists for `opencode run` alone.
        modelOptions: ModelOptions(modelArgs: ["--model", "{model}"], modelsCommand: ["models"]),
        // OpenCode 1.x puts every tool schema in the prompt, so it gets the small core list.
        skills: .opencodeConfigDir, instructions: .opencodeInstructionsFile, toolProfile: "core"
    )

    /// OpenCode 2.0 preview (`@opencode-ai/cli`, binary `opencode2`; 0.0.0-beta-19242 checked 2026-10-19).
    /// Status is heuristic for now. It ships `opencode2 acp` (Agent Client Protocol server), which is the
    /// route to a real event stream later. It runs in the project dir (the session cwd) and takes `--prompt`.
    /// `--standalone` gives each session a private server, so `OPENCODE_CONFIG_CONTENT` reaches it (the shared
    /// background service never sees a session's environment). Checked live on beta-19242 (2026-10-29): the
    /// standalone server accepts the `mcp.servers`, `skills` and `instructions` document and lists it as a
    /// config source. Not checked live: that the TUI connects the server and loads the skills (no model
    /// credentials were available to run a turn).
    /// Chat mode runs `opencode2 acp` (and `opencode acp` for 1.x) with the same environment. Checked live on
    /// beta-19271 and 1.19.5 (2026-12-09): `acp` reads `OPENCODE_CONFIG_CONTENT` (it started the MCP server
    /// listed there, and the config's `model` became the session's model), so chat gets the JoinerCode server,
    /// skills, instructions and model from the config document, with nothing passed in ACP's `mcpServers`.
    public static let opencode2 = HarnessManifest(
        id: "opencode2", displayName: "OpenCode 2", glyph: "chevron.left.forwardslash.chevron.right",
        colorHex: "#2F80ED",
        executables: ["opencode2"],
        args: ["--standalone", "--prompt", "{initialPrompt}"],
        // Same data folder as 1.x: a per-account XDG_DATA_HOME isolates the login (credentials live in the
        // folder's opencode.db; a 1.x auth.json there is imported on first run).
        env: ["XDG_DATA_HOME": "{accountDir}/data"],
        statusStrategy: .heuristic, supportsAccounts: true,
        version: VersionSpec(args: ["--version"], regex: #"v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)"#),
        latest: LatestSource(kind: .npm, value: "@opencode-ai/cli"),
        updateMethods: [UpdateMethod(id: "self", command: ["{exe}", "upgrade"])],
        hooks: .none, mcp: .opencode2ConfigContent,
        // `--session <id>` continues a session (opencode2 --help, 2026-12-08). The id is the one `opencode2 acp`
        // reports as its sessionId, which is what lets a chat session move to a terminal.
        conversation: ConversationSpec(resumeArgs: ["--session", "{conversationID}"]),
        // The TUI has no --model flag, but the config document's `model` takes "provider/model#variant"
        // (variant is effort; checked live on beta-19242, 2026-11-08). `opencode2 models` prints one
        // "provider/model" per line. Variants differ by model; these are the common ones.
        modelOptions: ModelOptions(modelsCommand: ["models"], effortLevels: ["low", "medium", "high", "xhigh", "max"],
                                   modelInConfig: true),
        // Code Mode is OpenCode 2's own progressive disclosure, so the full catalog costs little up front.
        skills: .opencodeSkillsConfig, instructions: .opencodeInstructionsFile, toolProfile: "full"
    )

    /// Antigravity CLI (agy 1.4.12 checked 2026-10-31). It has no config-dir flag or variable: everything,
    /// including the login (`antigravity-oauth-token`), lives under `$HOME/.gemini/antigravity-cli`. An
    /// account sets HOME to its own folder (checked live: a fresh HOME asks for a new Google login). That
    /// folder links the rest of the real home, and shares the settings, MCP config, plugins and GEMINI.md.
    /// Chat mode runs `agy acp` (`ChatDriverKind.acpArguments`, checked on agy 1.5.27): only `--add-dir` and
    /// `--log-file` carry over from these arguments; model, thought level and mode go over ACP, the JoinerCode
    /// MCP server goes in `session/new` unless the plugin is installed, and the HOME above is kept. The ACP
    /// session id is the conversation id `--conversation` takes, so a chat session can move to a terminal.
    public static let agy = HarnessManifest(
        id: "agy", displayName: "Antigravity", glyph: "arrow.up.right.circle", colorHex: "#7C5CFF",
        executables: ["agy"],
        args: ["-i", "{initialPrompt}", "--add-dir", "{attachmentsDir}"],
        env: ["HOME": "{accountDir}"],
        statusStrategy: .heuristic, supportsAccounts: true,
        defaultConfigDir: "~",
        accountSharedItems: [".gemini/config", ".gemini/GEMINI.md", ".gemini/antigravity-cli/settings.json",
                             ".gemini/antigravity-cli/bin", ".gemini/antigravity-cli/knowledge"],
        accountMirrorsHome: true,
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        // The CLI's own auto-updater endpoint answers "... Stable Version: 1.4.2. Rolled out to 100%".
        latest: LatestSource(kind: .url,
                             value: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app",
                             regex: #"Stable Version:\s*(\d+\.\d+\.\d+)"#),
        updateMethods: [UpdateMethod(id: "self", command: ["{exe}", "update"])],
        // MCP and skills come from the opt-in JoinerCode plugin (Settings > Harnesses), not from launch flags.
        hooks: .none, mcp: .agyMcpAdd,
        // agy logs "Created conversation <uuid>" for a new one and "Streaming conversation <uuid>"
        // when it opens one (cli 1.4.2), so each session gets its own log to read the id from.
        conversation: ConversationSpec(launchArgs: ["--log-file", "{sessionDir}/agy.log"],
                                       resumeArgs: ["--conversation", "{conversationID}"],
                                       locatorFile: "{sessionDir}/agy.log",
                                       idPattern: #"(?:Created|Streaming) conversation ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})"#),
        // `agy models` prints "<id>\t<label>" per line (cli 1.4.x).
        // Its model ids carry the effort ("gemini-4-neon-medium"); `--effort` next to one of those is
        // refused ("--effort is not supported for model ...", "conflicts with --effort", cli 1.5.12).
        modelOptions: ModelOptions(modelArgs: ["--model", "{model}"], effortArgs: ["--effort", "{effort}"],
                                   modelsCommand: ["models"], effortLevels: ["low", "medium", "high", "xhigh", "max"],
                                   effortInModelID: true)
    )

    static let piPackage = "@earendil-works/pi-coding-agent"
    static let piOldPackage = "@mariozechner/pi-coding-agent"

    public static let pi = HarnessManifest(
        id: "pi", displayName: "Pi", glyph: "pi", colorHex: "#E5A00D",
        executables: ["pi"],
        args: ["{initialPrompt}"],
        env: ["PI_CODING_AGENT_DIR": "{accountDir}", "PI_SKIP_VERSION_CHECK": "1"],
        // Status stays on screen heuristics. Pi's RPC mode (`pi --mode rpc`, docs/rpc.md in the package) does
        // report agent_start / agent_end (working / idle) and extension_ui_request (a select or confirm
        // waiting for the user), but it replaces the TUI with JSONL on stdin and stdout: the tab would have to
        // be a headless session with its own UI, like Claude's chat mode, instead of a terminal. Pi also has no
        // permission prompts of its own, so "needs input" only exists when an extension asks. A cheaper route
        // that keeps the TUI is a small `-e` extension that forwards agent_start / agent_end to the daemon;
        // tracked as a work item, not built here.
        statusStrategy: .heuristic, supportsAccounts: true,
        defaultConfigDir: "~/.pi/agent",
        accountSharedItems: ["settings.json", "keybindings.json", "models.json", "extensions", "skills", "prompts",
                             "themes", "AGENTS.md"],
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        // Published as @earendil-works/pi-coding-agent from 1.x; the old @mariozechner package is
        // deprecated and stopped at 0.73.1 (npm registry, 2026-11-13). An npm install of the old name is
        // reported, not updated: `npm install -g` of the new name next to it would fight over `pi`.
        latest: LatestSource(kind: .npm, value: piPackage),
        updateMethods: [
            UpdateMethod(id: "moved", detectPathContains: ["node_modules/\(piOldPackage)/"], command: [],
                         refusal: "Pi is now published as \(piPackage). This copy comes from the old \(piOldPackage) "
                             + "package, which gets no updates. To switch: npm uninstall -g \(piOldPackage) "
                             + "&& npm install -g \(piPackage)"),
            UpdateMethod(id: "npm", detectPathContains: ["node_modules"], command: ["npm", "install", "-g", "\(piPackage)@latest"]),
            UpdateMethod(id: "self", command: ["{exe}", "update", "--self"]),
        ],
        hooks: .none, mcp: .piExtension,
        // `--session <file>` opens that session file, creating it on first use, so the tab's file is
        // the conversation and launching with it again resumes it (pi README, 0.73).
        conversation: ConversationSpec(launchArgs: ["--session", "{sessionDir}/pi-session.jsonl"], resumeArgs: [],
                                       locatorFile: "{sessionDir}/pi-session.jsonl"),
        // `--thinking off|minimal|low|medium|high|xhigh|max` (pi --help, 1.5.2).
        modelOptions: ModelOptions(modelArgs: ["--model", "{model}"], effortArgs: ["--thinking", "{effort}"],
                                   effortLevels: ["off", "minimal", "low", "medium", "high", "xhigh", "max"])
    )

    /// Google's Gemini CLI (0.40.0 checked 2026-12-08: `gemini --help`, `gemini --acp`). Terminal sessions
    /// are plain TUI sessions with heuristic status. Chat mode runs `gemini --acp` (Agent Client Protocol);
    /// a login (`gemini` once in a terminal, or GEMINI_API_KEY) must exist, as ACP answers "Gemini API key is
    /// missing or not configured." without one. Resume by id is only offered through ACP (`session/load`).
    public static let gemini = HarnessManifest(
        id: "gemini", displayName: "Gemini CLI", glyph: "diamond", colorHex: "#4285F4",
        executables: ["gemini"],
        args: ["-i", "{initialPrompt}"],
        statusStrategy: .heuristic, supportsAccounts: false,
        version: VersionSpec(args: ["--version"], regex: #"(\d+\.\d+\.\d+)"#),
        latest: LatestSource(kind: .npm, value: "@google/gemini-cli"),
        updateMethods: [
            UpdateMethod(id: "brew", detectPathContains: ["/Cellar/", "/Caskroom/"], command: ["brew", "upgrade", "gemini-cli"]),
            UpdateMethod(id: "npm", detectPathContains: ["node_modules"], command: ["npm", "install", "-g", "@google/gemini-cli@latest"]),
        ],
        hooks: .none, mcp: .none,
        modelOptions: ModelOptions(modelArgs: ["--model", "{model}"])
    )

    public static let generic = HarnessManifest(
        id: "generic", displayName: "Shell", glyph: "terminal", colorHex: "#8E8E93",
        executables: ["zsh", "bash", "sh"], args: ["-l"],
        statusStrategy: .heuristic, supportsAccounts: false,
        version: VersionSpec(args: ["--version"], regex: nil)
    )
}

/// How a harness takes a model and an effort level, and which ones it offers.
public struct ModelOptions: Codable, Sendable, Hashable {
    /// Appended at launch when a model is chosen; `{model}` is the id.
    public var modelArgs: [String]
    /// Appended at launch when an effort is chosen; `{effort}` is the level.
    public var effortArgs: [String]
    /// Fixed choices, listed first.
    public var models: [ModelChoice]
    /// `<exe> <modelsCommand>` lists more models, one per line: an id, optionally a tab and a label.
    public var modelsCommand: [String]?
    /// Lowest first. Empty: no effort option.
    public var effortLevels: [String]
    /// True when the model goes in the harness's config document instead of a flag (OpenCode 2's TUI has
    /// no `--model`): "provider/model", or "provider/model#effort" when an effort is chosen too. An effort
    /// only travels with a model there.
    public var modelInConfig: Bool?
    /// Appended at launch when a compaction window applies; `{compactWindow}` is the token count. Nil: the
    /// harness has no such option (`HarnessLaunchDefaults`).
    public var compactArgs: [String]?
    /// True when a model id can end in its own effort level ("-medium"): such a model gets no effort flag.
    public var effortInModelID: Bool?

    public init(modelArgs: [String] = [], effortArgs: [String] = [], models: [ModelChoice] = [],
                modelsCommand: [String]? = nil, effortLevels: [String] = [], modelInConfig: Bool? = nil,
                compactArgs: [String]? = nil, effortInModelID: Bool? = nil) {
        self.modelArgs = modelArgs; self.effortArgs = effortArgs; self.models = models
        self.modelsCommand = modelsCommand; self.effortLevels = effortLevels; self.modelInConfig = modelInConfig
        self.compactArgs = compactArgs; self.effortInModelID = effortInModelID
    }

    /// Whether `model` already names an effort level, so the effort flag must stay off.
    public func modelCarriesEffort(_ model: String?) -> Bool {
        guard effortInModelID == true, let model, let last = model.split(separator: "-").last else { return false }
        return effortLevels.contains(String(last))
    }

    /// Whether a chosen model reaches the harness at all.
    public var takesModel: Bool { !modelArgs.isEmpty || modelInConfig == true }
    /// Whether a chosen effort reaches the harness at all.
    public var takesEffort: Bool { !effortLevels.isEmpty && (!effortArgs.isEmpty || modelInConfig == true) }

    /// The config document's `model` value for a session, nil when it has no usable model.
    public func configModel(model: String?, effort: String?) -> String? {
        guard modelInConfig == true, let model, ModelOptions.isValidModelID(model) else { return nil }
        guard let effort, effortLevels.contains(effort) else { return model }
        return model + "#" + effort
    }

    public static func isValidModelID(_ s: String) -> Bool { ModelChoice.isValidID(s) }

    /// Parses `modelsCommand` output. Lines that aren't an id (progress text, blanks) are skipped.
    /// A JSON catalog (`{"models": [{"slug", "display_name", "visibility"}]}`, Codex's) is read too;
    /// models it hides from its own picker are left out.
    public static func parseModelList(_ text: String) -> [ModelChoice] {
        if let catalog = parseModelCatalog(text) { return catalog }
        var seen: Set<String> = []
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let cols = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let id = cols.first, isValidModelID(id), seen.insert(id).inserted else { return nil }
            let label = cols.count > 1 && !cols[1].isEmpty ? cols[1] : id
            return ModelChoice(id: id, label: label)
        }
    }

    private static func parseModelCatalog(_ text: String) -> [ModelChoice]? {
        guard text.drop(while: \.isWhitespace).first == "{",
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else { return nil }
        var seen: Set<String> = []
        return models.compactMap { m in
            guard let id = m["slug"] as? String, isValidModelID(id), seen.insert(id).inserted else { return nil }
            if let visibility = m["visibility"] as? String, visibility != "list" { return nil }
            let label = (m["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            return ModelChoice(id: id, label: label)
        }
    }
}
