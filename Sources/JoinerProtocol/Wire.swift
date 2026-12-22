import Foundation

// Control channel: newline-delimited JSON over the daemon's unix socket (and, later, over the
// encrypted relay to phones/watch). One JSON object per line. Terminal byte streams use a
// separate attach connection, never this channel, except `output` frames for remote viewers.

public enum JoinerWire {
    public static let version = 1

    #if os(macOS)
    /// The daemon's unix socket. Only meaningful on the Mac.
    public static func socketURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/JoinerCode/joinerd.sock")
    }
    #endif

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// Wire lines skip `.sortedKeys`: nothing compares line bytes, and sorting costs on every event.
    /// `encoder` keeps sorted keys for persisted files and payloads that get diffed.
    static let lineEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Encodes a value as one line (JSON plus "\n").
    public static func line<T: Encodable>(_ value: T) throws -> Data {
        var data = try lineEncoder.encode(value)
        data.append(0x0A)
        return data
    }
}

public enum ClientKind: String, Codable, Sendable {
    case mac, ios, watch, android, cli, hook, windows

    /// A kind added after this build decodes as `.cli` (a short-lived client with no special rights)
    /// instead of failing the whole hello or event.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ClientKind(rawValue: raw) ?? .cli
    }
}

public struct ClientHello: Codable, Sendable {
    public var wireVersion: Int
    public var client: ClientKind
    public var clientVersion: String
    /// False: the client is hidden (app in the background, a gateway with no phone attached) and does
    /// not need the periodic system and memory ticks. Nil (older clients) means true, and a later hello
    /// without it keeps the connection's current setting. Change it later with `.setVisibility`.
    public var live: Bool?
    /// An agent's MCP bridge: the session token the daemon gave that agent (`JOINER_SESSION_TOKEN`).
    /// `.callTool` for a session id is accepted only with that session's token. A hello carrying a
    /// token is a short tool connection: the daemon skips the snapshot and does not subscribe it.
    public var sessionToken: String?
    /// The Mac app's own token (the daemon writes it to `mac.token` next to its socket, mode 600). A hello
    /// claiming `.mac` that carries it is verified; one without is still accepted until the daemon
    /// enforces it (`SessionTokens.enforceMac`). Nil from older apps.
    public var macToken: String?
    /// False: a short request connection (the Mac app's browser pane calling a tool). The daemon sends
    /// no snapshot and no event feed, only replies to this connection's own commands. Nil means true.
    public var subscribe: Bool?
    /// True: a copy of the app on another computer, driving this one over SSH. It shows and controls
    /// everything, but work only this computer's own app can do (app tools, device views) never goes
    /// to it. Nil (every older client) means false.
    public var remoteViewer: Bool?
    public init(wireVersion: Int = JoinerWire.version, client: ClientKind, clientVersion: String, live: Bool? = nil,
                sessionToken: String? = nil, macToken: String? = nil, subscribe: Bool? = nil, remoteViewer: Bool? = nil) {
        self.wireVersion = wireVersion; self.client = client; self.clientVersion = clientVersion; self.live = live
        self.sessionToken = sessionToken; self.macToken = macToken; self.subscribe = subscribe
        self.remoteViewer = remoteViewer
    }
}

/// Optional daemon features, listed in `ServerEvent.welcome`. Clients use one only when it is listed.
public enum DaemonFeature {
    /// `.setVisibility` and `ClientHello.live`.
    public static let visibility = "visibility"
    /// `ServerEvent.readerDelta`: the daemon pushes coalesced Reader pages, so a client applies them
    /// instead of asking again after `.turnsChanged` (which still follows for older clients).
    public static let readerDeltaPush = "readerDeltaPush"
    /// Chat drivers v2: `Session.driverCapabilities`, `.interruptSession`, `.messageWithMode`,
    /// `.editQueuedMessage`, `.handoffSession`, the checkpoint commands and `.startTournament`.
    public static let chatDriversV2 = "chatDriversV2"
    /// `.telemetryReport`.
    public static let telemetryReport = "telemetryReport"
    /// `.listTournaments`, `.mergeTournamentWinner` and `ServerEvent.tournamentUpdated`.
    public static let tournamentsV2 = "tournamentsV2"
    /// `.setPermissionMode`, `Session.permissionMode` and `SessionDriverCapabilities.permissionModes`.
    public static let permissionModes = "permissionModes"
    /// `.forkFromCheckpoint`.
    public static let checkpointFork = "checkpointFork"
    /// Chat first: the daemon decides chat or terminal for a request without `chatMode`, fills
    /// `HarnessInfo.chatDriver` and `.startsInChat`, raises failure cards (`Attention.failure`) and
    /// reports `SessionDriverCapabilities.compact` honestly.
    public static let chatFirst = "chatFirst"
    /// `Session.backgroundTasks` and `.backgroundTaskOutput`.
    public static let backgroundTasks = "backgroundTasks"
    /// `.listPages`, `.readPage` and `.removePage`.
    public static let pages = "pages"
    /// Showcase: page types and versions, `.readPage` with a version, `ServerEvent.pageUpserted` and
    /// `.pageRemoved`, `FullState.latestPageAt` and `Attention.pageID`.
    public static let showcase = "showcase"
    /// `.resolveLink`, `.listLinks`, `.listLinkedFolder` and `.readLinked`.
    public static let links = "links"
}

public struct NewSessionRequest: Codable, Sendable {
    public var projectID: ProjectID
    public var harnessID: HarnessID
    /// Nil lets the daemon auto-pick the account with the most headroom.
    public var accountID: AccountID?
    public var title: String?
    public var initialPrompt: String?
    public var tools: [ToolKind]
    public var useWorktree: Bool
    /// Nil means `.worker`.
    public var role: SessionRole?
    public var taskID: TaskID?
    /// Session that asked for this one (a coordinator spawning a worker).
    public var spawnedBy: SessionID?
    /// Model id or alias from `HarnessInfo.models` (or any id the harness accepts). Nil: the project's or
    /// global default for the role (`LaunchDefaultsResolver`); empty: the harness's own default.
    public var model: String?
    /// One of `HarnessInfo.effortLevels`. Nil and empty work as for `model`.
    public var effort: String?
    /// True starts it in chat (`Session.chatMode`), false in a terminal. Nil lets the daemon decide from
    /// the harness and the owner's `HarnessLaunchDefaults.startIn`.
    public var chatMode: Bool?

    public init(projectID: ProjectID, harnessID: HarnessID, accountID: AccountID? = nil, title: String? = nil,
                initialPrompt: String? = nil, tools: [ToolKind] = [], useWorktree: Bool = false,
                role: SessionRole? = nil, taskID: TaskID? = nil, spawnedBy: SessionID? = nil,
                model: String? = nil, effort: String? = nil, chatMode: Bool? = nil) {
        self.projectID = projectID; self.harnessID = harnessID; self.accountID = accountID
        self.title = title; self.initialPrompt = initialPrompt; self.tools = tools; self.useWorktree = useWorktree
        self.role = role; self.taskID = taskID; self.spawnedBy = spawnedBy
        self.model = model; self.effort = effort; self.chatMode = chatMode
    }
}

/// Requests from any client. Each carries a client-chosen `requestID` echoed in the reply.
public enum Command: Codable, Sendable {
    case hello(ClientHello)
    case upsertProject(Project)
    case removeProject(id: ProjectID)
    /// Reply payload: `FolderListing`. Nil lists the starting places. Folders inside the Mac user's
    /// home only (a phone picks where a new project lives).
    case listFolders(path: String?)
    /// Makes the folder a project, creating it first with `create` (its parent must exist). Reply
    /// payload: the `Project` (the existing one when the folder already is a project).
    case addProject(path: String, create: Bool)
    /// Reply payload: `[SessionID: String]`, what each running agent has going in the background
    /// ("3 subagents, 2 shells"). For tools that restart the daemon only when that is safe.
    case backgroundWork
    case upsertAccount(Account)
    case removeAccount(id: AccountID)
    case newSession(NewSessionRequest)
    case stopSession(id: SessionID)
    case removeSession(id: SessionID)
    /// Renames an agent's tab. An empty title is rejected.
    case renameSession(id: SessionID, title: String)
    /// Turns automatic naming on (unpins the name; it is renamed soon) or off (pins the current name).
    /// A rename by the owner also turns it off. Daemons older than this reply with an error.
    case setSessionAutoTitle(id: SessionID, enabled: Bool)
    /// Starts an ended session again in the same tab (same id). Resumes the harness conversation
    /// when the daemon has its id (`Session.canResumeConversation`), otherwise starts it fresh.
    case resumeSession(id: SessionID)
    /// Restarts a running session in place (same id, conversation resumed), e.g. to pick up a harness
    /// update. With `whenIdle`, a busy agent restarts as soon as it is ready or done instead of now.
    case restartSession(id: SessionID, whenIdle: Bool)
    /// Sets the model and effort an agent runs with (nil: harness default). A running agent restarts
    /// the next time it's idle and resumes its conversation.
    case setSessionModel(id: SessionID, model: String?, effort: String?)
    // Remote devices (Mac app only; the gateway refuses these from phones).
    /// Reply payload: `PairingOffer`. Valid for two minutes, single use.
    case createPairingOffer
    /// Completes (or rejects) a phone waiting with `PairingRequest.id`.
    case confirmPairing(requestID: String, accept: Bool)
    /// Reply payload: `[DeviceInfo]`. Changes also arrive as `.devices`.
    case listDevices
    /// Forgets a device and drops its connections at once. Nil revokes every device.
    case revokeDevice(id: DeviceID?)
    /// Makes a paired device watch-only (`DeviceInfo.readOnly`) or lets it act again. The change
    /// applies to its open connections too.
    case setDeviceReadOnly(id: DeviceID, readOnly: Bool)
    /// Reply payload: `RemoteNetworkStatus`. Starts the Mac's tailnet node if it isn't running.
    case remoteNetworkStatus
    /// Whether this connection's client is visible. The daemon sends its periodic system and memory
    /// ticks only while some subscribed client is visible; events still flow to hidden clients. Send it
    /// only to daemons whose welcome lists `DaemonFeature.visibility` (older ones can't decode it).
    case setVisibility(visible: Bool)
    case sendInput(sessionID: SessionID, text: String)
    case answer(attentionID: AttentionID, version: Int, optionID: String?, text: String?)
    case resize(sessionID: SessionID, cols: Int, rows: Int)
    case checkHarnessUpdates
    /// Updates now when no agent on this harness is working, otherwise queues the update until they
    /// finish (`HarnessInfo.updateState`). Idle agents restart onto the new version afterwards.
    case updateHarness(id: HarnessID)
    /// Reply payload: `HarnessReleaseNotes`. The daemon caches them for a few hours.
    case harnessReleaseNotes(id: HarnessID)
    /// Turns automatic updates on or off for one harness (`HarnessInfo.autoUpdate`). The daemon keeps it.
    case setHarnessAutoUpdate(id: HarnessID, enabled: Bool)
    /// Sets the global launch defaults for one harness (`HarnessInfo.launchDefaults`); nil clears them.
    case setHarnessLaunchDefaults(id: HarnessID, defaults: HarnessLaunchDefaults?)
    case setAdmissionPolicy(AdmissionPolicy)
    /// The owner stops, removes or reorders a job in the build queue (`HeavyJob.id`). Mac app only.
    case heavyJobAction(id: String, action: HeavyJobAction)
    /// From an agent's MCP bridge: run a JoinerCode tool. Reply arrives as `.toolResult`.
    case callTool(sessionID: SessionID?, name: String, argumentsJSON: String)
    /// From the Mac app: answer to a `.toolRequest` the daemon forwarded (browser tools live in the app).
    case toolResponse(requestID: String, ok: Bool, contentJSON: String)

    // v2: board and proposals
    case upsertTask(BoardTask)
    case removeTask(id: TaskID)
    case resolveProposal(id: ProposalID, approve: Bool)
    /// Changes an open proposal before it is approved: title, body, tasks, agents to start and the diff.
    /// Its id, project, kind, path, origin and state stay as the daemon has them. Fails once resolved.
    case editProposal(Proposal)
    // v2: workspace and review. Replies carry payloadJSON.
    /// Reply payload: `[FileChange]`.
    case listChanges(sessionID: SessionID)
    /// Reply payload: `{"diff": "<unified diff>"}`.
    case fileDiff(sessionID: SessionID, path: String)
    /// Delivers the comments to the agent as one message.
    case sendReview(sessionID: SessionID, comments: [ReviewComment], note: String?)
    case prAction(sessionID: SessionID, action: PRAction)
    case sessionAction(sessionID: SessionID, action: SessionAction)
    /// Message from the user (or the app on the user's behalf) delivered without typing into the terminal.
    /// Reply payload: `{"delivery":"typed"|"queued"|"api"}`, plus `"deliveryID"` when the daemon follows
    /// the message and reports it with `.messageDelivery` events.
    case message(sessionID: SessionID, text: String)
    // v2: instructions. Replies carry payloadJSON.
    /// Reply payload: `InstructionStack`.
    case instructionStack(projectID: ProjectID, harnessID: HarnessID, accountID: AccountID?)
    /// Reply payload: `[LintFinding]`.
    case lintInstructions(projectID: ProjectID)
    case applyLintFix(projectID: ProjectID, fixID: String)
    /// Side question answered by a forked, read-only copy of the session's conversation, so the agent
    /// keeps working and its context stays clean. Reply payload: `{"answer": "..."}`.
    case sideQuestion(sessionID: SessionID, text: String)
    /// Writes an instruction file (create or replace) for the Instructions editor. Paths must resolve
    /// inside the project root or the account's config dir.
    case writeInstructionFile(projectID: ProjectID, path: String, content: String)
    /// Earlier versions of an instruction file: each `.writeInstructionFile` (and each applied instruction
    /// edit) keeps the text it replaced. Reply payload: `[InstructionVersion]`, newest first. Restore a
    /// version by writing its content back with `.writeInstructionFile`.
    case instructionHistory(projectID: ProjectID, path: String)
    /// Readable view. Reply payload: `ReadableTurnsPage`. `after` is the id of the newest turn the client
    /// has (the page starts there, see `ReadableTurnsPage`); nil returns the last 200 turns. Each request
    /// also keeps `.turnsChanged` events flowing for that session for ten minutes.
    case readableTurns(sessionID: SessionID, after: String?)
    /// One subagent's conversation, same paging as `.readableTurns`. Keeps `.subagentTurnsChanged`
    /// flowing for that subagent for ten minutes.
    case subagentTurns(sessionID: SessionID, subagentID: String, after: String?)
    /// One image from a session's (or subagent's) transcript, by `ReadableImage.id`. Reply payload:
    /// `ReadableImageData`.
    case readableImage(sessionID: SessionID, subagentID: String?, imageID: String)
    /// A file an agent wrote (a page, a document, an image), to preview on another device. Relative
    /// paths start from the agent's folder. Reply payload: `FilePreview`.
    case readFile(sessionID: SessionID, path: String)
    /// Files the agent made or changed while it ran (pages, reports, pictures, documents), newest
    /// first: the ones its tools wrote and the ones that changed in its folders. Reply payload:
    /// `[AgentFile]`. Daemons older than this answer "malformed command" without the request id, so
    /// callers use a timeout.
    case listAgentFiles(sessionID: SessionID)
    /// A picture or file from another device (the phone's attach button), saved in the Mac's
    /// attachments folder so an agent can open it. `name` is a suggested file name (only its
    /// extension is kept); `base64` holds the bytes, at most `AttachmentUpload.maxBytes`. Reply
    /// payload: `AttachmentUpload`. The client then puts the path, escaped
    /// (`ReadableAttachments.escaped`), after its message text, as the Mac composer does.
    case uploadAttachment(name: String, base64: String)
    // Transcript browser. Mac app only for now (the gateway refuses these from phones).
    /// Reply payload: `[TranscriptSummary]`, newest first. `query` filters by title and message text.
    case listTranscripts(projectID: ProjectID, query: String?)
    /// Reply payload: `ReadableTurnsPage` of one past conversation, same paging as `.readableTurns`.
    case transcriptTurns(projectID: ProjectID, transcriptID: String, after: String?)
    /// Starts a new session that resumes (or, with `fork`, branches off) a past conversation.
    /// Reply payload: `{"sessionID": "..."}`.
    case openTranscript(projectID: ProjectID, transcriptID: String, fork: Bool)
    /// Reply payload: `[TranscriptCheckpoint]`, oldest first. Empty when the harness has none.
    case transcriptCheckpoints(projectID: ProjectID, transcriptID: String)
    /// Starts a new session forked from the conversation as it was just before `checkpointID`, after
    /// restoring files to that point when `restoreFiles`. Reply payload: `{"sessionID": "..."}`.
    case rewindTranscript(projectID: ProjectID, transcriptID: String, checkpointID: String, restoreFiles: Bool)
    /// Token usage over a date range (Usage.swift). Reply payload: `UsageReport`. Mac app only (the
    /// gateway refuses it). A daemon older than this can't decode it and answers "malformed command"
    /// without the request id, so callers should use a short timeout.
    case usageReport(UsageReportRequest)
    /// Finds turns in one conversation over the whole transcript (ConversationSearch.swift). Reply
    /// payload: `ConversationSearchResult`. Mac app only. A daemon older than this answers "malformed
    /// command" without the request id, so callers use a timeout and say search isn't available.
    case searchConversation(ConversationSearchRequest)

    // Remote builds (RemoteJobs.swift). Daemons older than this answer "malformed command" without the
    // request id, so callers use a timeout.
    /// Reply payload: `[BuildHostState]`. With `refresh`, checks every host first.
    case buildHosts(refresh: Bool?)
    /// Adds or replaces a build computer (by name, ignoring case). Mac app only.
    case upsertBuildHost(host: BuildHost)
    /// Mac app only.
    case removeBuildHost(name: String)
    /// Runs the setup checks against one host. Reply payload: `[BuildHostCheckStep]`. Mac app only.
    case testBuildHost(name: String)
    /// Makes the SSH key build computers accept, when there is none yet. Reply payload: `BuildHostKey`.
    /// Mac app only.
    case generateBuildHostKey
    /// Reply payload: `[RemoteJob]`, newest first. Nil limit: the daemon's default.
    case remoteJobs(limit: Int?)
    /// Reply payload: `RemoteJobLogChunk`. Nil `fromByte` starts at the beginning.
    case remoteJobLog(jobID: String, fromByte: Int?)
    /// Starts or stops `.remoteJobOutput` events for one job on this connection.
    case watchRemoteJob(jobID: String, on: Bool)
    case cancelRemoteJob(jobID: String)
    /// Nil routing returns the project to `BuildRouting.default`. Mac app only.
    case setBuildRouting(projectID: ProjectID, routing: BuildRouting?)
    /// Deletes the project mirrors on one host. Mac app only.
    case cleanBuildHostMirrors(name: String)

    // Reader v2 (ReaderV2.swift). Send these only to daemons whose welcome lists
    // `DaemonFeature.chatDriversV2`: an older one answers "malformed command" without the request id,
    // so callers use a timeout (as for every command added after wire version 1).
    /// Stops the current turn and keeps the session and its process. No reply payload.
    case interruptSession(id: SessionID)
    /// Like `.message`, with how to deliver it to a busy agent. Reply payload: `MessageWithModeReply`.
    case messageWithMode(sessionID: SessionID, text: String, mode: MessageMode)
    /// Changes the text of a held message (`QueuedUserMessage.id`); nil text cancels it. No reply payload.
    case editQueuedMessage(sessionID: SessionID, messageID: String, text: String?)
    /// Moves a session between chat (`toChatMode` true) and a terminal, one writer at a time.
    /// Reply payload: `HandoffResult`.
    case handoffSession(id: SessionID, toChatMode: Bool)
    /// Reply payload: `[TurnCheckpointSummary]`, oldest first.
    case listCheckpoints(sessionID: SessionID)
    /// Diff between two checkpoints; a nil `toRef` means the working tree. Reply payload: `CheckpointDiffReply`.
    case checkpointDiff(sessionID: SessionID, fromRef: String, toRef: String?)
    /// Puts the files back as they were at a checkpoint. Replies with an error when it can't (the
    /// harness cannot roll its conversation back). Reply payload: `CheckpointRestoreResult`.
    case restoreCheckpoint(sessionID: SessionID, refName: String)
    /// Runs a Best-of-N tournament; the reply comes when it ends. Reply payload: `TournamentRunSummary`.
    case startTournament(TournamentRequest)
    /// Token, cache and cost figures from the agents' telemetry, for one session or all (nil). Needs
    /// `DaemonFeature.telemetryReport`. Reply payload: `TelemetryReport`.
    case telemetryReport(sessionID: SessionID?)
    /// Recent tournament runs, newest first. Needs `DaemonFeature.tournamentsV2`. Reply payload: `[TournamentRunSummary]`.
    case listTournaments
    /// Merges one candidate's branch into the project. Needs `DaemonFeature.tournamentsV2`. Reply payload: `TournamentMergeResult`.
    case mergeTournamentWinner(runID: String, candidateID: String)
    /// Switches the agent's permission mode. Needs `DaemonFeature.permissionModes`. No reply payload.
    case setPermissionMode(sessionID: SessionID, mode: String)
    /// A new session whose worktree starts from a checkpoint. Needs `DaemonFeature.checkpointFork`.
    /// Reply payload: `ForkResult`.
    case forkFromCheckpoint(sessionID: SessionID, refName: String)
    /// The end of a background task's output (`Session.backgroundTasks`, by `SessionBackgroundTask.id` or
    /// `taskID`), at most `maxBytes` (capped at `BackgroundTaskOutput.maxBytes`). Only files the daemon
    /// recorded for that session's tasks are read. Needs `DaemonFeature.backgroundTasks`.
    /// Reply payload: `BackgroundTaskOutput`.
    case backgroundTaskOutput(sessionID: SessionID, taskID: String, maxBytes: Int?)
    // Pages (SavedPages.swift): what agents saved for the owner with `page_save`. Need `DaemonFeature.pages`.
    /// Reply payload: `[SavedPage]`, newest first.
    case listPages
    /// Reply payload: `FilePreview`, the saved copy with its pictures and styles inlined. `version` asks for
    /// an earlier one (`SavedPage.versions`, needs `DaemonFeature.showcase`); nil is the current one.
    case readPage(id: String, version: Int? = nil)
    /// Deletes the saved copy; the file it came from stays. No reply payload.
    case removePage(id: String)
    // Links (Links.swift): what an agent's terminal and replies point at. Need `DaemonFeature.links`.
    /// What a click or tap points at. Reply payload: `LinkTarget`, or `null` when there is no link there.
    case resolveLink(sessionID: SessionID, tap: LinkTap)
    /// Every link in the agent's replies, newest first, each target once. Reply payload: `[AgentLink]`.
    case listLinks(sessionID: SessionID)
    /// A folder the agent linked or works in. Reply payload: `LinkedFolder`.
    case listLinkedFolder(sessionID: SessionID, path: String)
    /// Part of a linked file, of something a linked page uses, or of a page on the computer's own
    /// `localhost` at a port the agent linked. Reply payload: `LinkedData`.
    case readLinked(sessionID: SessionID, request: LinkedRequest)
}

public struct CommandEnvelope: Codable, Sendable {
    public var requestID: String
    public var command: Command
    public init(requestID: String = UUID().uuidString, command: Command) {
        self.requestID = requestID; self.command = command
    }
}

public struct AdmissionPolicy: Codable, Sendable, Hashable {
    public var maxBootedDevices: Int          // iOS + Android combined
    public var maxConcurrentHeavyJobs: Int
    public var holdAtMemoryUsedFraction: Double   // start holding new heavy work above this
    public var minFreeDiskBytes: UInt64
    public var maxConcurrentAgents: Int?
    /// How heavy jobs share the Mac. Nil (policies saved before Nov 15, and tests): a plain count of
    /// `maxConcurrentHeavyJobs` slots, no memory reservation. `shared`: up to `maxConcurrentHeavyJobs`
    /// (1 to 3) while memory allows. `strict`: one at a time.
    public var heavyJobMode: HeavyJobMode?

    /// The plain shape: one slot by count. Tests build on it.
    public static let `default` = AdmissionPolicy(
        maxBootedDevices: 2, maxConcurrentHeavyJobs: 1, holdAtMemoryUsedFraction: 0.85,
        minFreeDiskBytes: 20 * 1_000_000_000, maxConcurrentAgents: nil
    )

    /// What a new install and a policy saved before the shared pool get: up to two heavy jobs at once,
    /// by memory.
    public static let recommended: AdmissionPolicy = {
        var p = AdmissionPolicy.default
        p.maxConcurrentHeavyJobs = 2
        p.heavyJobMode = .shared
        return p
    }()

    /// The most heavy jobs the shared pool runs at once (a short light job may ride along past it).
    public static let sharedHeavyJobCap = 3

    public init(maxBootedDevices: Int, maxConcurrentHeavyJobs: Int, holdAtMemoryUsedFraction: Double,
                minFreeDiskBytes: UInt64, maxConcurrentAgents: Int?, heavyJobMode: HeavyJobMode? = nil) {
        self.maxBootedDevices = maxBootedDevices; self.maxConcurrentHeavyJobs = maxConcurrentHeavyJobs
        self.holdAtMemoryUsedFraction = holdAtMemoryUsedFraction; self.minFreeDiskBytes = minFreeDiskBytes
        self.maxConcurrentAgents = maxConcurrentAgents; self.heavyJobMode = heavyJobMode
    }

    /// A policy saved before the shared pool (no mode) moves to it; one slot, the old default, becomes two.
    /// A count the person raised themselves is kept, within the shared cap.
    public func migratedToSharedPool() -> AdmissionPolicy {
        guard heavyJobMode == nil else { return self }
        var p = self
        p.heavyJobMode = .shared
        p.maxConcurrentHeavyJobs = maxConcurrentHeavyJobs <= 1 ? 2 : min(maxConcurrentHeavyJobs, Self.sharedHeavyJobCap)
        return p
    }

    /// How many heavy jobs may run at once under this policy (not counting a ride-along).
    public var heavyJobLimit: Int {
        switch heavyJobMode {
        case .strict: return 1
        case .shared: return min(max(1, maxConcurrentHeavyJobs), Self.sharedHeavyJobCap)
        case nil: return max(1, maxConcurrentHeavyJobs)
        }
    }
}

public struct FullState: Codable, Sendable {
    public var projects: [Project]
    public var accounts: [Account]
    public var sessions: [Session]
    public var attention: [Attention]
    public var harnesses: [HarnessInfo]
    public var system: SystemSnapshot?
    public var policy: AdmissionPolicy
    public var tasks: [BoardTask]?
    public var claims: [FileClaim]?
    public var proposals: [Proposal]?
    /// Every session's subagents, keyed by session id.
    public var subagents: [SessionID: [Subagent]]?
    /// Messages still on their way to an agent, and those that settled in the last few minutes.
    /// Nil from older daemons and when there are none.
    public var deliveries: [MessageDelivery]?
    /// The computer this daemon runs on. Nil from older daemons (all Macs).
    public var host: HostInfo?
    /// Build computers and recent remote jobs. Nil from older daemons and when there are none.
    public var buildHosts: [BuildHostState]?
    public var remoteJobs: [RemoteJob]?
    /// When a page was last saved to the Showcase, so a client can mark something new without listing them.
    /// Nil from older daemons and when there are none.
    public var latestPageAt: Date?

    public init(projects: [Project] = [], accounts: [Account] = [], sessions: [Session] = [],
                attention: [Attention] = [], harnesses: [HarnessInfo] = [], system: SystemSnapshot? = nil,
                policy: AdmissionPolicy = .default, tasks: [BoardTask]? = nil, claims: [FileClaim]? = nil,
                proposals: [Proposal]? = nil, subagents: [SessionID: [Subagent]]? = nil,
                deliveries: [MessageDelivery]? = nil, host: HostInfo? = nil, buildHosts: [BuildHostState]? = nil,
                remoteJobs: [RemoteJob]? = nil, latestPageAt: Date? = nil) {
        self.projects = projects; self.accounts = accounts; self.sessions = sessions
        self.attention = attention; self.harnesses = harnesses; self.system = system; self.policy = policy
        self.tasks = tasks; self.claims = claims; self.proposals = proposals
        self.subagents = subagents; self.deliveries = deliveries
        self.host = host; self.buildHosts = buildHosts; self.remoteJobs = remoteJobs
        self.latestPageAt = latestPageAt
    }
}

/// Pushed from the daemon to every subscribed client.
public enum ServerEvent: Codable, Sendable {
    /// `features`: optional features this daemon supports (`DaemonFeature`). Nil from older daemons.
    case welcome(wireVersion: Int, daemonVersion: String, features: [String]? = nil)
    case snapshot(FullState)
    case projectUpserted(Project)
    case projectRemoved(id: ProjectID)
    case accountUpserted(Account)
    case accountRemoved(id: AccountID)
    case sessionUpserted(Session)
    case sessionRemoved(id: SessionID)
    case attentionRaised(Attention)
    case attentionResolved(id: AttentionID, by: ClientKind)
    case harnesses([HarnessInfo])
    case system(SystemSnapshot)
    case policy(AdmissionPolicy)
    /// Terminal bytes for remote viewers (phone). Local Mac terminals use the attach channel.
    case output(sessionID: SessionID, base64: String)
    /// `payloadJSON` carries a command's result when it has one (`newSession`: `{"sessionID":"..."}`).
    case reply(requestID: String, ok: Bool, error: String?, payloadJSON: String? = nil)
    /// Daemon asks the Mac app to run a tool it owns (browser). App answers with `.toolResponse`.
    case toolRequest(requestID: String, sessionID: SessionID?, name: String, argumentsJSON: String)
    /// Result of a `.callTool`. `contentJSON` is an MCP `content` array.
    case toolResult(requestID: String, ok: Bool, contentJSON: String)

    // v2
    case taskUpserted(BoardTask)
    case taskRemoved(id: TaskID)
    /// Full replacement of one project's claims (they change together and expire).
    case claims(projectID: ProjectID, [FileClaim])
    case proposalUpserted(Proposal)
    case proposalRemoved(id: ProposalID)
    // Remote devices.
    case devices([DeviceInfo])
    case pairingRequest(PairingRequest)
    case pairingResolved(id: String)
    case remoteNetwork(RemoteNetworkStatus)
    /// The session's readable transcript changed (coalesced to about one per 300 ms). Refetch with `.readableTurns`.
    case turnsChanged(sessionID: SessionID)
    /// Full replacement of one session's subagent list (running ones and the most recent finished ones).
    case subagents(sessionID: SessionID, [Subagent])
    /// A subagent's readable transcript changed. Refetch with `.subagentTurns`.
    case subagentTurnsChanged(sessionID: SessionID, subagentID: String)
    /// The daemon's Local Network permission looks blocked (or is fine again). Mac app only.
    case localNetwork(LocalNetworkStatus)
    /// Whether the daemon has Full Disk Access, sent when the Mac app connects. Mac app only.
    case daemonAccess(DaemonAccess)
    // From the harness's hooks and terminal (SessionSignals.swift). Older clients skip these.
    /// A message sent with `.message` changed state (sending, delivered, not delivered).
    case messageDelivery(MessageDelivery)
    /// The main agent's turn started or ended.
    case turnMarker(TurnMarker)
    /// The agent asked its terminal for a desktop notification.
    case agentNotification(AgentNotification)
    // Remote builds. Older clients skip these.
    /// Full replacement of the build computer list.
    case buildHosts(hosts: [BuildHostState])
    /// A job was queued or changed phase.
    case remoteJobUpserted(job: RemoteJob)
    /// Output bytes of a running job (base64), sent only to connections watching it (`.watchRemoteJob`).
    case remoteJobOutput(jobID: String, data: String)
    // Reader v2. Sent only when the daemon listed `DaemonFeature.readerDeltaPush`; older clients skip it.
    /// The session's newest readable page, pushed as it changes (about every 50 ms while streaming). `seq`
    /// rises by one per push for that session; `page` is a delta page when it carries `order` (see
    /// `ReadableTurnsPage.expanded(holding:)`). `.turnsChanged` still follows, so a client that ignores
    /// this event keeps working.
    case readerDelta(sessionID: SessionID, seq: Int, page: ReadableTurnsPage)
    /// A tournament run started or changed (`TournamentRunSummary.status`). Sent only when the daemon
    /// listed `DaemonFeature.tournamentsV2`; older clients skip it.
    case tournamentUpdated(TournamentRunSummary)
    /// A page was saved to the Showcase, or saved again. Its content is not here: `.readPage`. Sent when the
    /// daemon lists `DaemonFeature.showcase`; older clients skip it.
    case pageUpserted(SavedPage)
    case pageRemoved(id: String)
    /// Full replacement of the simulators running on the owner's other Macs; ids are `<host>/<udid>`. Sent only
    /// to the Mac app, never to phones; older clients skip it.
    case remoteSims([DeviceLease])
}
