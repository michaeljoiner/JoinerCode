import Foundation
import Synchronization
import Darwin
import JoinerProtocol

public struct LaunchSpec: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    /// Variables to add on top of the daemon's environment.
    public var environment: [String: String]
    public var cwd: String
    /// Port reserved for an event stream (OpenCode `--port`), nil otherwise.
    public var eventPort: Int?
    /// Files written for this session (settings, MCP config).
    public var generatedFiles: [String]

    public init(executable: String, arguments: [String], environment: [String: String], cwd: String,
                eventPort: Int? = nil, generatedFiles: [String] = []) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.cwd = cwd; self.eventPort = eventPort; self.generatedFiles = generatedFiles
    }
}

public final class HarnessRegistry: Sendable {
    public let paths: HarnessPaths
    private let searchDirs: [String]

    private struct State {
        var manifests: [HarnessManifest] = []
        var installedVersion: [HarnessID: String] = [:]
        var latestVersion: [HarnessID: String] = [:]
        var checkedAt: [HarnessID: Date] = [:]
        /// Models from each harness's `modelsCommand`, refreshed with the version checks.
        var listedModels: [HarnessID: [ModelChoice]] = [:]
        /// Harnesses the daemon updates on its own (Settings > Harnesses), kept in `updateSettingsURL`.
        var autoUpdate: Set<HarnessID> = []
        /// Global launch defaults per harness (Settings > Harnesses), kept in `launchDefaultsURL`.
        var launchDefaults: [HarnessID: HarnessLaunchDefaults] = [:]
    }
    private let state = Mutex(State())

    /// - Parameters:
    ///   - paths: base directory for manifests, sessions and accounts (inject a temp dir in tests).
    ///   - searchDirs: directories searched for executables; nil uses PATH plus common install dirs.
    public init(paths: HarnessPaths = .default, searchDirs: [String]? = nil, loadUserManifests: Bool = true) {
        self.paths = paths
        self.searchDirs = searchDirs ?? Paths.searchDirs()
        let m = Self.loadManifests(dir: loadUserManifests ? paths.harnessesDir : nil)
        let auto = Self.loadAutoUpdate(paths.updateSettingsURL)
        let defaults = Self.loadLaunchDefaults(paths.launchDefaultsURL)
        state.withLock { $0.manifests = m; $0.autoUpdate = auto; $0.launchDefaults = defaults }
    }

    // MARK: Manifests

    static func loadManifests(dir: URL?) -> [HarnessManifest] {
        var list = BuiltinManifests.all
        guard let dir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return list }
        for f in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: f),
                  let m = try? JSONDecoder().decode(HarnessManifest.self, from: data) else { continue }
            if let i = list.firstIndex(where: { $0.id == m.id }) { list[i] = m } else { list.append(m) }
        }
        return list
    }

    /// Re-reads user manifests (call after the user edits the harnesses folder).
    public func reload() {
        let m = Self.loadManifests(dir: paths.harnessesDir)
        state.withLock { $0.manifests = m }
    }

    public var manifests: [HarnessManifest] { state.withLock { $0.manifests } }
    /// A retired harness id (OpenCode 1.x) resolves to the harness that replaced it.
    public func manifest(_ id: HarnessID) -> HarnessManifest? {
        let id = HarnessRetirement.current(id)
        return manifests.first { $0.id == id }
    }

    // MARK: Executables and versions

    public func resolveExecutable(_ id: HarnessID) -> String? {
        guard let m = manifest(id) else { return nil }
        for name in m.executables { if let p = Paths.which(name, dirs: searchDirs) { return p } }
        return nil
    }

    func resolveTool(_ name: String) -> String? { Paths.which(name, dirs: searchDirs) }

    /// Cheap and non-blocking: installed state comes from the file system, versions from the cache.
    /// Call `detectVersions()` once at startup to fill the cache.
    public func infos() -> [HarnessInfo] {
        let (ms, iv, lv, ca, listed, auto, defaults) = state.withLock {
            ($0.manifests, $0.installedVersion, $0.latestVersion, $0.checkedAt, $0.listedModels, $0.autoUpdate, $0.launchDefaults)
        }
        return ms.map { m in
            let installed = m.executables.contains { Paths.which($0, dirs: searchDirs) != nil }
            var info = HarnessInfo(id: m.id, displayName: m.displayName, glyph: m.glyph, colorHex: m.colorHex,
                                   installed: installed, installedVersion: installed ? iv[m.id] : nil,
                                   latestVersion: lv[m.id], lastCheckedAt: ca[m.id],
                                   statusStrategy: m.statusStrategy, supportsAccounts: m.supportsAccounts)
            info.canCoordinate = CoordinatorHarness.supports(m.id)
            if let opts = m.modelOptions {
                let fixed = Set(opts.models.map(\.id))
                let models = opts.models + (listed[m.id] ?? []).filter { !fixed.contains($0.id) }
                info.models = !opts.takesModel || models.isEmpty ? nil : models
                info.effortLevels = opts.takesEffort ? opts.effortLevels : nil
                info.launchDefaults = defaults[m.id]
            }
            if m.id != "generic" {
                info.autoUpdate = auto.contains(m.id) ? true : nil
                // A refused method (the package moved) shows no method, so automatic updates skip it;
                // asking for the update by hand returns the refusal text.
                if installed, let u = updateMethod(m.id), u.refusal == nil { info.updateMethod = u.id }
            }
            return info
        }
    }

    /// Runs each installed harness's version command (concurrently, 8s timeout) and caches the result.
    @discardableResult
    public func detectVersions() async -> [HarnessInfo] {
        let targets = manifests.compactMap { m in resolveExecutable(m.id).map { (m, $0) } }
        await withTaskGroup(of: (HarnessID, String?).self) { group in
            for (m, exe) in targets where m.id != "generic" {
                group.addTask {
                    let r = await ProcessRunner.run(exe, m.version.args, timeout: 8)
                    return (m.id, Versioning.extract(r.output, regex: m.version.regex))
                }
            }
            for await (id, v) in group { if let v { state.withLock { $0.installedVersion[id] = v } } }
        }
        await refreshModelLists()
        return infos()
    }

    /// Runs each installed harness's `modelsCommand` (concurrently, 30 s timeout). A failed or empty
    /// listing keeps the previous one.
    public func refreshModelLists() async {
        let targets = manifests.compactMap { m -> (HarnessID, String, [String])? in
            guard let cmd = m.modelOptions?.modelsCommand, let exe = resolveExecutable(m.id) else { return nil }
            return (m.id, exe, cmd)
        }
        await withTaskGroup(of: (HarnessID, [ModelChoice]).self) { group in
            for (id, exe, cmd) in targets {
                group.addTask {
                    let r = await ProcessRunner.run(exe, cmd, timeout: 30)
                    return (id, r.status == 0 && !r.timedOut ? ModelOptions.parseModelList(r.output) : [])
                }
            }
            for await (id, models) in group where !models.isEmpty {
                state.withLock { $0.listedModels[id] = Array(models.prefix(300)) }
            }
        }
    }

    /// Runs one harness's version command and records the result. Returns the version, if any.
    @discardableResult
    public func detectVersion(_ id: HarnessID) async -> String? {
        guard id != "generic", let m = manifest(id), let exe = resolveExecutable(id) else { return nil }
        let r = await ProcessRunner.run(exe, m.version.args, timeout: 8)
        let v = Versioning.extract(r.output, regex: m.version.regex)
        if let v { state.withLock { $0.installedVersion[id] = v } }
        return v
    }

    /// Every harness id with an executable on the search path (shells excluded).
    public func installedHarnessExecutables() -> [(HarnessID, String)] {
        manifests.filter { $0.id != "generic" }.compactMap { m in resolveExecutable(m.id).map { (m.id, $0) } }
    }

    public func setInstalledVersion(_ id: HarnessID, _ version: String?) {
        state.withLock { $0.installedVersion[id] = version }
    }

    public func setLatestVersion(_ id: HarnessID, _ version: String?, checkedAt: Date = .now) {
        state.withLock { $0.latestVersion[id] = version; $0.checkedAt[id] = checkedAt }
    }

    /// When any harness was last checked against its latest-version source. Nil before the first check.
    public var lastCheckedAt: Date? { state.withLock { $0.checkedAt.values.max() } }

    // MARK: Updates

    /// Picks the update method for the installed copy by looking at where its executable lives.
    public func updateMethod(_ id: HarnessID) -> UpdateMethod? {
        guard let m = manifest(id), let exe = resolveExecutable(id) else { return nil }
        return UpdateMethod.pick(m.updateMethods, executable: exe, resolved: Paths.realpath(exe))
    }

    public func isAutoUpdate(_ id: HarnessID) -> Bool { state.withLock { $0.autoUpdate.contains(id) } }

    /// Turns automatic updates on or off for a harness and saves the choice.
    public func setAutoUpdate(_ id: HarnessID, _ on: Bool) {
        let all = state.withLock { s -> Set<HarnessID> in
            if on { s.autoUpdate.insert(id) } else { s.autoUpdate.remove(id) }
            return s.autoUpdate
        }
        Self.saveAutoUpdate(all, to: paths.updateSettingsURL)
    }

    private struct UpdateSettings: Codable { var autoUpdate: [HarnessID] }

    /// The global launch defaults for one harness, nil when none are set.
    public func launchDefaults(_ id: HarnessID) -> HarnessLaunchDefaults? {
        state.withLock { $0.launchDefaults[HarnessRetirement.current(id)] }
    }

    /// Saves the global launch defaults for one harness; nil or empty clears them.
    public func setLaunchDefaults(_ id: HarnessID, _ defaults: HarnessLaunchDefaults?) {
        let all = state.withLock { s -> [HarnessID: HarnessLaunchDefaults] in
            s.launchDefaults[id] = defaults?.isEmpty == false ? defaults : nil
            return s.launchDefaults
        }
        try? FileManager.default.createDirectory(at: paths.launchDefaultsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(all) else { return }
        try? data.write(to: paths.launchDefaultsURL, options: .atomic)
    }

    static func loadLaunchDefaults(_ url: URL) -> [HarnessID: HarnessLaunchDefaults] {
        guard let data = try? Data(contentsOf: url),
              let d = try? JSONDecoder().decode([HarnessID: HarnessLaunchDefaults].self, from: data) else { return [:] }
        return d
    }

    static func loadAutoUpdate(_ url: URL) -> Set<HarnessID> {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(UpdateSettings.self, from: data) else { return [] }
        return Set(s.autoUpdate)
    }

    static func saveAutoUpdate(_ ids: Set<HarnessID>, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(UpdateSettings(autoUpdate: ids.sorted())) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Launch

    /// Builds the process to run for a session. For Claude it also writes the per-session settings
    /// and MCP config into `<supportRoot>/sessions/<id>/`.
    /// - Parameters:
    ///   - joinerCLIPath: absolute path of the `joiner` shim that hooks and the MCP bridge call.
    ///   - mcpServerCommand: argv of the MCP bridge; defaults to `[joinerCLIPath, "mcp", "--session", id]`.
    ///   - port: event port to use when the manifest needs `{port}`; a free one is picked when nil.
    ///   - resumeConversationID: reopen this conversation (`ConversationSpec.resumeArgs`).
    ///   - fork: branch it instead of continuing it (`ConversationSpec.forkArgs`).
    ///   - sessionInstructions: JoinerCode's rules for this session, added the way the manifest's
    ///     `instructions` says (system prompt flag, Codex developer instructions, OpenCode instructions file).
    ///   - skills: the skill pack, placed the way the manifest's `skills` says.
    ///   - lean: what a Claude session leaves out of its listings (`ClaudeLeanStart`). Nil: nothing.
    ///   - compactWindow: auto-compact window in tokens, passed with `ModelOptions.compactArgs`. Nil: none.
    public func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?,
                           joinerCLIPath: String, mcpServerCommand: [String]? = nil, port: Int? = nil,
                           resumeConversationID: String? = nil, fork: Bool = false,
                           sessionInstructions: String? = nil, skills: [SkillFile] = [],
                           compactWindow: Int? = nil, lean: ClaudeLeanStart? = nil,
                           httpHook: (baseURL: String, token: String)? = nil) throws -> LaunchSpec {
        guard let m = manifest(session.harnessID) else { throw HarnessError.unknownHarness(session.harnessID) }
        guard let exe = resolveExecutable(m.id) else { throw HarnessError.notInstalled(m.id) }

        if let account, let why = account.refusal(for: m.id) {
            throw HarnessError.accountNotAllowed("\(account.label) can't be used with \(m.displayName). \(why)")
        }

        // Never a coordinator that could write: an agent without a fence doesn't start as one.
        if session.isCoordinator, let why = CoordinatorHarness.refusal(m.id, name: m.displayName) { throw HarnessError.io(why) }

        let cwd = session.cwd.isEmpty ? project.rootPath : session.cwd
        let sessionDir = paths.sessionDir(session.id)
        let mcpCommand = mcpServerCommand ?? [joinerCLIPath, "mcp", "--session", session.id]
        var vars: [String: String] = [
            "sessionID": session.id, "cwd": cwd, "joinerCLI": joinerCLIPath, "sessionDir": sessionDir.path,
            "attachmentsDir": paths.attachmentsDir.path,
        ]
        if let p = initialPrompt, !p.isEmpty { vars["initialPrompt"] = Self.promptArgument(p) }
        if let account, HarnessRetirement.current(account.harnessID) == m.id, let dir = account.configDir { vars["accountDir"] = dir }

        let needsPort = (m.args + Array(m.env.values)).contains { $0.contains("{port}") }
        var eventPort: Int?
        if needsPort {
            eventPort = port ?? Self.freePort()
            if let eventPort { vars["port"] = String(eventPort) }
        }

        var generated: [String] = []
        var extraEnv: [String: String] = [:]
        let fm = FileManager.default
        // `--add-dir` and `additionalDirectories` need the folder to exist.
        if m.args.contains("{attachmentsDir}") || m.hooks == .claudeSettings {
            try? fm.createDirectory(at: paths.attachmentsDir, withIntermediateDirectories: true)
        }
        // Xcode's own MCP server, for Claude sessions in Apple projects once headless mode is on.
        let xcode = m.mcp == .claudeMcpConfig && XcodeMCP.wanted(project: project, session: session) ? XcodeMCP.availability() : nil
        var instructions = sessionInstructions.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if xcode != nil, let i = instructions { instructions = i + "\n\n" + XcodeMCP.instructions }
        // Claude always gets the JoinerCode plugin: its themes and image pane come with it, skills or not.
        let look = m.skills == .claudePluginDir ? ClaudeLook.load(from: paths.claudeLookURL) : nil
        let writesSkills = (!skills.isEmpty && m.skills != .none) || look != nil
        let writesInstructions = instructions != nil && m.instructions == .opencodeInstructionsFile
        if m.hooks == .claudeSettings || m.mcp == .claudeMcpConfig || m.mcp == .piExtension
            || !(m.conversation?.launchArgs.isEmpty ?? true) || writesSkills || writesInstructions {
            do { try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true) }
            catch { throw HarnessError.io("Cannot create \(sessionDir.path): \(error.localizedDescription)") }
        }
        // Capabilities the harness ships switched off, on unless the owner turned them off (Settings).
        let capabilitySettings = CapabilitySettings.load(from: paths.capabilitiesURL)
        var capabilities = HarnessCapabilities.enabled(for: m.id, coordinator: session.isCoordinator, settings: capabilitySettings)
        if m.hooks == .claudeSettings {
            // Claude's built-in computer use only where the plan has it and JoinerCode's cu_ tools are off.
            let computerUse = HarnessCapabilities.claudeBuiltInComputerUse(
                switchOn: capabilities.contains(HarnessCapabilities.claudeComputerUse.id),
                joinerComputerUse: session.tools.contains(.computerUse)
                    && HarnessCapabilities.joinerComputerUse(coordinator: session.isCoordinator, settings: capabilitySettings),
                organizationType: ClaudePlan.organizationType(configFile: claudeConfigFile(account: account, harness: m.id)))
            if !computerUse { capabilities.remove(HarnessCapabilities.claudeComputerUse.id) }
            prepareClaudeGlobalConfig(account: account, harness: m.id, cwd: cwd, computerUse: computerUse,
                                      chrome: capabilities.contains(HarnessCapabilities.claudeChrome.id))
            let url = sessionDir.appending(path: "claude-settings.json")
            var settings = Self.claudeSettings(joinerCLIPath: joinerCLIPath, sessionID: session.id, sessionDir: sessionDir.path,
                                               attachmentsDir: paths.attachmentsDir.path, theme: look?.themeSetting,
                                               deniedTools: computerUse ? [] : [Self.computerUseToolRule], httpHook: httpHook)
            lean?.apply(to: &settings)
            try Self.write(settings, to: url)
            if httpHook != nil { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
            vars["settingsPath"] = url.path; generated.append(url.path)
        }
        // Literal arguments added around the template-expanded ones (their text may contain braces).
        var capabilityPieces = HarnessCapabilities.launchPieces(for: m.id, enabled: capabilities)
        var leadingArgs: [String] = [], trailingArgs: [String] = []
        for (k, v) in capabilityPieces.env { extraEnv[k] = v }
        var opencodeSkillDirs: [String] = []
        if writesSkills {
            switch m.skills {
            case .claudePluginDir:
                let dir = sessionDir.appending(path: "claude-plugin")
                try SessionIntegration.writeClaudePlugin(at: dir, skills: skills, themes: look?.themes ?? [],
                                                         imagePaneAttachmentsDir: look?.imagePane == true ? paths.attachmentsDir.path : nil)
                vars["pluginDir"] = dir.path; generated.append(dir.path)
            case .opencodeConfigDir:
                let dir = sessionDir.appending(path: "opencode")
                try SessionIntegration.writeSkills(skills, into: dir.appending(path: "skills"))
                extraEnv["OPENCODE_CONFIG_DIR"] = dir.path; generated.append(dir.path)
            case .opencodeSkillsConfig:
                let dir = sessionDir.appending(path: "skills")
                try SessionIntegration.writeSkills(skills, into: dir)
                opencodeSkillDirs.append(dir.path); generated.append(dir.path)
            case .none: break
            }
        }
        var opencodeInstructionFiles: [String] = []
        if let instructions {
            switch m.instructions {
            case .claudeAppendSystemPrompt: trailingArgs += ["--append-system-prompt", instructions]
            case .codexDeveloperInstructions: leadingArgs += SessionIntegration.codexInstructionArgs(instructions)
            case .opencodeInstructionsFile:
                let url = sessionDir.appending(path: "joiner-instructions.md")
                do { try Data(instructions.utf8).write(to: url, options: .atomic) }
                catch { throw HarnessError.io("Cannot write \(url.path): \(error.localizedDescription)") }
                opencodeInstructionFiles.append(url.path); generated.append(url.path)
            case .none:
                // Pi takes the same flag as Claude. Its workers run without JoinerCode's text; a coordinator can't.
                if session.isCoordinator, m.id == "pi" { trailingArgs += ["--append-system-prompt", instructions] }
            }
        }
        if session.isCoordinator, m.id == "pi" {
            // In place of the capability's `--tools`, which adds to the default tools (bash, edit, write).
            capabilityPieces.args = CoordinatorFence.piArgs()
        }
        switch m.mcp {
        case .codexConfigOverrides:
            leadingArgs = SessionIntegration.codexMCPArgs(command: mcpCommand) + leadingArgs
        case .claudeMcpConfig:
            let url = sessionDir.appending(path: "claude-mcp.json")
            try Self.write(Self.claudeMCPConfig(command: mcpCommand, xcode: xcode), to: url)
            vars["mcpConfigPath"] = url.path; generated.append(url.path)
        case .opencodeConfigContent, .opencode2ConfigContent:
            let server: [String: Any] = ["type": "local", "command": mcpCommand, "enabled": true]
            var cfg: [String: Any] = m.mcp == .opencode2ConfigContent ? ["mcp": ["servers": ["joiner": server]]]
                                                                      : ["mcp": ["joiner": server]]
            if !opencodeInstructionFiles.isEmpty { cfg["instructions"] = opencodeInstructionFiles }
            if !opencodeSkillDirs.isEmpty { cfg["skills"] = opencodeSkillDirs }
            if let model = m.modelOptions?.configModel(model: session.model, effort: session.effort) { cfg["model"] = model }
            if session.isCoordinator { CoordinatorFence.opencode2(&cfg) }
            if let data = try? JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys, .withoutEscapingSlashes]) {
                extraEnv["OPENCODE_CONFIG_CONTENT"] = String(decoding: data, as: UTF8.self)
            }
        case .piExtension:
            let url = sessionDir.appending(path: "joiner-mcp.js")
            do { try Data(SessionIntegration.piMCPExtension(command: mcpCommand).utf8).write(to: url, options: .atomic) }
            catch { throw HarnessError.io("Cannot write \(url.path): \(error.localizedDescription)") }
            trailingArgs += ["--extension", url.path]; generated.append(url.path)
        case .agyMcpAdd, .none:
            break
        }

        var env: [String: String] = [:]
        for (k, v) in m.env { if let s = Template.substitute(v, vars) { env[k] = s } }
        for (k, v) in extraEnv { env[k] = v }
        if session.isCoordinator, m.id == "codex" {
            leadingArgs += CoordinatorFence.codexArgs(others: try CoordinatorFence.codexServers(executable: exe, environment: env, cwd: cwd))
        }
        env["JOINER_SESSION_ID"] = session.id
        env["JOINER_PROJECT_ID"] = project.id
        env["JOINER_CLI"] = joinerCLIPath

        var args = m.args
        if let opts = m.modelOptions {
            if let model = session.model, ModelOptions.isValidModelID(model) {
                vars["model"] = model; args += opts.modelArgs
            }
            if let effort = session.effort, opts.effortLevels.contains(effort), !opts.modelCarriesEffort(session.model) {
                vars["effort"] = effort; args += opts.effortArgs
            }
            if let window = compactWindow, HarnessLaunchDefaults.compactWindowRange.contains(window), let compact = opts.compactArgs {
                vars["compactWindow"] = String(window); args += compact
            }
        }
        // Capability flags: after the prompt and model, before the conversation flags (kept last).
        args += capabilityPieces.args
        // A resume subcommand (`codex resume <id>`) goes before every flag.
        var subcommand: [String] = []
        if let conv = m.conversation {
            args += conv.launchArgs
            if let id = resumeConversationID, !id.isEmpty {
                vars["conversationID"] = id
                args += conv.resumeArgs
                if fork && !conv.forkCommand.isEmpty {
                    subcommand = conv.forkCommand
                } else {
                    subcommand = conv.resumeCommand
                    if fork { args += conv.forkArgs }
                }
            }
        }
        let command = Template.expandArgs(subcommand, vars)
        return LaunchSpec(executable: exe, arguments: command + leadingArgs + Template.expandArgs(args, vars) + trailingArgs, environment: env,
                          cwd: cwd, eventPort: eventPort, generatedFiles: generated)
    }

    /// The session's conversation id when the harness wrote one to a file JoinerCode named
    /// (Antigravity's log, Pi's session file). Nil for harnesses that report it through hooks.
    public func conversationID(for session: Session) -> String? {
        guard let spec = manifest(session.harnessID)?.conversation else { return nil }
        return spec.locate(["sessionDir": paths.sessionDir(session.id).path, "sessionID": session.id])
    }

    /// Deletes the per-session folder (settings, MCP config, logs, Pi's session file).
    public func removeSessionFiles(_ id: SessionIDValue) {
        try? FileManager.default.removeItem(at: paths.sessionDir(id))
    }

    // MARK: Claude settings

    /// The deny rule that keeps the built-in computer-use server out of one session.
    static let computerUseToolRule = "mcp__computer-use"

    /// The account's `.claude.json`: its own folder for a JoinerCode account, else `claudeHomeDir`.
    func claudeConfigFile(account: Account?, harness: HarnessID) -> URL {
        let dir = account.flatMap { HarnessRetirement.current($0.harnessID) == harness ? $0.configDir : nil }
        return (dir.map { URL(fileURLWithPath: $0) } ?? paths.claudeHomeDir).appending(path: ".claude.json")
    }

    /// Turns on the switches Claude Code keeps only in `.claude.json` (`ClaudeGlobalConfig`). Best effort:
    /// a busy or missing file leaves the launch as it was.
    func prepareClaudeGlobalConfig(account: Account?, harness: HarnessID, cwd: String, computerUse: Bool, chrome: Bool) {
        let change = ClaudeGlobalConfig.Change(enableComputerUseFor: computerUse ? ClaudeGlobalConfig.projectKey(for: cwd) : nil,
                                               chromeOnboarded: chrome)
        ClaudeGlobalConfig.apply(change, file: claudeConfigFile(account: account, harness: harness))
    }

    /// Events that only report status; they must never slow the agent down. PermissionDenied and
    /// ElicitationResult are here so a prompt answered in the terminal clears its card at once.
    static let asyncClaudeEvents = ["SessionStart", "UserPromptSubmit", "PostToolUse", "Notification", "Stop",
                                    "SubagentStart", "SubagentStop", "StopFailure", "PreCompact", "PostCompact",
                                    "PostToolUseFailure", "PermissionDenied", "ElicitationResult"]
    /// Synchronous but quick: the daemon answers with queued peer messages as `additionalContext`.
    static let contextClaudeEvents: Set<String> = ["UserPromptSubmit", "PostToolUse"]
    /// Held open until the owner answers on the Mac, on a phone or in the terminal (`HeldHook` in
    /// JoinerCore). Claude keeps its own dialog up meanwhile and takes the first answer.
    static let heldClaudeEvents = ["PermissionRequest", "Elicitation"]
    /// How long a hook that waits on a person may wait, in seconds: a day, so a prompt left alone keeps
    /// its card. Keep it equal to `HeldHook.hookTimeout` in JoinerCore (this target can't import it);
    /// the shim leaves 5 s before it. Claude Code 2.1.337 honors timeouts over its old 600 s limit.
    static let heldHookTimeout = 86_400
    /// How long a gated tool call may wait on the build queue, in seconds.
    static let gatedHookTimeout = 600

    /// The first prompt as one argv element that no CLI reads as an option. A prompt that starts with
    /// "-" ("- fix the login bug", or "--dangerously-skip-permissions" written by another agent) gets
    /// a leading space. Kept in place rather than moved after a `--` terminator: the launcher appends
    /// Claude flags after the registry's argv (coordinator `--disallowedTools`), which a `--` would
    /// turn into prompt text, and OpenCode and Antigravity take the prompt as a flag's value.
    static func promptArgument(_ prompt: String) -> String {
        prompt.hasPrefix("-") ? " " + prompt : prompt
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// What a gated hook prints when the `joiner` binary is gone. Claude Code shows it to the agent.
    static let missingCLIMessage = "JoinerCode hook program is missing, so this tool is blocked. Ask the owner to restart JoinerCode."

    /// A shell command that runs `joiner <arguments>` when the binary is there. When it is missing, a
    /// gated hook (`failClosed`) exits 2, the only code Claude Code blocks on, and every other hook or
    /// the status line exits 0 quietly: exit 2 from Stop or UserPromptSubmit would trap or eat a turn,
    /// and the plain "not found" (127) only fills the transcript with errors. `exec` keeps the joiner
    /// exit code, so a real deny (2) or allow (0) passes through unchanged.
    public static func guardedCommand(joinerCLIPath: String, arguments: String, failClosed: Bool) -> String {
        let q = shellQuote(joinerCLIPath)
        let missing = failClosed ? "{ echo \"\(missingCLIMessage)\" >&2; exit 2; }" : "exit 0"
        return "[ -x \(q) ] || \(missing); exec \(q) \(arguments)"
    }

    /// Per-session Claude Code settings: hooks for every status event plus the status line used for usage.
    /// PreToolUse for Bash is synchronous (the daemon may hold heavy commands), PermissionRequest and
    /// Elicitation wait for the owner's answer, and everything else is async or a quick round trip.
    /// Only the synchronous PreToolUse hook fails closed when the `joiner` binary is missing; the hooks
    /// that wait for an answer fail open, which leaves Claude's own dialog in the terminal.
    /// `sessionDir`: the session's folder, passed as `--dir` to the hooks that can take the fast path
    /// (PostToolUse and UserPromptSubmit skip the daemon round trip while nothing is queued for the agent)
    /// and to the status line (which only tells the daemon what changed).
    public static func claudeSettings(joinerCLIPath: String, sessionID: String, includeStatusLine: Bool = true,
                                      sessionDir: String? = nil, attachmentsDir: String? = nil, theme: String? = nil,
                                      deniedTools: [String] = [],
                                      httpHook: (baseURL: String, token: String)? = nil) -> [String: Any] {
        let dirArgument = sessionDir.map { " --dir " + shellQuote($0) } ?? ""
        func cmd(_ event: String, failClosed: Bool) -> String {
            let fast = contextClaudeEvents.contains(event) ? dirArgument : ""
            return guardedCommand(joinerCLIPath: joinerCLIPath, arguments: "hook \(event) --session \(shellQuote(sessionID))" + fast,
                                  failClosed: failClosed)
        }
        func handler(_ event: String, async: Bool, timeout: Int) -> [String: Any] {
            let gated = event == "PreToolUse" && !async
            var h: [String: Any] = ["type": "command", "command": cmd(event, failClosed: gated), "timeout": timeout]
            if async { h["async"] = true }
            return h
        }
        var hooks: [String: Any] = [:]
        for e in asyncClaudeEvents where e != "PostToolUse" {
            hooks[e] = [["hooks": [handler(e, async: !contextClaudeEvents.contains(e), timeout: 5)]]]
        }
        if let httpHook {
            // After every tool call: posted to the daemon over loopback instead of running `joiner hook`
            // (no fork and exec per call). The reply carries queued messages as `additionalContext`. Claude
            // treats a failed post as a non-blocking error, so a gone daemon costs nothing.
            hooks["PostToolUse"] = [["matcher": "*", "hooks": [[
                "type": "http", "url": "\(httpHook.baseURL)/hook/\(sessionID)/PostToolUse",
                "headers": ["X-Joiner-Token": httpHook.token], "timeout": 5,
            ] as [String: Any]]]]
        } else {
            hooks["PostToolUse"] = [["matcher": "*", "hooks": [handler("PostToolUse", async: false, timeout: 5)]]]
        }
        // Bash and Xcode's build, test and run tools are gated: synchronous, with room for the daemon to
        // hold the call while the build slot or resources free up. Every other tool is reported async.
        let m = preToolUseMatchers(gated: gatedToolNames)
        hooks["PreToolUse"] = [
            ["matcher": m.sync, "hooks": [handler("PreToolUse", async: false, timeout: gatedHookTimeout)]],
            ["matcher": m.async, "hooks": [handler("PreToolUse", async: true, timeout: 5)]],
        ]
        hooks["SessionEnd"] = [["hooks": [handler("SessionEnd", async: false, timeout: 5)]]]
        // Approvals, AskUserQuestion and MCP forms: one blocking hook each, for every tool and server.
        for e in heldClaudeEvents {
            hooks[e] = [["matcher": "*", "hooks": [handler(e, async: false, timeout: heldHookTimeout)]]]
        }
        // Keep thinking readable: unset or false, the API redacts it and the transcript holds only a
        // signature, so the Reader can't open a thought. This changes what is shown, not what the model
        // thinks or what it costs. Only for the sessions JoinerCode launches; global settings are untouched.
        var settings: [String: Any] = ["hooks": hooks, "showThinkingSummaries": true]
        // Messages JoinerCode delivers through Claude's inbox socket (peer agents, digests) must not wait
        // on an approval dialog when the session bypasses permission prompts. The setting has no
        // per-sender form, and `--settings` is the narrowest scope: this one session, nothing global.
        // A repo or managed "hold" or "refuse" still wins over it.
        settings["crossSessionInbound"] = "accept"
        // The terminal is Ghostty (the Mac app's surface), whatever attaches later: notifications go out
        // as OSC 777, which the daemon passes on to the app and the phones, and mod images are drawn
        // with the kitty graphics protocol Ghostty supports.
        settings["preferredNotifChannel"] = "ghostty"
        settings["env"] = ["CLAUDE_CODE_FORCE_TERMINAL_IMAGES": "1"]
        // The owner's pasted and attached pictures. A settings entry, not `--add-dir`: Claude Code asks
        // at startup whether to trust each `--add-dir` folder with no trust record, which leaves a
        // freshly started agent stuck on a terminal prompt the Reader can't show. Settings entries are
        // granted without asking, and an absolute path also holds under blockFileToolReadsOutsideWorkingDirectories.
        var permissions: [String: Any] = [:]
        if let attachmentsDir, !attachmentsDir.isEmpty { permissions["additionalDirectories"] = [attachmentsDir] }
        // A capability switched off in Settings that the account may still have on (computer use).
        if !deniedTools.isEmpty { permissions["deny"] = deniedTools }
        if !permissions.isEmpty { settings["permissions"] = permissions }
        // A JoinerCode theme from the session's plugin (`ClaudeLook.themeSetting`). `--settings` outranks
        // the user's own choice for this session only; Claude Code reads it once, at startup.
        if let theme { settings["theme"] = theme }
        if includeStatusLine {
            settings["statusLine"] = ["type": "command",
                                      "command": guardedCommand(joinerCLIPath: joinerCLIPath,
                                                                arguments: "statusline --session \(shellQuote(sessionID))" + dirArgument,
                                                                failClosed: false)]
        }
        return settings
    }

    /// Tools whose PreToolUse hook is synchronous so the daemon can hold them for the build slot.
    public static let gatedToolNames = ["Bash"] + XcodeMCP.heavyTools.map { XcodeMCP.toolPrefix + $0 }

    /// The synchronous hook's matcher ("Bash|mcp__xcode__BuildProject|...") and the async one's (every other tool).
    public static func preToolUseMatchers(gated: [String]) -> (sync: String, async: String) {
        let alt = gated.joined(separator: "|")
        return (alt, "^(?!(\(alt))$).+")
    }

    public static func claudeMCPConfig(command: [String], xcode: XcodeMCP.Availability? = nil) -> [String: Any] {
        var servers: [String: Any] = ["joiner": ["type": "stdio", "command": command.first ?? "",
                                                 "args": Array(command.dropFirst()), "env": [String: String]()]]
        if let xcode { servers[XcodeMCP.serverName] = XcodeMCP.serverEntry(xcode) }
        return ["mcpServers": servers]
    }

    static func write(_ object: [String: Any], to url: URL) throws {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
        } catch { throw HarnessError.io("Cannot write \(url.path): \(error.localizedDescription)") }
    }

    /// Asks the kernel for an unused loopback TCP port.
    static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
