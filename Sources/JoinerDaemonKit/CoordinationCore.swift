import Foundation
import JoinerProtocol

// Pure coordination logic: glob matching, board rules, file claims, proposal effects.
// No I/O and no clock reads (callers pass `now`), so all of it is unit tested.

// MARK: Glob

enum Glob {
    /// Matches `path` against `pattern`. `**` matches any run of characters including `/`
    /// (and `**/` also matches zero directories), `*` matches within one path segment, `?` one
    /// character except `/`. Both are relative to the same root. Case-insensitive, like APFS: `Sources/Foo.swift`
    /// and `sources/foo.swift` are one file. Iterative (one row per pattern token), so a pattern like
    /// `*a*a*a*b` costs pattern length times path length, never exponential time.
    static func matches(_ pattern: String, _ path: String) -> Bool {
        let tokens = tokenize(Array(pattern.lowercased().unicodeScalars))
        let s = Array(path.lowercased().unicodeScalars)
        let n = s.count
        // prev2/prev/cur: rows for token prefixes i-1, i, i+1. reach[j]: the tokens so far match s[0..<j].
        var prev2 = [Bool](repeating: false, count: n + 1)
        var prev = [Bool](repeating: false, count: n + 1)
        prev[0] = true
        for (i, tok) in tokens.enumerated() {
            var cur = [Bool](repeating: false, count: n + 1)
            switch tok {
            case .literal(let c):
                for j in 0..<n where prev[j] && s[j] == c { cur[j + 1] = true }
                // `**/x` also matches `x` at a segment start (zero folders).
                if c == slash, i > 0, case .deep = tokens[i - 1] {
                    for j in 0...n where prev2[j] && (j == 0 || s[j - 1] == slash) { cur[j] = true }
                }
            case .one:
                for j in 0..<n where prev[j] && s[j] != slash { cur[j + 1] = true }
            case .any:
                for j in 0...n { cur[j] = prev[j] || (j > 0 && cur[j - 1] && s[j - 1] != slash) }
            case .deep:
                for j in 0...n { cur[j] = prev[j] || (j > 0 && cur[j - 1]) }
            }
            prev2 = prev; prev = cur
        }
        return prev[n]
    }

    private static let slash: Unicode.Scalar = "/"
    private static let star: Unicode.Scalar = "*"

    private enum Token { case literal(Unicode.Scalar), one, any, deep }

    private static func tokenize(_ p: [Unicode.Scalar]) -> [Token] {
        var out: [Token] = []
        var i = 0
        while i < p.count {
            if p[i] == star {
                var k = i
                while k < p.count, p[k] == star { k += 1 }
                out.append(k - i >= 2 ? .deep : .any)
                i = k
                continue
            }
            out.append(p[i] == "?" ? .one : .literal(p[i]))
            i += 1
        }
        return out
    }

    /// Pattern that claims the files beside a file (`Timer/*`), or `*` for a file at the root. Not the
    /// folders below: an edit to `port/build.sh` must not lock every file under `port/`.
    static func directoryPattern(forRelativePath rel: String) -> String {
        let dir = (rel as NSString).deletingLastPathComponent
        return dir.isEmpty || dir == "." ? "*" : dir + "/*"
    }

    /// `path` relative to `root`, or nil when it is outside it.
    static func relativePath(_ path: String, root: String) -> String? {
        func norm(_ s: String) -> String { URL(fileURLWithPath: s).standardizedFileURL.path }
        let r = norm(root), f = norm(path)
        let prefix = r.hasSuffix("/") ? r : r + "/"
        guard f.hasPrefix(prefix), f.count > prefix.count else { return nil }
        return String(f.dropFirst(prefix.count))
    }
}

// MARK: Store

/// Claims are not persisted: every session of the last run is gone when the file is read back.
struct CoordinationPersisted: Codable {
    var tasks: [BoardTask] = []
    var proposals: [Proposal] = []
    var taskCounters: [ProjectID: Int] = [:]
    var autoApprove: [ProjectID] = []
    /// When each resolved proposal was resolved, for the 7 day cleanup.
    var resolvedAt: [ProposalID: Date] = [:]
    /// Approvals that were running (what each effect already did), so a retry skips finished effects.
    var approvals: [ProposalID: ApprovalProgress]?
    /// Agents that open proposals' spawns replace; stopped only when the proposal is approved.
    var replacements: [ProposalID: [PendingReplacement]]?
    /// The Coordinator's token use per project for the day (CoordinationBudget.swift).
    var ledgers: [ProjectID: TokenLedger]?
    /// Usage limits holding automatic messages, by limit key (CoordinationLimits.swift), so a restart
    /// doesn't wake agents into a limit that still holds. Expired ones are dropped at load.
    var usageLimits: [String: UsageLimitTracker.Limit]?
}

/// What approving one proposal already did. Recorded as each effect finishes.
struct ApprovalProgress: Codable, Equatable, Sendable {
    var createdTasks: [TaskID]?
    /// Started agents by spawn title (lowercased).
    var started: [String: SessionID] = [:]
    var prCreated = false
    /// Finished one-shot effects: "ship", "diff", "worktree".
    var done: Set<String> = []

    var isEmpty: Bool { createdTasks == nil && started.isEmpty && !prCreated && done.isEmpty }
}

/// `agent_spawn(replaces:)` waiting for the user: the old agent keeps running until the proposal is approved.
struct PendingReplacement: Codable, Equatable, Sendable {
    /// The new agent's title.
    var title: String
    var oldSession: SessionID
    var tasks: [TaskID]
}

enum TaskFailure: Error, Equatable, CustomStringConvertible {
    case notFound(String)
    case blocked([Int])
    case taken(by: SessionID?)
    case notYours
    case badStatus(String)

    var description: String {
        switch self {
        case .notFound(let r): return "No task matches \"\(r)\"."
        case .blocked(let n): return "Blocked by unfinished task" + (n.count == 1 ? " " : "s ") + n.map { "#\($0)" }.joined(separator: ", ") + "."
        case .taken: return "Another agent already has this task."
        case .notYours: return "This task is assigned to another agent. You can add a note to it (task_update with only a note); its assignee or the coordinator changes the status."
        case .badStatus(let s): return "Unknown status \"\(s)\". Use pending, in_progress, review or done."
        }
    }
}

struct CoordinationStore {
    static let defaultClaimTTL: TimeInterval = 15 * 60
    static let maxClaimTTL: TimeInterval = 4 * 3600
    static let proposalRetention: TimeInterval = 7 * 24 * 3600
    /// After this long a resolved proposal keeps only its title and state; the body, diff and prompts go.
    static let proposalStripAfter: TimeInterval = 24 * 3600

    var tasks: [TaskID: BoardTask] = [:]
    var claims: [String: FileClaim] = [:]
    /// Branch pairs whose merge would conflict, per pair (MergeOverlap.swift). Not persisted: the next
    /// turn end checks again.
    var mergeOverlaps: [String: MergeOverlap] = [:]
    var proposals: [ProposalID: Proposal] = [:]
    var taskCounters: [ProjectID: Int] = [:]
    var autoApprove: Set<ProjectID> = []
    var resolvedAt: [ProposalID: Date] = [:]
    /// Proposals whose approval is running right now (not persisted): a second approve is refused.
    var applying: Set<ProposalID> = []
    var approvals: [ProposalID: ApprovalProgress] = [:]
    var replacements: [ProposalID: [PendingReplacement]] = [:]

    static let maxPatternLength = 256
    static let maxClaimsPerSession = 40

    // MARK: Persistence

    init() {}

    init(_ p: CoordinationPersisted) {
        tasks = Dictionary(p.tasks.map { ($0.id, $0) }) { a, _ in a }
        proposals = Dictionary(p.proposals.map { ($0.id, $0) }) { a, _ in a }
        taskCounters = p.taskCounters
        autoApprove = Set(p.autoApprove)
        resolvedAt = p.resolvedAt
        approvals = p.approvals ?? [:]
        replacements = p.replacements ?? [:]
        for t in tasks.values { taskCounters[t.projectID] = max(taskCounters[t.projectID] ?? 0, t.number) }
    }

    var persisted: CoordinationPersisted {
        CoordinationPersisted(tasks: tasks.values.sorted { ($0.projectID, $0.number) < ($1.projectID, $1.number) },
                              proposals: proposals.values.sorted { $0.createdAt < $1.createdAt },
                              taskCounters: taskCounters, autoApprove: autoApprove.sorted(), resolvedAt: resolvedAt,
                              approvals: approvals.isEmpty ? nil : approvals,
                              replacements: replacements.isEmpty ? nil : replacements)
    }

    /// After a restart: an approval that was cut off mid-way goes back to open, so the user can approve it
    /// again; its recorded progress makes the retry skip what already happened. Returns the reopened ones.
    mutating func reopenInterruptedApprovals() -> [Proposal] {
        var out: [Proposal] = []
        for id in approvals.keys {
            guard var p = proposals[id] else { approvals[id] = nil; continue }
            guard p.state == .approved, resolvedAt[id] == nil else { approvals[id] = nil; continue }
            p.state = .open
            proposals[id] = p
            out.append(p)
        }
        return out
    }

    // MARK: Tasks

    mutating func nextNumber(_ project: ProjectID) -> Int {
        let n = (taskCounters[project] ?? 0) + 1
        taskCounters[project] = n
        return n
    }

    func tasks(in project: ProjectID) -> [BoardTask] {
        tasks.values.filter { $0.projectID == project }.sorted { $0.number < $1.number }
    }

    /// Resolves `#12`, `12` or a task id within one project.
    func resolveTask(_ ref: String, in project: ProjectID) -> BoardTask? {
        let trimmed = ref.trimmingCharacters(in: .whitespaces)
        if let t = tasks[trimmed], t.projectID == project { return t }
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard let n = Int(digits) else { return nil }
        return tasks.values.first { $0.projectID == project && $0.number == n }
    }

    /// Numbers of the tasks in `blockedBy` that are not finished yet. A task in review is finished work
    /// waiting on the user, so what it blocked can start.
    func unfinishedBlockers(of task: BoardTask) -> [Int] {
        task.blockedBy.compactMap { tasks[$0] }.filter { $0.status != .done && $0.status != .review }.map(\.number).sorted()
    }

    /// Creates a task. `blockedBy` entries are task references and unknown ones are dropped.
    mutating func createTask(project: ProjectID, title: String, body: String, blockedBy: [String],
                             createdBy: SessionID?, now: Date) -> BoardTask {
        let ids = blockedBy.compactMap { resolveTask($0, in: project)?.id }
        let t = BoardTask(projectID: project, number: nextNumber(project), title: title, body: body,
                          blockedBy: ids, createdBy: createdBy, createdAt: now, updatedAt: now)
        tasks[t.id] = t
        return t
    }

    /// Atomic claim: fails when blocked or when another live session holds it. A task held by a session
    /// that is gone (`isLive` false; a missing session counts as gone) is free, and so is one marked in
    /// progress with nobody on it.
    mutating func claimTask(_ ref: String, project: ProjectID, by session: SessionID, now: Date,
                            isLive: (SessionID) -> Bool = { _ in true }) -> Result<BoardTask, TaskFailure> {
        guard var t = resolveTask(ref, in: project) else { return .failure(.notFound(ref)) }
        if t.assignee == session, t.status != .done { return .success(t) }
        if let other = t.assignee, other != session {
            guard !isLive(other) else { return .failure(.taken(by: other)) }
            t.assignee = nil
        }
        if t.assignee == nil, t.status == .inProgress { t.status = .pending }
        if t.status != .pending { return .failure(.taken(by: t.assignee)) }
        let blockers = unfinishedBlockers(of: t)
        if !blockers.isEmpty { return .failure(.blocked(blockers)) }
        t.assignee = session
        t.status = .inProgress
        t.updatedAt = now
        tasks[t.id] = t
        return .success(t)
    }

    static func parseStatus(_ s: String) -> TaskStatus? {
        switch s.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "pending", "todo": return .pending
        case "in_progress", "inprogress", "doing": return .inProgress
        case "review": return .review
        case "done": return .done
        default: return nil
        }
    }

    /// Status or note change by an agent. The status of a task held by someone else cannot be changed,
    /// except by the coordinator (`manager`), which runs the board and never takes a task itself. Any
    /// peer can add a note: it is appended, headed with the peer's title (`peerTitle`), and the assignee's
    /// own note stays.
    mutating func updateTask(_ ref: String, project: ProjectID, by session: SessionID, status: String?, note: String?,
                             now: Date, manager: Bool = false, peerTitle: String? = nil,
                             isLive: (SessionID) -> Bool = { _ in true }) -> Result<BoardTask, TaskFailure> {
        guard var t = resolveTask(ref, in: project) else { return .failure(.notFound(ref)) }
        // A holder that is gone holds nothing.
        if let a = t.assignee, a != session, !isLive(a) {
            t.assignee = nil
            if t.status == .inProgress { t.status = .pending }
        }
        if !manager, let a = t.assignee, a != session {
            guard status == nil, let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.notYours) }
            let line = "[\(peerTitle ?? "peer")] " + note
            t.note = (t.note.map { $0 + "\n" } ?? "") + line
            t.updatedAt = now
            tasks[t.id] = t
            return .success(t)
        }
        if let status {
            guard let st = Self.parseStatus(status) else { return .failure(.badStatus(status)) }
            if st == .inProgress, t.assignee == nil {
                let blockers = unfinishedBlockers(of: t)
                if !blockers.isEmpty { return .failure(.blocked(blockers)) }
            }
            t.status = st
            if st != .pending, t.assignee == nil, !manager { t.assignee = session }
            // Back to pending means nobody is on it, so anyone can claim it.
            if st == .pending { t.assignee = nil }
        }
        if let note { t.note = note }
        t.updatedAt = now
        tasks[t.id] = t
        return .success(t)
    }

    /// Moves a task to review with the summary as its note. On a task someone else holds the summary is
    /// kept as an attributed note and the status stays (see `updateTask`).
    mutating func completeTask(_ ref: String, project: ProjectID, by session: SessionID, summary: String,
                               now: Date, manager: Bool = false, peerTitle: String? = nil,
                               isLive: (SessionID) -> Bool = { _ in true }) -> Result<BoardTask, TaskFailure> {
        if !manager, let t = resolveTask(ref, in: project), let a = t.assignee, a != session, isLive(a) {
            return updateTask(ref, project: project, by: session, status: nil, note: summary, now: now, peerTitle: peerTitle, isLive: isLive)
        }
        return updateTask(ref, project: project, by: session, status: "review", note: summary, now: now, manager: manager, isLive: isLive)
    }

    /// Tasks `session` holds that are not finished (pending or in progress), for freeing when it ends.
    func openTasks(of session: SessionID) -> [BoardTask] {
        tasks.values.filter { $0.assignee == session && ($0.status == .pending || $0.status == .inProgress) }
            .sorted { $0.number < $1.number }
    }

    /// Pending tasks whose blockers are all done and that had at least one blocker.
    func unblockedTasks(in project: ProjectID) -> [BoardTask] {
        tasks(in: project).filter { $0.status == .pending && !$0.blockedBy.isEmpty && unfinishedBlockers(of: $0).isEmpty }
    }

    // MARK: Claims

    func claims(in project: ProjectID, now: Date) -> [FileClaim] {
        claims.values.filter { $0.projectID == project && $0.expiresAt > now }.sorted { $0.pattern < $1.pattern }
    }

    func claims(of session: SessionID, now: Date) -> [FileClaim] {
        claims.values.filter { $0.sessionID == session && $0.expiresAt > now }.sorted { $0.pattern < $1.pattern }
    }

    /// The claim that stops `session` from editing `relativePath`, if any. `workRoot` returns the checkout
    /// a live session works in (nil for sessions that are not live); claims only conflict inside one checkout.
    func conflict(relativePath: String, root: String, session: SessionID, project: ProjectID, now: Date,
                  workRoot: (SessionID) -> String?) -> FileClaim? {
        claims.values
            .filter { $0.projectID == project && $0.sessionID != session && $0.expiresAt > now }
            .sorted { $0.id < $1.id }
            .first { c in workRoot(c.sessionID) == root && Glob.matches(c.pattern, relativePath) }
    }

    /// Adds claims (or renews matching ones). Returns the claims now held, the other sessions' claims that
    /// look like they overlap, the patterns refused (with why), and whether anything a client sees changed.
    /// A renewal only moves the expiry when at least half the TTL would be gained, so an agent editing one
    /// folder all afternoon doesn't rewrite and rebroadcast its claim on every edit. `roots` are the
    /// spellings of the claimant's checkout root that absolute patterns are made relative to.
    mutating func addClaims(project: ProjectID, session: SessionID, patterns: [String], ttl: TimeInterval, now: Date,
                            workRoot: (SessionID) -> String?, root: String, roots: [String]? = nil)
        -> (held: [FileClaim], overlaps: [FileClaim], rejected: [String], changed: Bool) {
        let ttl = min(max(ttl, 60), Self.maxClaimTTL)
        var held: [FileClaim] = [], overlaps: [FileClaim] = [], rejected: [String] = []
        var changed = false
        var mine = claims.values.filter { $0.sessionID == session }.count
        for raw in patterns {
            let pattern: String
            switch Self.claimPattern(raw, roots: roots ?? [root]) {
            case .failure(let why): rejected.append(why.message); continue
            case .success(let p): pattern = p
            }
            for other in claims.values where other.projectID == project && other.sessionID != session
                && other.expiresAt > now && workRoot(other.sessionID) == root
                && (Glob.matches(other.pattern, pattern) || Glob.matches(pattern, other.pattern)) {
                overlaps.append(other)
            }
            let expiry = now.addingTimeInterval(ttl)
            if var existing = claims.values.first(where: { $0.sessionID == session && $0.pattern.lowercased() == pattern.lowercased() }) {
                if existing.expiresAt <= now || expiry > existing.expiresAt.addingTimeInterval(ttl / 2) {
                    existing.expiresAt = expiry
                    claims[existing.id] = existing
                    changed = true
                }
                held.append(existing)
            } else {
                guard mine < Self.maxClaimsPerSession else {
                    rejected.append("\(raw): you already hold \(Self.maxClaimsPerSession) claims. Release some with release_files first.")
                    continue
                }
                let c = FileClaim(projectID: project, sessionID: session, pattern: pattern, expiresAt: expiry)
                claims[c.id] = c
                held.append(c)
                mine += 1
                changed = true
            }
        }
        return (held, overlaps, rejected, changed)
    }

    /// A claim pattern relative to the checkout. An absolute path under one of `roots` becomes relative
    /// (compared without case, like APFS); one outside is refused, as are `..` and over-long patterns.
    struct Refusal: Error { var message: String }

    static func claimPattern(_ raw: String, roots: [String]) -> Result<String, Refusal> {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.count <= maxPatternLength else { return .failure(Refusal(message: "\(p.prefix(40))…: patterns are limited to \(maxPatternLength) characters.")) }
        if p.hasPrefix("/") || p.hasPrefix("~") {
            let rel = roots.lazy.compactMap { root -> String? in
                let r = root.hasSuffix("/") ? String(root.dropLast()) : root
                guard p.lowercased().hasPrefix(r.lowercased() + "/") else { return nil }
                return String(p.dropFirst(r.count + 1))
            }.first
            guard let rel else { return .failure(Refusal(message: "\(p) is outside your checkout. Claim paths relative to it, like Sources/App/*.")) }
            p = rel
        }
        p = normalizePattern(p)
        guard !p.isEmpty else { return .failure(Refusal(message: "\(raw): empty pattern.")) }
        guard !p.split(separator: "/").contains("..") else { return .failure(Refusal(message: "\(p): .. is not allowed in a claim.")) }
        return .success(p)
    }

    static func normalizePattern(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") { p.removeFirst(2) }
        if p.hasPrefix("/") { p.removeFirst() }
        if p.hasSuffix("/") { p += "**" }
        return p
    }

    /// Removes the session's claims (all, or those with one of `patterns`). Returns true when something changed.
    @discardableResult
    mutating func release(session: SessionID, patterns: [String]?) -> Bool {
        let wanted = patterns.map { Set($0.map(Self.normalizePattern)) }
        let ids = claims.values.filter { $0.sessionID == session && (wanted?.contains($0.pattern) ?? true) }.map(\.id)
        for id in ids { claims[id] = nil }
        return !ids.isEmpty
    }

    @discardableResult
    mutating func pruneExpiredClaims(now: Date) -> Bool {
        let ids = claims.values.filter { $0.expiresAt <= now }.map(\.id)
        for id in ids { claims[id] = nil }
        return !ids.isEmpty
    }

    // MARK: Deadlines

    /// Earliest moment something needs attention: a claim expiring or a resolved proposal ready to drop.
    func nextDeadline() -> Date? {
        let a = claims.values.map(\.expiresAt).min()
        let b = resolvedAt.values.map { $0.addingTimeInterval(Self.proposalRetention) }.min()
        let c = resolvedAt.filter { Self.hasPayload(proposals[$0.key]) }.values.map { $0.addingTimeInterval(Self.proposalStripAfter) }.min()
        return [a, b, c].compactMap { $0 }.min()
    }

    private static func hasPayload(_ p: Proposal?) -> Bool {
        guard let p else { return false }
        return !p.body.isEmpty || !p.tasks.isEmpty || !p.spawn.isEmpty || p.diff != nil || p.worktreeCleanup != nil
    }

    /// Empties the body, diff, task list and spawn prompts of proposals resolved over a day ago, so
    /// state.json doesn't carry them. Returns the proposals that changed.
    mutating func stripResolvedProposals(now: Date) -> [Proposal] {
        var out: [Proposal] = []
        for (id, at) in resolvedAt where at.addingTimeInterval(Self.proposalStripAfter) <= now {
            guard var p = proposals[id], p.state != .open, Self.hasPayload(p) else { continue }
            p.body = ""; p.tasks = []; p.spawn = []; p.diff = nil; p.worktreeCleanup = nil
            proposals[id] = p
            out.append(p)
        }
        return out
    }

    /// Removes proposals resolved more than 7 days ago. Returns their ids.
    mutating func pruneResolvedProposals(now: Date) -> [ProposalID] {
        let old = resolvedAt.filter { $0.value.addingTimeInterval(Self.proposalRetention) <= now }.map(\.key)
        for id in old { proposals[id] = nil; resolvedAt[id] = nil }
        return old
    }

    // MARK: Proposals

    /// What approving a proposal does, as data. The daemon runs the effects.
    enum ApprovalEffect: Equatable {
        case createTasks([String])
        case spawn([SpawnRequest])
        case ship
        case applyDiff(path: String, diff: String)
        /// Discards a merged session's leftover worktree (a `.notice` with `worktreeCleanup`).
        case removeWorktree(WorktreeInfo)
        case markOnly
    }

    static func approvalEffects(_ p: Proposal) -> [ApprovalEffect] {
        switch p.kind {
        case .idea:
            var out: [ApprovalEffect] = []
            if !p.tasks.isEmpty { out.append(.createTasks(p.tasks)) }
            if !p.spawn.isEmpty { out.append(.spawn(p.spawn)) }
            return out.isEmpty ? [.markOnly] : out
        case .ship: return [.ship]
        case .instructionEdit:
            guard let path = p.path, let diff = p.diff, !diff.isEmpty else { return [.markOnly] }
            return [.applyDiff(path: path, diff: diff)]
        case .notice: return p.worktreeCleanup.map { [.removeWorktree($0)] } ?? [.markOnly]
        }
    }

    /// Fills `taskID` on spawn requests from tasks created by the same proposal, in order: the n-th spawn
    /// without a task gets the n-th created task when counts line up one to one.
    static func linkSpawns(_ spawns: [SpawnRequest], to created: [BoardTask]) -> [SpawnRequest] {
        guard spawns.count == created.count else { return spawns }
        return zip(spawns, created).map { s, t in
            var s = s
            if s.taskID == nil { s.taskID = t.id }
            return s
        }
    }
}

// The coordinator's Bash guard (`BashWriteGuard`) lives in CoordinationBashGuard.swift.

// MARK: Digest

struct DigestEvent: Equatable {
    enum Kind: Equatable {
        case state(SessionState, String?)
        case taskCompleted(String)
        case checksFailed([String])
        case taskUnblocked(String)
        /// Working with no tool calls, prompts or status changes for this many minutes.
        case stuck(minutes: Int, activity: String?)
        /// Its pull request merged.
        case merged(Int)
        /// Its session ended for good ("was stopped", "crashed", "ended"); these tasks went back to pending.
        case ended(String, [Int])
        /// A worker's plain status message to the Coordinator, held for the digest (`PeerNoteRule`).
        case note(String)
        /// A verifier passed the task; it is done now (CoordinationVerifier.swift).
        case verified(String)
        /// A verifier failed the task this many times (0: it could not run); it waits in review.
        case verifyFailed(String, failures: Int, problems: [String])
        /// Its branch and another worker's (or its base, `isBase`) both changed these paths: merging will
        /// conflict (MergeOverlap.swift).
        case mergeConflict(with: String, isBase: Bool, paths: [String])
        /// The user approved (or dismissed) one of the Coordinator's proposals. `problems`: what failed.
        case proposalResolved(approved: Bool, problems: [String])
    }
    var key: String
    var title: String
    var kind: Kind
}

/// Collects events for one project and turns them into a single message. The daemon starts one timer
/// when the first event arrives and drains when it fires. A line that says exactly what the last digest
/// said about the same thing is left out, and a digest with nothing new is not sent.
struct DigestCoalescer {
    static let window: TimeInterval = 45
    /// The longest a digest that only reports finished turns and merges waits for a real reason to wake
    /// the Coordinator (something to act on, every worker idle, a prompt it is already handling). Each
    /// wake re-reads the Coordinator's whole context; in one day 113 such wakes cost about 40M cached
    /// input tokens and produced almost no work. 25 minutes keeps a forced wake inside Claude's one hour
    /// prompt cache, so even that wake reads its context from cache instead of writing it again.
    static let quietHold: TimeInterval = 25 * 60
    private(set) var events: [DigestEvent] = []
    /// When the oldest pending event arrived.
    private(set) var firstAt: Date?
    /// The last line sent per event key.
    private var sent: [String: String] = [:]

    /// Returns true when this is the first pending event (start the timer). A later event with the same key
    /// replaces the earlier one so only the latest state per agent is reported.
    mutating func add(_ e: DigestEvent, now: Date = Date()) -> Bool {
        let first = events.isEmpty
        if first { firstAt = now }
        if let i = events.firstIndex(where: { $0.key == e.key }) {
            // Status notes from one worker add up instead of replacing each other (the newest last).
            if case .note(let old) = events[i].kind, case .note(let new) = e.kind {
                events[i].kind = .note(String((old + "\n" + new).suffix(Self.maxNoteLength)))
            } else {
                events[i] = e
            }
        } else {
            events.append(e)
        }
        return first
    }

    /// The most of one worker's held status notes a digest carries (the newest part).
    static let maxNoteLength = 1200

    /// An event the Coordinator has to decide something about. A finished turn or a merge is not, unless
    /// the turn ended on a question (its last line asks something). Waiting for the build slot is not
    /// news either: the worker gets a message when the slot is its own.
    static func isActionable(_ e: DigestEvent) -> Bool {
        switch e.kind {
        case .state(.done, let msg): !isSlotWait(msg) && endsWithQuestion(msg)
        case .stuck(_, let activity): !isSlotWait(activity)
        // A coming merge conflict is worth knowing, not worth a wake of its own: it rides along.
        case .merged, .note, .mergeConflict: false
        // What the user decided rides along too: the Coordinator learns it before it next speaks.
        case .proposalResolved: false
        default: true
        }
    }

    /// The text says it is waiting in line for the build slot (or another heavy job slot).
    static func isSlotWait(_ text: String?) -> Bool {
        guard let t = text?.lowercased() else { return false }
        return t.range(of: #"(waiting|queued|in line|wait) for (the )?(build|heavy[- ]job) slot|still_queued|heavy_job_begin|wait_for_resources"#,
                       options: .regularExpression) != nil
    }

    static func endsWithQuestion(_ msg: String?) -> Bool {
        guard let msg else { return false }
        let last = msg.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return last?.trimmingCharacters(in: .whitespaces).hasSuffix("?") ?? false
    }

    var hasActionable: Bool { events.contains(where: Self.isActionable) }

    /// When a digest with nothing to act on may wake the Coordinator; nil when it may go now. It goes at
    /// once when every live worker is idle (`allWorkersIdle`): then only the Coordinator can move things on.
    func quietUntil(now: Date = Date(), allWorkersIdle: Bool = false) -> Date? {
        guard !events.isEmpty, !hasActionable, !allWorkersIdle, let firstAt else { return nil }
        let until = firstAt.addingTimeInterval(Self.quietHold)
        return until > now ? until : nil
    }

    mutating func drain() -> String? {
        defer { events = []; firstAt = nil }
        guard !events.isEmpty else { return nil }
        var lines: [String] = []
        var actionable = false
        for e in events {
            let before = lines.count
            switch e.kind {
            case .state(let st, let msg):
                let what: String
                switch st {
                case .done: what = "finished its turn"
                case .needsInput: what = "is waiting for input"
                case .error: what = "hit an error"
                default: what = st.rawValue
                }
                lines.append("- \(e.title) \(what)" + (msg.map { ": " + String($0.prefix(160)).replacingOccurrences(of: "\n", with: " ") } ?? ""))
            case .taskCompleted(let t): lines.append("- \(e.title) completed task \"\(t)\" (now in review)")
            case .checksFailed(let names): lines.append("- \(e.title): PR checks failing (\(names.prefix(4).joined(separator: ", ")))")
            case .taskUnblocked(let t): lines.append("- Task \"\(t)\" is unblocked and ready to assign")
            case .stuck(let m, let act):
                lines.append("- \(e.title) has shown no progress for \(m) minutes while working"
                             + (act.map { " (last: " + String($0.prefix(120)).replacingOccurrences(of: "\n", with: " ") + ")" } ?? "")
                             + ". Ask it with message_send or tell the user.")
            case .merged(let n): lines.append("- \(e.title): pull request #\(n) merged")
            case .mergeConflict(let other, let isBase, let paths):
                lines.append("- " + MergeOverlapText.digestLine(title: e.title, against: other, isBase: isBase, paths: paths))
            case .note(let text): lines.append("- \(e.title) wrote: " + text.replacingOccurrences(of: "\n", with: " / "))
            case .proposalResolved(let approved, let problems):
                if !approved {
                    lines.append("- The user dismissed your proposal \"\(e.title)\". Don't propose it again unless they ask.")
                } else if problems.isEmpty {
                    lines.append("- The user approved your proposal \"\(e.title)\" and it is done: agents it starts are running now "
                                 + "(peers_list). Don't ask again or propose it again.")
                } else {
                    lines.append("- The user approved your proposal \"\(e.title)\", but part of it failed: "
                                 + problems.joined(separator: " "))
                }
            case .ended(let how, let tasks):
                lines.append("- \(e.title) \(how)" + (tasks.isEmpty ? "" : "; task " + tasks.map { "#\($0)" }.joined(separator: ", ")
                             + " back to pending") + ". Respawn or reassign if the work still matters.")
            case .verified(let t): lines.append("- \(e.title) completed task \"\(t)\"; the verifier passed it, so it is done")
            case .verifyFailed(let t, let n, let problems):
                let why = problems.prefix(4).map { String($0.prefix(160)).replacingOccurrences(of: "\n", with: " ") }.joined(separator: "; ")
                lines.append("- \(e.title)'s task \"\(t)\" " + (n > 0 ? "failed verification \(n) times" : "could not be verified")
                             + (why.isEmpty ? "" : " (" + why + ")") + ". It waits in review: decide, or send it back with task_update.")
            }
            guard lines.count > before, let line = lines.last else { continue }
            if sent[e.key] == line { lines.removeLast(); continue }
            sent[e.key] = line
            if Self.isActionable(e) { actionable = true }
        }
        guard !lines.isEmpty else { return nil }
        if actionable { lines.append("Check peers_list and task_list, then decide the next step.") }
        return (["JoinerCode digest (automatic, not from the user):"] + lines).joined(separator: "\n")
    }
}

// MARK: Worker messages to the Coordinator

/// Which of a worker's messages to its Coordinator wake it at once. In two days 168 worker messages woke
/// coordinators, and most only said how things were going. The rule, checked in this order:
/// - a question (a sentence ending in "?", or "should I", "let me know", "your call" and the like) goes now;
/// - a blocker ("blocked", "stuck", "can't", "unable", "conflict", "waiting on you") goes now;
/// - a failure ("failed", "error", "crashed", "broken", "gave up") goes now;
/// - a finished task ("done", "finished", "completed", "ready for review", "merged", "PR #12") goes now;
/// - anything else is plain status and goes with the next digest (`DigestEvent.Kind.note`).
/// The words are a cheap guess, so it leans toward waking: a false "now" costs one wake, a false
/// "digest" leaves the Coordinator not knowing for up to `DigestCoalescer.quietHold`.
enum PeerNoteRule {
    enum Verdict: Equatable {
        case now(String)
        case digest
    }

    private static let question = #"\?(\s|$|["')\]])|\b(should i|shall i|can i|may i|do you want|would you (like|prefer)|which (one|option|way)|please (confirm|decide|advise)|let me know|your call|need (your|a) (decision|answer|input|go|ok|approval))\b"#
    private static let blocker = #"\b(blocked|blocker|blocking|stuck|cannot|can ?not|can't|unable|need help|need access|permission denied|conflicts?|conflicting|waiting (on|for) (you|your|the user|approval))\b"#
    private static let failure = #"\b(fail|fails|failed|failing|failure|errors?|crash|crashed|crashes|broke|broken|gave up|giving up|abandon(ed|ing)?|regress(ed|ion)?)\b"#
    private static let finished = #"\b(done|finished|completed?|ready for review|ready to merge|shipped|merged|landed|all tests pass(ed)?|pr #?\d+|pull request #?\d+|opened (a |the )?(pr|pull request))\b"#
    /// "when done", "once finished": a plan, not a result.
    private static let futureFinish = #"\b(when|once|until|till|after|before|then)( it'?s| it is| i'?m| i am| this is| that'?s| that is)? (done|finished|complete)\b"#

    static func classify(_ text: String) -> Verdict {
        let t = text.lowercased()
        func has(_ pattern: String, in s: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        if has(question, in: t) { return .now("question") }
        if has(blocker, in: t) { return .now("blocker") }
        if has(failure, in: t) { return .now("failure") }
        let stripped = t.replacingOccurrences(of: futureFinish, with: " ", options: .regularExpression)
        if has(finished, in: stripped) { return .now("task finished") }
        return .digest
    }
}
