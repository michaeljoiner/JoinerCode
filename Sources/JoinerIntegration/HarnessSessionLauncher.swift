import Foundation
import Synchronization
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
import JoinerMCP

/// `SessionLauncher` over `HarnessRegistry.launchSpec`.
///
/// Per session it: provisions the account directory, writes the Claude settings and MCP config,
/// sets `JOINER_TOOLS` and `JOINER_USER_STATUSLINE`, adds the shared-Mac and coordination
/// instructions and the JoinerCode skill pack the way each harness takes them (see
/// `HarnessManifest.instructions` and `.skills`), and for event-stream harnesses (OpenCode) starts an `OpenCodeEventClient` whose outcomes
/// go to the daemon through `DaemonHandle`.
public final class HarnessSessionLauncher: SessionLauncher, OptionLaunching, DirectPromptLauncher, CompactingLauncher, ReadableServing {
    public static let systemPromptHint = """
    This Mac is shared by many agents at once and has limited memory. Before builds, simulators, \
    emulators or video encodes, call the joiner system_status tool. If it says to hold, call \
    wait_for_resources and wait. Never boot more simulators or emulators than system_status allows.
    """

    /// For a one-off agent in the General project (`Project.generalID`).
    public static let generalHint = """
     This is a one-off task, not a code project. Your working folder (~/\(Project.generalFolderName)) is a scratch \
    folder: save reports, pages and other files you make there unless asked to put them elsewhere, so the owner \
    can open them from their phone. Work wherever on this Mac the task needs. Before deleting, moving or \
    overwriting anything you didn't make, list what you plan to change and ask first.
    """

    /// Names the build computers in every agent's instructions, so agents without the heavy-job hook
    /// (agy, OpenCode) use them too, and hooked ones reach for them before the gate has to. Empty when
    /// the project builds here only or no build computer is on.
    public static func buildHostHint(project: Project?, hosts: [BuildHost]) -> String {
        let on = hosts.filter(\.enabled)
        let routing = project?.buildRouting ?? .default
        guard !on.isEmpty, routing.mode != .local else { return "" }
        let pool = routing.host.map { name in on.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame } } ?? on
        guard let first = pool.first else { return "" }
        let names = pool.map { h in h.os.map { "\(h.name) (\($0 == "mac" ? "Mac" : $0))" } ?? h.name }.joined(separator: ", ")
        let when: String = switch routing.mode {
        case .always: "Run every build and test there, not on this Mac."
        case .prefer, .local: "Run builds and tests there whenever it is free; check with system_status or the build_hosts tool, and build here only when none is free."
        case .offer: "When this Mac's build slot is busy, run builds and tests there instead of waiting."
        }
        // Leave --host out when several fit: JoinerCode then picks the free one with the most memory, and
        // holds it briefly so the next agent's build goes to another.
        let hostFlag = pool.count == 1 || routing.host != nil ? " --host \(first.name)" : ""
        let label = pool.count == 1 ? "Build computer" : "Build computers"
        let picks = pool.count == 1 ? "" : " Leave --host out and JoinerCode picks whichever is free, so parallel builds spread across them."
        return " \(label) for this project: \(names). \(when) Use \"$JOINER_CLI\" remote run\(hostFlag) -- '<command>' "
            + "(or the remote_run tool): it copies the project's files there, runs the command in the same folder and streams the output; "
            + "add --pull <path> before -- to copy results back.\(picks) Archives, signing, uploads, Gradle, simulators and devices stay on this Mac."
    }

    public let registry: HarnessRegistry
    private let daemon: DaemonHandle
    private let fixedCLIPath: String
    /// Keeps the stable copy of `joiner` current; nil when a fixed path was given (tests).
    private let cliInstaller: JoinerCLIInstaller?
    private let log: (@Sendable (String) -> Void)?
    private let provisioner: AccountProvisioner
    private let userStatusLine: @Sendable () -> String?
    private let eventTasks = Mutex<[SessionID: Task<Void, Never>]>([:])
    private let eventPorts = Mutex<[SessionID: Int]>([:])
    /// OpenCode's main conversation per session, kept current from its event stream for the Reader.
    private let openCodeLive = Mutex<[SessionID: OpenCodeLiveConversation]>([:])
    private let agyWatchers = Mutex<[SessionID: AgySubagentWatcher]>([:])
    private let codexWatchers = Mutex<[SessionID: CodexSubagentWatcher]>([:])
    /// A session's own `codex app-server` (opt-in, see `CodexRemoteLaunch.enabled`).
    private let codexServers = Mutex<[SessionID: CodexAppServerProcess]>([:])

    /// - Parameters:
    ///   - joinerCLIPath: the `joiner` binary hooks and the MCP bridge run; defaults to the one next to joinerd.
    ///   - cliInstaller: when set, every launch first refreshes the daemon's own copy of `joiner` and
    ///     points the session's hooks, status line and MCP command at it (survives a deleted app bundle).
    ///   - userStatusLine: the user's own status line command, run by `joiner hook StatusLine`.
    ///     Defaults to `statusLine.command` in `~/.claude/settings.json`.
    public init(registry: HarnessRegistry, daemon: DaemonHandle, joinerCLIPath: String? = nil,
                cliInstaller: JoinerCLIInstaller? = nil, log: (@Sendable (String) -> Void)? = nil,
                provisioner: AccountProvisioner? = nil,
                userStatusLine: (@Sendable () -> String?)? = nil) {
        self.registry = registry
        self.daemon = daemon
        self.fixedCLIPath = joinerCLIPath ?? Daemon.Configuration.defaultCTTYHelper() ?? "joiner"
        self.cliInstaller = joinerCLIPath == nil ? cliInstaller : nil
        self.log = log
        self.provisioner = provisioner ?? AccountProvisioner(paths: registry.paths)
        self.userStatusLine = userStatusLine ?? { Self.readUserStatusLine() }
    }

    public func launchSpec(session: Session, project: Project, account: Account?,
                           initialPrompt: String?) throws -> JoinerDaemonKit.LaunchSpec {
        try buildLaunchSpec(session: session, project: project, account: account, initialPrompt: initialPrompt, options: nil)
    }

    /// Fork and hand-off start through here: `--resume <id> --fork-session` for Claude.
    public func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?,
                           options: LaunchOptions) throws -> JoinerDaemonKit.LaunchSpec {
        try buildLaunchSpec(session: session, project: project, account: account, initialPrompt: initialPrompt, options: options)
    }

    private func buildLaunchSpec(session stored: Session, project: Project, account: Account?, initialPrompt: String?,
                                 options: LaunchOptions?) throws -> JoinerDaemonKit.LaunchSpec {
        // JoinerCode's computer use (cu_ tools) only when its Settings switch is on, and never for coordinators.
        let capSettings = CapabilitySettings.load(from: registry.paths.capabilitiesURL)
        var session = stored
        session.tools = HarnessCapabilities.toolKinds(stored.tools, coordinator: stored.isCoordinator,
                                                      settings: capSettings)
        guard let manifest = registry.manifest(session.harnessID) else { throw HarnessError.unknownHarness(session.harnessID) }
        try prepareAccount(account, for: manifest)

        // Chat mode: the first message goes in as stream-json on stdin, not as a positional prompt. The daemon
        // has already decided chat or terminal for this session (`ChatModePolicy`), coordinators included.
        let chatKind = session.chatMode == true ? ChatDriverKind.forHarness(manifest.id) : nil
        let chat = chatKind != nil
        let role = (session.role ?? .worker).rawValue
        let toolKinds = session.tools.map(\.rawValue).joined(separator: ",")
        let effectiveProfile = HarnessCapabilities.effectiveToolProfile(manifestProfile: manifest.toolProfile, settings: capSettings)
        let defaults = launchDefaults(session: session, project: project)
        let scoutArgs = manifest.id == "claude" && !session.isCoordinator ? SessionIntegration.scoutArgs(model: defaults.scoutModel) : []
        let lean = leanStart(session: session, project: project, account: account, manifest: manifest)
        let joinerCLIPath = cliInstaller?.refresh(log: log) ?? fixedCLIPath
        let mcpCommand = Self.mcpCommand(joinerCLIPath: joinerCLIPath, session: session, profile: effectiveProfile,
                                         token: daemon.sessionToken(for: session.id))
        let spec = try registry.launchSpec(
            session: session, project: project, account: account, initialPrompt: chat ? nil : initialPrompt,
            joinerCLIPath: joinerCLIPath,
            mcpServerCommand: mcpCommand,
            resumeConversationID: options?.resumeSessionID, fork: options?.forkSession ?? false,
            sessionInstructions: Self.systemPromptHint + (session.projectID == Project.generalID ? Self.generalHint
                    : Self.buildHostHint(project: project, hosts: BuildHosts.offerable?.hosts() ?? [])
                        + VerifyRecipe.instructionHint(root: session.cwd))
                + (lean?.note ?? "") + CoordinationPrompts.suffix(
                    for: session, scout: !scoutArgs.isEmpty,
                    testCommand: project.verification?.enabled == false ? nil : project.verification?.verifyCommand),
            skills: Self.skillFiles(for: session), compactWindow: defaults.compactWindow, lean: lean,
            httpHook: daemon.httpHookEndpoint.map { ($0.baseURL, $0.token) })

        var args = spec.arguments
        var env = spec.environment
        if let token = daemon.sessionToken(for: session.id) { env["JOINER_SESSION_TOKEN"] = token }
        env["JOINER_TOOLS"] = toolKinds
        env["JOINER_ROLE"] = role   // `joiner mcp` hides coordinator-only tools from workers
        env["JOINER_TOOL_PROFILE"] = effectiveProfile
        if manifest.id == "claude" {
            args += CoordinatorLaunch.coordinatorArguments(for: session) + scoutArgs
            for file in spec.generatedFiles where file.hasSuffix("claude-settings.json") { CoordinatorLaunch.patchClaimHook(settingsPath: file, coordinator: session.isCoordinator) }
            if let statusLine = userStatusLine(), !statusLine.isEmpty { env["JOINER_USER_STATUSLINE"] = statusLine }
            args += xcodeSkillArgs(for: session)
        }
        let executable = spec.executable
        if let chatKind {
            // Chat mode: the daemon drives the agent over pipes with a ChatDriver (no PTY, no TUI), so
            // nothing else touches its input or output. The first message goes through the driver too.
            var acp: ACPLaunchOptions?
            switch chatKind {
            case .claudePipe: args += ClaudePipeDriver.streamArguments
            case .codexStdio: break   // the driver adds `app-server`
            case .acp:
                // `acp` subcommands take no model or mode flags: those, and the MCP server, go over the protocol.
                args = acpArguments(manifest: manifest, session: session)
                acp = Self.acpOptions(manifest: manifest, session: session, mcpCommand: mcpCommand,
                                      agyPluginInstalled: manifest.id == "agy" && AntigravityPlugin.isInstalled())
            case .piRPC: args = ["--mode", "rpc"] + args.filter { !$0.isEmpty }
            }
            // Antigravity's transcript is found through the HOME it ran with. No log watcher: the driver reports state.
            if manifest.id == "agy" { rememberAgyHome(session, home: env["HOME"]) }
            return JoinerDaemonKit.LaunchSpec(executable: executable, arguments: args, environment: env, cwd: spec.cwd,
                                              chatDriver: chatKind, acp: acp)
        }
        if manifest.id == "codex", CodexRemoteLaunch.enabled, !session.isCoordinator {
            let socket = CodexRemoteLaunch.socketPath(id: session.id)
            let split = CodexRemoteLaunch.rewrite(arguments: args, socket: socket)
            let server = CodexAppServerProcess(
                executable: spec.executable, serverArguments: split.server,
                environment: ProcessInfo.processInfo.environment.merging(env) { _, new in new }, cwd: spec.cwd, socket: socket)
            // If the server doesn't come up, the TUI runs on its own, as it always has.
            if server.start() {
                args = split.tui
                codexServers.withLock { $0.updateValue(server, forKey: session.id) }?.stop()
            }
        }
        if manifest.id == "generic", let p = initialPrompt, !p.isEmpty {
            args += ["-c", p]   // a Terminal tile with a prompt runs it as its first command
        }

        if let port = spec.eventPort, manifest.statusStrategy == .eventStream {
            startEventStream(sessionID: session.id, port: port)
        }
        if manifest.id == "agy" {
            rememberAgyHome(session, home: env["HOME"])
            startAgyWatcher(session)
        }
        if manifest.id == "codex" {
            startCodexWatcher(session, home: env["CODEX_HOME"] ?? CodexState.defaultHome(), cwd: spec.cwd,
                              threadID: options?.resumeSessionID)
        }
        return JoinerDaemonKit.LaunchSpec(executable: executable, arguments: args, environment: env, cwd: spec.cwd)
    }

    public func conversationID(for session: Session) -> String? { registry.conversationID(for: session) }

    /// The compaction window and scout model for this launch, from the project's, global and built-in
    /// defaults for the session's role. Read on every launch and resume, so a resumed agent gets them too;
    /// model and effort are not taken from here (they are stored on the session when it is created).
    func launchDefaults(session: Session, project: Project) -> ResolvedLaunchChoice {
        LaunchDefaultsResolver.resolve(harness: HarnessRetirement.current(session.harnessID), role: session.role ?? .worker,
                                       project: project.launchDefaults?[session.harnessID],
                                       global: registry.launchDefaults(session.harnessID))
    }

    /// What this Claude session leaves out of its listings, or nil for everything: other harnesses, one-off
    /// agents in the General project (documents and mail are their work), and projects set to full.
    func leanStart(session: Session, project: Project, account: Account?, manifest: HarnessManifest) -> ClaudeLeanStart? {
        guard manifest.hooks == .claudeSettings, session.projectID != Project.generalID,
              LaunchDefaultsResolver.leanListings(project: project.launchDefaults?[manifest.id],
                                                  global: registry.launchDefaults(manifest.id)) else { return nil }
        let dir = account?.configDir ?? manifest.defaultConfigDir ?? "~/.claude"
        let lean = ClaudeLeanStart.plan(
            configDir: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath),
            projectRoot: URL(fileURLWithPath: session.cwd.isEmpty ? project.rootPath : session.cwd))
        log?("lean start for \(session.title): \(lean.nameOnlySkills.count) skills by name only, claude.ai connectors "
             + (lean.dropsConnectors ? "off" : "on (the project's instructions name one)"))
        return lean
    }

    /// `--plugin-dir` for the agent skills the selected Xcode ships (app-resizability for the iPhone
    /// Duo, swiftui-specialist and the rest), written under the session folder for workers with the
    /// iOS Simulator tools. Nothing when Xcode has none or the folder can't be written.
    func xcodeSkillArgs(for session: Session,
                        developerDir: URL? = XcodeAgentSkills.developerDir()) -> [String] {
        guard !session.isCoordinator, session.tools.contains(.iosSimulator), let developerDir else { return [] }
        let skills = XcodeAgentSkills.load(developerDir: developerDir)
        guard !skills.isEmpty else { return [] }
        let dir = registry.paths.sessionDir(session.id).appending(path: "xcode-plugin")
        do { try XcodeAgentSkills.writePlugin(skills, at: dir) } catch {
            log?("Xcode skills not offered: \(error)")
            return []
        }
        return ["--plugin-dir", dir.path]
    }

    /// `ChatDriverKind.acpArguments` with `{attachmentsDir}` and `{sessionDir}` filled in. Both folders are
    /// created, since `--add-dir` and `--log-file` need them.
    func acpArguments(manifest: HarnessManifest, session: Session) -> [String] {
        let attachments = registry.paths.attachmentsDir
        let sessionDir = registry.paths.sessionDir(session.id)
        let args = ChatDriverKind.acpArguments(for: manifest.id)
        if args.contains(where: { $0.contains("{attachmentsDir}") }) {
            try? FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        }
        if args.contains(where: { $0.contains("{sessionDir}") }) {
            try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        }
        return args.map {
            $0.replacingOccurrences(of: "{attachmentsDir}", with: attachments.path)
                .replacingOccurrences(of: "{sessionDir}", with: sessionDir.path)
        }
    }

    /// What an ACP agent is told after `session/new`.
    ///
    /// - Model and effort: the session's, unless the manifest puts the model in its config document
    ///   (OpenCode 2), which reaches `acp` through the environment. An effort a model id already carries
    ///   (agy's `gemini-4-neon-high`) is not sent again.
    /// - Mode: the session's stored permission mode only. Otherwise the agent keeps its own (agy: `default`,
    ///   which asks before edits and commands, as a terminal agy worker does).
    /// - MCP: the JoinerCode server, except when something else hands it to the agent already: OpenCode's
    ///   config document (`OPENCODE_CONFIG_CONTENT`, which `opencode acp` and `opencode2 acp` read), or the
    ///   JoinerCode plugin for agy. So the tools are never registered twice.
    static func acpOptions(manifest: HarnessManifest, session: Session, mcpCommand: [String],
                           agyPluginInstalled: Bool) -> ACPLaunchOptions {
        let opts = manifest.modelOptions
        let modelInConfig = opts?.modelInConfig == true
        let model = modelInConfig ? nil : session.model.flatMap { ModelOptions.isValidModelID($0) ? $0 : nil }
        let effort: String? = {
            guard !modelInConfig, let e = session.effort, opts?.effortLevels.contains(e) == true,
                  opts?.modelCarriesEffort(model) != true else { return nil }
            return e
        }()
        let configCarriesMCP = manifest.mcp == .opencodeConfigContent || manifest.mcp == .opencode2ConfigContent
        let skipMCP = configCarriesMCP || (manifest.id == "agy" && agyPluginInstalled)
        var servers: [ACPMCPServer] = []
        if !skipMCP, let command = mcpCommand.first {
            servers = [ACPMCPServer(name: "joiner", command: command, args: Array(mcpCommand.dropFirst()))]
        }
        // A coordinator keeps the read-only rules it launched with, never a stored permission mode.
        return ACPLaunchOptions(model: model, effort: effort, mode: session.isCoordinator ? nil : session.permissionMode, mcpServers: servers)
    }

    /// `joiner mcp` with the session's tool toggles, role and profile as arguments, because some
    /// harnesses (Codex) start MCP servers with a filtered environment.
    static func mcpCommand(joinerCLIPath: String, session: Session, profile: String, token: String? = nil) -> [String] {
        [joinerCLIPath, "mcp", "--session", session.id,
         "--tools", session.tools.map(\.rawValue).joined(separator: ","),
         "--role", (session.role ?? .worker).rawValue,
         "--profile", ToolProfile(rawValue: profile)?.rawValue ?? ToolProfile.core.rawValue]
            + (token.map { ["--token", $0] } ?? [])
    }

    /// The skills that match the tools this session can use on this Mac.
    static func skillFiles(for session: Session, host: HostCapabilities = .detect()) -> [SkillFile] {
        let tools = ToolCatalog.session(tools: session.tools, coordinator: session.isCoordinator, host: host)
        return SkillPack.relevant(to: tools).map { SkillFile(name: $0.name, markdown: $0.markdown) }
    }

    public func subagentTurns(session: Session, subagentID: String) async throws -> [ReadableTurn]? {
        if session.harnessID == "agy" {
            // Best effort: agy's steps are protobuf without a schema (AgyTranscript).
            guard let path = AgyTranscript.path(conversationID: subagentID, directory: agyFolder(session)),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return AgyTranscript.turns(dbPath: path)
        }
        guard session.harnessID.hasPrefix("opencode"), let port = eventPorts.withLock({ $0[session.id] }) else { return nil }
        return try await OpenCodeTurns.fetch(port: port, sessionID: subagentID)
    }

    // MARK: Readable (main conversations served by the harness)

    /// OpenCode from its live cache (one fetch, then the event stream); agy from its conversation database.
    public func readableTurns(session: Session, conversationID: String) async throws -> ReadableServedTurns? {
        if session.harnessID == "agy" {
            guard let path = AgyTranscript.path(conversationID: conversationID, directory: agyFolder(session)),
                  FileManager.default.fileExists(atPath: path) else {
                return ReadableServedTurns(turns: [])   // a new conversation writes its file on the first message
            }
            return ReadableServedTurns(turns: AgyTranscript.turns(dbPath: path))
        }
        guard session.harnessID.hasPrefix("opencode"), let port = eventPorts.withLock({ $0[session.id] }),
              let live = openCodeLive.withLock({ $0[session.id] }) else { return nil }
        let served = try await live.served(port: port, conversationID: conversationID)
        return ReadableServedTurns(turns: served.turns, open: served.open)
    }

    public func readableCodexAppServer(session: Session) -> String? {
        codexServers.withLock { $0[session.id]?.socket }
    }

    public func readableWatchPath(session: Session, conversationID: String) -> String? {
        session.harnessID == "agy" ? AgyTranscript.path(conversationID: conversationID, directory: agyFolder(session)) : nil
    }

    public func sessionRemoved(_ session: Session) { registry.removeSessionFiles(session.id) }

    public func sessionEnded(_ session: Session) {
        eventTasks.withLock { $0.removeValue(forKey: session.id) }?.cancel()
        eventPorts.withLock { _ = $0.removeValue(forKey: session.id) }
        openCodeLive.withLock { _ = $0.removeValue(forKey: session.id) }
        agyWatchers.withLock { $0.removeValue(forKey: session.id) }?.stop()
        codexWatchers.withLock { $0.removeValue(forKey: session.id) }?.stop()
        codexServers.withLock { $0.removeValue(forKey: session.id) }?.stop()
    }

    /// Codex's thread (reported as the conversation id once Codex creates it, so the Reader and
    /// resume find it) and its subagents, read from Codex's state database while the session runs.
    private func startCodexWatcher(_ session: Session, home: String, cwd: String, threadID: String?) {
        let daemon = daemon, sid = session.id
        let watcher = CodexSubagentWatcher(
            home: home, cwd: cwd, startedAt: Date(), threadID: threadID,
            onThread: { id in daemon.apply(outcome: JoinerDaemonKit.HookOutcome(conversationID: id), to: sid) },
            emit: { signals in
                var o = JoinerDaemonKit.HookOutcome()
                o.subagents = signals
                daemon.apply(outcome: o, to: sid)
            },
            onTurn: { event in
                // The terminal UI has no hooks: its rollout is what says a turn ended.
                switch event {
                case .started: daemon.apply(outcome: JoinerDaemonKit.HookOutcome(newState: .working), to: sid)
                case .finished(let message):
                    daemon.apply(outcome: JoinerDaemonKit.HookOutcome(newState: .done, resolvesAttention: true,
                                                                      lastMessage: message), to: sid)
                }
            })
        codexWatchers.withLock { $0.updateValue(watcher, forKey: sid) }?.stop()
        watcher.start()
    }

    /// Antigravity's subagents, read from its conversation summaries while the session runs.
    private func startAgyWatcher(_ session: Session) {
        let registry = registry, daemon = daemon, sid = session.id
        let watcher = AgySubagentWatcher(
            directory: agyFolder(session),
            conversationID: { registry.conversationID(for: session) },
            onConversation: { id in daemon.apply(outcome: JoinerDaemonKit.HookOutcome(conversationID: id), to: sid) },
            emit: { signals in
                var o = JoinerDaemonKit.HookOutcome()
                o.subagents = signals
                daemon.apply(outcome: o, to: sid)
            })
        agyWatchers.withLock { $0.updateValue(watcher, forKey: sid) }?.stop()
        watcher.start()
    }

    /// The HOME an account's agy runs with, kept in the session folder so its transcript is still found
    /// after the daemon restarts. No file: the real home.
    private func rememberAgyHome(_ session: Session, home: String?) {
        let file = registry.paths.sessionDir(session.id).appending(path: "agy-home")
        if let home {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(home.utf8).write(to: file, options: .atomic)
        } else { try? FileManager.default.removeItem(at: file) }
    }

    func agyFolder(_ session: Session) -> String {
        let file = registry.paths.sessionDir(session.id).appending(path: "agy-home")
        guard let home = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !home.isEmpty else { return AgySubagentWatcher.directory }
        return AgySubagentWatcher.folder(home: home)
    }

    /// OpenCode permissions and questions are answered through its HTTP API, never with keystrokes.
    public func handlesAnswer(session: Session, attention: Attention) -> Bool {
        guard eventPorts.withLock({ $0[session.id] }) != nil else { return false }
        return attention.id.hasPrefix(OpenCodeEventParser.permissionPrefix)
            || attention.id.hasPrefix(OpenCodeEventParser.questionPrefix)
    }

    public func answerDirectly(session: Session, attention: Attention, option: AttentionOption?, text: String?) async throws {
        guard let port = eventPorts.withLock({ $0[session.id] }) else { throw HarnessError.io("OpenCode is not running") }
        if attention.id.hasPrefix(OpenCodeEventParser.permissionPrefix) {
            guard let reply = option.flatMap({ OpenCodePermissionReply(rawValue: $0.id) }) else {
                throw HarnessError.io("Pick Allow once, Always allow or Reject")
            }
            try await OpenCodeEventClient.replyToPermission(port: port, attentionID: attention.id, reply: reply)
        } else {
            let answer = option?.label ?? text ?? ""
            try await OpenCodeEventClient.replyToQuestion(port: port, attentionID: attention.id, answers: [[answer]])
        }
    }

    // MARK: Direct prompts (OpenCode)

    public func canSendPrompt(session: Session) -> Bool {
        session.harnessID == "opencode" && eventPorts.withLock { $0[session.id] } != nil
    }

    public func sendPrompt(session: Session, text: String) async throws {
        guard let port = eventPorts.withLock({ $0[session.id] }) else { throw HarnessError.io("OpenCode is not running") }
        try await OpenCodePrompt.send(port: port, text: text)
    }

    // MARK: Compact (OpenCode)

    public func canCompact(session: Session) -> Bool {
        session.harnessID.hasPrefix("opencode") && eventPorts.withLock { $0[session.id] } != nil
    }

    /// `/session/{id}/summarize` with the model the conversation is using.
    public func compact(session: Session, conversationID: String?) async throws {
        guard let port = eventPorts.withLock({ $0[session.id] }) else { throw HarnessError.io("OpenCode is not running") }
        try await OpenCodeSummarize.send(port: port, sessionID: conversationID, launchModel: session.model)
    }

    // MARK: Pieces

    /// Accounts whose config dir is the one the provisioner manages get their shared setup linked in.
    /// Any other custom directory is only created.
    private func prepareAccount(_ account: Account?, for manifest: HarnessManifest) throws {
        guard let account, account.harnessID == manifest.id, let dir = account.configDir else { return }
        if URL(fileURLWithPath: dir).standardizedFileURL.path
            == provisioner.accountDirectory(accountID: account.id, harness: manifest).standardizedFileURL.path {
            try provisioner.provision(accountID: account.id, harness: manifest)
        } else {
            do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            catch { throw HarnessError.io("Cannot create \(dir): \(error.localizedDescription)") }
        }
    }

    private func startEventStream(sessionID: SessionID, port: Int) {
        let client = OpenCodeEventClient(port: port, sessionID: sessionID)
        eventPorts.withLock { $0[sessionID] = port }
        let live = OpenCodeLiveConversation()
        openCodeLive.withLock { $0[sessionID] = live }
        let daemon = daemon
        let task = Task {
            for await outcome in client.events(messages: { live.apply($0) }) {
                if outcome.transcriptChanged {
                    daemon.readableTurnsChanged(sessionID)
                    if outcome == .none { continue }   // `==` ignores transcriptChanged
                }
                daemon.apply(outcome: OutcomeMapper.daemonOutcome(outcome), to: sessionID)
            }
        }
        eventTasks.withLock { $0.updateValue(task, forKey: sessionID) }?.cancel()
    }

    static func readUserStatusLine(settingsURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".claude/settings.json")) -> String? {
        guard let data = try? Data(contentsOf: settingsURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sl = obj["statusLine"] as? [String: Any],
              sl["type"] as? String == "command",
              let cmd = sl["command"] as? String, !cmd.isEmpty else { return nil }
        // Never wrap ourselves.
        return cmd.contains(" hook StatusLine") || cmd.contains(" statusline --session") ? nil : cmd
    }
}

/// Past Antigravity conversations for the project's Past conversations list (default home only; an
/// account's own HOME is not searched).
extension HarnessSessionLauncher: ExternalTranscriptProvider {
    public func transcripts(roots: [String]) -> [TranscriptSummary] {
        AgyTranscript.summaries(roots: roots)
    }

    public func transcriptTurns(harnessID: HarnessID, conversationID: String) -> [ReadableTurn]? {
        guard harnessID == "agy", let path = AgyTranscript.path(conversationID: conversationID),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return AgyTranscript.turns(dbPath: path)
    }
}
