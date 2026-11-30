import Foundation

// v2 wire types: coordination (board, file claims, peer messages, proposals), per-session
// workspace and metrics, review, and instruction files. Every field added to an existing
// persisted type is optional so older state files still decode.

public typealias TaskID = String
public typealias ProposalID = String

// MARK: Roles and workspace

public enum SessionRole: String, Codable, Sendable {
    /// Writes code. The default.
    case worker
    /// Plans, delegates and proposes. Cannot edit files.
    case coordinator
}

/// The git worktree a session runs in, when it has its own.
public struct WorktreeInfo: Codable, Sendable, Hashable {
    public var path: String
    public var branch: String
    /// What the branch started from (`origin/main`, a commit).
    public var baseRef: String
    public var createdAt: Date

    public init(path: String, branch: String, baseRef: String, createdAt: Date = .now) {
        self.path = path; self.branch = branch; self.baseRef = baseRef; self.createdAt = createdAt
    }
}

/// Totals of the session's uncommitted plus committed changes against its base.
public struct ChangeSummary: Codable, Sendable, Hashable {
    public var filesChanged: Int
    public var insertions: Int
    public var deletions: Int

    public init(filesChanged: Int, insertions: Int, deletions: Int) {
        self.filesChanged = filesChanged; self.insertions = insertions; self.deletions = deletions
    }
}

public enum PRState: String, Codable, Sendable { case draft, open, merged, closed }

public struct PRStatus: Codable, Sendable, Hashable {
    public var number: Int
    public var url: String
    public var state: PRState
    public var checksPassed: Int
    public var checksTotal: Int
    /// Names of failing checks.
    public var failing: [String]
    public var autoMerge: Bool
    public var updatedAt: Date
    /// `APPROVED`, `CHANGES_REQUESTED` or `REVIEW_REQUIRED` from GitHub. Nil when unknown.
    public var reviewDecision: String?
    /// Reviews plus conversation comments on the PR, for "send review comments to the agent".
    public var reviewCount: Int?
    /// `MERGEABLE`, `CONFLICTING` or `UNKNOWN` from GitHub. Nil when unknown.
    public var mergeable: String?
    /// Checks still running.
    public var checksPending: Int?

    public init(number: Int, url: String, state: PRState, checksPassed: Int = 0, checksTotal: Int = 0,
                failing: [String] = [], autoMerge: Bool = false, updatedAt: Date = .now,
                reviewDecision: String? = nil, reviewCount: Int? = nil, mergeable: String? = nil, checksPending: Int? = nil) {
        self.number = number; self.url = url; self.state = state; self.checksPassed = checksPassed
        self.checksTotal = checksTotal; self.failing = failing; self.autoMerge = autoMerge; self.updatedAt = updatedAt
        self.reviewDecision = reviewDecision; self.reviewCount = reviewCount; self.mergeable = mergeable
        self.checksPending = checksPending
    }

    /// Every check finished and passed (and there is at least one).
    public var isGreen: Bool { checksTotal > 0 && failing.isEmpty && checksPassed == checksTotal && (checksPending ?? 0) == 0 }
}

/// Per-project pull request behavior. Every field is optional; nil means the default noted on it.
public struct ProjectPRSettings: Codable, Sendable, Hashable {
    /// When checks fail, send the failing job's log tail to the agent without asking. Nil: off (the app offers it).
    public var autoFixChecks: Bool?
    /// Merge (squash) as soon as every check passes. Nil: off.
    public var autoMergeWhenGreen: Bool?
    /// After the PR merges: stop the agent, remove its clean worktree and close the tab. Nil: on.
    public var archiveAfterMerge: Bool?

    public static let defaultCoordinatorDailyTokens = 4_000_000

    public init(autoFixChecks: Bool? = nil, autoMergeWhenGreen: Bool? = nil, archiveAfterMerge: Bool? = nil) {
        self.autoFixChecks = autoFixChecks; self.autoMergeWhenGreen = autoMergeWhenGreen; self.archiveAfterMerge = archiveAfterMerge
    }
}

// MARK: Metrics

public struct CompactionEvent: Codable, Sendable, Hashable {
    public enum Trigger: String, Codable, Sendable { case auto, manual, idle }
    public var at: Date
    public var trigger: Trigger
    public var beforePercent: Double?
    public var afterPercent: Double?

    public init(at: Date = .now, trigger: Trigger, beforePercent: Double? = nil, afterPercent: Double? = nil) {
        self.at = at; self.trigger = trigger; self.beforePercent = beforePercent; self.afterPercent = afterPercent
    }
}

/// Live context, cache and cost numbers for one session. Claude fills it from the statusLine
/// feed and compaction hooks; other harnesses fill what they can.
public struct SessionMetrics: Codable, Sendable, Hashable {
    public var model: String?
    public var effort: String?
    /// 0...100.
    public var contextPercent: Double?
    public var contextTokens: Int?
    public var contextWindow: Int?
    /// Share of the last request's input served from cache, 0...100.
    public var cacheHitPercent: Double?
    public var lastRequestAt: Date?
    /// Prompt cache lifetime in seconds (3600 on subscriptions, 300 on API keys).
    public var cacheTTLSeconds: Int?
    public var costUSD: Double?
    public var linesAdded: Int?
    public var linesRemoved: Int?
    public var compactions: [CompactionEvent]

    public init(model: String? = nil, effort: String? = nil, contextPercent: Double? = nil, contextTokens: Int? = nil,
                contextWindow: Int? = nil, cacheHitPercent: Double? = nil, lastRequestAt: Date? = nil,
                cacheTTLSeconds: Int? = nil, costUSD: Double? = nil, linesAdded: Int? = nil,
                linesRemoved: Int? = nil, compactions: [CompactionEvent] = []) {
        self.model = model; self.effort = effort; self.contextPercent = contextPercent
        self.contextTokens = contextTokens; self.contextWindow = contextWindow; self.cacheHitPercent = cacheHitPercent
        self.lastRequestAt = lastRequestAt; self.cacheTTLSeconds = cacheTTLSeconds; self.costUSD = costUSD
        self.linesAdded = linesAdded; self.linesRemoved = linesRemoved; self.compactions = compactions
    }
}

// MARK: Board

public enum TaskStatus: String, Codable, Sendable, CaseIterable {
    case pending, inProgress, review, done
}

public struct BoardTask: Codable, Sendable, Identifiable, Hashable {
    public var id: TaskID
    public var projectID: ProjectID
    /// Short per-project number shown as #12.
    public var number: Int
    public var title: String
    public var body: String
    public var status: TaskStatus
    /// Tasks that must be done before this one can start.
    public var blockedBy: [TaskID]
    public var assignee: SessionID?
    /// Session that created it; nil means the user.
    public var createdBy: SessionID?
    public var note: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// What the worker (or its scout) found before starting: files with line ranges, how to check,
    /// what done means, risks. Nil until written. Older clients ignore it.
    public var handoff: String?
    /// The last verifier run on this task. While `state == .running` the task's status stays `.review`
    /// (an old client shows it as in review), and new clients show it as verifying (`isVerifying`).
    public var verification: TaskVerification?
    /// Small enough to skip the scout handoff and the verifier. Nil means no.
    public var trivial: Bool?

    public init(id: TaskID = UUID().uuidString, projectID: ProjectID, number: Int, title: String, body: String = "",
                status: TaskStatus = .pending, blockedBy: [TaskID] = [], assignee: SessionID? = nil,
                createdBy: SessionID? = nil, note: String? = nil, createdAt: Date = .now, updatedAt: Date = .now,
                handoff: String? = nil, verification: TaskVerification? = nil, trivial: Bool? = nil) {
        self.id = id; self.projectID = projectID; self.number = number; self.title = title; self.body = body
        self.status = status; self.blockedBy = blockedBy; self.assignee = assignee; self.createdBy = createdBy
        self.note = note; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.handoff = handoff; self.verification = verification; self.trivial = trivial
    }

    /// In review while a verifier checks it.
    public var isVerifying: Bool { status == .review && verification?.state == .running }
}

/// A verifier's check of a finished task: a read-only run on another model that reads the diff, runs
/// the tests and answers pass or fail.
public struct TaskVerification: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        case running, passed, failed
        /// The verifier could not run or gave no verdict; the task waits in review for a person.
        case error
    }
    public var state: State
    /// Failed verdicts so far on this task. After two the coordinator decides.
    public var failures: Int
    /// The last failed verdict's problems, or why the run did not finish.
    public var problems: [String]
    /// Which verifier ran, for display ("Codex", "Claude sonnet").
    public var verifier: String?
    public var updatedAt: Date
    /// What the verifier said about how it judged ("no tests configured, judged from the code").
    public var note: String?

    public init(state: State, failures: Int = 0, problems: [String] = [], verifier: String? = nil, updatedAt: Date = .now,
                note: String? = nil) {
        self.state = state; self.failures = failures; self.problems = problems; self.verifier = verifier; self.updatedAt = updatedAt
        self.note = note
    }

    enum CodingKeys: String, CodingKey { case state, failures, problems, verifier, updatedAt, note }

    /// Lenient: a state this build does not know reads as `.error`, so a newer daemon's value never
    /// breaks decoding the board.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(State.self, forKey: .state)) ?? .error
        failures = (try? c.decodeIfPresent(Int.self, forKey: .failures)) ?? 0
        problems = (try? c.decodeIfPresent([String].self, forKey: .problems)) ?? []
        verifier = try? c.decodeIfPresent(String.self, forKey: .verifier)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? .distantPast
        note = try? c.decodeIfPresent(String.self, forKey: .note)
    }
}

extension BoardTask {
    /// One line for a task row about its verifier, or nil: "Verifying" while it runs, else the first line
    /// of the first problem of a failed or unfinished check on a task that is not done.
    public var verificationLine: String? {
        guard let v = verification, status != .done else { return nil }
        let first = v.problems.first?.split(separator: "\n").first.map(String.init) ?? ""
        switch v.state {
        case .running: return status == .review ? "Verifying" : nil
        case .failed: return "Verification failed" + (first.isEmpty ? "" : ": " + first)
        case .error: return "Not verified" + (first.isEmpty ? "" : ": " + first)
        case .passed: return nil
        }
    }
}

/// Per-project scout and verifier behavior. Every field is optional; nil means the default noted on it.
public struct ProjectVerificationSettings: Codable, Sendable, Hashable {
    /// Check finished coordinator tasks with a verifier before they count as done. Nil: on.
    public var enabled: Bool?
    /// "claude", "codex" or "auto" (nil): Codex for Claude workers when it is installed, else Claude.
    public var verifier: String?
    /// Model for the verifier. Nil: sonnet for Claude, Codex's own default for Codex.
    public var model: String?
    /// Spawned workers write a scout handoff before non-trivial work. Nil: on.
    public var scoutHandoff: Bool?
    /// Shell command JoinerCode runs in the worker's checkout, in the build slot, before the verifier
    /// reads the work ("swift test", "./gradlew test"). A non-zero exit fails the task without asking
    /// a model. Nil: no command; the verifier judges from the code.
    public var verifyCommand: String?

    public init(enabled: Bool? = nil, verifier: String? = nil, model: String? = nil, scoutHandoff: Bool? = nil,
                verifyCommand: String? = nil) {
        self.enabled = enabled; self.verifier = verifier; self.model = model; self.scoutHandoff = scoutHandoff
        self.verifyCommand = verifyCommand
    }
}

/// A session's lease on paths it is editing. Other sessions get a warning before editing them.
public struct FileClaim: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var projectID: ProjectID
    public var sessionID: SessionID
    /// Glob relative to the project root (`Timer/**`).
    public var pattern: String
    public var expiresAt: Date

    public init(id: String = UUID().uuidString, projectID: ProjectID, sessionID: SessionID, pattern: String, expiresAt: Date) {
        self.id = id; self.projectID = projectID; self.sessionID = sessionID; self.pattern = pattern; self.expiresAt = expiresAt
    }
}

/// Something a coordinator (or any agent) suggests. Nothing happens until the user approves it.
public struct Proposal: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// New work: approving creates the tasks and, if `spawn` is set, starts the agents.
        case idea
        /// Finished work ready to open or merge a PR.
        case ship
        /// An edit to an instruction file (`path` plus `diff`).
        case instructionEdit
        /// A risk or conflict worth a look; approving only dismisses it.
        case notice
    }
    public enum State: String, Codable, Sendable { case open, approved, dismissed }

    public var id: ProposalID
    public var projectID: ProjectID
    public var sessionID: SessionID?
    public var kind: Kind
    public var title: String
    public var body: String
    /// Tasks to create on approval.
    public var tasks: [String]
    /// Agents to start on approval, one per entry (harness id and a prompt).
    public var spawn: [SpawnRequest]
    public var path: String?
    public var diff: String?
    public var state: State
    public var createdAt: Date
    /// On a `.notice`: a worktree with uncommitted changes left behind after its PR merged. Approving
    /// discards those changes and removes it; dismissing keeps it.
    public var worktreeCleanup: WorktreeInfo?

    public init(id: ProposalID = UUID().uuidString, projectID: ProjectID, sessionID: SessionID? = nil, kind: Kind,
                title: String, body: String = "", tasks: [String] = [], spawn: [SpawnRequest] = [],
                path: String? = nil, diff: String? = nil, state: State = .open, createdAt: Date = .now,
                worktreeCleanup: WorktreeInfo? = nil) {
        self.id = id; self.projectID = projectID; self.sessionID = sessionID; self.kind = kind; self.title = title
        self.body = body; self.tasks = tasks; self.spawn = spawn; self.path = path; self.diff = diff
        self.state = state; self.createdAt = createdAt; self.worktreeCleanup = worktreeCleanup
    }
}

public struct SpawnRequest: Codable, Sendable, Hashable {
    public var harnessID: HarnessID
    public var title: String
    public var prompt: String
    public var taskID: TaskID?
    public var useWorktree: Bool
    /// The account the agent runs under. Nil: the project's default, or the one with the most room when
    /// the default is nearly used up (`AccountPicker`).
    public var accountID: AccountID?
    /// Model and effort asked for by `agent_spawn`. Nil: the project's or global default for workers.
    public var model: String?
    public var effort: String?
    /// The worker writes a scout handoff into its task before starting. Nil: no.
    public var scout: Bool?

    public init(harnessID: HarnessID, title: String, prompt: String, taskID: TaskID? = nil, useWorktree: Bool = true,
                accountID: AccountID? = nil, model: String? = nil, effort: String? = nil, scout: Bool? = nil) {
        self.harnessID = harnessID; self.title = title; self.prompt = prompt; self.taskID = taskID; self.useWorktree = useWorktree
        self.accountID = accountID; self.model = model; self.effort = effort; self.scout = scout
    }

    /// A model `agent_spawn` may ask for: a short alias or id of ASCII letters, digits and `._-:/[]`, no
    /// leading dash ("opus", "claude-fable-5[1m]", "openai/gpt-6").
    public static func isValidModel(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 64, s.first != "-" else { return false }
        return s.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || "._-:/[]".contains($0) }
    }
}

// MARK: Review

public enum FileChangeKind: String, Codable, Sendable { case added, modified, deleted, renamed }

public struct FileChange: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public var path: String
    public var oldPath: String?
    public var kind: FileChangeKind
    public var insertions: Int
    public var deletions: Int
    public var binary: Bool

    public init(path: String, oldPath: String? = nil, kind: FileChangeKind, insertions: Int, deletions: Int, binary: Bool = false) {
        self.path = path; self.oldPath = oldPath; self.kind = kind
        self.insertions = insertions; self.deletions = deletions; self.binary = binary
    }
}

public struct ReviewComment: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var path: String
    /// Line in the new file (or the old file when `onOldSide`).
    public var line: Int
    public var onOldSide: Bool
    public var text: String

    public init(id: String = UUID().uuidString, path: String, line: Int, onOldSide: Bool = false, text: String) {
        self.id = id; self.path = path; self.line = line; self.onOldSide = onOldSide; self.text = text
    }
}

public enum PRAction: String, Codable, Sendable {
    case create, refresh, enableAutoMerge, merge, fixChecks
    /// Fetches the PR's reviews and comments with `gh` and sends them to the agent as one message.
    case sendReviewComments
    /// After the PR merged: stops the agent, removes its worktree when clean (asks when not) and closes the tab.
    case archive
}

public enum SessionAction: String, Codable, Sendable {
    /// `/compact` for Claude, the summarize API for OpenCode.
    case compact
    case clear
    /// New session that resumes this one's conversation on a fresh branch of it.
    case fork
    /// New session seeded with a summary of this one.
    case handOff
}

// MARK: Instructions

public enum InstructionScope: String, Codable, Sendable {
    case managed, user, project, local, nested, rules, memory, skills, imported
}

public enum InstructionLoad: String, Codable, Sendable {
    /// In context from the first turn.
    case launch
    /// Loads when the agent reads files under its directory.
    case lazy
    /// Loads when a file matching `glob` is touched.
    case glob
    /// Present but this harness ignores it (`note` says why).
    case ignored
}

public struct InstructionSource: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public var path: String
    public var scope: InstructionScope
    public var load: InstructionLoad
    public var tokens: Int
    public var lines: Int
    public var glob: String?
    public var note: String?
    /// Confirmed by an InstructionsLoaded hook in a live session.
    public var confirmed: Bool

    public init(path: String, scope: InstructionScope, load: InstructionLoad, tokens: Int, lines: Int,
                glob: String? = nil, note: String? = nil, confirmed: Bool = false) {
        self.path = path; self.scope = scope; self.load = load; self.tokens = tokens; self.lines = lines
        self.glob = glob; self.note = note; self.confirmed = confirmed
    }
}

public struct InstructionStack: Codable, Sendable, Hashable {
    public var projectID: ProjectID
    public var harnessID: HarnessID
    public var accountID: AccountID?
    public var sources: [InstructionSource]
    public var launchTokens: Int

    public init(projectID: ProjectID, harnessID: HarnessID, accountID: AccountID? = nil,
                sources: [InstructionSource], launchTokens: Int) {
        self.projectID = projectID; self.harnessID = harnessID; self.accountID = accountID
        self.sources = sources; self.launchTokens = launchTokens
    }
}

public struct LintFinding: Codable, Sendable, Hashable, Identifiable {
    public enum Severity: String, Codable, Sendable { case info, warning, error }
    public var id: String { ruleID + ":" + path + ":" + String(line ?? 0) }
    public var ruleID: String
    public var severity: Severity
    public var path: String
    public var line: Int?
    public var message: String
    /// A fix the daemon can apply with `.applyLintFix`, when one exists.
    public var fixID: String?
    public var fixTitle: String?

    public init(ruleID: String, severity: Severity, path: String, line: Int? = nil, message: String,
                fixID: String? = nil, fixTitle: String? = nil) {
        self.ruleID = ruleID; self.severity = severity; self.path = path; self.line = line
        self.message = message; self.fixID = fixID; self.fixTitle = fixTitle
    }
}

/// One earlier version of an instruction file, kept by the daemon when it replaced the file.
public struct InstructionVersion: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    /// Absolute path of the file this version belongs to.
    public var path: String
    /// When the daemon replaced this text with a newer one.
    public var savedAt: Date
    public var content: String

    public init(id: String, path: String, savedAt: Date, content: String) {
        self.id = id; self.path = path; self.savedAt = savedAt; self.content = content
    }
}
