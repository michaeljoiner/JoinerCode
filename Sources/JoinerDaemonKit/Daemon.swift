import Foundation
import Darwin
import Network
import JoinerProtocol
import JoinerCore

struct PersistedState: Codable {
    var projects: [Project] = []
    var accounts: [Account] = []
    var sessions: [Session] = []
    var policy: AdmissionPolicy = .default
    /// Claude's own session id per JoinerCode session (daemon-private, not on the wire).
    var claudeSessionIDs: [SessionID: String]?
    /// Board, claims and proposals (nil in files written before v2).
    var coordination: CoordinationPersisted?
    /// Hooks held open for the owner's answer when this was written (PermissionHooks.swift). Nil when none.
    var heldRequests: [HeldRequestRecord]?
    /// Rows the last decode skipped, for the log (never written; see DaemonCorePersistence.swift).
    var dropped: [String] = []

    enum CodingKeys: String, CodingKey {
        case projects, accounts, sessions, policy, claudeSessionIDs, coordination, heldRequests
    }
}

/// A running (or finished, output still replayable) agent process.
final class LiveSession: @unchecked Sendable {
    let id: SessionID
    var pid: pid_t
    var master: Int32
    var slave: Int32 = -1
    var ring = RingBuffer()
    /// Screen and input modes seen in the output, for attach replays (AttachReplay.swift).
    var screen = ScreenTracker(capacity: RingBuffer.defaultCapacity)
    /// Last keyboard input from an attached terminal or the phone (PromptSync leaves a menu the
    /// person is using at the keyboard alone).
    var lastTypedAt = Date.distantPast
    /// Optional libghostty-vt model of the visible screen (ScreenModel.swift); nil unless JOINER_SCREEN_MODEL=vt.
    var model: (any ScreenModel)?
    var attachers: [UUID: Connection] = [:]
    var readSource: DispatchSourceRead?
    var procSource: DispatchSourceProcess?
    var writer: FDWriter
    var killWork: DispatchWorkItem?
    var exited = false
    var sawOutput = false
    /// Stopped by the user (or a coordinator), not by itself.
    var stopRequested = false
    /// Stopped to restart in place (harness update): resume as soon as it has exited.
    var restartAfterExit = false
    /// Set when the input writer gave up (the agent stopped reading input); see `makeInputWriter`.
    var inputOverflowed = false
    /// Its terminal as handed to the keeper; nil when the agent ends with this daemon (TerminalVault.swift).
    var kept: KeptTerminal?
    /// When the process started. Set for kept terminals.
    var startedAt: ProcessStart?
    var memoModes: TerminalModes?
    var memoScheduled = false
    var lastOutputAt = Date.distantPast
    /// The process tree's memory as last sent to clients (`refreshStats`).
    var reportedResident: UInt64?

    init(id: SessionID, pid: pid_t, master: Int32, writer: FDWriter) {
        self.id = id; self.pid = pid; self.master = master; self.writer = writer
    }
}

final class Connection: @unchecked Sendable {
    enum Mode { case undecided, control, attach(LiveSession), hook(sessionID: SessionID, event: String), busy }
    let id = UUID()
    let fd: Int32
    let writer: FDWriter
    var readSource: DispatchSourceRead?
    var mode: Mode = .undecided
    var kind: ClientKind = .cli
    /// From the hello of an agent's MCP bridge (see SessionTokens).
    var sessionToken: String?
    /// From a `.mac` hello (see `SessionTokens.macToken`).
    var macToken: String?
    /// From the hello: the app on another computer, over SSH (`ClientHello.remoteViewer`).
    var remoteViewer = false
    /// This computer's own app: a subscribed `.mac` connection that isn't a remote viewer.
    var isLocalApp: Bool { kind == .mac && subscribed && !remoteViewer }
    var subscribed = false
    /// The client is visible and wants the periodic stats and system ticks (`.setVisibility`).
    var live = true
    var framer = LineFramer()
    var hookBuffer = Data()
    /// The hook payload passed the 2 MB cap; `hookBuffer` then holds a small marker object instead.
    var hookTruncated = false
    /// Running `.callTool` router calls, cancelled when the connection closes.
    var toolTasks: [UUID: Task<Void, Never>] = [:]
    var idleTimer: DispatchWorkItem?
    var closed = false
    /// Synchronous hook (PreToolUse): the peer finished sending and waits for one answer line.
    var hookEOF = false
    /// A held hook's payload length, from its header (the sender keeps its write half open).
    var hookBytes: Int?
    var hookApplied = false
    /// The hook CLI took the fast path (`"nowait"` in the header): it reads no answer, so the hook is
    /// only applied, and queued messages stay queued for a hook that waits (HookFastPath.swift).
    var hookNoWait = false
    var readSuspended = false
    var gateTask: Task<Void, Never>?
    /// Browser screencast feed; cancelling it stops the CDP screencast.
    var streamTask: Task<Void, Never>?
    /// An attacher that never resizes the PTY (the phone's read-only mirror) and asked to be told its
    /// size, as `CSI 8 ; rows ; cols t` in the stream. The size last told.
    var reportsSize = false
    var reportedSize: (cols: Int, rows: Int)?
    /// An attacher that sizes the PTY (`joiner attach`): the id it sends with its resizes, and its
    /// terminal's size. With two screens on one session, the one typing gets its size (Attach sizing).
    var attachID: String?
    var attachSize: (cols: Int, rows: Int)?
    /// Remote jobs whose live output this connection asked for (`.watchRemoteJob`).
    var watchedJobs: Set<String> = []

    init(fd: Int32, writer: FDWriter) { self.fd = fd; self.writer = writer }
}

private struct PendingTool {
    var origin: Connection
    var originalRequestID: String
    var timeout: DispatchWorkItem
}

/// An owner decision a tool is waiting on (browser origins). `done` runs once, on `queue`.
private struct OwnerApproval {
    var done: @Sendable (Bool) -> Void
    var timeout: DispatchWorkItem
}

private struct PendingAsk {
    /// The call waiting for the answer; nil between slices (the agent was told to call again).
    var origin: Connection?
    var requestID: String?
    var options: [AttentionOption]
    var timeout: DispatchWorkItem
    var slice: DispatchWorkItem?
}

public final class Daemon: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var socketURL: URL
        public var stateURL: URL
        /// Nil resolves the login PATH via `/bin/zsh -lic` at start.
        public var loginPATH: String?
        public var logger: DaemonLogger?
        public var daemonVersion: String
        public var statsInterval: TimeInterval
        /// Cadence of `.system` broadcasts while a client is subscribed.
        public var systemInterval: TimeInterval
        public var stopGrace: TimeInterval
        public var toolTimeout: TimeInterval
        /// Helper that makes the PTY the child's controlling terminal (`<helper> __ctty <exe> args...`).
        /// Defaults to the `joiner` binary next to the running executable, if present.
        public var cttyHelperPath: String?
        /// The `joiner` binary that runs the terminal keeper, so agents outlive this daemon. It must sit where
        /// an app rebuild can't take it away. Nil (tests): agents end with the daemon.
        public var terminalKeeperPath: String?
        /// Bring back, at start, the agents a crash or restart of the daemon cut off (SessionRestart.swift).
        public var resumeInterrupted = false
        /// Name agents automatically with a small model (AutoTitle.swift). joinerd turns it on; tests
        /// leave it off unless they swap in a fake runner, so no test ever calls a real model.
        public var autoTitle = false
        /// Tells the owner about a daemon-level problem (title, body). joinerd posts a system
        /// notification; nil (tests) only logs.
        public var notifyOwner: (@Sendable (_ title: String, _ body: String) -> Void)?
        /// The last subscribed Mac app connection closed (joinerd clears the app's live device views).
        public var macAppDisconnected: (@Sendable () -> Void)?
        /// Folder holding one folder per session (`<dir>/<session id>/`) where the hook fast path's
        /// `hook-quiet` file lives (HookFastPath.swift). Nil: no fast path, every hook round-trips.
        public var hookFilesDirectory: URL?
        /// Rollout switch set by the installed daemon. Old driver tests can still run in isolation.
        public var terminalFirst = false
        /// Coordinators may run in chat (section 4.6). On by default; starting joinerd with
        /// JOINER_COORDINATOR_CHAT=0 turns it off; tests set it here instead of through the environment.
        public var coordinatorChat: Bool = ChatModePolicy.coordinatorChat

        public static func defaultStateURL() -> URL {
            FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/JoinerCode/state.json")
        }

        public static func defaultCTTYHelper() -> String? {
            let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath()
            return cliCandidates(besideDaemon: exe.path).first { FileManager.default.isExecutableFile(atPath: $0) }
        }

        /// Where `joiner` sits for a joinerd at `daemon`: in the same folder, or, for joinerd inside its
        /// helper app (`Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd`), in the folder holding that app.
        static func cliCandidates(besideDaemon daemon: String) -> [String] {
            let dir = URL(fileURLWithPath: daemon).deletingLastPathComponent()
            var out = [dir.appending(path: "joiner").path]
            if dir.path.hasSuffix(".app/Contents/MacOS") {
                let helpers = dir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                out.append(helpers.appending(path: "joiner").path)
            }
            return out
        }

        public init(socketURL: URL = JoinerWire.socketURL(), stateURL: URL = Configuration.defaultStateURL(),
                    loginPATH: String? = nil, logger: DaemonLogger? = nil, daemonVersion: String = "0.1.0",
                    statsInterval: TimeInterval = 5, systemInterval: TimeInterval = 3, stopGrace: TimeInterval = 3, toolTimeout: TimeInterval = 30,
                    cttyHelperPath: String? = Configuration.defaultCTTYHelper()) {
            self.cttyHelperPath = cttyHelperPath
            self.socketURL = socketURL; self.stateURL = stateURL; self.loginPATH = loginPATH
            self.logger = logger; self.daemonVersion = daemonVersion; self.statsInterval = statsInterval
            self.systemInterval = systemInterval
            self.stopGrace = stopGrace; self.toolTimeout = toolTimeout
        }
    }

    let launcher: SessionLauncher
    let hooks: HookInterpreter
    let governor: ResourceGovernor
    /// Internal so the verifier can take the build slot through heavy_job_begin (CoordinationVerifier.swift).
    let tools: ToolRouter
    let harnesses: HarnessCatalog
    let config: Configuration
    let queue = DispatchQueue(label: "joinerd.main")
    static let queueKey = DispatchSpecificKey<Bool>()

    // Everything below is confined to `queue`.
    var loginPATH = ""
    var projects: [ProjectID: Project] = [:]
    var accounts: [AccountID: Account] = [:]
    var sessions: [SessionID: Session] = [:]
    var live: [SessionID: LiveSession] = [:]
    /// The keeper holding the agents' terminals, and what it gave back at start until a session claims it.
    var vault: TerminalVault?
    var takenBack: [SessionID: TerminalVault.Held] = [:]
    var retentionTimer: DispatchSourceTimer?
    var pathMonitor: NWPathMonitor?
    var localNetwork: LocalNetworkStatus?
    var localNetworkProbing = false
    var lastLocalNetworkProbe: Date?
    var notifyDedupe = NotifyDedupe()
    var attention: [AttentionID: Attention] = [:]
    private var answeringDirectly: Set<AttentionID> = []
    /// The shared build pool by default; a saved policy replaces it (`loadState`).
    private var policy: AdmissionPolicy = .recommended
    var system: SystemSnapshot?
    /// The system snapshot clients last got, and when (`publishSystem`).
    var systemSent: (snapshot: SystemSnapshot, at: Date)?
    var harnessInfos: [HarnessInfo] = []
    let sessionTokens: SessionTokens
    var connections: [UUID: Connection] = [:]
    private var pendingTools: [String: PendingTool] = [:]
    /// `ask_user` calls held open, keyed by the attention they raised.
    private var pendingAsks: [AttentionID: PendingAsk] = [:]
    /// Outcomes of `ask_user` questions that ended while no call was waiting, for the agent's next call.
    private var askOutcomes: [AttentionID: (text: String, ok: Bool, at: Date)] = [:]
    /// How long one `ask_user` call waits before it returns "still waiting" (Claude Code moves a tool
    /// call to the background after 120 s, and the agent then loses track of it).
    var askSlice: TimeInterval = 95
    /// Attentions raised by `notify_user`: hook outcomes must not clear them.
    private var notifyAttentions: Set<AttentionID> = []
    /// Allow/Deny cards a tool is waiting on (see `approveBrowserOrigins`).
    private var ownerApprovals: [AttentionID: OwnerApproval] = [:]
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var statsTimer: DispatchSourceTimer?
    private var systemTask: Task<Void, Never>?
    private var agentSignature: [Int32] = []
    private var saveWork: DispatchWorkItem?
    private var saveDeadline: DispatchTime?
    /// Encodes and writes state.json off this queue (DaemonCorePersistence.swift).
    let stateWriter: StateFileWriter
    /// The state file exists but couldn't be used: never write over it this run.
    private(set) var saveBlocked = false
    /// What the owner was told when the state file couldn't be used (nil when it loaded).
    private(set) var stateNotice: String?
    /// Process sources reaping removed sessions' processes without blocking a thread.
    private var reapSources: [pid_t: DispatchSourceProcess] = [:]
    private var started = false
    /// Hooks held open for the owner's answer: approvals, questions, MCP forms (queue-confined).
    /// See PermissionHooks.swift.
    var permissions = PermissionHub()
    /// Messages to agents followed until the harness reports them (queue-confined). See MessageDelivery.swift.
    var deliveries = DeliveryTracker()
    var deliveryChecks: [SessionID: DispatchWorkItem] = [:]
    /// How long an idle agent gets to report a message before it counts as not delivered.
    var deliveryIdleTimeout = DeliveryTracker.idleTimeout
    /// How long a pasted message's Enter is held while a card or prompt has the screen (HeldEnter.swift).
    var enterHoldLimit = HeldEnter.holdLimit
    /// Sessions removed this run: their tokens no longer work (see `toolTokenProblem`).
    var revokedSessions: Set<SessionID> = []
    /// Sessions the last daemon left running, and whether they were mid-task, until they are resumed
    /// and told what happened (SessionRestart.swift).
    var cutOff: [SessionID: CutOffRun] = [:]
    /// Screen-read prompt cards per session (queue-confined). See PromptSync.swift.
    var promptSync: [SessionID: PromptSyncState] = [:]
    /// Status, metrics and delivery state (queue-confined). See StatusRuntime.swift.
    var status = StatusHub()
    /// Files each agent's edit tools wrote (queue-confined). See AgentFiles.swift.
    var agentFiles = AgentFilesHub()
    /// What each agent's links point at, and what following them opened up (Links.swift).
    var linkHub: [SessionID: SessionLinks] = [:]
    /// Automatic agent names (queue-confined). See AutoTitle.swift.
    var autoTitle = AutoTitleHub()
    /// Coordination state (board, claims, proposals, inbox, digests). See CoordinationDaemon.swift.
    let coord = CoordinationRuntime()
    /// Readable-view transcript tails (queue-confined). See ReadableRuntime.swift.
    let readable = ReadableHub()
    /// Per-session O(1) tool doom-loop detectors. See DoomLoopDetector.swift.
    let doomLoops = DoomLoopRegistry()
    /// Per-session git turn checkpoint counters (queue-confined). See TurnCheckpoints.swift.
    var checkpointTurns: [SessionID: Int] = [:]
    /// Single-writer chat drivers (Claude pipe, Codex stdio, ACP). See ChatDriverHub.swift.
    let chatDrivers = ChatDriverHub()
    /// Chat-mode sessions the daemon drives, their live text, queues and cards (queue-confined). See Daemon+ChatDrivers.swift.
    let chat = ChatRuntime()
    /// Subagents each session's harness spawned (queue-confined). See Subagents.swift.
    let subagents = SubagentHub()
    let workspace: WorkspaceService
    let browser: BrowserScreencaster
    let remote: RemoteControl
    /// Saved terminal output per session, next to the state file.
    let transcripts: TranscriptStore
    /// Pages agents saved for the owner (SavedPages.swift), and when the last one was (queue-confined).
    lazy var pageLibrary = PageLibrary(folder: Self.pagesFolder(stateURL: config.stateURL))
    var latestPageAt: Date?
    /// Token usage per hour, session and model, read from transcripts (UsageService.swift).
    lazy var usage = UsageService(url: Self.usageFileURL(stateURL: config.stateURL)) { [logger = config.logger] in logger?.log($0) }
    private let scratch = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1024, alignment: 16)

    public init(launcher: SessionLauncher = DefaultSessionLauncher(),
                hooks: HookInterpreter = DefaultHookInterpreter(),
                governor: ResourceGovernor = DefaultResourceGovernor(),
                tools: ToolRouter = DefaultToolRouter(),
                harnesses: HarnessCatalog = DefaultHarnessCatalog(),
                workspace: WorkspaceService = DefaultWorkspaceService(),
                browser: BrowserScreencaster = DefaultBrowserScreencaster(),
                remote: RemoteControl = DefaultRemoteControl(),
                configuration: Configuration = Configuration()) {
        self.launcher = launcher; self.hooks = hooks; self.governor = governor
        self.tools = tools; self.harnesses = harnesses; self.config = configuration
        self.workspace = workspace; self.browser = browser; self.remote = remote
        self.sessionTokens = SessionTokens(keyURL: configuration.stateURL.deletingLastPathComponent().appending(path: "session-token.key"))
        self.transcripts = TranscriptStore(directory: configuration.stateURL.deletingLastPathComponent().appending(path: "transcripts"),
                                           queue: queue)
        queue.setSpecific(key: Self.queueKey, value: true)
        let logger = configuration.logger
        self.stateWriter = StateFileWriter(url: configuration.stateURL) { logger?.log($0) }
    }

    deinit { scratch.deallocate() }

    func log(_ s: String) { config.logger?.log(s) }

    // MARK: Lifecycle

    public func start() throws {
        if let p = config.loginPATH { LoginEnvironment.prime(p) }
        let path = LoginEnvironment.cachedPATH
        try queue.sync {
            guard !started else { return }
            loginPATH = path
            installComputeSink()
            installRemoteSimSink()
            OTLPReceiver.shared.reload()
            signal(SIGPIPE, SIG_IGN)
            try bindSocket()
            setUpVault()
            loadState()
            governor.setPolicy(policy)
            harnessInfos = decorateHarnessInfos(harnesses.infos())
            seedDefaultAccounts()
            started = true
            log("joinerd \(config.daemonVersion) listening on \(config.socketURL.path)")
            if config.resumeInterrupted { resumeCutOffSessions() }
            startRetention()
            startLocalNetworkMonitor()
            startUsage()
            loadLatestPage()
        }
    }

    /// Stops the daemon. Agents whose terminal is kept go on running for the next daemon; `endingAgents` ends
    /// them too (the owner asked for everything to stop).
    public func stop(endingAgents: Bool = false) {
        queue.sync {
            guard started else { return }
            started = false
            let staying = endingAgents ? [] : leaveRunning()
            // Before any connection closes, so hooks cut off below know another daemon is coming.
            if !staying.isEmpty { RestartGap.open(socket: config.socketURL.path) }
            saveWork?.cancel()
            persistNow(synchronously: true)
            // Saved as held, for the next daemon to find; closing their connections below is not an answer.
            permissions.held.removeAll()
            for check in deliveryChecks.values { check.cancel() }
            deliveryChecks.removeAll()
            usage.saveNow()
            for ap in ownerApprovals.values { ap.timeout.cancel(); ap.done(false) }
            ownerApprovals.removeAll()
            acceptSource?.cancel(); acceptSource = nil
            statsTimer?.cancel(); statsTimer = nil
            retentionTimer?.cancel(); retentionTimer = nil
            pathMonitor?.cancel(); pathMonitor = nil
            systemTask?.cancel(); systemTask = nil
            for c in Array(connections.values) { closeConnection(c) }
            var killed: [pid_t] = []
            for l in live.values where !l.exited {
                l.killWork?.cancel()
                if staying.contains(l.id) {
                    l.readSource?.cancel(); l.procSource?.cancel(); l.writer.close()
                    if l.slave >= 0 { close(l.slave); l.slave = -1 }
                    continue
                }
                releaseKept(l)
                kill(-l.pid, SIGKILL); kill(l.pid, SIGKILL)
                l.readSource?.cancel(); l.procSource?.cancel(); l.writer.close()
                if l.slave >= 0 { close(l.slave); l.slave = -1 }
                killed.append(l.pid)
            }
            // Reap them, but never wait without limit: a process stuck in the kernel can sit half-exited
            // for good, and a blocking waitpid on one once left the daemon alive but deaf (Nov 4).
            let deadline = Date().addingTimeInterval(2)
            while !killed.isEmpty && Date() < deadline {
                killed.removeAll { pid in var st: Int32 = 0; return waitpid(pid, &st, WNOHANG) != 0 }
                if !killed.isEmpty { usleep(20_000) }
            }
            if !killed.isEmpty { log("stop: \(killed.count) agent process(es) didn't exit in time; leaving them to launchd") }
            live.removeAll()
            vault?.onLost = nil
            vault?.disconnect()
            if !staying.isEmpty { log("stop: \(staying.count) agent(s) keep running for the next daemon") }
            for src in reapSources.values { src.cancel() }
            reapSources.removeAll()
            transcripts.flush()
            unlink(config.socketURL.path)
            log("joinerd stopped")
        }
    }

    /// Every installed harness that supports accounts gets a "Default" account (nil configDir, so the
    /// harness's own login such as ~/.claude) when it has none. Sessions then always carry an account,
    /// usage has somewhere to land, and Settings lists the login that is already in use.
    private func seedDefaultAccounts() {
        var added = false
        for h in harnessInfos where h.supportsAccounts && h.installed {
            guard !accounts.values.contains(where: { $0.harnessID == h.id }) else { continue }
            let a = Account(harnessID: h.id, label: "Default", colorHex: h.colorHex)
            accounts[a.id] = a
            added = true
        }
        if added { markDirty() }
    }

    private func bindSocket() throws {
        let url = config.socketURL
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: url.path) {
            if let probe = try? UnixSocket.connect(path: url.path) {
                close(probe)
                throw DaemonError.alreadyRunning(url.path)
            }
            unlink(url.path)
        }
        var addr = try UnixSocket.makeAddress(path: url.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.syscall("socket", errno) }
        // No process-wide umask here: it raced with other threads creating directories (tests saw
        // "bind failed: Permission denied"). The parent directory is 0700, so the brief window before
        // the chmod below exposes nothing.
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { let e = errno; close(fd); throw UnixSocketError.syscall("bind", e) }
        chmod(url.path, 0o600)
        guard listen(fd, 128) == 0 else { let e = errno; close(fd); throw UnixSocketError.syscall("listen", e) }
        UnixSocket.setNonBlocking(fd)
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptReady() }
        src.setCancelHandler { close(fd) }
        acceptSource = src
        src.resume()
    }

    private func acceptReady() {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { close(fd); continue }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            UnixSocket.setNonBlocking(fd)
            let writer = FDWriter(fd: fd, queue: queue)
            let conn = Connection(fd: fd, writer: writer)
            writer.onFailure = { [weak self, weak conn] in if let conn { self?.closeConnection(conn) } }
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.readReady(conn)
            }
            src.setCancelHandler { close(fd) }
            conn.readSource = src
            connections[conn.id] = conn
            armIdleTimer(conn)
            src.resume()
        }
    }

    private func armIdleTimer(_ c: Connection) {
        c.idleTimer?.cancel()
        let w = DispatchWorkItem { [weak self, weak c] in if let c { self?.closeConnection(c) } }
        c.idleTimer = w
        queue.asyncAfter(deadline: .now() + 10, execute: w)
    }

    private func readReady(_ c: Connection) {
        // A hook connection is read to its end in one turn when the bytes are there (the CLI wrote it
        // all and shut its write half), so hooks apply in the order they arrived, whatever their size.
        for _ in 0..<Self.hookReadTurns {
            let n = read(c.fd, scratch, 64 * 1024)
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { return }
                closeConnection(c); return
            }
            if n == 0 {
                if case .hook(_, let ev) = c.mode, !c.hookEOF, !c.hookNoWait, Self.hookWantsAnswer(ev) {
                    if ev == "PreToolUse" { beginGatedHook(c) }
                    else if Self.heldHookEvents.contains(ev) { beginHeldHook(c, halfClosed: true) }
                    else { beginContextHook(c) }
                } else { closeConnection(c) }
                return
            }
            received(c, Data(bytes: scratch, count: n))
            guard !c.closed, case .hook = c.mode else { return }
        }
    }

    /// 64 KB reads per turn for a hook connection: past the 2 MB payload cap.
    static let hookReadTurns = 40

    func closeConnection(_ c: Connection) {
        guard !c.closed else { return }
        c.closed = true
        c.idleTimer?.cancel()
        c.gateTask?.cancel(); c.gateTask = nil
        c.streamTask?.cancel(); c.streamTask = nil
        // Tool calls the caller can no longer receive: stop them so they let go of locks and slots.
        for t in c.toolTasks.values { t.cancel() }
        c.toolTasks.removeAll()
        switch c.mode {
        case .hook(let sid, let event):
            if !c.hookApplied {
                c.hookApplied = true
                // A held hook that never arrived whole has no card, and its dialog is still in the terminal.
                if !Self.heldHookEvents.contains(event) { applyHook(sessionID: sid, event: event, payload: c.hookBuffer) }
            }
            heldHookDropped(c)
            // A fast-path hook took nothing; if something is queued, the next hook must come and ask.
            if c.hookNoWait { hookQueueChanged(sid) }
        case .attach(let s):
            s.attachers[c.id] = nil
        default: break
        }
        connections[c.id] = nil
        c.writer.close()
        if c.readSuspended { c.readSource?.resume(); c.readSuspended = false }
        c.readSource?.cancel(); c.readSource = nil
        if c.subscribed {
            c.subscribed = false; updateStatsTimer()
            // The app's live device views close with it; only the main (subscribed) app connection counts.
            if c.kind == .mac, !c.remoteViewer, !connections.values.contains(where: { $0.isLocalApp }) {
                config.macAppDisconnected?()
            }
        }
    }

    // MARK: Incoming bytes

    private func received(_ c: Connection, _ data: Data) {
        switch c.mode {
        case .attach(let s):
            // Focus and mouse reports and query answers come from the terminal, not from a person.
            if TerminalReports.containsTyping(data) {
                s.lastTypedAt = Date()
                sizeForTypist(c, s)
            }
            s.writer.write(data)
        case .hook(let sid, let event):
            guard !c.hookTruncated else { break }
            if c.hookBuffer.count + data.count <= Self.hookPayloadCap {
                c.hookBuffer.append(data)
            } else {
                // Cut JSON is no JSON: hand the consumers a valid marker instead of the broken bytes.
                c.hookTruncated = true
                c.hookBuffer = Self.truncatedHookPayload
                log("hook \(event) for session \(sid.prefix(8)): payload over \(Self.hookPayloadCap >> 20) MB, passed on as truncated")
            }
            // A held hook says how long its payload is and keeps its write half open: it is whole now.
            if let n = c.hookBytes, !c.hookEOF, c.hookBuffer.count >= n, Self.heldHookEvents.contains(event) {
                beginHeldHook(c, halfClosed: false)
            }
        case .busy:
            break
        case .undecided, .control:
            c.framer.append(data)
            while let line = c.framer.nextLine() {
                switch c.mode {
                case .undecided: decideMode(c, firstLine: line)
                case .control: handleControlLine(c, line)
                default: break
                }
                if c.closed { return }
                switch c.mode {
                case .attach, .hook:
                    let rest = c.framer.drainRemainder()
                    if !rest.isEmpty { received(c, rest) }
                    return
                default: continue
                }
            }
            if c.framer.overflowed { closeConnection(c) }
        }
    }

    private func decideMode(_ c: Connection, firstLine line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            closeConnection(c); return
        }
        if handleBrowserFirstLine(c, obj) || handleSimFramesFirstLine(c, obj) { return }
        if let sid = obj["attach"] as? String {
            c.idleTimer?.cancel()
            guard let live = live[sid] else {
                if replayTranscript(c, sid) { return }
                let msg = sessions[sid] == nil ? "joiner: no such session\r\n" : "joiner: no saved output for this session\r\n"
                c.writer.write(Data(msg.utf8))
                closeAfterFlush(c); return
            }
            let cols = (obj["cols"] as? Int) ?? 0, rows = (obj["rows"] as? Int) ?? 0
            c.reportsSize = obj["reportSize"] as? Bool == true
            c.attachID = obj["aid"] as? String
            if !c.reportsSize, cols > 0, rows > 0 { c.attachSize = (cols, rows) }
            c.mode = .attach(live)
            resyncOnOverflow(c)
            attachReplay(c, live, cols: cols, rows: rows)
        } else if let event = obj["hook"] as? String, let sid = obj["session"] as? String {
            c.mode = .hook(sessionID: sid, event: event)
            if obj["truncated"] != nil { c.hookTruncated = true; c.hookBuffer = Self.truncatedHookPayload }
            if obj["nowait"] != nil, Self.hookCanSkipAnswer(event) { c.hookNoWait = true }
            if let n = obj["bytes"] as? Int, n >= 0 { c.hookBytes = n }
            // This session's `joiner hook` holds permission prompts for the daemon (it says so on every hook).
            if obj["prompts"] != nil, sessions[sid] != nil { status.sessions[sid, default: SessionStatusState()].promptHooks = true }
            if let m = obj["messaging"] { noteClaudeMessaging(sid, m) }  // CoordinationInbox.swift
            // A CLI that asks for it is told right away that the daemon is listening; without that it
            // lets a gated call through instead of waiting on a daemon that is alive but not answering.
            // Opt in, so an older CLI never reads the ack as its answer.
            if obj["ack"] != nil { c.writer.write(Self.hookAckLine) }
            armIdleTimer(c)
        } else if let env = try? JoinerWire.decoder.decode(CommandEnvelope.self, from: line) {
            c.idleTimer?.cancel()
            c.mode = .control
            handle(c, env)
        } else {
            closeConnection(c)
        }
    }

    func closeAfterFlush(_ c: Connection) {
        if c.writer.isIdle { closeConnection(c); return }
        c.writer.onDrain = { [weak self, weak c] in if let c { self?.closeConnection(c) } }
        // A peer that stopped reading would otherwise keep the connection and its backlog for good.
        c.writer.failIfPending(after: Self.drainDeadline)
    }

    /// An attached terminal that falls behind by more than a couple of MB loses the backlog and gets a
    /// fresh replay of the screen, instead of being disconnected.
    private func resyncOnOverflow(_ c: Connection) {
        c.writer.maxPending = FDWriter.attachMaxPending
        c.writer.onOverflow = { [weak self, weak c] in
            guard let self, let c, !c.closed, case .attach(let l) = c.mode else { return }
            self.log("attach \(l.id.prefix(8)): terminal fell behind; sending a fresh replay")
            if l.exited { self.closeConnection(c); return }
            self.attachReplay(c, l, cols: 0, rows: 0)
        }
    }

    static let drainDeadline: TimeInterval = 30
    static let hookPayloadCap = 2 * 1024 * 1024
    static let truncatedHookPayload = Data(#"{"joiner_truncated":true}"#.utf8)
    static let hookAckLine = Data("{\"ack\":1}\n".utf8)

    private func handleControlLine(_ c: Connection, _ line: Data) {
        guard let env = try? JoinerWire.decoder.decode(CommandEnvelope.self, from: line) else {
            send(c, .reply(requestID: "", ok: false, error: "malformed command"))
            return
        }
        handle(c, env)
    }

    // MARK: Output helpers

    func send(_ c: Connection, _ e: ServerEvent) {
        if let d = try? JoinerWire.line(e) { c.writer.write(d) }
    }

    func broadcast(_ e: ServerEvent) {
        guard let d = try? JoinerWire.line(e) else { return }
        for c in connections.values where c.subscribed { c.writer.write(d) }
    }

    func reply(_ c: Connection, _ id: String, _ ok: Bool, _ error: String? = nil, payload: String? = nil) {
        send(c, .reply(requestID: id, ok: ok, error: error, payloadJSON: payload))
    }

    private func fullState() -> FullState {
        let compute = computeSnapshot()
        return FullState(projects: projects.values.sorted { $0.createdAt < $1.createdAt },
                  accounts: accounts.values.sorted { $0.label < $1.label },
                  sessions: sessions.values.sorted { $0.startedAt < $1.startedAt },
                  attention: attention.values.sorted { $0.createdAt < $1.createdAt },
                  harnesses: harnessInfos, system: system, policy: policy,
                  tasks: coordTasks(), claims: coordClaims(), proposals: coordProposals(),
                  subagents: allSubagents, deliveries: deliveries.snapshot(now: Date()), host: HostIdentity.current,
                  buildHosts: compute?.hosts, remoteJobs: compute?.jobs, latestPageAt: latestPageAt)
    }

    // MARK: Commands

    private func handle(_ c: Connection, _ env: CommandEnvelope) {
        let rid = env.requestID
        switch env.command {
        // Reader v2 chat driver commands (Daemon+ChatCommands.swift).
        case .interruptSession, .messageWithMode, .editQueuedMessage, .handoffSession:
            handleChatCommand(c, rid, env.command)
        // Per-turn checkpoints (Daemon+Checkpoints.swift).
        case .listCheckpoints, .checkpointDiff, .restoreCheckpoint:
            handleCheckpointCommand(c, rid, env.command)
        // Best-of-N tournaments (Daemon+Tournament.swift).
        case .startTournament(let req):
            handleStartTournament(c, rid, req)
        // Reader v2 round 2: stubs until the daemon lanes fill them in.
        case .telemetryReport(let sid):
            handleTelemetryReport(c, rid, sid)
        case .mergeTournamentWinner, .listTournaments:
            handleTournamentCommand(c, rid, env.command)
        case .setPermissionMode(let sid, let mode):
            handlePermissionMode(c, rid, sid, mode)
        case .forkFromCheckpoint(let sid, let ref):
            handleForkFromCheckpoint(c, rid, sid, ref)
        case .hello(let hello):
            c.kind = hello.client
            c.macToken = hello.macToken
            c.remoteViewer = hello.remoteViewer == true
            if hello.sessionToken != nil || hello.subscribe == false {
                // An agent's MCP bridge, or any short request connection: no snapshot and no event feed.
                if let token = hello.sessionToken { c.sessionToken = token }
                if c.subscribed { c.subscribed = false; updateStatsTimer() }
                reply(c, rid, true)
                send(c, .welcome(wireVersion: JoinerWire.version, daemonVersion: config.daemonVersion, features: welcomeFeatures))
                return
            }
            let wasSubscribed = c.subscribed, wasLive = c.live
            c.subscribed = true
            if let l = hello.live { c.live = l }
            reply(c, rid, true)
            send(c, .welcome(wireVersion: JoinerWire.version, daemonVersion: config.daemonVersion, features: welcomeFeatures))
            send(c, .snapshot(fullState()))
            // Paired phones aren't in the snapshot (it also goes to phones); the Mac app gets them here.
            if hello.client == .mac {
                Task { [self] in
                    let list = await remote.devices()
                    queue.async { self.send(c, .devices(list)) }
                }
                if let n = localNetwork, n.blocked { send(c, .localNetwork(n)) }
                send(c, .daemonAccess(Self.currentAccess()))
                send(c, .remoteSims(RemoteSimHub.sims))
            }
            if !wasSubscribed || wasLive != c.live { updateStatsTimer() }
            // CLI and hook processes connect every few seconds; only long-lived clients are worth a line,
            // and only when they first subscribe (a gateway re-sends hello when its visibility changes).
            if !wasSubscribed, hello.client != .cli, hello.client != .hook {
                log("client connected: \(hello.client.rawValue) \(hello.clientVersion)")
            }

        case .upsertProject(let p):
            guard !p.name.isEmpty, !p.rootPath.isEmpty else { reply(c, rid, false, "project needs a name and a root path"); return }
            projects[p.id] = p
            broadcast(.projectUpserted(p)); markDirty(); reply(c, rid, true)

        case .listFolders(let path):
            handleListFolders(c, rid, path: path)

        case .addProject(let path, let create):
            handleAddProject(c, rid, path: path, create: create)

        case .readFile(let sid, let path):
            handleReadFile(c, rid, sid, path: path)

        case .listAgentFiles(let sid):
            handleListAgentFiles(c, rid, sid)

        case .resolveLink(let sid, let tap):
            handleResolveLink(c, rid, sid, tap: tap)

        case .listLinks(let sid):
            handleListLinks(c, rid, sid)

        case .listLinkedFolder(let sid, let path):
            handleListLinkedFolder(c, rid, sid, path: path)

        case .readLinked(let sid, let request):
            handleReadLinked(c, rid, sid, request: request)

        case .listPages:
            handleListPages(c, rid)

        case .readPage(let id, let version):
            handleReadPage(c, rid, id: id, version: version)

        case .removePage(let id):
            handleRemovePage(c, rid, id: id)

        case .backgroundTaskOutput(let sid, let taskID, let maxBytes):
            handleBackgroundTaskOutput(c, rid, sid, taskID: taskID, maxBytes: maxBytes)

        case .uploadAttachment(let name, let base64):
            handleUploadAttachment(c, rid, name: name, base64: base64)

        case .backgroundWork:
            var out: [SessionID: String] = [:]
            for (id, l) in live where !l.exited { if let w = backgroundWork(id) { out[id] = w } }
            reply(c, rid, true, payload: Self.json(out))

        case .removeProject(let id):
            guard projects[id] != nil else { reply(c, rid, false, "no such project"); return }
            for s in sessions.values where s.projectID == id { removeSession(s.id) }
            purgeCoordination(id)
            projects[id] = nil
            broadcast(.projectRemoved(id: id)); markDirty(); reply(c, rid, true)

        case .upsertAccount(let a):
            accounts[a.id] = a
            broadcast(.accountUpserted(a)); markDirty(); reply(c, rid, true)

        case .removeAccount(let id):
            guard accounts[id] != nil else { reply(c, rid, false, "no such account"); return }
            accounts[id] = nil
            broadcast(.accountRemoved(id: id)); markDirty(); reply(c, rid, true)

        case .newSession(var req):
            if let problem = adjustGeneralRequest(&req) { reply(c, rid, false, problem); return }
            guard let project = projects[req.projectID] else { reply(c, rid, false, "no such project"); return }
            if let problem = validateNewSession(req) { reply(c, rid, false, problem); return }
            startNewSession(req, project) { [self] result in
                queue.async {
                    switch result {
                    case .success(let id): self.reply(c, rid, true, payload: #"{"sessionID":"\#(id)"}"#)
                    case .failure(let e): self.reply(c, rid, false, e.message)
                    }
                }
            }

        case .stopSession(let id):
            guard sessions[id] != nil else { reply(c, rid, false, "no such session"); return }
            if let l = live[id], !l.exited { l.stopRequested = true; terminate(l) }
            chatStop(id)
            reply(c, rid, true)

        case .removeSession(let id):
            guard sessions[id] != nil else { reply(c, rid, false, "no such session"); return }
            removeSession(id); reply(c, rid, true)

        case .renameSession(let id, let title):
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var s = sessions[id] else { reply(c, rid, false, "no such session"); return }
            guard !t.isEmpty else { reply(c, rid, false, "title is empty"); return }
            // Shown as "Coordinator" everywhere, so another name would only confuse the agents that address it.
            guard !s.isCoordinator else { reply(c, rid, false, "A coordinator keeps the name Coordinator."); return }
            autoTitleOwnerRenamed(&s, to: String(t.prefix(80))); commit(s); reply(c, rid, true)

        case .setSessionAutoTitle(let id, let enabled):
            handleSetAutoTitle(c, rid, id, enabled: enabled)

        case .resumeSession(let id):
            handleResume(c, rid, id)

        case .restartSession(let id, let whenIdle):
            handleRestart(c, rid, id, whenIdle: whenIdle)

        case .setSessionModel(let id, let model, let effort):
            guard var s = sessions[id] else { reply(c, rid, false, "no such session"); return }
            if let model, !model.isEmpty, !ModelChoice.isValidID(model) { reply(c, rid, false, "not a model id"); return }
            let choice = modelChoice(harness: s.harnessID, model: model, effort: effort)
            guard choice.model != s.model || choice.effort != s.effort else { reply(c, rid, true); return }
            (s.model, s.effort) = choice
            commit(s)
            // Running agents pick it up on their next start: right away when idle, else once idle. One
            // whose conversation can't be resumed (no id known, as with OpenCode 2) keeps running: a
            // restart would start it over with an empty conversation.
            if chat.sessions[id] != nil { chatSetModel(c, rid, s, model: choice.model, effort: choice.effort) }
            else if let l = live[id], !l.exited, canResumeConversation(s) { handleRestart(c, rid, id, whenIdle: true) }
            else { reply(c, rid, true) }

        case .setVisibility(let visible):
            if c.live != visible { c.live = visible; updateStatsTimer() }
            reply(c, rid, true)

        case .createPairingOffer, .confirmPairing, .listDevices, .revokeDevice, .setDeviceReadOnly, .remoteNetworkStatus:
            handleRemoteCommand(c, rid, env.command)

        case .sendInput(let sid, let text):
            guard let l = live[sid], !l.exited else { reply(c, rid, false, "session is not running"); return }
            if TerminalReports.containsTyping(Data(text.utf8)) { l.lastTypedAt = Date() }
            l.inputOverflowed = false
            l.writer.write(Data(text.utf8))
            if l.inputOverflowed { reply(c, rid, false, Self.inputDroppedMessage) } else { reply(c, rid, true) }

        case .answer(let attentionID, let version, let optionID, let text):
            answer(c, rid, attentionID, version, optionID, text)

        case .resize(let sid, let cols, let rows):
            guard let l = live[sid], !l.exited else { reply(c, rid, false, "session is not running"); return }
            let size = (cols: min(max(cols, 1), 1000), rows: min(max(rows, 1), 1000))
            noteAttachSize(l, requestID: rid, size: size)
            PTY.setWindowSize(l.master, cols: size.cols, rows: size.rows)
            l.model?.resize(cols: size.cols, rows: size.rows)
            reportWindowSize(l)
            reply(c, rid, true)

        case .checkHarnessUpdates:
            reply(c, rid, true)
            Task { [self] in
                let infos = await harnesses.checkUpdates()
                queue.async { self.adoptHarnessInfos(infos) }
            }

        case .updateHarness(let id):
            requestHarnessUpdate(id) { [self] error in
                queue.async { self.reply(c, rid, error == nil, error) }
            }
        case .harnessReleaseNotes(let id):
            handleHarnessReleaseNotes(c, rid, id)
        case .setHarnessAutoUpdate(let id, let enabled):
            handleSetHarnessAutoUpdate(c, rid, id, enabled)
        case .setHarnessLaunchDefaults(let id, let defaults):
            handleSetHarnessLaunchDefaults(c, rid, id, defaults)

        case .setAdmissionPolicy(var p):
            // An app from before the shared pool sends no mode: it keeps the one in force, and its count
            // becomes the pool's limit.
            if p.heavyJobMode == nil {
                p.heavyJobMode = policy.heavyJobMode ?? .shared
                p.maxConcurrentHeavyJobs = min(max(1, p.maxConcurrentHeavyJobs), AdmissionPolicy.sharedHeavyJobCap)
            }
            policy = p
            governor.setPolicy(p)
            broadcast(.policy(p)); markDirty(); reply(c, rid, true)

        case .heavyJobAction(let id, let action):
            guard c.kind == .mac else { reply(c, rid, false, "Only the Mac app can change the build queue"); return }
            let governor = governor
            Task { [self] in
                let problem = await governor.heavyJobAction(id: id, action: action)
                queue.async { self.reply(c, rid, problem == nil, problem) }
            }

        case .callTool(let sid, let name, let args):
            if let problem = toolTokenProblem(c, sessionID: sid, toolName: name) { reply(c, rid, false, problem); return }
            reply(c, rid, true)
            callTool(c, rid, sid, name, c.kind == .mac ? args : Self.withoutPrivateArguments(args))

        case .toolResponse(let requestID, let ok, let content):
            guard let p = pendingTools.removeValue(forKey: requestID) else { reply(c, rid, false, "unknown tool request"); return }
            p.timeout.cancel()
            send(p.origin, .toolResult(requestID: p.originalRequestID, ok: ok, contentJSON: content))
            reply(c, rid, true)

        // v2 commands: wired by the coordination and workspace work.
        case .upsertTask, .removeTask, .resolveProposal, .editProposal, .listChanges, .fileDiff, .sendReview, .prAction,
             .instructionStack, .lintInstructions, .applyLintFix:
            if !handleCoordinationCommand(c, rid, env.command) { reply(c, rid, false, "not available yet") }

        case .readableTurns(let sid, let after):
            handleReadableTurns(c, rid, sid, after: after)
        case .subagentTurns(let sid, let aid, let after):
            handleSubagentTurns(c, rid, sid, subagentID: aid, after: after)
        case .readableImage(let sid, let aid, let imageID):
            handleReadableImage(c, rid, sid, subagentID: aid, imageID: imageID)

        case .listTranscripts, .transcriptTurns, .openTranscript, .transcriptCheckpoints, .rewindTranscript:
            if !handleTranscriptCommand(c, rid, env.command) { reply(c, rid, false, "not available yet") }

        case .sideQuestion(let sid, let text):
            handleSideQuestion(c, rid, sessionID: sid, text: text)

        case .writeInstructionFile(let pid, let path, let content):
            handleWriteInstructionFile(c, rid, projectID: pid, path: path, content: content)
        case .instructionHistory(let pid, let path):
            handleInstructionHistory(c, rid, projectID: pid, path: path)

        case .message(let sid, let text):
            handleMessage(c, rid, sid, text)

        case .usageReport(let req):
            handleUsageReport(c, rid, req)
        case .searchConversation(let req):
            handleSearchConversation(c, rid, req)

        case .buildHosts, .upsertBuildHost, .removeBuildHost, .testBuildHost, .generateBuildHostKey, .remoteJobs,
             .remoteJobLog, .watchRemoteJob, .cancelRemoteJob, .setBuildRouting, .cleanBuildHostMirrors:
            handleCompute(c, rid, env.command)

        case .sessionAction(let sid, let action):
            handleSessionAction(c, rid, sid, action)
        }
    }

    /// What the welcome tells clients this daemon can do. Terminal-first leaves out chat-first: every
    /// new agent runs in a terminal, so the apps hide their Chat or Terminal choices.
    var welcomeFeatures: [String] {
        config.terminalFirst ? Self.allWelcomeFeatures.filter { $0 != DaemonFeature.chatFirst } : Self.allWelcomeFeatures
    }

    static let allWelcomeFeatures = [DaemonFeature.visibility, DaemonFeature.readerDeltaPush, DaemonFeature.chatDriversV2,
                                  DaemonFeature.permissionModes, DaemonFeature.telemetryReport, DaemonFeature.tournamentsV2,
                                  DaemonFeature.checkpointFork, DaemonFeature.chatFirst, DaemonFeature.backgroundTasks,
                                  DaemonFeature.pages, DaemonFeature.links, DaemonFeature.showcase]

    // MARK: Sessions

    func finishNewSession(_ req: NewSessionRequest, _ project: Project, _ verdict: AdmissionVerdict,
                          prepared: NewSessionPrep, completion: @escaping @Sendable (Result<SessionID, StartFailure>) -> Void) {
        if verdict.level == .hold {
            completion(.failure(StartFailure(message: "Held by resource governor: " + verdict.reasons.joined(separator: "; "))))
            return
        }
        if let e = prepared.error { completion(.failure(StartFailure(message: e))); return }
        if let problem = validateAccount(req) {
            coordinationDiscardWorktree(prepared, project)
            completion(.failure(StartFailure(message: problem))); return
        }
        // An account named in the request is the user's choice. Otherwise the project's default, unless it
        // is over 85% of its 5 hour or weekly window; then the account with the most room left.
        var pickNote: String?
        let account: Account?
        if let named = req.accountID.flatMap({ accounts[$0] }) {
            account = named
        } else {
            let pick = AccountPicker.pick(Array(accounts.values), harnessID: req.harnessID,
                                          harnessName: harnessInfos.first { $0.id == req.harnessID }?.displayName,
                                          preferred: project.defaultAccounts[req.harnessID])
            account = pick.account; pickNote = pick.note
            if let n = pickNote { log("account pick for \(req.harnessID): \(n)") }
        }
        // The tab shows the harness logo, so the default name doesn't repeat it.
        let n = sessions.values.filter { $0.projectID == project.id && !$0.isCoordinator }.count + 1
        var session = Session(id: prepared.id, projectID: project.id, harnessID: req.harnessID, accountID: account?.id,
                              title: req.title ?? "Agent \(n)", cwd: prepared.worktree?.path ?? project.rootPath,
                              state: .starting, tools: req.tools, role: req.role, worktree: prepared.worktree, taskID: req.taskID)
        let startNote = [prepared.note, pickNote].compactMap { $0 }.joined(separator: " ")
        session.lastMessage = startNote.isEmpty ? nil : startNote
        session.harnessVersion = installedVersion(req.harnessID)
        // Chat or terminal: the daemon decides (ChatModePolicy, section 3.1), so workers it spawns and clients
        // that never send `chatMode` get the same answer as the Mac launcher.
        session.chatMode = config.terminalFirst ? false : ChatModePolicy.modeForNewSession(
            harness: req.harnessID, role: req.role, explicit: req.chatMode,
            project: project.launchDefaults?[req.harnessID], global: harnessInfos.first { $0.id == req.harnessID }?.launchDefaults,
            coordinatorChat: config.coordinatorChat)
        // A name the coordinator chose may be replaced by an automatic one; any other given name is kept.
        if req.title != nil { session.titleSource = req.spawnedBy != nil ? .spawn : .owner }
        (session.model, session.effort) = launchModelChoice(req, project: project, account: account)
        let launchOptions = statusTakeLaunchOptions(&session)
        do {
            let spec = try launchSpecFor(session: session, project: project, account: account,
                                         initialPrompt: req.initialPrompt, options: launchOptions)
            // The launcher has the last word: a chat the launch can't drive runs in a terminal, stored as such.
            if spec.chatDriver == nil, session.chatMode == true { session.chatMode = nil }
            session.pid = try launchProcess(&session, spec: spec, firstMessage: req.initialPrompt,
                                            resumeID: launchOptions?.resumeSessionID)
        } catch {
            launcher.sessionEnded(session)
            chatLaunchFailed(session.id)
            coordinationDiscardWorktree(prepared, project)
            completion(.failure(StartFailure(message: "\(error)"))); return
        }
        sessions[session.id] = session
        broadcast(.sessionUpserted(session)); markDirty()
        updateAgents()
        coordinationSessionStarted(session, req)
        autoTitleSessionStarted(session, req)
        completion(.success(session.id))
        log("session \(session.id) started: \(session.harnessID) in \(session.cwd)")
    }

    /// What the agent's process runs with: the daemon's environment, the login PATH and the session's own variables.
    func agentEnvironment(session: Session, spec: LaunchSpec) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE") { env[key] = nil }
        env["PATH"] = loginPATH
        TerminalIdentity.apply(to: &env)
        env["JOINER_SESSION_ID"] = session.id
        env["JOINER_SOCKET"] = config.socketURL.path
        if env["HOME"] == nil { env["HOME"] = NSHomeDirectory() }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        for (k, v) in spec.environment { env[k] = v }
        if session.harnessID == "claude", Self.otelExportEnabled(directory: OTLPReceiver.defaultDirectory()),
           let port = OTLPReceiver.shared.startOnDemand() {
            for (k, v) in OTLPReceiver.environment(port: port) { env[k] = v }
            env["OTEL_RESOURCE_ATTRIBUTES"] = ["session.id=\(session.id)", env["OTEL_RESOURCE_ATTRIBUTES"]]
                .compactMap { $0 }.joined(separator: ",")
        }
        return env
    }

    /// Opt-in OpenTelemetry export from Claude into the daemon's own OTLP receiver, off by default. On when
    /// the daemon runs with `JOINER_OTEL_EXPORT=1`, or when the file `otlp/export-enabled` exists in the
    /// daemon's state folder (create or delete it; it is read at each launch, so no restart is needed).
    /// A setting on the wire would need a protocol change, so this is a config key instead.
    static func otelExportEnabled(directory: URL) -> Bool {
        if ProcessInfo.processInfo.environment["JOINER_OTEL_EXPORT"] == "1" { return true }
        return FileManager.default.fileExists(atPath: directory.appending(path: "export-enabled").path)
    }

    func spawn(session: Session, spec: LaunchSpec) throws -> pid_t {
        pretrustWorktree(session)
        pretrustGeneral(session)
        let env = agentEnvironment(session: session, spec: spec)
        let exe = PTY.resolveExecutable(spec.executable, path: env["PATH"] ?? loginPATH)
        var launchExe = exe, launchArgs = spec.arguments
        if let helper = config.cttyHelperPath {
            launchExe = helper
            launchArgs = ["__ctty", exe] + spec.arguments
        }
        let p = try PTY.spawn(executable: launchExe, arguments: launchArgs, environment: env,
                              cwd: spec.cwd, cols: 120, rows: 32)
        let l = LiveSession(id: session.id, pid: p.pid, master: p.master,
                            writer: FDWriter(fd: p.master, queue: queue, maxPending: Self.inputBacklogCap))
        l.model = ScreenModelConfig.make(cols: 120, rows: 32)
        l.slave = p.slave
        live[session.id] = l
        startIO(l)
        keepTerminal(l, session: session)
        return p.pid
    }

    /// Watches a session's terminal and process.
    func startIO(_ l: LiveSession) {
        l.writer = makeInputWriter(l)
        let rs = DispatchSource.makeReadSource(fileDescriptor: l.master, queue: queue)
        rs.setEventHandler { [weak self, weak l] in
            guard let self, let l else { return }
            self.masterReadable(l)
        }
        let master = l.master
        rs.setCancelHandler { close(master) }
        l.readSource = rs
        rs.resume()

        let ps = DispatchSource.makeProcessSource(identifier: l.pid, eventMask: .exit, queue: queue)
        ps.setEventHandler { [weak self, weak l] in
            guard let self, let l else { return }
            self.reap(l)
        }
        l.procSource = ps
        ps.resume()
        queue.async { [weak self, weak l] in if let self, let l { self.reap(l, nonBlocking: true) } }
    }

    /// The agent's input backlog limit. Past it the agent isn't reading; the backlog is dropped.
    static let inputBacklogCap = 4 * 1024 * 1024
    static let inputDroppedMessage = "The agent isn't reading its input, so this text was dropped. Try again once it responds."
    /// One turn of PTY reads processes at most this much, so other sessions get the queue in between.
    static let readTurnCap = 256 * 1024

    /// A writer for the agent's input that, when the agent stops reading and the backlog passes the cap,
    /// logs it, drops the backlog and starts over, instead of refusing input for good.
    func makeInputWriter(_ l: LiveSession) -> FDWriter {
        let w = FDWriter(fd: l.master, queue: queue, maxPending: Self.inputBacklogCap)
        w.onFailure = { [weak self, weak l] in
            guard let self, let l, !l.exited else { return }
            l.inputOverflowed = true
            self.log("session \(l.id): agent isn't reading input; dropped the pending input")
            l.writer = self.makeInputWriter(l)
        }
        return w
    }

    private func masterReadable(_ l: LiveSession) {
        guard !l.exited else { return }
        // Read what is there (up to the turn cap) and process it once: a streaming TUI writes in
        // small pieces, and every pass below costs a VT parse, a scan and a write per attacher.
        var batch = Data()
        var ended = false
        while batch.count < Self.readTurnCap {
            let n = read(l.master, scratch, 64 * 1024)
            if n > 0 { batch.append(scratch.assumingMemoryBound(to: UInt8.self), count: n); continue }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { break }
            ended = true; break
        }
        if !batch.isEmpty {
            // The PTY size can change from an attach or a repaint without passing `.resize`; one
            // ioctl per turn (not per read) keeps the screen model in step.
            if let m = l.model, let size = PTY.windowSize(l.master) { m.resize(cols: size.cols, rows: size.rows) }
            consumeOutput(l, batch)
        }
        if ended {
            // EOF: slave side closed. Stop reading; process exit is reported by the process source.
            l.readSource?.cancel(); l.readSource = nil
        }
    }

    private func consumeOutput(_ l: LiveSession, _ chunk: Data) {
        l.ring.append(chunk)
        l.screen.feed(chunk)
        l.lastOutputAt = Date()
        memoOnOutput(l)
        if let m = l.model {
            m.feed(chunk)
            promptSyncSoon(l.id)
            screenStatusOnOutput(l.id)
        }
        transcripts.append(l.id, chunk)
        for c in l.attachers.values { c.writer.write(chunk) }
        statusScan(l, chunk)
        readableChatOutput(l, chunk)
        if !l.sawOutput {
            l.sawOutput = true
            if var s = sessions[l.id], s.state == .starting,
               harnessInfos.first(where: { $0.id == s.harnessID })?.statusStrategy != .hooks {
                s.state = .working
                commit(s)
            }
        }
    }

    /// `nonBlocking`: a first look, not the kernel saying it exited.
    private func reap(_ l: LiveSession, nonBlocking: Bool = false) {
        guard !l.exited else { return }
        var status: Int32 = 0
        let r = waitpid(l.pid, &status, WNOHANG)
        if r == 0 { return }   // still running
        // Taken back from another daemon, so not our child: its start time says whether it still runs.
        if r < 0, nonBlocking, let started = l.startedAt, ProcessStart.of(l.pid) == started { return }
        finish(l, status: r < 0 ? nil : status)
    }

    private func finish(_ l: LiveSession, status: Int32?) {
        l.exited = true
        l.killWork?.cancel()
        l.procSource?.cancel(); l.procSource = nil
        // Drain whatever the process wrote before exiting.
        while true {
            let n = read(l.master, scratch, 64 * 1024)
            if n <= 0 { break }
            consumeOutput(l, Data(bytes: scratch, count: n))
        }
        l.readSource?.cancel(); l.readSource = nil
        l.writer.close()
        if l.slave >= 0 { close(l.slave); l.slave = -1 }
        releaseKept(l)
        for c in Array(l.attachers.values) { closeAfterFlush(c) }
        l.attachers.removeAll()
        transcripts.flush(l.id)
        releaseEndedOutput(l)
        if let s = sessions[l.id] { refreshConversationID(s) }
        if var s = sessions[l.id] {
            s.state = .exited
            s.pid = nil
            s.residentBytes = nil
            s.endReason = l.stopRequested ? .stopped : .exited
            s.updateWaiting = nil
            s.restartPending = nil
            if !l.restartAfterExit { self.status.restartWhenIdle.remove(s.id) }
            s.hasSavedOutput = true
            s.canResumeConversation = canResumeConversation(s) ? true : nil
            if let status {
                if status & 0x7f == 0 {
                    let code = (status >> 8) & 0xff
                    if code != 0 { s.lastMessage = "Exited with code \(code)" }
                } else {
                    s.lastMessage = "Killed by signal \(status & 0x7f)"
                }
            }
            for a in attention.values where a.sessionID == s.id { resolveAttention(a.id, by: .hook) }
            commit(s)
            statusSessionEnded(s.id, keepClaudeID: true)
            releaseSlot(s.id)
            launcher.sessionEnded(s)
            coordinationSessionEnded(s, restarting: l.restartAfterExit)
            usageSessionEnded(s)
            endToolSession(s.id)
            log("session \(s.id) exited")
            if l.restartAfterExit { let id = s.id; queue.async { self.resumeAfterRestart(id) } }
            chatTerminalEnded(s.id)
        }
    }

    /// How much output an ended session keeps in memory for an attach replay. The whole run is in
    /// its transcript on disk.
    static let endedRingBytes = 512 * 1024

    /// An ended session's terminal model and most of its 1 MB ring go; the newest output stays for
    /// an attach replay, and the tracker keeps its absolute offsets, so the replay still lines up.
    func releaseEndedOutput(_ l: LiveSession) {
        l.model = nil
        guard l.ring.count > Self.endedRingBytes || l.ring.capacity > Self.endedRingBytes else { return }
        var kept = RingBuffer(capacity: Self.endedRingBytes)
        kept.append(l.ring.suffix(Self.endedRingBytes))
        l.ring = kept
    }

    func terminate(_ l: LiveSession) {
        kill(-l.pid, SIGTERM)
        kill(l.pid, SIGTERM)
        l.killWork?.cancel()
        let w = DispatchWorkItem { [weak self, weak l] in
            guard let self, let l, !l.exited else { return }
            kill(-l.pid, SIGKILL); kill(l.pid, SIGKILL)
            _ = self
        }
        l.killWork = w
        queue.asyncAfter(deadline: .now() + config.stopGrace, execute: w)
    }

    func removeSession(_ id: SessionID) {
        agentFiles.written[id] = nil
        linkHub[id] = nil
        if let l = live[id] {
            if !l.exited {
                l.exited = true
                l.killWork?.cancel()
                kill(-l.pid, SIGKILL); kill(l.pid, SIGKILL)
                l.procSource?.cancel(); l.readSource?.cancel(); l.writer.close()
                if l.slave >= 0 { close(l.slave); l.slave = -1 }
                releaseKept(l)
                reapLater(l.pid)
            }
            for c in Array(l.attachers.values) { closeConnection(c) }
            live[id] = nil
        }
        for a in attention.values where a.sessionID == id { resolveAttention(a.id, by: .hook) }
        transcripts.remove(id)
        status.restartWhenIdle.remove(id)
        if let s = sessions[id] { launcher.sessionRemoved(s) }
        if let s = sessions[id] { releaseSlot(id); launcher.sessionEnded(s); coordinationSessionRemoved(s); endToolSession(id) }
        if sessions[id] != nil { revokedSessions.insert(id) }
        sessions[id] = nil
        permissions.lost[id] = nil
        deliverySessionRemoved(id)
        statusSessionEnded(id)
        readableSessionRemoved(id)
        subagentSessionRemoved(id)
        doomLoops.remove(sessionID: id)
        checkpointTurns[id] = nil
        chatDrivers.detach(sessionID: id)
        chatSessionRemoved(id)
        broadcast(.sessionRemoved(id: id)); markDirty()
        updateAgents()
    }

    /// Reaps a killed process when it exits, from a process source on `queue`: never a blocking
    /// waitpid, which a process stuck in the kernel would hold a thread on for good.
    private func reapLater(_ pid: pid_t) {
        var st: Int32 = 0
        if waitpid(pid, &st, WNOHANG) != 0 { return }
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        let tryReap: @Sendable () -> Void = { [weak self] in
            var st: Int32 = 0
            guard waitpid(pid, &st, WNOHANG) != 0, let self else { return }
            self.reapSources.removeValue(forKey: pid)?.cancel()
        }
        src.setEventHandler(handler: tryReap)
        reapSources[pid] = src
        src.resume()
        // It may have exited between the first check and the source starting to watch.
        queue.async(execute: tryReap)
    }

    func commit(_ session: Session) {
        var s = session
        s.updatedAt = .now
        let previous = sessions[s.id]
        sessions[s.id] = s
        defer {
            coordinationSessionCommitted(old: previous, new: s); restartIfPendingAndIdle(old: previous, new: s)
            autoTitleSessionCommitted(old: previous, new: s)
            deliveryStateChanged(old: previous, new: s)
            if previous?.state != s.state { runQueuedHarnessUpdates() }
            if previous?.state != s.state { subagentParentChanged(s.id) }
            if previous?.state != s.state { usageSessionCommitted(old: previous, new: s) }
        }
        // Most commits come from hooks that restate what is already known ("working" to an agent that
        // is working): no client hears those. Status-only changes are saved lazily (QuietBroadcasts.swift).
        switch Self.commitChange(previous, s) {
        case .timeOnly: markDirty(within: Self.timeOnlySaveDelay)
        case .statusOnly: broadcast(.sessionUpserted(s)); markDirty(within: Self.statusSaveDelay)
        case .other: broadcast(.sessionUpserted(s)); markDirty()
        }
        updateAgents()
    }

    /// Tells the governor which agent processes are alive (only when the set changed).
    func updateAgents() {
        let pids = live.values.filter { !$0.exited }.map(\.pid).sorted()
        guard pids != agentSignature else { return }
        agentSignature = pids
        governor.agentsChanged(count: pids.count, pids: pids)
    }

    func releaseSlot(_ sessionID: SessionID) {
        Task { [governor] in await governor.releaseHeavySlot(sessionID: sessionID) }
    }

    // MARK: Attention and hooks

    func resolveAttention(_ id: AttentionID, by: ClientKind) {
        guard attention.removeValue(forKey: id) != nil else { return }
        notifyAttentions.remove(id)
        // A held hook whose card goes any other way than by its answer leaves with nothing to print.
        if let held = permissions.held.removeValue(forKey: id) { letGoHeldHook(held.connection); markDirty() }
        // Dismissed, timed out or its session went away: an owner approval that ends unanswered is a no.
        if let ap = ownerApprovals.removeValue(forKey: id) { ap.timeout.cancel(); ap.done(false) }
        if let ask = pendingAsks.removeValue(forKey: id) {
            ask.timeout.cancel()
            finishAsk(id, ask, text: "The question was dismissed before the user answered.", ok: false)
        }
        broadcast(.attentionResolved(id: id, by: by))
    }

    /// Hook and event-stream outcomes replace an agent's own prompts, never the ones a tool call owns.
    func isToolOwned(_ id: AttentionID) -> Bool {
        pendingAsks[id] != nil || notifyAttentions.contains(id) || ownerApprovals[id] != nil || permissions.held[id] != nil
    }

    func endToolSession(_ id: SessionID) {
        let tools = tools
        Task { await tools.sessionEnded(id) }
    }

    static func textContent(_ text: String) -> String {
        let item: [String: String] = ["type": "text", "text": text]
        guard let d = try? JSONSerialization.data(withJSONObject: [item]) else { return "[]" }
        return String(decoding: d, as: UTF8.self)
    }

    private func answer(_ c: Connection, _ rid: String, _ id: AttentionID, _ version: Int, _ optionID: String?, _ text: String?) {
        guard let a = attention[id] else { reply(c, rid, false, "already resolved"); return }
        guard a.version == version else { reply(c, rid, false, "stale answer: attention is at version \(a.version)"); return }
        var chosen: AttentionOption?
        if let optionID {
            guard let opt = a.options.first(where: { $0.id == optionID }) else { reply(c, rid, false, "unknown option"); return }
            chosen = opt
        } else if let text {
            guard a.acceptsText else { reply(c, rid, false, "this prompt does not take text"); return }
            _ = text
        } else {
            reply(c, rid, false, "answer needs an option or text"); return
        }
        log("answer from \(c.kind.rawValue): session \(a.sessionID.prefix(8)) \(a.kind.rawValue) \"\(a.title.prefix(60))\" -> "
            + (chosen.map { "\($0.id) \"\($0.label.prefix(40))\"" } ?? "text"))

        // An owner approval: only the option marked Allow says yes.
        if let ap = ownerApprovals.removeValue(forKey: id) {
            ap.timeout.cancel()
            ap.done(chosen?.role == .allow)
            resolveAttention(id, by: c.kind)
            reply(c, rid, true)
            return
        }
        // A held `ask_user` call: the answer goes back to the agent as the tool result.
        if let ask = pendingAsks.removeValue(forKey: id) {
            ask.timeout.cancel()
            finishAsk(id, ask, text: chosen?.label ?? text ?? "", ok: true)
            finishAnswer(a, by: c.kind)
            reply(c, rid, true)
            return
        }
        // A card a chat driver raised: the answer goes back on the driver's control channel.
        if answerChatCard(c, rid, a, optionID: optionID, text: text) { return }
        // A prompt its hook holds open (an approval, AskUserQuestion, an MCP form): the answer goes
        // back through the hook, and nothing is typed.
        if answerHeld(c, rid, a, optionID: optionID, text: text) { return }
        let kind = c.kind
        // OpenCode answers through its HTTP API.
        if let s = sessions[a.sessionID], launcher.handlesAnswer(session: s, attention: a) {
            guard answeringDirectly.insert(id).inserted else {
                reply(c, rid, false, "An answer is already being delivered."); return
            }
            Task { [self] in
                do {
                    try await launcher.answerDirectly(session: s, attention: a, option: chosen, text: text)
                    queue.async {
                        self.answeringDirectly.remove(id)
                        // The API may have already closed this prompt or moved to
                        // the next one. Never clear newer state on a late reply.
                        if self.sessions[s.id]?.runKey == s.runKey, self.attention[id] == a {
                            self.finishAnswer(a, by: kind)
                        }
                        self.reply(c, rid, true)
                    }
                } catch {
                    queue.async {
                        self.answeringDirectly.remove(id)
                        self.reply(c, rid, false, "could not deliver the answer: \(error)")
                    }
                }
            }
            return
        }
        guard let l = live[a.sessionID], !l.exited else { reply(c, rid, false, "session is not running"); return }
        // Claude's folder trust menu: keys from the selection on screen, typed apart (StatusTrust.swift).
        if a.kind == .permission, isClaudeTrustCard(a) {
            if let problem = answerTrustCard(a, optionID: optionID, by: kind) { reply(c, rid, false, problem) }
            else { reply(c, rid, true) }
            return
        }
        // Checked against the screen and typed with the keys it shows (PromptSync.swift).
        if let result = answerFromScreen(a, optionID: optionID, text: text, by: kind) {
            if result.isEmpty { reply(c, rid, true) } else { reply(c, rid, false, result) }
            return
        }
        if config.terminalFirst, [.ios, .android, .watch].contains(c.kind),
           a.kind == .permission || a.kind == .question {
            reply(c, rid, false, "Couldn't verify this prompt. Open the terminal to check it.")
            return
        }
        let bytes = chosen?.keystrokes ?? ((text ?? "") + "\r")
        // A prompt's option with no keys of its own (read off the screen, or reported by the harness
        // with no menu to read) and a screen that can't say what to type: nothing would be written.
        // The card must not go as if it had been answered.
        if bytes.isEmpty, a.kind == .permission || a.kind == .question, !isToolOwned(a.id) {
            log("answer for session \(a.sessionID.prefix(8)) has nothing to type: asking for the terminal")
            answerInTerminalInstead(a, detail: "JoinerCode can't answer this prompt for you. Answer it in the terminal.")
            reply(c, rid, false, "JoinerCode can't answer this prompt for you. Answer it in the agent's terminal.")
            return
        }
        if !bytes.isEmpty { l.writer.write(Data(bytes.utf8)) }
        finishAnswer(a, by: kind)
        reply(c, rid, true)
    }

    private func finishAnswer(_ a: Attention, by kind: ClientKind) {
        resolveAttention(a.id, by: kind)
        if var s = sessions[a.sessionID], s.state == .needsInput,
           !attention.values.contains(where: { $0.sessionID == s.id && $0.kind != .idle }) {
            s.state = .working
            commit(s)
        }
    }

    static let slotReleasingEvents: Set<String> = [
        "PostToolUse", "PostToolUseFailure", "Stop", "StopFailure", "SessionEnd",
    ]

    func applyHook(sessionID: SessionID, event: String, payload: Data) {
        // Every consumer below reads the payload through `HookJSON.object`; the parse goes with the hook.
        defer { HookJSON.forget() }
        guard let s = sessions[sessionID], s.state != .exited else { return }
        heldHooksObserve(event: event, payload: payload, sessionID: sessionID)
        let filtered = statusFilter(hooks.interpret(harnessID: s.harnessID, event: event, payload: payload, session: s),
                                    event: event, payload: payload, sessionID: sessionID)
        applyOutcome(heldFilter(filtered, sessionID: sessionID), to: sessionID)
        statusAfterHook(event: event, sessionID: sessionID)
        turnHook(event: event, payload: payload, sessionID: sessionID)
        subagentHook(event: event, payload: payload, sessionID: sessionID)
        readableHook(event: event, payload: payload, sessionID: sessionID)
        coordinationHook(event: event, payload: payload, sessionID: sessionID)
        usageHook(event: event, payload: payload, sessionID: sessionID)
        autoTitleHook(event: event, payload: payload, sessionID: sessionID)
        if Self.slotReleasingEvents.contains(event) {
            releaseSlot(sessionID)
            let tool = HookJSON.object(payload)?["tool_name"] as? String
            Task { [governor] in await governor.hookEnded(sessionID: sessionID, event: event, toolName: tool) }
        }
    }

    /// Applies a status outcome from any source (hooks, event streams, heuristics) to a session.
    /// Safe to call from any thread.
    public func apply(outcome: HookOutcome, to sessionID: SessionID) {
        queue.async { self.applyOutcome(outcome, to: sessionID) }
    }

    private func applyOutcome(_ outcome: HookOutcome, to sessionID: SessionID) {
        guard sessions[sessionID]?.state != .exited else { return }
        var outcome = Self.quietingLimit(outcome)
        if let cid = outcome.conversationID { noteConversationID(cid, for: sessionID) }
        if !outcome.subagents.isEmpty { applySubagentSignals(outcome.subagents, to: sessionID) }
        guard var s = sessions[sessionID] else { return }
        if !outcome.usage.isEmpty { applyUsage(outcome.usage, accountID: s.accountID) }
        // A chat driver owns its session's cards: a hook's guess at the same prompt would be a second one.
        if chat.sessions[sessionID] != nil {
            outcome.attention = nil
            outcome.resolvesAttention = false
        }
        if outcome.resolvesAttention || outcome.attention != nil {
            for a in attention.values where a.sessionID == sessionID && !isToolOwned(a.id) { resolveAttention(a.id, by: .hook) }
        }
        if var a = outcome.attention {
            a.version = max(a.version, 1)
            if a.risk == nil { a.risk = RiskClassifier.classify(a) }
            attention[a.id] = a
            broadcast(.attentionRaised(a))
        }
        let before = s
        if let st = outcome.newState { s.state = st }
        if let m = outcome.lastMessage { s.lastMessage = m }
        else if s.state != .waitingForResources, s.lastMessage?.hasPrefix(Self.waitingPrefix) == true { s.lastMessage = nil }
        // Usage-only outcomes (status line ticks) must not churn the session.
        if s.state != before.state || s.lastMessage != before.lastMessage || outcome.newState != nil
            || outcome.lastMessage != nil || outcome.attention != nil {
            commit(s)
        }
        if s.state != before.state { usageStateChanged(sessionID, from: before.state, to: s.state) }
        statusAfterOutcome(sessionID)
    }

    static let waitingPrefix = "Waiting on build lock"

    /// A usage limit is information, not a question: the state says `.rateLimited` (rows show it, with
    /// the reset from `Session.usageLimit`), but no attention item is raised, so it never counts as
    /// "needs you", never notifies and needs no answer. It clears when the agent works again. The
    /// turn did end, so prompts it had open are stale and go.
    static func quietingLimit(_ outcome: HookOutcome) -> HookOutcome {
        guard outcome.attention?.kind == .limit else { return outcome }
        var o = outcome
        o.attention = nil
        o.resolvesAttention = true
        return o
    }

    func applyUsage(_ snapshots: [UsageSnapshot], accountID: AccountID?) {
        guard let accountID, var a = accounts[accountID] else { return }
        var changed = false
        func differs(_ x: UsageSnapshot?, _ y: UsageSnapshot) -> Bool {
            guard let x else { return true }
            return x.fraction != y.fraction || x.resetsAt != y.resetsAt
        }
        for u in snapshots {
            switch u.windowLabel {
            case "5h":
                if differs(a.usage, u) { changed = true }
                a.usage = u
            case "weekly", "7d":
                if differs(a.weeklyUsage, u) { changed = true }
                a.weeklyUsage = u
            default: break
            }
        }
        accounts[accountID] = a
        if changed { broadcast(.accountUpserted(a)); markDirty() }
    }

    // MARK: Synchronous hooks (PreToolUse gating)

    /// The hook CLI sent its payload and shut down its write half; it now waits for one answer line.
    private func beginGatedHook(_ c: Connection) {
        guard case .hook(let sid, let event) = c.mode else { closeConnection(c); return }
        c.hookEOF = true; c.hookApplied = true
        c.idleTimer?.cancel()
        c.readSource?.suspend(); c.readSuspended = true
        defer { HookJSON.forget() }
        guard let s = sessions[sid], s.state != .exited else { answerHook(c, .allow); return }
        let filtered = statusFilter(hooks.interpret(harnessID: s.harnessID, event: event, payload: c.hookBuffer, session: s),
                                    event: event, payload: c.hookBuffer, sessionID: sid)
        let outcome = heldFilter(filtered, sessionID: sid)
        applyOutcome(outcome, to: sid)
        subagentHook(event: event, payload: c.hookBuffer, sessionID: sid)
        readableHook(event: event, payload: c.hookBuffer, sessionID: sid)
        if let decision = coordinationPreToolDecision(session: s, payload: c.hookBuffer) { answerHook(c, decision); return }
        guard let command = outcome.heavyCommand else { answerHook(c, .allow); return }
        c.gateTask = Task { [self] in
            let decision = await governor.acquireHeavySlot(sessionID: sid, command: command) { reason in
                self.queue.async { self.markWaiting(sid, reason: reason) }
            }
            queue.async { self.finishGate(c, sid, decision) }
        }
    }

    private func markWaiting(_ sid: SessionID, reason: String) {
        guard var s = sessions[sid], s.state != .exited else { return }
        s.state = .waitingForResources
        s.lastMessage = "\(Self.waitingPrefix): \(reason)"
        commit(s)
    }

    private func finishGate(_ c: Connection, _ sid: SessionID, _ decision: HeavyGateDecision) {
        if var s = sessions[sid], s.state == .waitingForResources {
            s.state = .working
            if s.lastMessage?.hasPrefix(Self.waitingPrefix) == true { s.lastMessage = nil }
            commit(s)
        }
        if c.closed {
            // The hook went away (timeout or kill) while we held its slot: nobody will release it.
            if decision == .allow { releaseSlot(sid) }
            return
        }
        answerHook(c, decision)
    }

    func answerHook(_ c: Connection, _ decision: HeavyGateDecision) {
        var obj: [String: String]
        switch decision {
        case .allow: obj = ["decision": "allow"]
        case .timedOut: obj = ["decision": "timeout"]
        case .deny(let reason): obj = ["decision": "deny", "reason": reason]
        }
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            var line = d; line.append(0x0A)
            c.writer.write(line)
        }
        closeAfterFlush(c)
    }

    // MARK: Public hooks for adapters

    /// Replaces the harness list (installed versions, update checks) and tells subscribed clients.
    public func setHarnessInfos(_ infos: [HarnessInfo]) {
        queue.async { self.adoptHarnessInfos(infos) }
    }

    /// Number of live (not exited) sessions of a harness; used to refuse updates while in use.
    public func runningSessionCount(harnessID: HarnessID) -> Int {
        queue.sync {
            live.values.filter { l in !l.exited && sessions[l.id]?.harnessID == harnessID }.count
        }
    }

    // MARK: Tools

    /// Tool calls at least this long are logged with their time.
    static let slowToolLog: Duration = .seconds(20)

    private func callTool(_ c: Connection, _ rid: String, _ sid: SessionID?, _ name: String, _ args: String) {
        if handleCoordinationTool(c, rid, sid, name, args) { return }
        // These two need the attention system, so they never reach the tool router.
        if name == "notify_user" { notifyUser(c, rid, sid, args); return }
        if name == "ask_user" {
            if let id = Self.parseArgs(args)["pageId"] as? String, !id.isEmpty { askAboutPage(c, rid, sid, args, pageID: id) } else { askUser(c, rid, sid, args) }
            return
        }
        // The daemon keeps the pages and knows which files a session may read.
        if name == "page_save" {
            savePage(c, rid, sid, Self.parseArgs(args))
            return
        }
        if name == "page_list" || name == "page_read" { readPages(c, rid, sid, name, Self.parseArgs(args)); return }
        if tools.isAppTool(name) {
            guard let mac = connections.values.first(where: { $0.isLocalApp }) else {
                send(c, .toolResult(requestID: rid, ok: false,
                                    contentJSON: #"[{"type":"text","text":"The JoinerCode app is not running, so browser tools are unavailable."}]"#))
                return
            }
            let forwardID = UUID().uuidString
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let p = self.pendingTools.removeValue(forKey: forwardID) else { return }
                self.send(p.origin, .toolResult(requestID: p.originalRequestID, ok: false,
                                                contentJSON: #"[{"type":"text","text":"The app did not answer in time."}]"#))
            }
            pendingTools[forwardID] = PendingTool(origin: c, originalRequestID: rid, timeout: timeout)
            queue.asyncAfter(deadline: .now() + config.toolTimeout, execute: timeout)
            send(mac, .toolRequest(requestID: forwardID, sessionID: sid, name: name, argumentsJSON: args))
        } else {
            let key = UUID()
            c.toolTasks[key] = Task { [self] in
                let started = ContinuousClock.now
                let r = await tools.call(sessionID: sid, name: name, argumentsJSON: args)
                // The daemon's own time for a call. Agents' transcripts can't give it: Claude Code writes
                // a parallel batch's results together, so a quick call looks as slow as its slowest neighbor.
                let took = ContinuousClock.now - started
                if took >= Self.slowToolLog {
                    let secs = Int(took.components.seconds)
                    queue.async { self.log("tool \(name) for \(sid.map { String($0.prefix(8)) } ?? "app") took \(secs) s" + (r.ok ? "" : ", failed")) }
                }
                let contentJSON: String
                if let alert = self.doomLoops.record(sessionID: sid, tool: name, arguments: args, ok: r.ok) {
                    contentJSON = DoomLoopRegistry.appendWarning(to: r.contentJSON, alert: alert)
                } else {
                    contentJSON = r.contentJSON
                }
                queue.async {
                    c.toolTasks[key] = nil
                    guard !c.closed else { return }
                    self.send(c, .toolResult(requestID: rid, ok: r.ok, contentJSON: contentJSON))
                }
            }
        }
    }

    /// Arguments whose names start with `_` are for the Mac app's own calls (`_viewer` gets unfenced
    /// page text and marks the user as driving). The MCP bridge strips them; an agent on the socket
    /// directly could still send them, so the daemon strips them from every caller but the app.
    static func withoutPrivateArguments(_ json: String) -> String {
        // Cheap skip; a backslash may be a `\u005f` escape spelling the underscore.
        guard json.contains("_") || json.contains("\\"),
              let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              obj.keys.contains(where: { $0.hasPrefix("_") }) else { return json }
        let kept = obj.filter { !$0.key.hasPrefix("_") }
        guard let d = try? JSONSerialization.data(withJSONObject: kept) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func parseArgs(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    /// `notify_user`: an `.idle` attention for the session (the Mac app turns it into a native notification
    /// while it is in the background). Without a session it falls back to a system notification.
    private func notifyUser(_ c: Connection, _ rid: String, _ sid: SessionID?, _ args: String) {
        let obj = Self.parseArgs(args)
        let title = (obj["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "JoinerCode"
        let body = (obj["body"] as? String) ?? (obj["message"] as? String)
        let choices = (obj["choices"] as? [String]) ?? []
        // A card about an unreachable host is the moment to check whether macOS is blocking the LAN.
        if Self.mentionsUnreachableHost(title + " " + (body ?? "")) { checkLocalNetwork(force: false) }
        let blockedNote = localNetwork?.blocked == true
            ? " Note: macOS is blocking this Mac's background service from the local network (Local Network permission), which makes LAN hosts look dead. The JoinerCode app shows a banner for it; don't send more cards about it."
            : ""
        // Agents repeat themselves: the same title inside ten minutes is one card.
        guard notifyDedupe.admit(title) else {
            send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent("Already notified with this title a few minutes ago; not sending another." + blockedNote)))
            return
        }
        guard let sid, sessions[sid] != nil else {
            Self.systemNotification(title: title, body: body ?? "")
            send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent("Notification shown.")))
            return
        }
        var options = choices.prefix(3).enumerated().map { i, label in
            AttentionOption(id: "c\(i)", label: label, keystrokes: label + "\r", isPrimary: i == 0, role: .other)
        }
        if options.isEmpty { options = [AttentionOption(id: "dismiss", label: "Dismiss", keystrokes: "", isPrimary: true, role: .other)] }
        let a = Attention(sessionID: sid, kind: .idle, title: title, detail: body, options: options)
        attention[a.id] = a
        notifyAttentions.insert(a.id)
        broadcast(.attentionRaised(a))
        send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent("User notified." + blockedNote)))
    }

    /// `ask_user`: raises a question and holds the call open until `.answer` arrives, for at most
    /// `askSlice` at a time. Then the call returns "still_waiting" with the question's id and the
    /// question stays up; calling again with `attentionId` waits on, and an answer that came in between
    /// calls is handed to the next one. The overall timeout counts from the first call.
    func askUser(_ c: Connection, _ rid: String, _ sid: SessionID?, _ args: String, page: SavedPage? = nil) {
        let obj = Self.parseArgs(args)
        guard let sid, sessions[sid] != nil else {
            send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent("ask_user needs a running session.")))
            return
        }
        askOutcomes = askOutcomes.filter { $0.value.at.timeIntervalSinceNow > -3600 }
        if let resume = (obj["attentionId"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) {
            if let done = askOutcomes.removeValue(forKey: resume) {
                send(c, .toolResult(requestID: rid, ok: done.ok, contentJSON: Self.textContent(done.text)))
            } else if var ask = pendingAsks[resume], attention[resume]?.sessionID == sid {
                ask.slice?.cancel()
                ask.origin = c; ask.requestID = rid
                ask.slice = scheduleAskSlice(resume)
                pendingAsks[resume] = ask
            } else {
                send(c, .toolResult(requestID: rid, ok: false, contentJSON: Self.textContent(
                    "No open question \(resume) for this session: it was answered, dismissed or timed out over an hour ago.")))
            }
            return
        }
        let question = (obj["question"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Your agent has a question"
        let raw = (obj["options"] as? [[String: Any]]) ?? []
        let options = raw.enumerated().compactMap { i, o -> AttentionOption? in
            guard let label = o["label"] as? String else { return nil }
            return AttentionOption(id: (o["id"] as? String) ?? "o\(i)", label: label, keystrokes: "", isPrimary: i == 0, role: .other)
        }
        let seconds = min(max((obj["timeoutSeconds"] as? Double) ?? 1800, 1), 86_400)
        var a = Attention(sessionID: sid, kind: .question, title: question, options: options, acceptsText: true)
        a.pageID = page?.id; a.pageTitle = page?.title
        let attentionID = a.id
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, let ask = self.pendingAsks.removeValue(forKey: attentionID) else { return }
            self.finishAsk(attentionID, ask, text: "timed_out", ok: true)
            self.resolveAttention(attentionID, by: .hook)
            if var s = self.sessions[sid], s.state == .needsInput { s.state = .working; self.commit(s) }
        }
        pendingAsks[a.id] = PendingAsk(origin: c, requestID: rid, options: options, timeout: timeout,
                                       slice: scheduleAskSlice(a.id))
        queue.asyncAfter(deadline: .now() + seconds, execute: timeout)
        attention[a.id] = a
        broadcast(.attentionRaised(a))
        if var s = sessions[sid], s.state != .exited { s.state = .needsInput; s.lastMessage = question; commit(s) }
    }

    /// How long an origin approval card waits for the owner before it counts as a no.
    public static let originApprovalTimeout: TimeInterval = 300

    /// The browser engine's origin approver: asks the owner, on the card of the session that asked,
    /// whether its browser may open `origins` (already normalized, shown exactly as they will be
    /// matched). True only for an explicit Allow. No running session, nobody to ask (no Mac app and
    /// no phone gateway connected), a dismissal or the timeout all count as a no.
    public func approveBrowserOrigins(sessionID: SessionID?, origins: [String],
                                      timeout: TimeInterval = Daemon.originApprovalTimeout) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queue.async { self.raiseOriginApproval(sessionID, origins, timeout: timeout) { cont.resume(returning: $0) } }
        }
    }

    func raiseOriginApproval(_ sid: SessionID?, _ origins: [String], timeout: TimeInterval,
                             done: @escaping @Sendable (Bool) -> Void) {
        guard started, let sid, let s = sessions[sid], s.state != .exited, !origins.isEmpty, ownerCanBeAsked else {
            log("browser origins \(origins.joined(separator: ", ")) refused: no running session or nobody to ask")
            done(false); return
        }
        let one = origins.count == 1
        let title = one ? "Allow this agent's browser to open \(origins[0])?"
                        : "Allow this agent's browser to open \(origins.count) new sites?"
        let detail = "The agent asked to add \(one ? "this site" : "these sites") to its browser allowlist:\n"
            + origins.joined(separator: "\n")
        let options = [AttentionOption(id: "allow", label: "Allow", keystrokes: "", isPrimary: false, role: .allow),
                       AttentionOption(id: "deny", label: "Deny", keystrokes: "", isPrimary: true, role: .deny)]
        var a = Attention(sessionID: sid, kind: .permission, title: title, detail: detail, options: options)
        a.risk = .high   // widens what the agent can reach: never from the lock screen
        postOwnerCard(a, timeout: timeout, done: done)
        log("session \(sid.prefix(8)): asking the owner to allow browser origins \(origins.joined(separator: ", "))")
    }

    /// Shows a card a tool owns and waits for nothing: `done` gets true only for the option with role allow;
    /// any other answer, a dismissal, the timeout or `endOwnerCard` gives false.
    private func postOwnerCard(_ a: Attention, timeout: TimeInterval?, done: @escaping @Sendable (Bool) -> Void) {
        let id = a.id
        let timer = DispatchWorkItem { [weak self] in self?.resolveAttention(id, by: .hook) }
        ownerApprovals[id] = OwnerApproval(done: done, timeout: timer)
        if let timeout { queue.asyncAfter(deadline: .now() + timeout, execute: timer) }
        attention[id] = a
        broadcast(.attentionRaised(a))
    }

    /// A tool's own card on its session (computer use's app approvals and its Stop card). Returns the card's
    /// id, or nil, with `done(false)`, when the session isn't running or, with `needsOwner`, nobody can answer.
    public func raiseOwnerCard(_ card: Attention, timeout: TimeInterval?, needsOwner: Bool,
                               done: @escaping @Sendable (Bool) -> Void) async -> AttentionID? {
        await withCheckedContinuation { (cont: CheckedContinuation<AttentionID?, Never>) in
            queue.async {
                guard self.started, let s = self.sessions[card.sessionID], s.state != .exited,
                      !needsOwner || self.ownerCanBeAsked else {
                    done(false); cont.resume(returning: nil); return
                }
                self.postOwnerCard(card, timeout: timeout, done: done)
                cont.resume(returning: card.id)
            }
        }
    }

    /// Takes a tool's card down; its `done` gets false.
    public func endOwnerCard(_ id: AttentionID) {
        queue.async { self.resolveAttention(id, by: .hook) }
    }

    /// Someone can answer an owner approval: the Mac app, or the phone gateway (it subscribes only
    /// while a paired phone is attached or can be reached by push).
    var ownerCanBeAsked: Bool {
        connections.values.contains { $0.subscribed && ($0.kind == .mac || $0.kind == .ios) }
    }

    /// Ends the waiting call's slice: it returns "still_waiting" and the question stays open.
    private func scheduleAskSlice(_ id: AttentionID) -> DispatchWorkItem {
        let w = DispatchWorkItem { [weak self] in
            guard let self, var ask = self.pendingAsks[id], let origin = ask.origin, let rid = ask.requestID else { return }
            self.send(origin, .toolResult(requestID: rid, ok: true, contentJSON: Self.textContent(
                "still_waiting: the user hasn't answered yet and the question is still up. "
                + "Call ask_user again with attentionId \"\(id)\" to keep waiting (no other arguments needed).")))
            ask.origin = nil; ask.requestID = nil; ask.slice = nil
            self.pendingAsks[id] = ask
        }
        queue.asyncAfter(deadline: .now() + askSlice, execute: w)
        return w
    }

    /// Hands an ended question's outcome to the waiting call, or keeps it for the agent's next call.
    private func finishAsk(_ id: AttentionID, _ ask: PendingAsk, text: String, ok: Bool) {
        ask.slice?.cancel()
        if let origin = ask.origin, let rid = ask.requestID {
            send(origin, .toolResult(requestID: rid, ok: ok, contentJSON: Self.textContent(text)))
        } else {
            askOutcomes[id] = (text, ok, Date())
        }
    }

    /// A macOS notification from the daemon (joinerd's `notifyOwner`).
    public static func postSystemNotification(title: String, body: String) { systemNotification(title: title, body: body) }

    private static func systemNotification(title: String, body: String) {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// A new agent's model and effort: the request's own choice, else the project's, global or built-in
    /// default for its role (`LaunchDefaultsResolver`). Stored on the session, so a resume keeps them.
    func launchModelChoice(_ req: NewSessionRequest, project: Project, account: Account?) -> (model: String?, effort: String?) {
        let r = LaunchDefaultsResolver.resolve(
            harness: req.harnessID, role: req.role ?? .worker, explicitModel: req.model, explicitEffort: req.effort,
            project: project.launchDefaults?[req.harnessID], global: harnessInfos.first { $0.id == req.harnessID }?.launchDefaults)
        var model = r.model
        // Codex on a ChatGPT login refuses its API-key default model; name one it takes when nothing else does.
        if model == nil, req.model == nil, req.harnessID == "codex", account?.effectiveAuth == .subscription {
            model = ChatModePolicy.codexChatGPTModel
        }
        return modelChoice(harness: req.harnessID, model: model, effort: r.effort)
    }

    /// The model and effort to store: an empty model means the default, and an effort the harness
    /// doesn't list is dropped.
    func modelChoice(harness: HarnessID, model: String?, effort: String?) -> (model: String?, effort: String?) {
        let m = model.flatMap { $0.isEmpty || !ModelChoice.isValidID($0) ? nil : $0 }
        let levels = harnessInfos.first { $0.id == harness }?.effortLevels ?? []
        let e = effort.flatMap { levels.contains($0) ? $0 : nil }
        return (m, e)
    }

    // MARK: Stats (only while a client is connected)

    private func updateStatsTimer() {
        // Hidden clients (app in the background, a gateway with no phone attached) still get events,
        // but the 5 s memory and 3 s system ticks run only while a visible one is connected.
        let hasClients = connections.values.contains { $0.subscribed && $0.live }
        // A client came, went or turned visible: the next system tick goes out whatever it says.
        systemSent = nil
        if hasClients, statsTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: config.statsInterval, leeway: .milliseconds(500))
            t.setEventHandler { [weak self] in self?.refreshStats() }
            statsTimer = t
            t.resume()
            if let stream = governor.snapshotStream(interval: config.systemInterval) {
                systemTask = Task { [weak self] in
                    for await snap in stream {
                        guard let self else { return }
                        self.queue.async { self.publishSystem(snap) }
                    }
                }
            }
        } else if !hasClients, let t = statsTimer {
            t.cancel(); statsTimer = nil
            systemTask?.cancel(); systemTask = nil
        }
    }

    private func refreshStats() {
        let running = live.values.filter { !$0.exited }
        if !running.isEmpty {
            let usage = ProcessStats.residentBytes(roots: running.map(\.pid))
            for l in running {
                guard let bytes = usage[l.pid] else { continue }
                let rounded = (bytes / 1_048_576) * 1_048_576
                // Against what this run last reported: a quiet tick copies no session.
                guard Self.residentChangeIsNotable(old: l.reportedResident, new: rounded), var s = sessions[l.id] else { continue }
                l.reportedResident = rounded
                s.residentBytes = rounded
                sessions[s.id] = s
                broadcast(.sessionUpserted(s))
            }
        }
        guard systemTask == nil else { return }
        Task { [self] in
            if let snap = await governor.snapshot() {
                queue.async { self.publishSystem(snap) }
            }
        }
    }

    /// An agent's memory moves by a few MB on every tick, and each change used to send the whole
    /// session to every client (and on to phones), redrawing every view that lists sessions. Only a
    /// move of at least 16 MB or 10% is worth that.
    static func residentChangeIsNotable(old: UInt64?, new: UInt64) -> Bool {
        guard let old else { return true }
        let delta = old > new ? old - new : new - old
        return delta >= max(16 * 1_048_576, old / 10)
    }

    // MARK: Persistence

    /// A project's default accounts keyed by a retired harness move to its replacement.
    static func retireHarnesses(in project: Project) -> Project {
        var p = project
        for (old, new) in HarnessRetirement.replacements {
            if let id = p.defaultAccounts.removeValue(forKey: old), p.defaultAccounts[new] == nil { p.defaultAccounts[new] = id }
        }
        return p
    }

    private func loadState() {
        let st: PersistedState
        switch StateFile.load(config.stateURL, decoder: JoinerWire.decoder, log: { log($0) }) {
        case .missing: finishAdoption([]); return
        case .unusable(let keptAt):
            finishAdoption([])
            saveBlocked = true
            stateNotice = "JoinerCode could not read its saved state, so it started empty. The file was kept at "
                + keptAt + ". Nothing will be saved until the daemon restarts."
            log("state: " + (stateNotice ?? ""))
            config.notifyOwner?("JoinerCode could not load its state", stateNotice ?? "")
            return
        case .loaded(let loaded, let fromBackup):
            st = loaded
            if fromBackup { markDirty() }
        }
        if !st.dropped.isEmpty {
            log("state: skipped \(st.dropped.count) unreadable row(s): " + st.dropped.prefix(10).joined(separator: "; "))
        }
        projects = Dictionary(st.projects.map { ($0.id, Self.retireHarnesses(in: $0)) }) { a, _ in a }
        accounts = Dictionary(st.accounts.map { a in
            var a = a
            a.harnessID = HarnessRetirement.current(a.harnessID)
            return (a.id, a)
        }) { a, _ in a }
        // A policy saved before the shared pool moves to it (one slot, the old default, becomes two).
        policy = st.policy.migratedToSharedPool()
        if policy != st.policy { log("policy: heavy jobs now share the Mac by memory, up to \(policy.heavyJobLimit) at once"); markDirty() }
        loadCoordination(st.coordination)
        loadHeldRequests(st.heldRequests)
        status.restoreClaudeSessionIDs(st.claudeSessionIDs ?? [:])
        governor.setPolicy(policy)
        var adopted: [LiveSession] = []
        for var s in st.sessions {
            s.harnessID = HarnessRetirement.current(s.harnessID)
            if s.state != .exited, let l = adoptRunning(s) {
                // Still running under us now. A new run number makes every client attach again.
                s.runs = (s.runs ?? 1) + 1
                refreshConversationID(s)
                s.canResumeConversation = canResumeConversation(s) ? true : nil
                sessions[s.id] = s
                adopted.append(l)
                continue
            }
            // Still running when the daemon went away: resumed at start (or when its tab opens), then told.
            if s.state != .exited {
                cutOff[s.id] = CutOffRun(wasBusy: [.working, .starting, .needsInput, .waitingForResources].contains(s.state),
                                         lastSeen: s.updatedAt)
                s.state = .exited; s.endReason = .interrupted
            }
            s.pid = nil; s.residentBytes = nil; s.activity = nil; s.updateWaiting = nil; s.restartPending = nil
            // Background tasks end with the agent's process; their output files aren't known any more.
            s.backgroundTasks = nil
            s.hasSavedOutput = transcripts.exists(s.id) ? true : nil
            refreshConversationID(s)
            s.canResumeConversation = canResumeConversation(s) ? true : nil
            // Every app shows a coordinator as "Coordinator" and none can rename one now. An older rename
            // only lingers where agents address it (message_send, peers_list), so it goes back.
            if s.isCoordinator, s.title != "Coordinator" {
                log("session \(s.id): coordinator title \"\(s.title)\" back to \"Coordinator\"")
                s.formerTitles = AutoTitle.formerTitles(adding: s.title, to: s.formerTitles, newTitle: "Coordinator")
                s.title = "Coordinator"; s.titleSource = nil
                markDirty()
            }
            sessions[s.id] = s
        }
        transcripts.prune(keeping: Set(sessions.keys))
        finishAdoption(adopted)
        // A retired harness was mapped to its replacement: write that down now, not on the next change.
        let retired = Set(HarnessRetirement.replacements.keys)
        if st.accounts.contains(where: { retired.contains($0.harnessID) })
            || st.sessions.contains(where: { retired.contains($0.harnessID) })
            || st.projects.contains(where: { !retired.isDisjoint(with: $0.defaultAccounts.keys) }) {
            markDirty()
        }
    }

    /// Schedules a state save within `delay` seconds. Saves coalesce: a pending save that is already
    /// due sooner covers this one, and a sooner request pulls a later one in. Metric ticks pass a
    /// longer delay so a busy agent's status line doesn't rewrite state.json twice a second.
    func markDirty(within delay: TimeInterval = 0.5) {
        let deadline = DispatchTime.now() + delay
        if let due = saveDeadline, due <= deadline { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.persistNow() }
        saveWork = w
        saveDeadline = deadline
        queue.asyncAfter(deadline: deadline, execute: w)
    }

    /// Builds the state value here (on `queue`) and hands encoding and the write to `stateWriter`.
    private func persistNow(synchronously: Bool = false) {
        saveWork = nil
        saveDeadline = nil
        guard !saveBlocked else { return }
        var st = PersistedState(projects: projects.values.sorted { $0.createdAt < $1.createdAt },
                                accounts: accounts.values.sorted { $0.label < $1.label },
                                sessions: sessions.values.sorted { $0.startedAt < $1.startedAt },
                                policy: policy, claudeSessionIDs: status.claudeSessionIDSnapshot(sessions.keys))
        st.coordination = persistedCoordination()
        st.heldRequests = permissions.records
        if synchronously { stateWriter.saveSync(st) } else { stateWriter.save(st) }
    }
}
