import Foundation
import JoinerProtocol

// Seams the orchestrator wires to JoinerHarness / JoinerSystem / JoinerMCP later.
// Every protocol has a default implementation so joinerd runs standalone.

// MARK: Launching

public struct LaunchSpec: Sendable {
    /// Absolute path, or a bare name resolved against the login PATH.
    public var executable: String
    public var arguments: [String]
    /// Extra variables layered over the daemon's base environment (PATH, TERM, JOINER_* are set by the daemon first).
    public var environment: [String: String]
    public var cwd: String
    /// Set for a chat-mode session the daemon drives over pipes with a `ChatDriver` (no PTY). The
    /// arguments are the driver's.
    public var chatDriver: ChatDriverKind?
    /// What an ACP agent is told over the protocol once its session opens (model, mode, MCP servers).
    /// Set by the launcher when `chatDriver` is `.acp`.
    public var acp: ACPLaunchOptions?

    public init(executable: String, arguments: [String] = [], environment: [String: String] = [:], cwd: String,
                chatDriver: ChatDriverKind? = nil, acp: ACPLaunchOptions? = nil) {
        self.executable = executable; self.arguments = arguments
        self.environment = environment; self.cwd = cwd; self.chatDriver = chatDriver; self.acp = acp
    }
}

/// What an ACP agent needs after `session/new`, since `acp` subcommands take no model or mode flags.
public struct ACPLaunchOptions: Sendable, Hashable {
    /// The session's model id, as the manifest spells it. Nil: the agent's own default.
    public var model: String?
    /// Thought level, when the model id does not carry it.
    public var effort: String?
    /// Permission mode id to set after the session opens. Nil: the mode `session/new` reports stays.
    public var mode: String?
    /// Stdio MCP servers for `session/new` and the reopen requests. Every `JOINER_*` variable of the
    /// driver's environment is added to each server's `env`.
    public var mcpServers: [ACPMCPServer]
    /// Send pictures named in a message as image blocks when the agent takes them.
    public var promptAttachments: Bool
    /// Where pasted pictures are saved. Only files in this folder are attached. Nil: `AttachmentFolder.url`.
    public var attachmentsDir: String?

    public init(model: String? = nil, effort: String? = nil, mode: String? = nil, mcpServers: [ACPMCPServer] = [],
                promptAttachments: Bool = true, attachmentsDir: String? = nil) {
        self.model = model; self.effort = effort; self.mode = mode; self.mcpServers = mcpServers
        self.promptAttachments = promptAttachments; self.attachmentsDir = attachmentsDir
    }
}

/// One stdio MCP server for an ACP agent's `session/new`.
public struct ACPMCPServer: Sendable, Hashable {
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]

    public init(name: String, command: String, args: [String] = [], env: [String: String] = [:]) {
        self.name = name; self.command = command; self.args = args; self.env = env
    }
}

/// Which protocol driver runs a chat-mode session.
public enum ChatDriverKind: String, Sendable, Hashable {
    case claudePipe, codexStdio, acp, piRPC

    /// The driver kind a harness id has, nil when its chat mode is not driven by the daemon.
    public static func forHarness(_ id: HarnessID) -> ChatDriverKind? {
        if id == "claude" { return .claudePipe }
        if id == "codex" { return .codexStdio }
        if id == "opencode" || id == "opencode2" || id == "gemini" || id == "agy" { return .acp }
        if id == "pi" { return .piRPC }
        return nil
    }

    /// The arguments that make an ACP agent speak ACP on stdio. `{attachmentsDir}` and `{sessionDir}` are
    /// placeholders the launcher fills in, as in a manifest. `agy acp` takes no model, effort or mode flags
    /// (agy 1.5.27): those go over the protocol (`ACPLaunchOptions`).
    public static func acpArguments(for id: HarnessID) -> [String] {
        switch id {
        case "opencode", "opencode2": return ["acp"]
        case "gemini": return ["--acp"]
        case "agy": return ["acp", "--add-dir", "{attachmentsDir}", "--log-file", "{sessionDir}/agy.log"]
        default: return []
        }
    }

    /// Whether the harness's terminal opens the conversation the driver keeps, so a session can move
    /// between chat and a terminal. Claude and Codex resume by conversation id; Pi shares its session file;
    /// OpenCode's ACP session id is its own session id, and so is Antigravity's (`session/list` over ACP
    /// and `agy conversations list` show the same ids, agy 1.5.27). Gemini's terminal resumes by index.
    public static func canHandoffToTerminal(_ kind: ChatDriverKind, harness: HarnessID) -> Bool {
        kind != .acp || harness == "opencode" || harness == "opencode2" || harness == "agy"
    }
}

public protocol SessionLauncher: Sendable {
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec
    /// True when the answer to `attention` goes through an API (OpenCode's HTTP server) instead of PTY keystrokes.
    func handlesAnswer(session: Session, attention: Attention) -> Bool
    /// Delivers the answer for an attention the launcher claimed with `handlesAnswer`. Throws when it fails.
    func answerDirectly(session: Session, attention: Attention, option: AttentionOption?, text: String?) async throws
    /// True when this session's agent can carry on under another daemon: nothing it needs lives inside this one.
    /// Only then is its terminal kept across a restart (TerminalVault.swift).
    func survivesDaemonRestart(_ session: Session) -> Bool
    /// The daemon took back an agent that kept running through a restart: start again whatever `launchSpec`
    /// starts beside the process (event streams, transcript watchers).
    func sessionAdopted(_ session: Session)
    /// Called when a session's process has exited, was removed, or failed to spawn after `launchSpec`.
    /// Launchers that started per-session helpers (event streams) stop them here.
    func sessionEnded(_ session: Session)
    /// The session's tab was closed for good: delete anything kept for it.
    func sessionRemoved(_ session: Session)
    /// The harness's conversation id when it can be read from disk (Antigravity's log, Pi's session
    /// file). Harnesses that report it through hooks or events return nil.
    func conversationID(for session: Session) -> String?
    /// A subagent's turns when the harness serves them itself (OpenCode's HTTP API). Nil: not supported.
    func subagentTurns(session: Session, subagentID: String) async throws -> [ReadableTurn]?
}

public extension SessionLauncher {
    /// Claude reports through hooks, Pi through its screen, and a shell needs nothing. OpenCode, Codex and Antigravity
    /// have helpers in the daemon (event stream, app-server, watchers), so they are resumed.
    func survivesDaemonRestart(_ session: Session) -> Bool { ["claude", "pi", "generic"].contains(session.harnessID) }
    func sessionAdopted(_ session: Session) {}
    func sessionEnded(_ session: Session) {}
    func sessionRemoved(_ session: Session) {}
    func conversationID(for session: Session) -> String? { nil }
    func subagentTurns(session: Session, subagentID: String) async throws -> [ReadableTurn]? { nil }
    func handlesAnswer(session: Session, attention: Attention) -> Bool { false }
    func answerDirectly(session: Session, attention: Attention, option: AttentionOption?, text: String?) async throws {}
}

/// Runs the harness id as a command name through the login shell (`claude`, `opencode`, `agy`, `pi`),
/// or an interactive `$SHELL` for "generic".
public struct DefaultSessionLauncher: SessionLauncher {
    public init() {}

    public func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        var env: [String: String] = [:]
        if let dir = account?.configDir, session.harnessID == "claude" { env["CLAUDE_CONFIG_DIR"] = dir }
        if session.harnessID == "generic" {
            return LaunchSpec(executable: shell, arguments: ["-l"], environment: env, cwd: session.cwd)
        }
        var command = "exec " + Self.quote(session.harnessID)
        // A prompt starting with "-" would be read as an option; a leading space keeps it a prompt.
        if session.harnessID == "claude", let p = initialPrompt, !p.isEmpty { command += " " + Self.quote(p.hasPrefix("-") ? " " + p : p) }
        return LaunchSpec(executable: shell, arguments: ["-c", command], environment: env, cwd: session.cwd)
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

// MARK: Hooks

public struct HookOutcome: Sendable {
    public var newState: SessionState?
    public var attention: Attention?
    public var resolvesAttention: Bool
    public var lastMessage: String?
    /// PreToolUse Bash command, so the governor can gate heavy jobs.
    public var heavyCommand: String?
    /// Usage windows for the session's account ("5h", "weekly").
    public var usage: [UsageSnapshot]
    /// The harness's own conversation id (OpenCode), kept so the session can be resumed.
    public var conversationID: String?
    /// Subagent news from an event stream (OpenCode child sessions).
    public var subagents: [SubagentSignal] = []

    public init(newState: SessionState? = nil, attention: Attention? = nil,
                resolvesAttention: Bool = false, lastMessage: String? = nil,
                heavyCommand: String? = nil, usage: [UsageSnapshot] = [], conversationID: String? = nil) {
        self.newState = newState; self.attention = attention
        self.resolvesAttention = resolvesAttention; self.lastMessage = lastMessage
        self.heavyCommand = heavyCommand; self.usage = usage; self.conversationID = conversationID
    }
}

public protocol HookInterpreter: Sendable {
    func interpret(harnessID: HarnessID, event: String, payload: Data, session: Session) -> HookOutcome
}

/// Understands Claude Code style hook events.
public struct DefaultHookInterpreter: HookInterpreter {
    public init() {}

    public func interpret(harnessID: HarnessID, event: String, payload: Data, session: Session) -> HookOutcome {
        let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
        switch event {
        case "Notification":
            let message = (obj["message"] as? String) ?? "Needs your attention"
            // The idle reminder ("waiting for your input") follows a finished turn; nothing to answer.
            if message.localizedCaseInsensitiveContains("waiting for your input") { return HookOutcome() }
            let attention: Attention
            if message.lowercased().contains("permission") {
                attention = Attention(
                    sessionID: session.id, kind: .permission, title: "Permission needed", detail: message,
                    options: [
                        AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true, role: .allow),
                        AttentionOption(id: "allow-always", label: "Allow, don't ask again", keystrokes: "2", role: .allowAlways),
                        AttentionOption(id: "deny", label: "Deny", keystrokes: "\u{1b}", role: .deny),
                    ])
            } else {
                attention = Attention(sessionID: session.id, kind: .idle, title: "Waiting for you",
                                      detail: message, acceptsText: true)
            }
            return HookOutcome(newState: .needsInput, attention: attention, lastMessage: message)
        case "Stop":
            return HookOutcome(newState: .done, resolvesAttention: true)
        case "UserPromptSubmit":
            let prompt = (obj["prompt"] as? String).map { String($0.prefix(200)) }
            return HookOutcome(newState: .working, resolvesAttention: true, lastMessage: prompt)
        case "PreToolUse", "PostToolUse":
            return HookOutcome(newState: .working, resolvesAttention: true)
        default:
            return HookOutcome()
        }
    }
}

// MARK: Resources

/// Answer to a synchronous PreToolUse hook (see `Daemon` hook channel).
public enum HeavyGateDecision: Sendable, Equatable {
    case allow
    /// Gave up waiting; the hook prints nothing and the command runs ungated.
    case timedOut
    /// The hook exits with code 2 and prints the reason on stderr.
    case deny(String)
}

public protocol ResourceGovernor: Sendable {
    func snapshot() async -> SystemSnapshot?
    func admitAgentStart() async -> AdmissionVerdict
    func setPolicy(_ policy: AdmissionPolicy)
    /// Live agents changed (start, exit, state change): their count and process-group leader pids.
    func agentsChanged(count: Int, pids: [Int32])
    /// System snapshots every `interval` seconds and immediately on memory pressure changes, for as
    /// long as the stream is consumed. Nil makes the daemon poll `snapshot()` instead.
    func snapshotStream(interval: TimeInterval) -> AsyncStream<SystemSnapshot>?
    /// Classifies `command`; when it is heavy, waits for a heavy-job slot (calling `onWait` with the
    /// reason if it has to queue) and holds the slot for `sessionID` until `releaseHeavySlot`.
    func acquireHeavySlot(sessionID: SessionID, command: String,
                          onWait: @escaping @Sendable (String) -> Void) async -> HeavyGateDecision
    func releaseHeavySlot(sessionID: SessionID) async
    /// A hook that ends a tool call or a turn (`Daemon.slotReleasingEvents`), with the tool it names.
    func hookEnded(sessionID: SessionID, event: String, toolName: String?) async
    /// The owner's stop, remove or reorder from the build queue. Nil when done, else why not.
    func heavyJobAction(id: String, action: HeavyJobAction) async -> String?
}

public extension ResourceGovernor {
    func agentsChanged(count: Int, pids: [Int32]) {}
    func snapshotStream(interval: TimeInterval) -> AsyncStream<SystemSnapshot>? { nil }
    func acquireHeavySlot(sessionID: SessionID, command: String,
                          onWait: @escaping @Sendable (String) -> Void) async -> HeavyGateDecision { .allow }
    func releaseHeavySlot(sessionID: SessionID) async {}
    func hookEnded(sessionID: SessionID, event: String, toolName: String?) async {}
    func heavyJobAction(id: String, action: HeavyJobAction) async -> String? { "The build queue isn't available" }
}

public struct DefaultResourceGovernor: ResourceGovernor {
    public init() {}
    public func snapshot() async -> SystemSnapshot? { nil }
    public func admitAgentStart() async -> AdmissionVerdict { AdmissionVerdict(level: .go) }
    public func setPolicy(_ policy: AdmissionPolicy) {}
}

// MARK: Tools

public protocol ToolRouter: Sendable {
    func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String)
    /// True when the tool runs inside the Mac app (the daemon forwards it as `.toolRequest`).
    func isAppTool(_ name: String) -> Bool
    /// The session exited or was removed: free whatever the router holds for it.
    func sessionEnded(_ sessionID: SessionID) async
}

public extension ToolRouter {
    func isAppTool(_ name: String) -> Bool { name.hasPrefix("browser_") }
    func sessionEnded(_ sessionID: SessionID) async {}
}

public struct DefaultToolRouter: ToolRouter {
    public init() {}
    public func call(sessionID: SessionID?, name: String, argumentsJSON: String) async -> (ok: Bool, contentJSON: String) {
        (false, #"[{"type":"text","text":"Tool \#(name) is not available: no tool router is wired."}]"#)
    }
}

// MARK: Harnesses

public protocol HarnessCatalog: Sendable {
    func infos() -> [HarnessInfo]
    func checkUpdates() async -> [HarnessInfo]
    func update(_ id: HarnessID) async throws
    /// Release notes for the versions after the installed one. Cached by the catalog.
    func releaseNotes(_ id: HarnessID) async throws -> HarnessReleaseNotes
    /// Turns the daemon's automatic updates on or off for one harness and returns the fresh list.
    func setAutoUpdate(_ id: HarnessID, enabled: Bool) -> [HarnessInfo]
    /// Saves the global launch defaults for one harness (nil clears them) and returns the fresh list.
    func setLaunchDefaults(_ id: HarnessID, _ defaults: HarnessLaunchDefaults?) -> [HarnessInfo]
}

public extension HarnessCatalog {
    func releaseNotes(_ id: HarnessID) async throws -> HarnessReleaseNotes {
        throw DaemonError.message("Release notes are not available")
    }
    func setAutoUpdate(_ id: HarnessID, enabled: Bool) -> [HarnessInfo] { infos() }
    func setLaunchDefaults(_ id: HarnessID, _ defaults: HarnessLaunchDefaults?) -> [HarnessInfo] { infos() }
}

public struct DefaultHarnessCatalog: HarnessCatalog {
    public init() {}

    public func infos() -> [HarnessInfo] {
        [
            HarnessInfo(id: "claude", displayName: "Claude Code", glyph: "C", colorHex: "#D97757",
                        installed: Self.onPath("claude"), statusStrategy: .hooks, supportsAccounts: true),
            HarnessInfo(id: "opencode", displayName: "OpenCode", glyph: "O", colorHex: "#3B82F6",
                        installed: Self.onPath("opencode"), statusStrategy: .eventStream, supportsAccounts: true),
            HarnessInfo(id: "agy", displayName: "Antigravity", glyph: "A", colorHex: "#8B5CF6",
                        installed: Self.onPath("agy"), statusStrategy: .heuristic, supportsAccounts: true),
            HarnessInfo(id: "pi", displayName: "Pi", glyph: "P", colorHex: "#10B981",
                        installed: Self.onPath("pi"), statusStrategy: .eventStream, supportsAccounts: false),
            HarnessInfo(id: "generic", displayName: "Terminal", glyph: ">", colorHex: "#6B7280",
                        installed: true, statusStrategy: .heuristic, supportsAccounts: false),
        ]
    }

    public func checkUpdates() async -> [HarnessInfo] { infos() }

    public func update(_ id: HarnessID) async throws {
        throw DaemonError.message("Updating \(id) is not wired yet")
    }

    private static func onPath(_ name: String) -> Bool {
        let path = LoginEnvironment.cachedPATH
        return path.split(separator: ":").contains {
            FileManager.default.isExecutableFile(atPath: "\($0)/\(name)")
        }
    }
}

public enum DaemonError: Error, Sendable, CustomStringConvertible {
    case message(String)
    case alreadyRunning(String)
    public var description: String {
        switch self {
        case .message(let m): return m
        case .alreadyRunning(let p): return "another joinerd is already listening on \(p)"
        }
    }
}

// MARK: Workspace (v2)

/// Git worktrees, diffs, GitHub PR/CI and instruction files. Implemented in JoinerWorkspace and wired
/// by the integration layer; the daemon calls it for `.listChanges`, `.fileDiff`, `.prAction`,
/// `.instructionStack`, `.lintInstructions`, `.applyLintFix` and when starting a session with a worktree.
public protocol WorkspaceService: Sendable {
    /// Creates a worktree for a new session. Nil when the project root is not a git repository.
    func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo?
    /// Removes the worktree and its branch when it has no unmerged work, unless `force`.
    func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws
    /// Changes in `cwd` against `base` (the worktree's base ref, or HEAD for the main checkout).
    func changeSummary(cwd: String, base: String?) async -> ChangeSummary?
    func listChanges(cwd: String, base: String?) async throws -> [FileChange]
    func fileDiff(cwd: String, base: String?, path: String) async throws -> String
    /// PR for the branch, nil when there is none or `gh` is unavailable.
    func prStatus(cwd: String, branch: String) async -> PRStatus?
    func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus?
    /// Tail of the failing checks' logs, for handing to an agent.
    func failingChecksLog(cwd: String, branch: String) async -> String?
    func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack
    func lintInstructions(project: Project) async -> [LintFinding]
    func applyLintFix(project: Project, fixID: String) async throws
    /// Captures a lightweight index-free git checkpoint under `refs/joiner/turns/<session>/<turn>`.
    func captureTurnCheckpoint(cwd: String, sessionID: SessionID, turn: Int) async
    /// Prunes old turn checkpoints under `refs/joiner/turns/` to keep repo disk overhead bounded.
    func pruneTurnCheckpoints(cwd: String) async
    /// The highest turn number among the session's saved checkpoints; 0 when it has none.
    func highestCheckpointTurn(cwd: String, sessionID: SessionID) async -> Int
}

public extension WorkspaceService {
    func captureTurnCheckpoint(cwd: String, sessionID: SessionID, turn: Int) async {}
    func pruneTurnCheckpoints(cwd: String) async {}
    func highestCheckpointTurn(cwd: String, sessionID: SessionID) async -> Int { 0 }
}

public struct DefaultWorkspaceService: WorkspaceService {
    public init() {}
    struct Unavailable: Error, CustomStringConvertible { var description: String { "Workspace features are not wired." } }
    public func createWorktree(project: Project, sessionID: SessionID, title: String) async throws -> WorktreeInfo? { nil }
    public func removeWorktree(_ worktree: WorktreeInfo, project: Project, force: Bool) async throws {}
    public func changeSummary(cwd: String, base: String?) async -> ChangeSummary? { nil }
    public func listChanges(cwd: String, base: String?) async throws -> [FileChange] { throw Unavailable() }
    public func fileDiff(cwd: String, base: String?, path: String) async throws -> String { throw Unavailable() }
    public func prStatus(cwd: String, branch: String) async -> PRStatus? { nil }
    public func prAction(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? { throw Unavailable() }
    public func failingChecksLog(cwd: String, branch: String) async -> String? { nil }
    public func instructionStack(project: Project, harnessID: HarnessID, account: Account?) async -> InstructionStack {
        InstructionStack(projectID: project.id, harnessID: harnessID, accountID: account?.id, sources: [], launchTokens: 0)
    }
    public func lintInstructions(project: Project) async -> [LintFinding] { [] }
    public func applyLintFix(project: Project, fixID: String) async throws { throw Unavailable() }
}

// MARK: Browser screencast (v2)

public struct BrowserTabInfo: Codable, Sendable, Equatable {
    public var id: Int
    public var url: String
    public var title: String
    public var active: Bool
    public init(id: Int, url: String, title: String, active: Bool = false) {
        self.id = id; self.url = url; self.title = title; self.active = active
    }
}

/// One user input forwarded to a browser tab. Mouse positions are either CSS pixels (`x`, `y`) or
/// fractions of the frame (`nx`, `ny`, 0 to 1); the implementation converts fractions with the page's viewport size.
public struct BrowserInputEvent: Sendable, Equatable {
    public enum Kind: String, Sendable { case mouse, key, text }
    public var kind: Kind
    /// Mouse: down, up, move or wheel. Key: down, up or char.
    public var type: String = ""
    public var x: Double?, y: Double?
    public var nx: Double?, ny: Double?
    public var button: String = "left"
    public var clickCount: Int = 1
    public var deltaX: Double = 0, deltaY: Double = 0
    public var modifiers: Int = 0
    public var key: String = "", code: String = ""
    public var keyCode: Int = 0
    public var text: String?
    public init(kind: Kind) { self.kind = kind }
}

/// What the daemon's screencast channel needs from the browser engine. Implemented in JoinerIntegration
/// with `BrowserEngine`; the default reports no engine, so the app keeps its own web view.
public protocol BrowserScreencaster: Sendable {
    var isAvailable: Bool { get }
    /// Session ids that currently have a browser context.
    func contextIDs() async -> [String]
    func tabs(sessionID: String) async throws -> [BrowserTabInfo]
    /// JPEG frames, and small JSON change notices that start with `{` (written to the viewer as is).
    /// Call `ack` once a record is written, so Chrome stops encoding frames for a backed-up viewer.
    /// The screencast stops when the consumer of the stream is cancelled.
    func screencast(sessionID: String, tabID: Int?, maxWidth: Int) async throws -> AsyncStream<ScreencastRecord>
    func input(sessionID: String, tabID: Int?, event: BrowserInputEvent) async throws
}

/// One screencast record and its acknowledgement (same shape as JoinerBrowser's `ScreencastItem`).
public typealias ScreencastRecord = (data: Data, ack: @Sendable () -> Void)

public struct DefaultBrowserScreencaster: BrowserScreencaster {
    public init() {}
    struct Unavailable: Error, CustomStringConvertible { var description: String { "The browser engine is not available." } }
    public var isAvailable: Bool { false }
    public func contextIDs() async -> [String] { [] }
    public func tabs(sessionID: String) async throws -> [BrowserTabInfo] { [] }
    public func screencast(sessionID: String, tabID: Int?, maxWidth: Int) async throws -> AsyncStream<ScreencastRecord> { throw Unavailable() }
    public func input(sessionID: String, tabID: Int?, event: BrowserInputEvent) async throws { throw Unavailable() }
}

/// The remote gateway (JoinerGateway): pairing and the device table, for the Mac app's commands.
/// The gateway itself talks to the daemon over the unix socket like any client; this seam only
/// carries the commands the Mac app sends about devices. The default reports no gateway.
public protocol RemoteControl: Sendable {
    var isAvailable: Bool { get }
    func createPairingOffer() async throws -> PairingOffer
    func confirmPairing(requestID: String, accept: Bool) async throws
    func devices() async -> [DeviceInfo]
    /// Nil revokes every device.
    func revoke(deviceID: DeviceID?) async
    /// Current state of the tailnet node; starts it when it isn't running.
    func networkStatus() async -> RemoteNetworkStatus
    /// Makes a device watch-only or lets it act again. Throws when the device is unknown or the
    /// change could not be saved.
    func setReadOnly(deviceID: DeviceID, readOnly: Bool) async throws
}

struct DeviceAccessUnsupported: Error, CustomStringConvertible {
    var description: String { "This build can't change a device's access." }
}

public extension RemoteControl {
    func setReadOnly(deviceID: DeviceID, readOnly: Bool) async throws { throw DeviceAccessUnsupported() }
}

public struct DefaultRemoteControl: RemoteControl {
    public init() {}
    struct Unavailable: Error, CustomStringConvertible { var description: String { "Remote access is not set up on this Mac." } }
    public var isAvailable: Bool { false }
    public func createPairingOffer() async throws -> PairingOffer { throw Unavailable() }
    public func confirmPairing(requestID: String, accept: Bool) async throws { throw Unavailable() }
    public func devices() async -> [DeviceInfo] { [] }
    public func revoke(deviceID: DeviceID?) async {}
    public func networkStatus() async -> RemoteNetworkStatus {
        RemoteNetworkStatus(state: .failed, message: "Remote access is not set up on this Mac.")
    }
}
