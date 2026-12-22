import Foundation

// Shared model types. These cross the wire to companion apps (iOS, watchOS, Android),
// so keep them plain Codable values: no platform types, no closures, stable field names.
// Additive changes only; bump `JoinerWire.version` for anything breaking.

public typealias ProjectID = String
public typealias SessionID = String
public typealias AccountID = String
public typealias HarnessID = String
public typealias AttentionID = String

public enum ProjectKind: String, Codable, Sendable, CaseIterable {
    case ios, android, iosAndAndroid = "ios+android", web, mac, mixed, other
}

public struct Project: Codable, Sendable, Identifiable, Hashable {
    public var id: ProjectID
    public var name: String
    public var kind: ProjectKind
    public var rootPath: String
    public var colorHex: String
    /// Default account per harness, e.g. ["claude": "acct-max"].
    public var defaultAccounts: [HarnessID: AccountID]
    public var defaultTools: [ToolKind]
    public var createdAt: Date
    public var lastActiveAt: Date
    /// Let the Coordinator start agents and create tasks without a Proposal. Nil means off.
    public var autoApproveAgents: Bool?
    /// With `autoApproveAgents`: start without asking only while fewer than this many workers run;
    /// past it a spawn waits for the user as usual. Nil means the per-project cap (4).
    public var autoApproveWorkerLimit: Int?
    /// Pull requests (see `ProjectPRSettings`). Nil means the defaults.
    public var prSettings: ProjectPRSettings?
    /// The Coordinator's token allowance per calendar day (input plus output, from its status line).
    /// Nil uses `ProjectPRSettings.defaultCoordinatorDailyTokens`; 0 means no limit.
    public var coordinatorDailyTokens: Int?
    /// Position in the Mac sidebar (set by dragging there), so phones list projects in the same order.
    /// Nil for projects never placed: they follow the placed ones, oldest first.
    public var sortIndex: Int?
    /// Model, effort and compaction defaults per harness and role for this project. Nil or a missing
    /// harness inherits the global defaults (`HarnessInfo.launchDefaults`).
    public var launchDefaults: [HarnessID: HarnessLaunchDefaults]?
    /// Scout handoffs and the verifier gate (see `ProjectVerificationSettings`). Nil means the defaults.
    public var verification: ProjectVerificationSettings?
    /// Where this project's builds run (`BuildRouting`). Nil means `BuildRouting.default` (prefer).
    public var buildRouting: BuildRouting?

    public init(
        id: ProjectID = UUID().uuidString, name: String, kind: ProjectKind, rootPath: String,
        colorHex: String = "#2F6BFF", defaultAccounts: [HarnessID: AccountID] = [:],
        defaultTools: [ToolKind] = [], createdAt: Date = .now, lastActiveAt: Date = .now,
        autoApproveAgents: Bool? = nil
    ) {
        self.id = id; self.name = name; self.kind = kind; self.rootPath = rootPath
        self.colorHex = colorHex; self.defaultAccounts = defaultAccounts
        self.defaultTools = defaultTools; self.createdAt = createdAt; self.lastActiveAt = lastActiveAt
        self.autoApproveAgents = autoApproveAgents
    }
}

extension Project {
    /// The Mac sidebar's order: placed projects by `sortIndex`, then the rest oldest first.
    public static func sidebarOrder(_ list: [Project]) -> [Project] {
        list.sorted { a, b in
            switch (a.sortIndex, b.sortIndex) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.createdAt < b.createdAt
            }
        }
    }
}

public enum ToolKind: String, Codable, Sendable, CaseIterable {
    case browser, iosSimulator, androidEmulator, appStoreConnect, gitWorktree, computerUse
}

public struct Account: Codable, Sendable, Identifiable, Hashable {
    public var id: AccountID
    public var harnessID: HarnessID
    public var label: String
    /// Per-account config dir (CLAUDE_CONFIG_DIR, XDG dirs, ...). Nil means the harness default.
    public var configDir: String?
    public var colorHex: String
    /// The short window (5 hours for Claude).
    public var usage: UsageSnapshot?
    /// The weekly window, when the harness reports one.
    public var weeklyUsage: UsageSnapshot?
    /// Who issued the login. Nil on accounts saved before providers existed; read `effectiveProvider`.
    public var provider: AccountProvider?
    /// Subscription or API key. Nil on older accounts; read `effectiveAuth`.
    public var auth: AccountAuth?

    public init(id: AccountID = UUID().uuidString, harnessID: HarnessID, label: String,
                configDir: String? = nil, colorHex: String = "#D97757", usage: UsageSnapshot? = nil,
                weeklyUsage: UsageSnapshot? = nil, provider: AccountProvider? = nil, auth: AccountAuth? = nil) {
        self.provider = provider; self.auth = auth
        self.id = id; self.harnessID = harnessID; self.label = label
        self.configDir = configDir; self.colorHex = colorHex; self.usage = usage
        self.weeklyUsage = weeklyUsage
    }
}

public struct UsageSnapshot: Codable, Sendable, Hashable {
    public var windowLabel: String      // "5h", "weekly"
    public var fraction: Double?        // 0...1, nil when unknown
    public var resetsAt: Date?
    public var updatedAt: Date

    public init(windowLabel: String, fraction: Double?, resetsAt: Date? = nil, updatedAt: Date = .now) {
        self.windowLabel = windowLabel; self.fraction = fraction
        self.resetsAt = resetsAt; self.updatedAt = updatedAt
    }
}

public enum SessionState: String, Codable, Sendable, CaseIterable {
    case starting
    /// Launched and waiting for its first prompt.
    case ready
    case working
    case needsInput
    case waitingForResources   // held by admission control (RAM, build lock, device lease)
    case done
    case error
    case rateLimited
    case parked
    case exited

    /// A state this build doesn't know (sent by a newer daemon) decodes as `.working`, so one new
    /// state never makes a whole session list unreadable on an older phone.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SessionState(rawValue: raw) ?? .working
    }
}

public struct Session: Codable, Sendable, Identifiable, Hashable {
    public var id: SessionID
    public var projectID: ProjectID
    public var harnessID: HarnessID
    public var accountID: AccountID?
    public var title: String
    public var cwd: String
    public var state: SessionState
    public var lastMessage: String?
    public var startedAt: Date
    public var updatedAt: Date
    public var pid: Int32?
    /// Resident memory of the agent's process tree, bytes. Filled by the daemon.
    public var residentBytes: UInt64?
    public var tools: [ToolKind]
    /// Nil means `.worker`.
    public var role: SessionRole?
    public var worktree: WorktreeInfo?
    public var changes: ChangeSummary?
    public var pr: PRStatus?
    public var metrics: SessionMetrics?
    /// The board task this session is working on.
    public var taskID: TaskID?
    /// What the harness says it is doing right now (OSC 7501 `msg`, last tool), one line.
    public var activity: String?
    /// Why the process ended. Nil while it runs.
    public var endReason: EndReason?
    /// The daemon holds the harness's own conversation id, so `.resumeSession` brings the
    /// conversation back (Claude `--resume`, OpenCode `--session`). Otherwise it starts fresh.
    public var canResumeConversation: Bool?
    /// Terminal output from earlier runs is saved on disk and replays on attach after the process ends.
    public var hasSavedOutput: Bool?
    /// How many times this tab's process has started (nil is 1). Clients re-attach when it changes.
    public var runs: Int?
    /// Harness version the running process started with.
    public var harnessVersion: String?
    /// A newer version of the harness is installed; the process picks it up when restarted.
    public var updateWaiting: Bool?
    /// A restart was requested and will happen the next time the agent is idle.
    public var restartPending: Bool?
    /// Model chosen for this agent (passed at launch). Nil: the harness default. What the harness
    /// reports it is actually running is `metrics?.model`.
    public var model: String?
    /// Effort chosen for this agent. Nil: the harness default.
    public var effort: String?
    /// Chat mode: the harness runs headless under a chat driver (stream-json, app-server, ACP or RPC) and
    /// the Reader is its main view. True: chat. False: terminal, by the user's choice. Nil: terminal.
    public var chatMode: Bool?
    /// The session's account is at its usage limit: JoinerCode holds its own messages to the agent
    /// (digests, other agents' messages) until then. Nil when not limited. Older clients ignore it.
    public var usageLimit: UsageLimitHold?
    /// Where `title` came from. Nil: older daemons, or the default name. `.owner` pins it: the daemon
    /// never names it automatically again until the owner turns automatic naming back on.
    public var titleSource: TitleSource?
    /// Names it had before, newest first (a few at most), so peers can still address it by an old name.
    public var formerTitles: [String]?
    /// What the chat driver behind this session can do. Nil from older daemons and for terminal
    /// sessions: clients then assume the old behaviour.
    public var driverCapabilities: SessionDriverCapabilities?
    /// Share of the last turn's input tokens served from the prompt cache, 0...1. Nil when unknown.
    public var cacheHitRate: Double?
    /// Messages the daemon holds for this session until its turn ends (or sends into it, for steers).
    /// Nil from older daemons and when there are none.
    public var queuedMessages: [QueuedUserMessage]?
    /// The permission mode the agent runs in now (one of `driverCapabilities.permissionModes`). Nil when
    /// the harness has none or an older daemon.
    public var permissionMode: String?
    /// Chat mode: background shell commands and subagents the agent started, running and recently
    /// ended. Nil when there are none, from older daemons and for terminal sessions.
    public var backgroundTasks: [SessionBackgroundTask]?

    /// Distinct per process run, for keying terminal surfaces.
    public var runKey: String { id + "#" + String(runs ?? 1) }

    public var isCoordinator: Bool { role == .coordinator }

    /// The name to show. A coordinator is always "Coordinator", as the Mac shows it, whatever its stored
    /// title says (an accidental rename once left one called "upda" on the phones only).
    public var displayTitle: String { isCoordinator ? "Coordinator" : title }

    public init(id: SessionID = UUID().uuidString, projectID: ProjectID, harnessID: HarnessID,
                accountID: AccountID? = nil, title: String, cwd: String, state: SessionState = .starting,
                lastMessage: String? = nil, startedAt: Date = .now, updatedAt: Date = .now,
                pid: Int32? = nil, residentBytes: UInt64? = nil, tools: [ToolKind] = [],
                role: SessionRole? = nil, worktree: WorktreeInfo? = nil, changes: ChangeSummary? = nil,
                pr: PRStatus? = nil, metrics: SessionMetrics? = nil, taskID: TaskID? = nil, activity: String? = nil) {
        self.id = id; self.projectID = projectID; self.harnessID = harnessID; self.accountID = accountID
        self.title = title; self.cwd = cwd; self.state = state; self.lastMessage = lastMessage
        self.startedAt = startedAt; self.updatedAt = updatedAt; self.pid = pid
        self.residentBytes = residentBytes; self.tools = tools
        self.role = role; self.worktree = worktree; self.changes = changes; self.pr = pr
        self.metrics = metrics; self.taskID = taskID; self.activity = activity
    }
}

/// Who named an agent.
public enum TitleSource: String, Codable, Sendable {
    /// A small model named it from what it is doing; the daemon keeps it current.
    case auto
    /// The owner named it (renamed it, or gave the name at start). Pinned.
    case owner
    /// The coordinator named it when it spawned it. Automatic naming may replace it.
    case spawn

    /// A source this build doesn't know decodes as `.owner`, so a newer daemon's value never makes a
    /// session unreadable and never invites an overwrite.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TitleSource(rawValue: raw) ?? .owner
    }
}

/// An account at its usage limit, as one of its sessions sees it. What the user types still goes through.
public struct UsageLimitHold: Codable, Sendable, Hashable {
    public var since: Date
    /// When the limit resets, from the account's usage windows. Nil when unknown.
    public var resetsAt: Date?
    /// With no known reset: when JoinerCode next tries to deliver what it holds.
    public var retryAt: Date?

    public init(since: Date, resetsAt: Date? = nil, retryAt: Date? = nil) {
        self.since = since; self.resetsAt = resetsAt; self.retryAt = retryAt
    }

    /// The reset when known, else the next try.
    public var until: Date? { resetsAt ?? retryAt }
}

public enum EndReason: String, Codable, Sendable {
    /// The daemon (or the Mac) stopped while the agent was running. Opening the tab resumes it.
    case interrupted
    /// The user stopped it.
    case stopped
    /// The agent's process ended on its own (`/exit`, a crash).
    case exited
}

public enum AttentionKind: String, Codable, Sendable {
    case permission, question, idle, error, limit, resources
}

/// What choosing an option means, so every client maps Allow and Deny the same way instead of
/// guessing from labels or position.
public enum AttentionOptionRole: String, Codable, Sendable {
    /// Lets this one request through.
    case allow
    /// Lets it through and stops asking ("Yes, don't ask again"). A standing approval.
    case allowAlways
    /// Refuses the request.
    case deny
    /// Anything else (a choice in a question).
    case other

    /// A role this build doesn't know decodes as `.other`, never as an allow or a deny.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AttentionOptionRole(rawValue: raw) ?? .other
    }
}

public struct AttentionOption: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    /// Bytes to write to the agent's PTY when chosen (e.g. "1", "\r", "\u{1b}").
    public var keystrokes: String
    public var isPrimary: Bool
    /// Nil from older daemons. Clients pick Allow and Deny with `Attention.allowOption` and
    /// `Attention.denyOption`, never by position.
    public var role: AttentionOptionRole?

    public init(id: String, label: String, keystrokes: String, isPrimary: Bool = false, role: AttentionOptionRole? = nil) {
        self.id = id; self.label = label; self.keystrokes = keystrokes; self.isPrimary = isPrimary; self.role = role
    }
}

public struct Attention: Codable, Sendable, Identifiable, Hashable {
    public var id: AttentionID
    public var sessionID: SessionID
    public var kind: AttentionKind
    public var title: String
    public var detail: String?
    public var options: [AttentionOption]
    /// True when a free-text answer is accepted.
    public var acceptsText: Bool
    public var createdAt: Date
    /// Incremented on change; answers carry it so a stale answer (phone vs Mac race) is rejected.
    public var version: Int
    /// For permissions: whether Allow is safe from the lock screen. Nil is unknown (treated as high).
    public var risk: AttentionRisk?
    /// Set on cards the harness's permission hook raised: what is being asked, in parts. Their answer
    /// goes back through the hook. Nil on every other card and from older daemons.
    public var request: AttentionRequest?
    /// Whether a chat card can still be answered on the agent's live channel: "live", "message" (answer
    /// goes as a chat message) or "notResumable". Read it with `responseMode`. Nil from older daemons
    /// and on cards with no live channel.
    public var responseCapability: String?
    /// The plan an `ExitPlanMode` card asks to approve, as Markdown. Nil on every other card.
    public var planMarkdown: String?
    /// Set on the card the daemon raises when a chat session fails (kind `error`, the session `exited`).
    /// Its options are `ChatFailure.retryOption`, `.terminalOption` and `.dismissOption`. Nil on every
    /// other card and from older daemons.
    public var failure: ChatFailure?
    /// A saved page to look at before answering (`ask_user` with `pageId`), and its title. Open it with
    /// `Command.readPage`. Nil on most cards and from older daemons.
    public var pageID: String?
    public var pageTitle: String?

    public init(id: AttentionID = UUID().uuidString, sessionID: SessionID, kind: AttentionKind,
                title: String, detail: String? = nil, options: [AttentionOption] = [],
                acceptsText: Bool = false, createdAt: Date = .now, version: Int = 1) {
        self.id = id; self.sessionID = sessionID; self.kind = kind; self.title = title
        self.detail = detail; self.options = options; self.acceptsText = acceptsText
        self.createdAt = createdAt; self.version = version
    }
}

/// Why a chat session failed. Carried by its failure card (`Attention.failure`).
public struct ChatFailure: Codable, Sendable, Hashable {
    /// One of the `kind` constants below. A client that meets a kind it doesn't know shows a plain
    /// failure card.
    public var kind: String
    /// The account a login failure belongs to. One card covers every session waiting on it.
    public var accountID: AccountID?
    /// More about it: the end of the agent's error output, or how many agents are waiting.
    public var detail: String?

    public init(kind: String, accountID: AccountID? = nil, detail: String? = nil) {
        self.kind = kind; self.accountID = accountID; self.detail = detail
    }

    /// Not logged in. Clients offer their login flow.
    public static let auth = "auth"
    /// The model was refused. Clients offer the model picker.
    public static let model = "model"
    /// The agent did not start.
    public static let startFailed = "startFailed"
    /// The agent stopped mid-turn, twice in a short time.
    public static let crashed = "crashed"
    public static let kinds = [auth, model, startFailed, crashed]

    /// Option ids on a failure card, sent with role `other` and answered with `Command.answer`.
    public static let retryOption = "retry"
    public static let terminalOption = "terminal"
    public static let dismissOption = "dismiss"
}

public extension Attention {
    /// A card that marks a failed chat session.
    var isFailure: Bool { failure != nil }
}

// The one place that decides which option is Allow and which is Deny. The Mac app, the iPhone app,
// the notification extension and push payloads all use these. A wrong pick here answers a permission
// prompt the opposite way, so when nothing is clearly a deny (or an allow) the answer is nil and the
// caller opens the session instead of answering.
public extension Attention {
    /// The option that refuses a permission. By role when the daemon sent roles. From older daemons:
    /// a non-primary option whose id is a known deny id or whose keystroke is Esc. Never "the first
    /// option that isn't primary": that one is usually "Yes, don't ask again".
    var denyOption: AttentionOption? {
        guard kind == .permission else { return nil }
        if options.contains(where: { $0.role != nil }) {
            return options.first { $0.role == .deny }
        }
        let denyIDs: Set<String> = ["no", "deny", "reject"]
        return options.first { !$0.isPrimary && (denyIDs.contains($0.id.lowercased()) || $0.keystrokes == "\u{1b}") }
    }

    /// The option that allows this one request. By role when the daemon sent roles, otherwise the
    /// primary option. Never falls back to "the first option".
    var allowOption: AttentionOption? {
        guard kind == .permission else { return nil }
        if options.contains(where: { $0.role != nil }) {
            return options.first { $0.role == .allow }
        }
        return options.first { $0.isPrimary }
    }

    /// True when choosing `option` grants something (once or for good), so it needs whatever
    /// confirmation an allow needs. Unknown options count as allowing.
    func isAllowing(_ option: AttentionOption) -> Bool {
        guard kind == .permission else { return false }
        if let role = option.role { return role != .deny }
        return option.id != denyOption?.id
    }
}

// MARK: Harnesses

public enum StatusStrategy: String, Codable, Sendable {
    case hooks        // harness calls `joiner hook` (Claude Code)
    case eventStream  // harness exposes an event API (OpenCode SSE, Pi RPC)
    case heuristic    // screen model + output quiescence
}

/// A model an agent can be started with: the id passed to the harness and a short label.
public struct ModelChoice: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public init(id: String, label: String) { self.id = id; self.label = label }

    /// The listed model a loose name means: the id or label itself (any case), else the one listed id
    /// that holds every word of it ("astra-6.3" or "Astra 6.3" is "gpt-6.3-astra"). Nil when none or
    /// several match.
    public static func resolve(_ name: String, in models: [ModelChoice]) -> ModelChoice? {
        let n = name.lowercased()
        if let exact = models.first(where: { $0.id.lowercased() == n || $0.label.lowercased() == n }) { return exact }
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().split(whereSeparator: { " -_/:".contains($0) }).map(String.init))
        }
        let want = words(name)
        guard !want.isEmpty else { return nil }
        let hits = models.filter { want.isSubset(of: words($0.id)) }
        return hits.count == 1 ? hits[0] : nil
    }

    /// Model ids reach a command line, so only plain ids pass: no leading dash, no spaces.
    public static func isValidID(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 120, s.first != "-" else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || "._/:@-[]".contains($0) }
    }
}

public struct HarnessInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: HarnessID
    public var displayName: String
    public var glyph: String
    public var colorHex: String
    public var installed: Bool
    public var installedVersion: String?
    public var latestVersion: String?
    public var lastCheckedAt: Date?
    public var statusStrategy: StatusStrategy
    public var supportsAccounts: Bool
    /// Models the harness can be started with. Nil or empty: it has no model option.
    public var models: [ModelChoice]?
    /// Effort levels, lowest first. Nil or empty: it has no effort option.
    public var effortLevels: [String]?
    /// The daemon updates this harness on its own when a new version is out (Settings > Agents).
    /// Nil from older daemons and when off.
    public var autoUpdate: Bool?
    /// Where an update stands: queued behind working agents, running, or failed. Nil: nothing pending.
    public var updateState: HarnessUpdateState?
    /// One line about the update: why it waits, or why it failed.
    public var updateNote: String?
    /// How this install updates ("npm", "brew", "self"). Nil when unknown.
    public var updateMethod: String?
    /// Global model, effort and compaction defaults per role (Settings > Agents). Nil: none set.
    public var launchDefaults: HarnessLaunchDefaults?
    /// The chat driver this harness runs under in chat mode: `claudePipe`, `codexStdio`, `acp` or `piRPC`.
    /// Nil: terminal only, or an older daemon.
    public var chatDriver: String?
    /// New sessions of this harness start in chat, after the owner's `startIn` choices. Nil from older
    /// daemons (see `DaemonFeature.chatFirst`).
    public var startsInChat: Bool?
    /// It can be a project's coordinator (`CoordinatorHarness`). Nil from older daemons: only Claude Code can.
    public var canCoordinate: Bool?

    public var updateAvailable: Bool {
        guard let installedVersion, let latestVersion else { return false }
        return Self.compareVersions(installedVersion, latestVersion) == .orderedAscending
    }

    /// Numeric dotted-version comparison ("1.10.0" > "1.9.2"). A leading "v" and any suffix after
    /// the numeric part ("-beta.1") are ignored; missing components count as 0.
    public static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        func parts(_ s: String) -> [Int] {
            var t = Substring(s.trimmingCharacters(in: .whitespaces))
            if t.first == "v" || t.first == "V" { t = t.dropFirst() }
            let numeric = t.prefix { $0.isNumber || $0 == "." }
            return numeric.split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        // Equal numeric parts: order builds such as "0.0.0-beta-19242" by their trailing build number.
        func build(_ s: String) -> Int? {
            let digits = s.reversed().prefix { $0.isNumber }
            return digits.isEmpty ? nil : Int(String(digits.reversed()))
        }
        if a.contains("-"), b.contains("-"), let l = build(a), let r = build(b), l != r {
            return l < r ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    public init(id: HarnessID, displayName: String, glyph: String, colorHex: String,
                installed: Bool = false, installedVersion: String? = nil, latestVersion: String? = nil,
                lastCheckedAt: Date? = nil, statusStrategy: StatusStrategy, supportsAccounts: Bool) {
        self.id = id; self.displayName = displayName; self.glyph = glyph; self.colorHex = colorHex
        self.installed = installed; self.installedVersion = installedVersion
        self.latestVersion = latestVersion; self.lastCheckedAt = lastCheckedAt
        self.statusStrategy = statusStrategy; self.supportsAccounts = supportsAccounts
    }
}

// MARK: System resources and admission control

public enum MemoryPressure: String, Codable, Sendable { case normal, warning, critical }
public enum ThermalLevel: String, Codable, Sendable { case nominal, fair, serious, critical }
public enum DevicePlatform: String, Codable, Sendable { case ios, android }

public struct DeviceLease: Codable, Sendable, Hashable, Identifiable {
    public var id: String            // simulator UDID or emulator serial
    public var platform: DevicePlatform
    public var name: String
    public var holderSessionID: SessionID?
    public var since: Date
    /// Last orientation JoinerCode set (nil: portrait, as booted). Screenshots already come out
    /// upright, so this is for knowing where the next quarter turn goes.
    public var orientation: DeviceOrientation?
    /// Last hinge angle JoinerCode set on a folding phone, in degrees (nil: as booted, closed).
    public var hingeAngle: Double?
    /// A simulator's services: "slim" (simslim turned the unneeded ones off) or "stock". Nil when unknown
    /// (no simslim, an emulator, or an older daemon). Only in snapshots, never saved with the lease.
    public var simMode: String?
    /// Of a slim simulator, the simslim categories left on (push and StoreKit live in "store", ...).
    public var keptCategories: [String]?
    /// The device's memory footprint at its last measurement, and when that was.
    public var memoryBytes: UInt64?
    public var memoryMeasuredAt: Date?

    public init(id: String, platform: DevicePlatform, name: String, holderSessionID: SessionID? = nil, since: Date = .now,
                orientation: DeviceOrientation? = nil, hingeAngle: Double? = nil, simMode: String? = nil,
                keptCategories: [String]? = nil, memoryBytes: UInt64? = nil, memoryMeasuredAt: Date? = nil) {
        self.id = id; self.platform = platform; self.name = name
        self.holderSessionID = holderSessionID; self.since = since; self.orientation = orientation
        self.hingeAngle = hingeAngle
        self.simMode = simMode; self.keptCategories = keptCategories
        self.memoryBytes = memoryBytes; self.memoryMeasuredAt = memoryMeasuredAt
    }
}

extension DeviceLease {
    /// The name of the other Mac this simulator runs on (its id is `<host>/<udid>`), nil for a device here.
    public var remoteHost: String? { Self.remoteHost(id: id) }

    public static func remoteHost(id: String) -> String? {
        guard let slash = id.firstIndex(of: "/"), slash != id.startIndex,
              UUID(uuidString: String(id[id.index(after: slash)...])) != nil else { return nil }
        return String(id[..<slash])
    }
}

/// How far a folding phone (the iPhone Duo) is open. Closed shows the outer screen; open, the inner one.
public enum FoldPose: String, Codable, Sendable, CaseIterable {
    case closed, partiallyOpen, open

    public var hingeDegrees: Double {
        switch self {
        case .closed: 0
        case .partiallyOpen: 90
        case .open: 180
        }
    }

    public init(hingeDegrees d: Double) {
        self = d < 30 ? .closed : d > 150 ? .open : .partiallyOpen
    }
}

/// How a device is held. Raw values are what `devicectl device orientation set` takes.
public enum DeviceOrientation: String, Codable, Sendable, CaseIterable {
    case portrait, landscapeLeft, landscapeRight, portraitUpsideDown

    /// The next orientation turning the device a quarter to the right (clockwise) or left.
    public func rotated(clockwise: Bool) -> DeviceOrientation {
        let order: [DeviceOrientation] = [.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight]
        let i = order.firstIndex(of: self) ?? 0
        return order[(i + (clockwise ? 1 : 3)) % 4]
    }
}

/// What the owner does to a job from the build queue (`Command.heavyJobAction`).
public enum HeavyJobAction: String, Codable, Sendable {
    /// A running job: end its processes and free its slot.
    case stop
    /// A queued job: take it out of the line.
    case remove
    /// A queued job: run it next (nothing goes ahead of it), or move it one place, or to the end.
    case moveTop, moveUp, moveDown, moveBottom
}

public enum HeavyJobKind: String, Codable, Sendable {
    case xcodebuild, gradle, ffmpeg, archive, swiftBuild, mlInference, other
}

public struct HeavyJob: Codable, Sendable, Hashable, Identifiable {
    public enum Phase: String, Codable, Sendable { case running, queued }
    public var id: String
    public var kind: HeavyJobKind
    public var command: String
    public var sessionID: SessionID?
    public var pid: Int32?
    public var phase: Phase
    public var startedAt: Date
    /// How long the holder said it would take (heavy_job_begin expected_minutes).
    public var expectedMinutes: Int?
    /// How much of the shared build pool the job takes. Nil from older daemons.
    public var weight: HeavyJobWeight?
    /// Memory set aside for the job while it runs (or will be, once admitted). Nil from older daemons.
    public var reservedBytes: UInt64?
    /// How long jobs like this one usually run (its own estimate, else past runs). Nil when unknown.
    public var typicalSeconds: Double?
    /// Queued: when it is expected to start, from what the jobs ahead have left. A lower bound when
    /// `estimateUnknownJobs` is above zero. Stays put while nothing changes, so clients count down to it.
    public var estimatedStartAt: Date?
    /// Queued: jobs ahead (or running) that give no estimate.
    public var estimateUnknownJobs: Int?
    /// Queued: why it isn't running yet, in plain words ("Waiting for memory: needs about 4 GB").
    public var waitReason: String?
    /// Running: it went alongside a full pool because it is short and light.
    public var rodeAlong: Bool?
    /// Running: minutes it has used no CPU, once it looks stuck. Nil while it works and from older daemons.
    public var stuckMinutes: Int? = nil

    public init(id: String = UUID().uuidString, kind: HeavyJobKind, command: String,
                sessionID: SessionID? = nil, pid: Int32? = nil, phase: Phase, startedAt: Date = .now, expectedMinutes: Int? = nil,
                weight: HeavyJobWeight? = nil, reservedBytes: UInt64? = nil, typicalSeconds: Double? = nil,
                estimatedStartAt: Date? = nil, estimateUnknownJobs: Int? = nil, waitReason: String? = nil, rodeAlong: Bool? = nil) {
        self.id = id; self.kind = kind; self.command = command; self.sessionID = sessionID
        self.pid = pid; self.phase = phase; self.startedAt = startedAt; self.expectedMinutes = expectedMinutes
        self.weight = weight; self.reservedBytes = reservedBytes; self.typicalSeconds = typicalSeconds
        self.estimatedStartAt = estimatedStartAt; self.estimateUnknownJobs = estimateUnknownJobs
        self.waitReason = waitReason; self.rodeAlong = rodeAlong
    }
}

/// How much of the build pool a heavy job takes. `light`: a SwiftPM target build, a filtered test, a
/// typecheck. `standard`: an xcodebuild build or test, a whole-package build. `exclusive`: runs alone
/// (archives, Gradle, ffmpeg, local ML).
public enum HeavyJobWeight: String, Codable, Sendable, CaseIterable {
    case light, standard, exclusive
}

/// How heavy jobs share the Mac. `strict`: one at a time. `shared`: up to the policy's limit at once
/// while memory allows, exclusive jobs alone.
public enum HeavyJobMode: String, Codable, Sendable, CaseIterable {
    case strict, shared
}

/// A heavy job that finished recently, for the build queue's history.
public struct FinishedHeavyJob: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: HeavyJobKind
    public var command: String
    public var sessionID: SessionID?
    public var startedAt: Date
    public var endedAt: Date
    /// How long it waited in line before it ran, when it waited.
    public var waitedSeconds: Double?
    public var weight: HeavyJobWeight?

    public init(id: String, kind: HeavyJobKind, command: String, sessionID: SessionID? = nil, startedAt: Date, endedAt: Date,
                waitedSeconds: Double? = nil, weight: HeavyJobWeight? = nil) {
        self.id = id; self.kind = kind; self.command = command; self.sessionID = sessionID
        self.startedAt = startedAt; self.endedAt = endedAt; self.waitedSeconds = waitedSeconds; self.weight = weight
    }

    public var seconds: TimeInterval { endedAt.timeIntervalSince(startedAt) }
}

public struct AdmissionVerdict: Codable, Sendable, Hashable {
    public enum Level: String, Codable, Sendable { case go, caution, hold }
    public var level: Level
    /// Human readable, also shown to agents: "RAM 21.3 of 24 GB, wait for gradle to finish".
    public var reasons: [String]

    public init(level: Level, reasons: [String] = []) { self.level = level; self.reasons = reasons }
}

public struct SystemSnapshot: Codable, Sendable, Hashable {
    public var timestamp: Date
    public var memoryTotalBytes: UInt64
    public var memoryUsedBytes: UInt64
    public var memoryPressure: MemoryPressure
    public var swapUsedBytes: UInt64
    public var cpuUsage: Double            // 0...1 across all cores
    public var loadAverage1m: Double
    public var thermal: ThermalLevel
    public var diskFreeBytes: UInt64
    public var devices: [DeviceLease]
    public var maxDevices: Int
    public var heavyJobs: [HeavyJob]
    public var verdict: AdmissionVerdict
    /// When the Mac last booted, so a client can show uptime without a value that changes every tick.
    /// Nil from older daemons.
    public var bootedAt: Date?
    /// Size of the boot volume, for drawing free space against. Nil from older daemons.
    public var diskTotalBytes: UInt64?
    /// Whether simslim is installed (slim simulators and the memory-aware device cap). Nil from older daemons.
    public var simslimInstalled: Bool?
    /// With simslim: the memory the booted devices use and the budget more devices are admitted against.
    public var devicesMemoryBytes: UInt64?
    public var deviceMemoryBudgetBytes: UInt64?
    /// Heavy jobs that ended recently, newest first. Nil from older daemons.
    public var recentHeavyJobs: [FinishedHeavyJob]?

    public init(timestamp: Date = .now, memoryTotalBytes: UInt64, memoryUsedBytes: UInt64,
                memoryPressure: MemoryPressure, swapUsedBytes: UInt64, cpuUsage: Double,
                loadAverage1m: Double, thermal: ThermalLevel, diskFreeBytes: UInt64,
                devices: [DeviceLease], maxDevices: Int, heavyJobs: [HeavyJob], verdict: AdmissionVerdict,
                bootedAt: Date? = nil, diskTotalBytes: UInt64? = nil) {
        self.timestamp = timestamp; self.memoryTotalBytes = memoryTotalBytes
        self.memoryUsedBytes = memoryUsedBytes; self.memoryPressure = memoryPressure
        self.swapUsedBytes = swapUsedBytes; self.cpuUsage = cpuUsage; self.loadAverage1m = loadAverage1m
        self.thermal = thermal; self.diskFreeBytes = diskFreeBytes; self.devices = devices
        self.maxDevices = maxDevices; self.heavyJobs = heavyJobs; self.verdict = verdict
        self.bootedAt = bootedAt; self.diskTotalBytes = diskTotalBytes
    }
}

extension Project {
    /// The built-in project for one-off agents that belong to no code project (tidying a drive, a quick
    /// question). The daemon makes it on the first `newSession` that names it. Its agents start in
    /// `generalFolderName` under home, never get a worktree, and never a coordinator.
    public static let generalID: ProjectID = "joinercode-general"
    public static let generalName = "General"
    public static let generalFolderName = "JoinerCode General"
    public var isGeneral: Bool { id == Self.generalID }
}
