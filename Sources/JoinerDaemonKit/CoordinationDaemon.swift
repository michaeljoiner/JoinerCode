import Foundation
import JoinerProtocol

// Daemon side of the coordination layer: board and claim commands, proposals, the peer and workspace
// MCP tools, the PreToolUse claim gate, coordinator digests and worktree upkeep. State lives in
// `CoordinationRuntime` (confined to the daemon queue); the rules live in CoordinationCore.swift.

struct PeerMessage: Sendable {
    var from: String
    var text: String
    var at: Date
}

struct PRRefreshState {
    var attempt = 0
    var work: DispatchWorkItem?
}

/// Result of preparing a new session off the daemon queue (worktree creation is async).
struct NewSessionPrep: Sendable {
    var id: SessionID = UUID().uuidString
    var worktree: WorktreeInfo?
    var note: String?
    var error: String?
}

final class CoordinationRuntime: @unchecked Sendable {
    var store = CoordinationStore()
    var inbox: [SessionID: [PeerMessage]] = [:]
    var timer: DispatchSourceTimer?
    var timerFire: Date?
    var digests: [ProjectID: DigestCoalescer] = [:]
    var digestTimers: [ProjectID: DispatchWorkItem] = [:]
    var prRefresh: [SessionID: PRRefreshState] = [:]
    var spawnedBy: [SessionID: SessionID] = [:]
    /// PR follow-ups, Claude inbox addresses, progress watch and the Coordinator's budget (CoordinationPR.swift and friends).
    var extras = CoordinationExtras()
    /// Verifier runs waiting and running (CoordinationVerifier.swift).
    var verifier = VerifierQueue()
}

extension Daemon {
    static let maxLiveWorkers = 4
    static let prBackoffSeconds: [Double] = [60, 120, 300, 600]
    static let coordinatorToolNames: Set<String> = ["agent_spawn", "agent_stop"]
    static let peerToolNames: Set<String> = [
        "peers_list", "task_list", "task_get", "task_create", "task_claim", "task_update", "task_complete",
        "claim_files", "release_files", "message_send", "inbox_read", "idea_propose", "propose_instruction_edit",
        "agent_spawn", "agent_stop", "changes_list", "changes_diff", "pr_status", "pr_comments", "accounts_list",
        "lease_acquire", "lease_release", "lease_list", "verify_recipe",
    ]
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    // MARK: Small helpers

    func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in queue.async { cont.resume(returning: body()) } }
    }

    func workRoot(_ s: Session) -> String { s.worktree?.path ?? projects[s.projectID]?.rootPath ?? s.cwd }

    func liveWorkRoot(_ id: SessionID) -> String? {
        guard let s = sessions[id], s.state != .exited else { return nil }
        return workRoot(s)
    }

    func coordinatorSession(in project: ProjectID) -> Session? {
        sessions.values.first { $0.projectID == project && $0.isCoordinator && $0.state != .exited }
    }

    func liveWorkers(in project: ProjectID) -> [Session] {
        sessions.values.filter { $0.projectID == project && !$0.isCoordinator && isLive($0) }
    }

    /// The live workers that hold one of the coordinator's slots. An agent the owner started
    /// themselves only holds one while it is busy: once it sits idle it is theirs, and the coordinator
    /// can neither stop it nor reuse it.
    func workerSlots(in project: ProjectID) -> [Session] {
        liveWorkers(in: project).filter { $0.role == .worker || workerIsBusy($0) }
    }

    /// A session with a running process that nobody asked to stop. Exited records, records without a
    /// process and agents mid-stop don't count toward the worker limit and can't be named by agent_stop.
    func isLive(_ s: Session) -> Bool {
        guard s.state != .exited else { return false }
        // A chat session has no PTY: its driver is the process.
        if chat.sessions[s.id] != nil { return chatDrivers.isActive(s.id) }
        guard let l = live[s.id] else { return false }
        return !l.exited && !l.stopRequested
    }

    /// Stops an agent the coordination tools named (agent_stop, a replacement), terminal or chat.
    func stopAgent(_ id: SessionID) {
        if let l = live[id], !l.exited { l.stopRequested = true; terminate(l) }
        chatStop(id)
    }

    /// What agent_stop and message_send accept for this agent: its title when that resolves to it, else its id.
    func peerName(_ s: Session) -> String {
        resolvePeer(s.title, in: s.projectID)?.id == s.id ? s.title : s.id
    }

    /// Public so adapters can name holders in `system_status`: "<agent title> (<project name>)".
    public func sessionLabel(_ id: SessionID) -> String? {
        queue.sync {
            guard let s = sessions[id] else { return nil }
            return "\(s.title) (\(projects[s.projectID]?.name ?? "unknown project"))"
        }
    }

    /// The session's working directory (its worktree when it has one), nil when unknown.
    public func sessionDirectory(_ id: SessionID) -> String? {
        queue.sync { sessions[id]?.cwd }
    }

    /// A peer by id, short id, title or title prefix. When titles repeat (a restarted "kernel" next to
    /// the old one), the most recently active session wins rather than whichever the dictionary yields.
    func resolvePeer(_ ref: String, in project: ProjectID, excluding: SessionID? = nil) -> Session? {
        let peers = sessions.values.filter { $0.projectID == project && isLive($0) && $0.id != excluding }
            .sorted { $0.updatedAt > $1.updatedAt }
        if let s = peers.first(where: { $0.id == ref }) { return s }
        let r = ref.trimmingCharacters(in: .whitespaces).lowercased()
        guard !r.isEmpty else { return nil }
        if let s = peers.first(where: { $0.title.lowercased() == r }) { return s }
        // Renamed (automatically or by the owner): the name it had still reaches it.
        if let s = peers.first(where: { $0.formerTitles?.contains { $0.lowercased() == r } == true }) { return s }
        if r.count >= 6, let s = peers.first(where: { $0.id.lowercased().hasPrefix(r) }) { return s }
        return peers.first { $0.title.lowercased().hasPrefix(r) }
    }

    /// For destructive tools (agent_stop, replaces): an exact id or title, or a prefix that only one
    /// candidate has. Several titles sharing the prefix is an error that lists them, never a guess.
    static func resolveStrict(_ ref: String, among candidates: [Session]) -> Result<Session, StartFailure> {
        let r = ref.trimmingCharacters(in: .whitespaces).lowercased()
        guard !r.isEmpty else { return .failure(StartFailure(message: "Name an agent by its title or id.")) }
        let recent = candidates.sorted { $0.updatedAt > $1.updatedAt }
        if let s = recent.first(where: { $0.id.lowercased() == r }) { return .success(s) }
        if let s = recent.first(where: { $0.title.lowercased() == r }) { return .success(s) }
        if let s = recent.first(where: { $0.formerTitles?.contains { $0.lowercased() == r } == true }) { return .success(s) }
        var seen = Set<String>()
        let byPrefix = recent.filter { $0.title.lowercased().hasPrefix(r) || (r.count >= 6 && $0.id.lowercased().hasPrefix(r)) }
            .filter { seen.insert($0.title.lowercased()).inserted }
        if byPrefix.count == 1, let s = byPrefix.first { return .success(s) }
        if byPrefix.count > 1 {
            return .failure(StartFailure(message: "\"\(ref)\" matches several agents: " + byPrefix.map(\.title).sorted().joined(separator: ", ")
                                         + ". Use the full title or the id."))
        }
        return .failure(StartFailure(message: "No agent matches \"\(ref)\". Call peers_list for titles."))
    }

    /// The agent `ref` names, live or ended (the most recent with that title), for agent_spawn(replaces:).
    func replaceableSession(_ ref: String, in project: ProjectID, excluding: SessionID) -> Result<Session, StartFailure> {
        let all = sessions.values.filter { $0.projectID == project && $0.id != excluding && !$0.isCoordinator }
        return Self.resolveStrict(ref, among: Array(all))
    }

    /// A task or lease holder that is gone: no record, or ended and not about to restart in place.
    func holderIsGone(_ id: SessionID) -> Bool {
        guard let s = sessions[id] else { return true }
        if let l = live[id], l.restartAfterExit { return false }
        return s.state == .exited
    }

    /// What a replacement needs to know: what the old agent had open, what it said last, and what it
    /// last told the others. The tasks are handed over when the replacement starts.
    func handoverBrief(from old: Session) -> (text: String, tasks: [TaskID]) {
        let marker = "Left unfinished when \(old.title) ended"
        let open = coord.store.tasks(in: old.projectID).filter { t in
            t.status != .done && (t.assignee == old.id || (t.assignee == nil && t.note?.contains(marker) == true))
        }.sorted { $0.number < $1.number }
        var lines = ["You're taking over from \(old.title)" + (old.state == .exited ? ", which has ended." : ", which is being stopped.")
                     + " Pick up where it left off; peers_list shows who holds what now."]
        if !open.isEmpty {
            lines.append("Its open tasks (now yours):")
            for t in open {
                lines.append("- #\(t.number) \(t.title) [\(Self.wireStatus(t.status))]" + (t.note.map { ": " + String($0.prefix(240)) } ?? ""))
            }
        }
        if let last = old.lastMessage, !last.isEmpty {
            lines.append("What it said last: " + String(last.prefix(600)).replacingOccurrences(of: "\n", with: " "))
        }
        let sent = coord.extras.sentLog[old.id] ?? []
        if !sent.isEmpty {
            lines.append("What it last told the others:")
            for m in sent.suffix(3) { lines.append("- to \(m.to): " + String(m.text.prefix(300)).replacingOccurrences(of: "\n", with: " ")) }
        }
        return (lines.joined(separator: "\n"), open.map(\.id))
    }

    /// Agent titles in open proposals' spawns: agents the user hasn't approved yet (lowercased).
    func pendingSpawnTitles(in project: ProjectID) -> Set<String> {
        Set(coord.store.proposals.values.filter { $0.projectID == project && $0.state == .open }
            .flatMap { $0.spawn.map { $0.title.lowercased() } })
    }

    /// Drops a removed project's board, claims and proposals.
    func purgeCoordination(_ project: ProjectID) {
        for t in coord.store.tasks.values where t.projectID == project {
            coord.store.tasks[t.id] = nil; broadcast(.taskRemoved(id: t.id))
        }
        for p in coord.store.proposals.values where p.projectID == project {
            coord.store.proposals[p.id] = nil; coord.store.resolvedAt[p.id] = nil; broadcast(.proposalRemoved(id: p.id))
        }
        coord.store.claims = coord.store.claims.filter { $0.value.projectID != project }
        coord.store.approvals = coord.store.approvals.filter { coord.store.proposals[$0.key] != nil }
        coord.store.replacements = coord.store.replacements.filter { coord.store.proposals[$0.key] != nil }
        coord.store.taskCounters[project] = nil
        coord.store.autoApprove.remove(project)
        broadcast(.claims(projectID: project, []))
    }

    /// Claims are not persisted, so this never marks state dirty.
    func broadcastClaims(_ project: ProjectID) {
        broadcast(.claims(projectID: project, coord.store.claims(in: project, now: .now)))
    }

    func upsertBoardTask(_ t: BoardTask) {
        coord.store.tasks[t.id] = t
        broadcast(.taskUpserted(t)); markDirty()
    }

    func upsertProposal(_ p: Proposal) {
        coord.store.proposals[p.id] = p
        broadcast(.proposalUpserted(p)); markDirty()
    }

    /// Schedules the single deadline timer when the earliest deadline moved earlier than what is armed.
    func ensureCoordinationTimer() {
        guard let d = coord.store.nextDeadline() else { return }
        if let armed = coord.timerFire, armed <= d, coord.timer != nil { return }
        coord.timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + max(0.05, d.timeIntervalSinceNow), leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.coordinationDeadline() }
        coord.timer = t; coord.timerFire = d
        t.resume()
    }

    private func coordinationDeadline() {
        coord.timer?.cancel(); coord.timer = nil; coord.timerFire = nil
        let now = Date()
        let expiredProjects = Set(coord.store.claims.values.filter { $0.expiresAt <= now }.map(\.projectID))
        if coord.store.pruneExpiredClaims(now: now) { for p in expiredProjects { broadcastClaims(p) } }
        for id in coord.store.pruneResolvedProposals(now: now) { broadcast(.proposalRemoved(id: id)); markDirty() }
        for p in coord.store.stripResolvedProposals(now: now) { broadcast(.proposalUpserted(p)); markDirty() }
        ensureCoordinationTimer()
    }

    // MARK: Persistence

    func loadCoordination(_ p: CoordinationPersisted?) {
        guard let p else { return }
        coord.store = CoordinationStore(p)
        coord.extras.ledgers = p.ledgers ?? [:]
        restoreUsageLimits(p.usageLimits)
        coord.store.claims.removeAll()   // every session of the last run is gone
        _ = coord.store.reopenInterruptedApprovals()
        _ = coord.store.pruneResolvedProposals(now: .now)
        _ = coord.store.stripResolvedProposals(now: .now)
        ensureCoordinationTimer()
        // Sessions load after this. Checked: the only caller is Daemon.loadState, which `start` runs
        // inside `queue.sync` on the daemon queue, followed by the session rows and `started = true` in
        // that same block. A block queued here therefore runs after all of that and before any
        // client command (those are queued on the same serial queue later). Should a future caller
        // run off the queue, the block still runs on it, after the caller's own synchronous work.
        queue.async { [weak self] in self?.coordinationSweepAfterLoad() }
    }

    /// After a restart: tasks held by sessions that are gone for good go back on the board (a cut-off
    /// session that is about to be resumed keeps its tasks), and the coordinator hears it once it runs.
    /// Open PRs get one refresh, since a PR may have merged while the daemon was down.
    func coordinationSweepAfterLoad() {
        let now = Date()
        refreshUsageLimitsAfterLoad()
        clearStaleVerifications()
        func resumesSoon(_ id: SessionID) -> Bool {
            // Same test as resumeCutOffSessions; without resumeInterrupted nothing comes back on its own.
            guard config.resumeInterrupted, let run = cutOff[id], let s = sessions[id] else { return false }
            return now.timeIntervalSince(run.lastSeen) < Self.resumeCutOffWithin && canResumeConversation(s)
        }
        var freedBy: [SessionID: (project: ProjectID, numbers: [Int])] = [:]
        for t in coord.store.tasks.values where t.status == .pending || t.status == .inProgress {
            guard let a = t.assignee, holderIsGone(a), !resumesSoon(a) else { continue }
            freedBy[a, default: (t.projectID, [])].numbers.append(t.number)
            var u = t
            u.assignee = nil; u.status = .pending; u.updatedAt = now
            let title = sessions[a]?.title ?? "its agent"
            u.note = "Left unfinished when \(title) ended." + (t.note.map { " " + $0 } ?? "")
            upsertBoardTask(u)
        }
        for (sid, freed) in freedBy {
            let title = sessions[sid]?.title ?? "An agent"
            let e = DigestEvent(key: "ended:" + sid, title: title, kind: .ended("did not come back after the restart", freed.numbers.sorted()))
            if coordinatorSession(in: freed.project) != nil { enqueueDigest(freed.project, e) }
            else { coord.extras.heldDigests[freed.project, default: []].append(e) }
        }
        var i = 0
        for s in sessions.values where s.worktree != nil && (s.pr?.state == .open || s.pr?.state == .draft) {
            // Spread out, so a dozen open PRs don't all call gh at once.
            let sid = s.id
            queue.asyncAfter(deadline: .now() + 20 + Double(i) * 7 + Double.random(in: 0..<10)) { [weak self] in
                self?.schedulePRRefresh(sid, attempt: 0, delay: 0)
            }
            i += 1
        }
    }

    /// Digest events from before the project's coordinator was running, delivered when it starts.
    func flushHeldDigests(_ s: Session) {
        guard s.isCoordinator, s.state != .exited, let held = coord.extras.heldDigests.removeValue(forKey: s.projectID) else { return }
        for e in held { enqueueDigest(s.projectID, e) }
    }

    func persistedCoordination() -> CoordinationPersisted {
        var p = coord.store.persisted
        p.ledgers = coord.extras.ledgers.isEmpty ? nil : coord.extras.ledgers
        p.usageLimits = savedUsageLimits()
        return p
    }

    func coordTasks() -> [BoardTask] { coord.store.persisted.tasks }
    func coordClaims() -> [FileClaim] { coord.store.claims.values.filter { $0.expiresAt > .now }.sorted { $0.id < $1.id } }
    func coordProposals() -> [Proposal] { coord.store.persisted.proposals }

    /// A worktree was created for a session that then failed to launch: remove it.
    func coordinationDiscardWorktree(_ prep: NewSessionPrep, _ project: Project) {
        guard let wt = prep.worktree else { return }
        Task { [self] in try? await workspace.removeWorktree(wt, project: project, force: true) }
    }

    // MARK: Peer message delivery

    /// Delivers a message; one that can't be delivered stays in the inbox `inbox_read` returns (a
    /// delivered one isn't kept there, or the agent would read it twice). Peer messages and digests
    /// to Claude sessions go through Claude's own inbox socket when JoinerCode found it
    /// (CoordinationInbox.swift); everything else, and any socket failure, uses `deliver(text:to:from:)`:
    /// typed when idle, `additionalContext` on the next hook mid-turn, labeled and rate limited.
    /// While the target's account is at its usage limit, everything but what the user asked for
    /// (`fromOwner`) is held and goes out once the limit lifts (CoordinationLimits.swift).
    @discardableResult
    func deliverMessage(_ text: String, to target: SessionID, fromPeer: SessionID?, viaInbox: Bool = false,
                        fromOwner: Bool = false) -> DeliveryOutcome {
        guard let s = sessions[target], s.state != .exited else { return .failed("The session is not running.") }
        if !fromOwner, let limit = usageLimitHold(s) {
            holdForLimit(text, to: target, fromPeer: fromPeer, viaInbox: viaInbox)
            return .heldForLimit(limit.until)
        }
        let fromTitle = fromPeer.flatMap { sessions[$0]?.title }
        let source: DeliverySource = fromPeer.map { .peer($0, title: fromTitle ?? "another agent") } ?? .system
        let outcome: DeliveryOutcome
        if viaInbox || fromPeer != nil, inboxCanInterrupt(s), let sent = deliverThroughClaudeInbox(text, to: s, from: source) {
            outcome = sent
        } else {
            outcome = deliver(text: text, to: target, from: source)
        }
        // Only what could not be delivered waits for inbox_read. A rate-limited or duplicate message was
        // refused on purpose; keeping it would hand it over anyway.
        if case .failed = outcome {
            var inbox = coord.inbox[target] ?? []
            inbox.append(PeerMessage(from: fromTitle ?? "JoinerCode", text: text, at: .now))
            if inbox.count > 50 { inbox.removeFirst(inbox.count - 50) }
            coord.inbox[target] = inbox
        }
        return outcome
    }

    static let exchangeWindow: TimeInterval = 10 * 60
    static let maxExchanges = 8

    /// Two agents messaging each other back and forth: at most `maxExchanges` messages between one pair
    /// (both directions) per `exchangeWindow`. Nil when this one may go, else how long until it may.
    func exchangePause(_ a: SessionID, _ b: SessionID, now: Date) -> TimeInterval? {
        let key = a < b ? a + "|" + b : b + "|" + a
        var log = (coord.extras.exchanges[key] ?? []).filter { now.timeIntervalSince($0) < Self.exchangeWindow }
        if log.count >= Self.maxExchanges, let first = log.first {
            coord.extras.exchanges[key] = log
            return Self.exchangeWindow - now.timeIntervalSince(first)
        }
        log.append(now)
        coord.extras.exchanges[key] = log
        return nil
    }

    /// Claude handles an inbox message at once: an open permission or question menu is cancelled
    /// (every pending tool call comes back rejected). So the inbox is only for a session that isn't
    /// waiting on the user or running a tool (a menu only opens for a started tool). Otherwise the
    /// message queues and rides along on the next hook as `additionalContext`, or types when idle.
    func inboxCanInterrupt(_ s: Session) -> Bool {
        if s.state == .needsInput || permissions.covers(s.id) { return false }
        if (status.sessions[s.id]?.tools.count ?? 0) > 0 { return false }
        return !attention.values.contains { $0.sessionID == s.id && ($0.kind == .permission || $0.kind == .question) }
    }

    // MARK: Commands

    /// Handles the v2 commands this layer owns. False means "not mine".
    func handleCoordinationCommand(_ c: Connection, _ rid: String, _ command: Command) -> Bool {
        switch command {
        case .upsertTask(var t):
            guard projects[t.projectID] != nil else { reply(c, rid, false, "no such project"); return true }
            let existing = coord.store.tasks[t.id]
            if let existing { t.number = existing.number; t.createdAt = existing.createdAt }
            else { t.number = coord.store.nextNumber(t.projectID) }
            t.updatedAt = .now
            upsertBoardTask(t)
            if t.status == .done, existing?.status != .done { digestUnblocked(t.projectID) }
            reply(c, rid, true)
        case .removeTask(let id):
            guard coord.store.tasks.removeValue(forKey: id) != nil else { reply(c, rid, false, "no such task"); return true }
            broadcast(.taskRemoved(id: id)); markDirty(); reply(c, rid, true)
        case .resolveProposal(let id, let approve):
            resolveProposal(c, rid, id, approve)
        case .editProposal(let edited):
            editProposal(c, rid, edited)
        case .listChanges(let sid):
            workspaceReply(c, rid, sid) { ws, s in
                let changes = try await ws.listChanges(cwd: s.cwd, base: s.worktree?.baseRef)
                return String(decoding: try JoinerWire.encoder.encode(changes), as: UTF8.self)
            }
        case .fileDiff(let sid, let path):
            guard Self.isSafeRelative(path) else { reply(c, rid, false, "invalid path"); return true }
            workspaceReply(c, rid, sid) { ws, s in
                let diff = try await ws.fileDiff(cwd: s.cwd, base: s.worktree?.baseRef, path: path)
                let data = try JSONSerialization.data(withJSONObject: ["diff": diff])
                return String(decoding: data, as: UTF8.self)
            }
        case .sendReview(let sid, let comments, let note):
            guard let s = sessions[sid], s.state != .exited else { reply(c, rid, false, "session is not running"); return true }
            guard !comments.isEmpty || !(note ?? "").isEmpty else { reply(c, rid, false, "no comments to send"); return true }
            let outcome = deliverMessage(Self.reviewMessage(comments, note: note), to: sid, fromPeer: nil, fromOwner: true)
            reply(c, rid, outcome.isSuccess, outcome.message)
        case .prAction(let sid, let action):
            prAction(c, rid, sid, action)
        case .instructionStack(let projectID, let harnessID, let accountID):
            guard let project = projects[projectID] else { reply(c, rid, false, "no such project"); return true }
            let account = accountID.flatMap { accounts[$0] }
            Task { [self] in
                let stack = await workspace.instructionStack(project: project, harnessID: harnessID, account: account)
                let json = (try? JoinerWire.encoder.encode(stack)).map { String(decoding: $0, as: UTF8.self) }
                queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
            }
        case .lintInstructions(let projectID):
            guard let project = projects[projectID] else { reply(c, rid, false, "no such project"); return true }
            Task { [self] in
                let findings = await workspace.lintInstructions(project: project)
                let json = (try? JoinerWire.encoder.encode(findings)).map { String(decoding: $0, as: UTF8.self) }
                queue.async { self.reply(c, rid, json != nil, json == nil ? "could not encode" : nil, payload: json) }
            }
        case .applyLintFix(let projectID, let fixID):
            guard let project = projects[projectID] else { reply(c, rid, false, "no such project"); return true }
            let history = instructionHistoryDir
            Task { [self] in
                do {
                    // Like every other instruction write, keep the text being replaced so it can be undone.
                    let parts = fixID.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 {
                        let target = parts[0] == "add-gitignore" ? project.rootPath + "/.gitignore" : String(parts[2])
                        if Glob.relativePath(target, root: project.rootPath) != nil {
                            InstructionHistory.record(target: InstructionWrite.resolved(target), replacingWith: nil, base: history)
                        }
                    }
                    try await workspace.applyLintFix(project: project, fixID: fixID)
                    queue.async { self.reply(c, rid, true) }
                } catch { queue.async { self.reply(c, rid, false, "\(error)") } }
            }
        default:
            return false
        }
        return true
    }

    static func isSafeRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }

    static func reviewMessage(_ comments: [ReviewComment], note: String?) -> String {
        var lines = ["Review of your changes from the user:"]
        for c in comments {
            let at = c.line > 0 ? "\(c.path):\(c.line)" : c.path
            lines.append("- \(at)\(c.onOldSide ? " (before the change)" : ""): \(c.text)")
        }
        if let note, !note.isEmpty {
            if !comments.isEmpty { lines.append("") }
            lines.append(note)
        }
        return lines.joined(separator: "\n")
    }

    private func workspaceReply(_ c: Connection, _ rid: String, _ sid: SessionID,
                                _ body: @escaping @Sendable (any WorkspaceService, Session) async throws -> String) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        Task { [self] in
            do {
                let json = try await body(workspace, s)
                queue.async { self.reply(c, rid, true, payload: json) }
            } catch { queue.async { self.reply(c, rid, false, "\(error)") } }
        }
    }

    private func prAction(_ c: Connection, _ rid: String, _ sid: SessionID, _ action: PRAction) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        guard let wt = s.worktree else { reply(c, rid, false, "This session is not on its own branch. Start it with a worktree to use pull requests."); return }
        if action == .sendReviewComments || action == .archive || action == .fixChecks {
            prFollowUp(c, rid, s, wt, action); return
        }
        let text = prCreateText(s)
        Task { [self] in
            do {
                let status = try await workspace.prAction(cwd: wt.path, branch: wt.branch, action: action, title: text.title, body: text.body)
                queue.async {
                    self.applyPR(status, to: sid)
                    self.reply(c, rid, true)
                }
            } catch { queue.async { self.reply(c, rid, false, "\(error)") } }
        }
    }

    // MARK: Proposals

    /// Approving is idempotent: the proposal leaves `open` and is marked applying before anything runs,
    /// so a second approve (another client, a double tap, a retry during the await) is refused. Each
    /// effect records what it made, so a retry after an interrupted run skips what already happened.
    private func resolveProposal(_ c: Connection, _ rid: String, _ id: ProposalID, _ approve: Bool) {
        if coord.store.applying.contains(id) { reply(c, rid, false, "This proposal is already being applied."); return }
        guard var p = coord.store.proposals[id], p.state == .open else { reply(c, rid, false, "proposal is not open"); return }
        guard approve else {
            p.state = .dismissed
            markResolved(p); reply(c, rid, true)
            tellProposer(p, approved: false, problems: [])
            return
        }
        // An instruction edit under commands, agents or skills writes a file that can run commands:
        // only the Mac may approve it, so a phone can't get by proposal what it can't write directly.
        if let problem = Self.instructionEditOriginProblem(p, projectRoot: projects[p.projectID]?.rootPath,
                                                           origin: InstructionWrite.Origin(c.kind)) {
            reply(c, rid, false, problem); return
        }
        coord.store.applying.insert(id)
        if coord.store.approvals[id] == nil { coord.store.approvals[id] = ApprovalProgress() }
        p.state = .approved
        upsertProposal(p)
        let proposal = p
        Task { [self] in
            let problems = await runApproval(proposal)
            queue.async { self.finishApproval(proposal, problems: problems, c, rid) }
        }
    }

    /// Why `origin` may not approve or edit instruction-edit proposal `p`, or nil.
    static func instructionEditOriginProblem(_ p: Proposal, projectRoot: String?, origin: InstructionWrite.Origin) -> String? {
        guard p.kind == .instructionEdit, origin == .phone else { return nil }
        guard let path = p.path, let projectRoot else { return InstructionWrite.Failure.macOnly(p.path ?? "").description }
        do { try InstructionWrite.checkProjectPath(path, projectRoot: projectRoot, origin: origin) }
        catch { return "\(error)" }
        return nil
    }

    private func finishApproval(_ p: Proposal, problems: [String], _ c: Connection, _ rid: String) {
        coord.store.applying.remove(p.id)
        let progress = coord.store.approvals[p.id] ?? ApprovalProgress()
        guard !problems.isEmpty else {
            coord.store.approvals[p.id] = nil
            markResolved(p); reply(c, rid, true)
            tellProposer(p, approved: true, problems: [])
            return
        }
        if progress.isEmpty {
            // Nothing happened: back to open, so the user can retry or dismiss it.
            var reopened = p
            reopened.state = .open
            upsertProposal(reopened)
            reply(c, rid, false, problems.joined(separator: " "))
            return
        }
        // Some of it happened: resolve it (a retry would repeat the finished part) and say what failed.
        coord.store.approvals[p.id] = nil
        markResolved(p)
        upsertProposal(Proposal(projectID: p.projectID, sessionID: p.sessionID, kind: .notice,
                                title: "Approved \"\(p.title)\", but part of it failed",
                                body: problems.map { "- " + $0 }.joined(separator: "\n")))
        reply(c, rid, true, "Approved, but part of it failed: " + problems.joined(separator: " "))
        tellProposer(p, approved: true, problems: problems)
    }

    /// The Coordinator that made a proposal hears what the user decided, with its next digest. Without
    /// this it only had "the user has to approve it" and asked again about agents already running.
    func tellProposer(_ p: Proposal, approved: Bool, problems: [String]) {
        guard let sid = p.sessionID, sessions[sid]?.isCoordinator == true, p.kind != .notice else { return }
        enqueueDigest(p.projectID, DigestEvent(key: "proposal:" + p.id, title: p.title,
                                               kind: .proposalResolved(approved: approved, problems: problems)))
    }

    func markResolved(_ p: Proposal) {
        coord.store.resolvedAt[p.id] = .now
        coord.store.approvals[p.id] = nil
        // An agent this proposal would have replaced keeps running, and nobody inherits its tasks.
        for r in coord.store.replacements.removeValue(forKey: p.id) ?? [] {
            coord.extras.handoverTasks[Self.leaseKey(p.projectID, r.title)] = nil
        }
        upsertProposal(p)
        ensureCoordinationTimer()
    }

    private func progress(_ id: ProposalID) async -> ApprovalProgress {
        await onQueue { [self] in coord.store.approvals[id] ?? ApprovalProgress() }
    }

    private func record(_ id: ProposalID, _ change: @escaping @Sendable (inout ApprovalProgress) -> Void) async {
        await onQueue { [self] in
            var pr = coord.store.approvals[id] ?? ApprovalProgress()
            change(&pr)
            coord.store.approvals[id] = pr
            markDirty()
        }
    }

    /// Runs the effects of approving `p`. Returns what failed (empty on success).
    private func runApproval(_ p: Proposal) async -> [String] {
        var created: [BoardTask] = []
        var problems: [String] = []
        for effect in CoordinationStore.approvalEffects(p) {
            switch effect {
            case .markOnly: break
            case .createTasks(let titles):
                created = await onQueue { [self] in
                    if let ids = coord.store.approvals[p.id]?.createdTasks { return ids.compactMap { coord.store.tasks[$0] } }
                    let tasks = titles.map { coord.store.createTask(project: p.projectID, title: $0, body: "", blockedBy: [], createdBy: p.sessionID, now: .now) }
                    for t in tasks { broadcast(.taskUpserted(t)) }
                    coord.store.approvals[p.id, default: ApprovalProgress()].createdTasks = tasks.map(\.id)
                    markDirty()
                    return tasks
                }
            case .spawn(let requests):
                let only = requests.count == 1
                for r in CoordinationStore.linkSpawns(requests, to: created) {
                    let key = r.title.lowercased()
                    if await progress(p.id).started[key] != nil { continue }
                    // The agent it replaces stops now, inside the approval, never before it.
                    await onQueue { [self] in startReplacing(proposal: p, title: r.title, onlySpawn: only) }
                    switch await spawnWorker(project: p.projectID, request: r, spawnedBy: p.sessionID) {
                    case .success(let sid): await record(p.id) { $0.started[key] = sid }
                    case .failure(let e): problems.append("\(r.title) did not start: \(e.message)")
                    }
                }
            case .ship:
                if await progress(p.id).done.contains("ship") { break }
                if let e = await ship(p) { problems.append(e) } else { await record(p.id) { _ = $0.done.insert("ship") } }
            case .applyDiff(let path, let diff):
                if await progress(p.id).done.contains("diff") { break }
                let root = await onQueue { [self] in projects[p.projectID]?.rootPath }
                guard let root else { problems.append("The project is gone."); break }
                if let e = Self.diffConfinementProblem(diff, path: path) { problems.append(e); break }
                Self.recordInstructionHistory(path: path, root: root, base: instructionHistoryDir)
                if let e = await Self.applyDiff(diff, path: path, root: root) { problems.append(e) }
                else { await record(p.id) { _ = $0.done.insert("diff") } }
            case .removeWorktree(let wt):
                if await progress(p.id).done.contains("worktree") { break }
                if let e = await discardLeftoverWorktree(p, wt) { problems.append(e) }
                else { await record(p.id) { _ = $0.done.insert("worktree") } }
            }
        }
        return problems
    }

    /// Before an approved spawn that replaces an agent starts: stop the old one and hand its open tasks
    /// to the new title. Matched by title; a proposal with one spawn and one replacement matches even
    /// when the user renamed the agent.
    func startReplacing(proposal p: Proposal, title: String, onlySpawn: Bool) {
        guard let list = coord.store.replacements[p.id] else { return }
        let r = list.first { $0.title.lowercased() == title.lowercased() } ?? (onlySpawn && list.count == 1 ? list.first : nil)
        guard let r else { return }
        stopAgent(r.oldSession)
        if !r.tasks.isEmpty { coord.extras.handoverTasks[Self.leaseKey(p.projectID, title)] = r.tasks }
    }

    private func ship(_ p: Proposal) async -> String? {
        let target: (cwd: String, branch: String, title: String)? = await onQueue { [self] in
            guard let sid = p.sessionID, let s = sessions[sid], let wt = s.worktree else { return nil }
            return (wt.path, wt.branch, s.title)
        }
        guard let target else { return "A ship proposal needs its session to be on a worktree." }
        do {
            if await !progress(p.id).prCreated {
                _ = try await workspace.prAction(cwd: target.cwd, branch: target.branch, action: .create, title: p.title, body: p.body)
                await record(p.id) { $0.prCreated = true }
            }
            let status = try await workspace.prAction(cwd: target.cwd, branch: target.branch, action: .enableAutoMerge, title: nil, body: nil)
            if let sid = p.sessionID { await onQueue { [self] in applyPR(status, to: sid) } }
            return nil
        } catch { return "Could not open the pull request: \(error)" }
    }

    static let maxDiffBytes = 256 * 1024

    /// Why an instruction-edit diff may not be applied, or nil. Every file header (`diff --git`, `---`,
    /// `+++`) must name `path` and nothing else; renames, copies and mode changes are refused. Lines inside
    /// a hunk are skipped by counting, so a removed line that reads `-- x` is not taken for a header.
    static func diffConfinementProblem(_ diff: String, path: String) -> String? {
        guard diff.utf8.count <= maxDiffBytes else { return "The diff is larger than \(maxDiffBytes / 1024) KB." }
        guard isSafeRelative(path) else { return "The proposal's path must be relative to the project." }
        let other = "The diff touches a file other than \(path)."
        var oldLeft = 0, newLeft = 0
        var headers = 0
        var style: Bool?   // true: a/ b/ prefixes (git apply -p1); false: bare paths
        func check(_ raw: Substring, side: String) -> String? {
            var name = String(raw)
            if let tab = name.firstIndex(of: "\t") { name = String(name[..<tab]) }
            if name == "/dev/null" { return nil }
            let prefixed = name == side + path
            let bare = name == path
            guard prefixed || bare else { return other }
            if let s = style, s != prefixed { return "The diff mixes path styles." }
            style = prefixed
            headers += 1
            return nil
        }
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if oldLeft > 0 || newLeft > 0 {
                switch line.first {
                case " ", nil: oldLeft -= 1; newLeft -= 1; continue
                case "-": oldLeft -= 1; continue
                case "+": newLeft -= 1; continue
                case "\\": continue
                default: oldLeft = 0; newLeft = 0
                }
            }
            if line.hasPrefix("@@") {
                // @@ -a,b +c,d @@
                let parts = line.split(separator: " ")
                func count(_ s: Substring?) -> Int {
                    guard let s else { return 0 }
                    let nums = s.dropFirst().split(separator: ",")
                    return nums.count > 1 ? Int(nums[1]) ?? 0 : 1
                }
                oldLeft = count(parts.count > 1 ? parts[1] : nil)
                newLeft = count(parts.count > 2 ? parts[2] : nil)
                continue
            }
            if line.hasPrefix("diff --git ") {
                guard line == "diff --git a/\(path) b/\(path)" else { return other }
                continue
            }
            if line.hasPrefix("--- "), let e = check(line.dropFirst(4), side: "a/") { return e }
            if line.hasPrefix("+++ "), let e = check(line.dropFirst(4), side: "b/") { return e }
            for word in ["rename from", "rename to", "copy from", "copy to", "old mode", "new mode", "similarity index", "GIT binary patch"]
            where line.hasPrefix(word) {
                return "The diff renames, copies or changes the mode of a file; only edits to \(path) are allowed."
            }
        }
        return headers == 0 ? "The diff has no file headers for \(path)." : nil
    }

    static func applyDiff(_ diff: String, path: String, root: String) async -> String? {
        if let problem = diffConfinementProblem(diff, path: path) { return problem }
        // Bare paths (`--- CLAUDE.md`) apply with -p0, git-style ones (`--- a/CLAUDE.md`) with the default -p1.
        let bare = diff.split(separator: "\n").contains { $0 == "+++ \(path)" || $0.hasPrefix("+++ \(path)\t") }
        let strip = bare ? ["-p0"] : []
        let body = diff.hasSuffix("\n") ? diff : diff + "\n"
        let check = await runProcess("/usr/bin/git", ["apply", "--check"] + strip + ["-"], cwd: root, stdin: body)
        guard check.status == 0 else { return "The diff does not apply to \(path): " + check.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        let run = await runProcess("/usr/bin/git", ["apply"] + strip + ["-"], cwd: root, stdin: body)
        return run.status == 0 ? nil : "git apply failed: " + run.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func runProcess(_ exe: String, _ args: [String], cwd: String, stdin: String?) async -> (status: Int32, output: String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
            let out = Pipe(), inp = Pipe()
            p.standardOutput = out; p.standardError = out
            p.standardInput = inp
            DispatchQueue.global().async {
                do { try p.run() } catch { cont.resume(returning: (-1, "\(error)")); return }
                if let stdin { try? inp.fileHandleForWriting.write(contentsOf: Data(stdin.utf8)) }
                try? inp.fileHandleForWriting.close()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    // MARK: Spawning

    /// Why a session could not start.
    struct StartFailure: Error, Sendable { var message: String }

    /// Refuses a named account that the provider's terms or the harness's own login model don't allow.
    func validateAccount(_ req: NewSessionRequest) -> String? {
        guard let id = req.accountID, let account = accounts[id],
              let why = account.refusal(for: req.harnessID) else { return nil }
        let name = harnessInfos.first { $0.id == req.harnessID }?.displayName ?? req.harnessID
        return "\(account.label) can't be used with \(name). \(why)"
    }

    /// Checks a `newSession` request before any work happens. Nil when it is fine.
    func validateNewSession(_ req: NewSessionRequest) -> String? {
        if req.role == .coordinator {
            if let why = CoordinatorHarness.refusal(req.harnessID, name: harnessInfos.first { $0.id == req.harnessID }?.displayName) { return why }
            if coordinatorSession(in: req.projectID) != nil { return "This project already has a coordinator." }
        }
        if let problem = validateAccount(req) { return problem }
        // Spawns still starting (admission, worktree) hold a slot too, so parallel spawns can't overshoot.
        if req.spawnedBy != nil, req.role != .coordinator,
           workerSlots(in: req.projectID).count + (coord.extras.starting[req.projectID]?.count ?? 0) >= Self.maxLiveWorkers {
            return "This project already has \(Self.maxLiveWorkers) live workers. Wait for one to finish."
        }
        return nil
    }

    /// Starts a session through the normal path (admission control, worktree) without a client connection.
    func startNewSession(_ req: NewSessionRequest, _ project: Project,
                         completion: @escaping @Sendable (Result<SessionID, StartFailure>) -> Void) {
        Task { [self] in
            let verdict = await governor.admitAgentStart()
            let prep = await prepareNewSession(req, project, verdict)
            queue.async { self.finishNewSession(req, project, verdict, prepared: prep, completion: completion) }
        }
    }

    private func prepareNewSession(_ req: NewSessionRequest, _ project: Project, _ verdict: AdmissionVerdict) async -> NewSessionPrep {
        var prep = NewSessionPrep()
        guard req.useWorktree, req.role != .coordinator, verdict.level != .hold else { return prep }
        let title = req.title ?? harnessInfos.first { $0.id == req.harnessID }?.displayName ?? req.harnessID
        do {
            if let wt = try await workspace.createWorktree(project: project, sessionID: prep.id, title: title) {
                prep.worktree = wt
            } else {
                prep.note = "Not a git repository: running in the project folder without a worktree."
            }
        } catch {
            prep.error = "Could not create the worktree: \(error)"
        }
        return prep
    }

    /// Called on the queue after a session was registered: assigns its task and remembers who spawned it.
    func coordinationSessionStarted(_ s: Session, _ req: NewSessionRequest) {
        if let by = req.spawnedBy { coord.spawnedBy[s.id] = by }
        // Messages sent while its spawn waited for approval.
        if let held = coord.extras.pendingMessages.removeValue(forKey: Self.leaseKey(s.projectID, s.title)) {
            for m in held { deliverMessage(m.text, to: s.id, fromPeer: m.from) }
        }
        // A replacement takes over the tasks the agent it replaces left open.
        if let ids = coord.extras.handoverTasks.removeValue(forKey: Self.leaseKey(s.projectID, s.title)) {
            for id in ids {
                // The old agent may still be stopping: one that was asked to stop holds nothing.
                guard var t = coord.store.tasks[id], t.status != .done,
                      t.assignee.map({ a in sessions[a].map { !isLive($0) } ?? true }) ?? true else { continue }
                t.assignee = s.id; t.status = .inProgress; t.updatedAt = .now
                upsertBoardTask(t)
            }
        }
        // Its task, unless that is finished or a live agent already has it.
        guard let tid = req.taskID, var t = coord.store.tasks[tid], t.projectID == s.projectID, t.status != .done,
              t.assignee.map({ $0 == s.id || holderIsGone($0) || sessions[$0].map { !isLive($0) } ?? true }) ?? true else { return }
        t.assignee = s.id
        if t.status == .pending { t.status = .inProgress }
        t.updatedAt = .now
        upsertBoardTask(t)
    }

    func spawnWorker(project projectID: ProjectID, request r: SpawnRequest, spawnedBy: SessionID?) async -> Result<SessionID, StartFailure> {
        await withCheckedContinuation { (cont: CheckedContinuation<Result<SessionID, StartFailure>, Never>) in
            queue.async { [self] in
                guard let project = projects[projectID] else { cont.resume(returning: .failure(StartFailure(message: "no such project"))); return }
                var prompt = r.prompt
                let task = r.taskID.flatMap { coord.store.tasks[$0] }
                if let t = task {
                    prompt += "\n\nBoard task #\(t.number): \(t.title). It is assigned to you. Call task_complete with a summary when it is ready for review."
                }
                if r.scout == true {
                    prompt += "\n\n" + CoordinationPrompts.scoutHandoff(scoutAgent: hasScoutAgent(harness: r.harnessID, project: project),
                                                                         taskNumber: task?.number)
                }
                // No `chatMode`: `finishNewSession` applies ChatModePolicy, so workers start in chat on the
                // harnesses that default to it and in a terminal on the rest.
                let req = NewSessionRequest(projectID: projectID, harnessID: r.harnessID, accountID: r.accountID.flatMap { accounts[$0]?.id },
                                            title: r.title, initialPrompt: prompt,
                                            useWorktree: r.useWorktree, role: .worker, taskID: r.taskID, spawnedBy: spawnedBy,
                                            model: r.model, effort: r.effort)
                if let problem = validateNewSession(req) { cont.resume(returning: .failure(StartFailure(message: problem))); return }
                // Reserve the slot and the title until the session is registered (or failed).
                let key = r.title.lowercased()
                coord.extras.starting[projectID, default: []].append(key)
                startNewSession(req, project) { [self] result in
                    // Called on the daemon queue by finishNewSession.
                    if var list = coord.extras.starting[projectID], let i = list.firstIndex(of: key) {
                        list.remove(at: i)
                        coord.extras.starting[projectID] = list.isEmpty ? nil : list
                    }
                    cont.resume(returning: result)
                }
            }
        }
    }

    // MARK: Accounts for agents

    /// An account named by id or label ("Seat 3", any case), or "auto": the one with the most room left.
    /// The harness an account named in agent_spawn belongs to, when the name or id picks accounts of one
    /// harness only. Coordinators often name "Seat 2" and leave the harness out, and the spawn failed.
    func harnessOfAccount(_ ref: String) -> HarnessID? {
        guard !ref.isEmpty, ref.lowercased() != "auto" else { return nil }
        let hits = Set(accounts.values.filter { $0.id == ref || $0.label.lowercased() == ref.lowercased() }
            .map { HarnessRetirement.current($0.harnessID) })
        return hits.count == 1 ? hits.first : nil
    }

    func resolveAccount(_ ref: String, harness: HarnessID) -> Result<AccountID, StartFailure> {
        let h = HarnessRetirement.current(harness)
        let mine = accounts.values.filter { HarnessRetirement.current($0.harnessID) == h }
        let names = mine.map(\.label).sorted().joined(separator: ", ")
        guard !mine.isEmpty else { return .failure(StartFailure(message: "\(harness) has no accounts set up in JoinerCode.")) }
        if ref.lowercased() == "auto" {
            let best = mine.min { AccountPicker.usedFraction($0) < AccountPicker.usedFraction($1) || (
                AccountPicker.usedFraction($0) == AccountPicker.usedFraction($1) && $0.label < $1.label) }
            return best.map { .success($0.id) } ?? .failure(StartFailure(message: "No \(harness) account to pick."))
        }
        if let a = mine.first(where: { $0.id == ref || $0.label.lowercased() == ref.lowercased() }) { return .success(a.id) }
        return .failure(StartFailure(message: "No \(harness) account named \"\(ref)\". Accounts: \(names)."))
    }

    /// accounts_list: one line per account with its usage, the project's default and who runs on it.
    func accountsText(project: ProjectID, harness: String?) -> String {
        let defaults = projects[project]?.defaultAccounts ?? [:]
        let list = accounts.values
            .filter { a in harness.map { HarnessRetirement.current(a.harnessID) == HarnessRetirement.current($0) } ?? true }
            .sorted { ($0.harnessID, $0.label) < ($1.harnessID, $1.label) }
        guard !list.isEmpty else { return harness.map { "No \($0) accounts." } ?? "No accounts set up." }
        let time = DateFormatter(); time.dateStyle = .none; time.timeStyle = .short
        func window(_ name: String, _ u: UsageSnapshot?) -> String? {
            guard let u, let f = u.fraction else { return nil }
            if let r = u.resetsAt, r <= .now { return "\(name) 0% (reset)" }
            return "\(name) \(Int((f * 100).rounded()))%" + (u.resetsAt.map { ", resets \(time.string(from: $0))" } ?? "")
        }
        return list.map { a in
            let name = harnessInfos.first { $0.id == a.harnessID }?.displayName ?? a.harnessID
            var parts = [window("5h", a.usage), window("week", a.weeklyUsage)].compactMap { $0 }
            if parts.isEmpty { parts = ["usage unknown"] }
            var line = "\(a.label) (\(name)): " + parts.joined(separator: "; ")
            if defaults[a.harnessID] == a.id { line += " [project default]" }
            if AccountPicker.isOverCeiling(a) { line += " [nearly used up]" }
            let on = sessions.values.filter { $0.accountID == a.id && $0.state != .exited }.map(\.title).sorted()
            if !on.isEmpty { line += ". Running: " + on.joined(separator: ", ") }
            return line
        }.joined(separator: "\n") + "\nPass a name to agent_spawn(account:) or \"auto\" for the one with the most room."
    }

    // MARK: Session lifecycle hooks (called from Daemon.swift)

    /// A session's record was committed. `old` is the previous record.
    func coordinationSessionCommitted(old: Session?, new s: Session) {
        if old?.state != s.state || old?.activity != s.activity { noteProgress(s) }
        guard old?.state != s.state else { return }
        coordinationStateChanged(s)
        if s.isCoordinator { flushHeldDigests(s) }
        // Usage limits are tracked per account: a stop on the limit holds the account, a finished turn lifts it.
        if s.state == .rateLimited { noteUsageLimitHit(s) } else if s.state == .done { noteTurnFinished(s) }
        if !s.isCoordinator, [.done, .needsInput, .error].contains(s.state), old != nil {
            // A worker that just messaged the coordinator (or completed a task) already said what the
            // digest would; the turn ending adds nothing.
            let told = coord.extras.toldCoordinator[s.id].map { Date().timeIntervalSince($0) < 120 } ?? false
            if !(s.state == .done && told) {
                enqueueDigest(s.projectID, DigestEvent(key: "state:" + s.id, title: s.title, kind: .state(s.state, s.lastMessage)))
            }
        }
        if !s.isCoordinator { wakeQuietDigestIfAllIdle(s.projectID) }
        // The change summary only moves when the turn edited a file or ran a shell command. Harnesses
        // that send no tool hooks (so JoinerCode can't tell) refresh every turn as before.
        if s.state == .done, s.worktree != nil || s.changes != nil {
            let hooked = coord.extras.toolHooksSeen.contains(s.id)
            if !hooked || coord.extras.turnWrote.remove(s.id) != nil { refreshChanges(s.id) }
        }
    }

    /// From PreToolUse: remember that this turn may have changed files.
    func noteToolForChanges(_ sid: SessionID, payload: Data) {
        coord.extras.toolHooksSeen.insert(sid)
        guard let tool = HookJSON.object(payload)?["tool_name"] as? String else { return }
        if tool == "Bash" || Self.editTools.contains(tool) { coord.extras.turnWrote.insert(sid) }
    }

    /// Frees the session's unfinished tasks (pending or in progress). Returns their numbers.
    @discardableResult
    func freeTasks(of s: Session) -> [Int] {
        var freed: [Int] = []
        for var t in coord.store.openTasks(of: s.id) {
            t.assignee = nil; t.status = .pending; t.updatedAt = .now
            t.note = "Left unfinished when \(s.title) ended." + (t.note.map { " " + $0 } ?? "")
            upsertBoardTask(t)
            freed.append(t.number)
        }
        return freed
    }

    /// `restarting`: the process ends only to start again in place (an update, a model change), so its
    /// tasks and leases stay with it.
    func coordinationSessionEnded(_ s: Session, restarting: Bool = false) {
        if coord.store.release(session: s.id, patterns: nil) { broadcastClaims(s.projectID) }
        coord.inbox[s.id] = nil
        coord.prRefresh.removeValue(forKey: s.id)?.work?.cancel()
        coordinationExtrasEnded(s.id)
        coord.extras.toldCoordinator[s.id] = nil
        guard !restarting else { return }
        releaseLeases(of: s)
        guard !s.isCoordinator else { return }
        // Its unfinished tasks go back on the board, and the coordinator hears it ended: a worker that
        // died used to leave tasks "in progress" forever and the coordinator none the wiser.
        // Pending-but-assigned ones too: nobody else could claim those either.
        let freed = freeTasks(of: s)
        let how = s.endReason == .stopped ? "was stopped" : (s.lastMessage?.hasPrefix("Killed") == true ? "crashed" : "ended")
        enqueueDigest(s.projectID, DigestEvent(key: "ended:" + s.id, title: s.title, kind: .ended(how, freed.sorted())))
    }

    /// The session record is about to be deleted. A tab closed while its agent still ran is an end like
    /// any other (tasks, leases and the digest); an already ended one only drops what it still held.
    func coordinationSessionRemoved(_ s: Session) {
        let wasRunning = s.state != .exited
        coordinationSessionEnded(s, restarting: !wasRunning)
        if !wasRunning {
            releaseLeases(of: s)
            let freed = freeTasks(of: s)
            if !freed.isEmpty, !s.isCoordinator {
                enqueueDigest(s.projectID, DigestEvent(key: "ended:" + s.id, title: s.title, kind: .ended("was closed", freed.sorted())))
            }
        }
        coord.spawnedBy[s.id] = nil
        coord.extras.sentLog[s.id] = nil
        coordinationExtrasRemoved(s.id)
        guard let wt = s.worktree, let project = projects[s.projectID] else { return }
        Task { [self] in
            do { try await workspace.removeWorktree(wt, project: project, force: false) }
            catch { log("kept worktree \(wt.path): \(error)") }
        }
    }

    // MARK: Changes and PR upkeep

    func refreshChanges(_ sid: SessionID) {
        guard let s = sessions[sid] else { return }
        let cwd = s.cwd, base = s.worktree?.baseRef
        Task { [self] in
            let summary = await workspace.changeSummary(cwd: cwd, base: base)
            queue.async {
                guard var cur = self.sessions[sid], cur.changes != summary else { return }
                cur.changes = summary
                self.commit(cur)
            }
        }
    }

    func applyPR(_ status: PRStatus?, to sid: SessionID, attempt: Int = 0) {
        guard var s = sessions[sid] else { return }
        let before = s.pr
        // Refreshes don't fetch review bodies (lean fields), so they report no count: keep the last one.
        var status = status
        if status?.reviewCount == nil, status?.number == before?.number { status?.reviewCount = before?.reviewCount }
        func same(_ a: PRStatus?, _ b: PRStatus?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            var x = a; x.updatedAt = b.updatedAt
            return x == b
        }
        let changed = !same(before, status)
        if changed {
            s.pr = status
            commit(s)
            if let st = status, !st.failing.isEmpty, st.failing != before?.failing {
                enqueueDigest(s.projectID, DigestEvent(key: "pr:" + sid, title: s.title, kind: .checksFailed(st.failing)))
            }
        }
        prChanged(sid, from: before, to: status, changed: changed)
        schedulePRRefresh(sid, attempt: changed ? 0 : attempt)
    }

    /// Refreshes `session.pr` with backoff (1, 2, 5, 10 minutes) only while the PR is open. A change
    /// resets the backoff.
    func schedulePRRefresh(_ sid: SessionID, attempt: Int = 0, delay fixedDelay: TimeInterval? = nil) {
        coord.prRefresh[sid]?.work?.cancel()
        guard let s = sessions[sid], let pr = s.pr, pr.state == .open || pr.state == .draft,
              let wt = s.worktree else {
            coord.prRefresh[sid] = nil
            return
        }
        let delay = fixedDelay ?? Self.prBackoffSeconds[min(attempt, Self.prBackoffSeconds.count - 1)]
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task {
                let status = await self.workspace.prStatus(cwd: wt.path, branch: wt.branch)
                self.queue.async { self.applyPR(status ?? self.sessions[sid]?.pr, to: sid, attempt: attempt + 1) }
            }
        }
        coord.prRefresh[sid] = PRRefreshState(attempt: attempt, work: work)
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Digest

    // When a digest wakes the Coordinator:
    // - Events coalesce for `DigestCoalescer.window` (45 s), and two digests are at least
    //   `digestMinInterval` (120 s) apart.
    // - A digest that only reports finished turns (no question at the end) and merges is held. It goes
    //   with the next digest that has something to act on, rides along on the next prompt or tool call
    //   the Coordinator handles anyway (`digestRidesAlong`), or wakes it on its own once every live
    //   worker is idle or after `DigestCoalescer.quietHold` (25 minutes).
    // - A worker queued for the build slot, holding a heavy job slot, waiting for resources or queued
    //   for a named lease is busy, not idle (`workerIsBusy`): it will move on by itself once the slot
    //   or lease comes. Before trusting "every worker idle" a system snapshot older than
    //   `resourceSnapshotMaxAge` is fetched again. "Waiting for the build slot" alone is not news.
    // - A worker's plain status message to the Coordinator joins the digest; a question, a blocker, a
    //   failure or a finished task still goes at once (`PeerNoteRule`).
    // - Over today's token budget (CoordinationBudget.swift) or while its account is at its usage
    //   limit (CoordinationLimits.swift) nothing wakes it; the events keep coalescing until then.
    // - Each release logs one line with its reason ("digest Name: released (reason), n lines").

    func enqueueDigest(_ project: ProjectID, _ event: DigestEvent) {
        guard coordinatorSession(in: project) != nil else { return }
        let first = coord.digests[project, default: DigestCoalescer()].add(event)
        // Something to act on, or every worker idle, cuts short a quiet hold (the timer then fires after
        // the usual window).
        let endsQuietHold = coord.extras.digestQuiet.contains(project)
            && (DigestCoalescer.isActionable(event) || allWorkersIdle(project))
        guard first || endsQuietHold || digestHeldAndNowAllowed(project) else { return }
        scheduleDigestFlush(project, after: DigestCoalescer.window)
    }

    private func scheduleDigestFlush(_ project: ProjectID, after delay: TimeInterval) {
        coord.extras.digestQuiet.remove(project)
        coord.digestTimers[project]?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.flushDigest(project) }
        coord.digestTimers[project] = w
        queue.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// No live worker is busy (`workerIsBusy`) and none is being spawned: only the Coordinator can move
    /// the project on.
    func allWorkersIdle(_ project: ProjectID) -> Bool {
        if coord.extras.starting[project]?.isEmpty == false { return false }
        return !liveWorkers(in: project).contains { workerIsBusy($0) }
    }

    /// Working, starting, or waiting on something that comes by itself: queued for or holding a heavy
    /// job slot (the build slot) in the last system snapshot, held by admission control, or queued for
    /// a named lease. A worker whose turn ended while its heavy_job_begin waits in the background
    /// shows `.done`, yet it gets a message when the slot is its own.
    func workerIsBusy(_ s: Session) -> Bool {
        if [.working, .starting, .waitingForResources].contains(s.state) { return true }
        // A turn can end while a subagent it started keeps going (a scout mapping the task): still busy.
        if hasRunningSubagents(s.id) { return true }
        if system?.heavyJobs.contains(where: { $0.sessionID == s.id }) == true { return true }
        let prefix = s.projectID + "|"
        return coord.extras.leases.contains { $0.key.hasPrefix(prefix) && $0.value.queue.contains { $0.session == s.id } }
    }

    static let resourceSnapshotMaxAge: TimeInterval = 15

    /// The system snapshot (heavy jobs) is recent enough to judge "every worker idle" by. The Mac app
    /// keeps it fresh while it is open; otherwise `flushDigest` asks for one first.
    func resourceSnapshotIsFresh(now: Date = Date()) -> Bool {
        let newest = max(system?.timestamp ?? .distantPast, coord.extras.digestSnapshotTriedAt ?? .distantPast)
        return now.timeIntervalSince(newest) < Self.resourceSnapshotMaxAge
    }

    /// A worker's state changed: a held quiet digest goes once every worker is idle.
    func wakeQuietDigestIfAllIdle(_ project: ProjectID) {
        guard coord.extras.digestQuiet.contains(project), allWorkersIdle(project) else { return }
        scheduleDigestFlush(project, after: DigestCoalescer.window)
    }

    func flushDigest(_ project: ProjectID) {
        coord.digestTimers[project] = nil
        guard let c = coordinatorSession(in: project) else { coord.digests[project] = nil; return }
        // Its account is at its usage limit: the release flushes the digest (CoordinationLimits.swift).
        guard usageLimitHold(c) == nil else { return }
        // Over today's token budget: hold the digest (the events keep coalescing) instead of waking it.
        guard coordinatorWithinBudget(c) else { return }
        // At most one digest per interval: events keep coalescing meanwhile.
        if let last = coord.extras.lastDigestAt[project] {
            let wait = last.addingTimeInterval(coord.extras.digestMinInterval).timeIntervalSinceNow
            if wait > 0 {
                let w = DispatchWorkItem { [weak self] in self?.flushDigest(project) }
                coord.digestTimers[project] = w
                queue.asyncAfter(deadline: .now() + wait, execute: w)
                return
            }
        }
        // "Finished its turn" is never dropped, even alone: it is how the coordinator learns a worker
        // stopped and may be waiting for its next step. But alone it waits (`quietHold`) for a real
        // reason to wake, so a run of finished turns costs one wake instead of one each.
        guard let pending = coord.digests[project] else { return }
        let idle = allWorkersIdle(project)
        if !pending.hasActionable, idle, !resourceSnapshotIsFresh() {
            // Only "every worker idle" would send it: check the build slot queue first.
            refreshResourceSnapshot(thenFlush: project)
            return
        }
        if let until = pending.quietUntil(allWorkersIdle: idle) {
            coord.extras.digestQuiet.insert(project)
            let w = DispatchWorkItem { [weak self] in self?.flushDigest(project) }
            coord.digestTimers[project] = w
            queue.asyncAfter(deadline: .now() + max(1, until.timeIntervalSinceNow), execute: w)
            return
        }
        let reason = pending.hasActionable ? "something to act on" : idle ? "every worker idle" : "held for the longest quiet hold"
        guard let text = takeDigest(project, reason: reason) else { return }
        deliverMessage(text, to: c.id, fromPeer: nil, viaInbox: true)
    }

    /// One fresh system snapshot from the governor, then the digest decision again. A governor with
    /// no snapshot (tests, no monitor) counts as checked, so this never loops.
    private func refreshResourceSnapshot(thenFlush project: ProjectID) {
        guard coord.extras.digestSnapshotFetch.insert(project).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            let snap = await self.governor.snapshot()
            self.queue.async {
                self.coord.extras.digestSnapshotFetch.remove(project)
                self.coord.extras.digestSnapshotTriedAt = Date()
                if let snap { self.system = snap }
                self.flushDigest(project)
            }
        }
    }

    /// Drains the project's digest for sending now: no timer, no quiet hold, the interval restarts.
    /// `reason` goes to the log, one line per release, so wakes can be counted by cause.
    func takeDigest(_ project: ProjectID, reason: String) -> String? {
        coord.digestTimers.removeValue(forKey: project)?.cancel()
        coord.extras.digestQuiet.remove(project)
        guard let text = coord.digests[project]?.drain() else { return nil }
        coord.extras.lastDigestAt[project] = Date()
        noteDigestReleased(project, reason: reason, text: text)
        return text
    }

    func noteDigestReleased(_ project: ProjectID, reason: String, text: String) {
        coord.extras.lastDigestReason[project] = reason
        let lines = text.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
        log("digest \(projects[project]?.name ?? project): released (\(reason)), \(lines) line\(lines == 1 ? "" : "s")")
    }

    /// The Coordinator is handling a prompt or a tool call: a pending digest joins it as the hook's
    /// `additionalContext` (StatusRuntime `beginContextHook`) instead of waking it later. A digest too
    /// long to ride along whole keeps its normal path.
    func digestRidesAlong(_ c: Session) {
        let project = c.projectID
        guard c.isCoordinator, coordinatorSession(in: project)?.id == c.id,
              coord.digests[project]?.events.isEmpty == false,
              usageLimitHold(c) == nil, !coord.extras.budgetHeld.contains(project) else { return }
        var trial = coord.digests[project] ?? DigestCoalescer()
        guard let text = trial.drain() else {
            // Only repeats of what it already heard: nothing to send.
            coord.digests[project] = trial
            coord.digestTimers.removeValue(forKey: project)?.cancel()
            coord.extras.digestQuiet.remove(project)
            return
        }
        let wrapped = DeliveryQueue.wrap(text, from: .system)
        guard wrapped.count <= DeliveryQueue.contextCap,
              status.sessions[c.id, default: SessionStatusState()].delivery.enqueue(wrapped, from: .system, now: Date()) else { return }
        hookQueueChanged(c.id)
        coord.digests[project] = trial
        coord.digestTimers.removeValue(forKey: project)?.cancel()
        coord.extras.digestQuiet.remove(project)
        coord.extras.lastDigestAt[project] = Date()
        noteDigestReleased(project, reason: "rode along on the coordinator's own turn", text: text)
    }

    func digestUnblocked(_ project: ProjectID) {
        for t in coord.store.unblockedTasks(in: project) {
            enqueueDigest(project, DigestEvent(key: "unblocked:" + t.id, title: t.title, kind: .taskUnblocked(t.title)))
        }
    }

    // MARK: PreToolUse gate

    /// Decision for a PreToolUse hook: claim enforcement for edit tools, the write guard for the
    /// coordinator's Bash. Nil means "not mine, continue" (heavy-job gating).
    func coordinationPreToolDecision(session s: Session, payload: Data) -> HeavyGateDecision? {
        // The coordinator fails closed: a payload that can't be read (too large and cut off, or malformed)
        // or a Bash call without a command string is denied, never waved through.
        guard let obj = HookJSON.object(payload), let tool = obj["tool_name"] as? String else {
            return s.isCoordinator ? .deny("The coordinator's tool call could not be checked, so it was blocked. Keep shell commands short and plain.") : nil
        }
        let input = obj["tool_input"] as? [String: Any] ?? [:]
        if tool == "Bash" {
            guard s.isCoordinator else { return nil }
            guard let cmd = input["command"] as? String else { return .deny("The coordinator's Bash call has no command to check.") }
            guard let reason = BashWriteGuard.denyReason(cmd) else { return nil }
            return .deny("The coordinator is read-only. \(reason)")
        }
        // Builds, tests and runs through Xcode's tools are a worker's job too.
        if s.isCoordinator, tool.hasPrefix("mcp__xcode") {
            return .deny("The coordinator does not build, test or run apps. Ask a worker with message_send or agent_spawn.")
        }
        guard Self.editTools.contains(tool) else { return nil }
        if s.isCoordinator { return .deny("The coordinator does not edit files. Delegate with agent_spawn or message_send.") }
        guard let raw = (input["file_path"] as? String) ?? (input["notebook_path"] as? String) else { return .allow }
        let root = workRoot(s)
        guard let rel = Glob.relativePath(Self.resolved(raw), root: Self.resolved(root)) else { return .allow }
        let now = Date()
        if let other = coord.store.conflict(relativePath: rel, root: root, session: s.id, project: s.projectID, now: now,
                                            workRoot: { self.liveWorkRoot($0) }) {
            let owner = sessions[other.sessionID]?.title ?? "another agent"
            let mins = max(1, Int(other.expiresAt.timeIntervalSince(now) / 60))
            let until = other.expiresAt.formatted(date: .omitted, time: .shortened)
            return .deny("\(rel) is claimed by \"\(owner)\" (\(other.pattern), until \(until), about \(mins) min left). Do not edit it. Message the owner with message_send(to: \"\(owner)\"), work on something else first, or try again after \(until).")
        }
        let r = coord.store.addClaims(project: s.projectID, session: s.id, patterns: [Glob.directoryPattern(forRelativePath: rel)],
                                      ttl: CoordinationStore.defaultClaimTTL, now: now, workRoot: { self.liveWorkRoot($0) }, root: root)
        // A renewal that changes nothing a client shows is not broadcast.
        if r.changed {
            broadcastClaims(s.projectID)
            ensureCoordinationTimer()
        }
        return .allow
    }

    /// Resolves symlinks of the existing part of a path (`/var` vs `/private/var`).
    static func resolved(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return dir.appending(path: url.lastPathComponent).path
    }

    // MARK: MCP tools

    private static func args(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    private func toolResult(_ c: Connection, _ rid: String, ok: Bool, _ text: String) {
        send(c, .toolResult(requestID: rid, ok: ok, contentJSON: Self.textContent(text)))
    }

    /// Answers the coordination and workspace tools. Returns false for any other tool name.
    func handleCoordinationTool(_ c: Connection, _ rid: String, _ sid: SessionID?, _ name: String, _ argsJSON: String) -> Bool {
        guard Self.peerToolNames.contains(name) else { return false }
        guard let sid, let s = sessions[sid] else { toolResult(c, rid, ok: false, "\(name) needs a JoinerCode session."); return true }
        if Self.coordinatorToolNames.contains(name), !s.isCoordinator {
            toolResult(c, rid, ok: false, "\(name) is only available to the project coordinator.")
            return true
        }
        let a = Self.args(argsJSON)
        func str(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func strs(_ k: String) -> [String] { (a[k] as? [String]) ?? [] }
        let now = Date()
        let pid = s.projectID
        let alive: (SessionID) -> Bool = { !self.holderIsGone($0) }

        func taskLine(_ t: BoardTask) -> String {
            var line = "#\(t.number) [\(t.isVerifying ? "verifying" : Self.wireStatus(t.status))] \(t.title)"
            let blockers = coord.store.unfinishedBlockers(of: t)
            if !blockers.isEmpty { line += " (blocked by " + blockers.map { "#\($0)" }.joined(separator: ", ") + ")" }
            if let who = t.assignee.flatMap({ sessions[$0]?.title }) { line += " (assigned to \(who))" }
            return line
        }
        func fail(_ r: TaskFailure) { toolResult(c, rid, ok: false, r.description) }
        func ok(_ t: String) { toolResult(c, rid, ok: true, t) }
        func taskResult(_ r: Result<BoardTask, TaskFailure>, verb: String, setSessionTask: Bool = false) {
            switch r {
            case .failure(let f): fail(f)
            case .success(let t):
                upsertBoardTask(t)
                if setSessionTask, var cur = sessions[sid], cur.taskID != t.id { cur.taskID = t.id; commit(cur) }
                ok("\(verb): " + taskLine(t))
            }
        }

        switch name {
        case "peers_list":
            send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.structuredTextContent(peersText(for: s), peersStructured(for: s))))
        case "task_list":
            let all = coord.store.tasks(in: pid)
            var tasks = all
            var footer = ""
            if let st = str("status").flatMap(CoordinationStore.parseStatus) { tasks = tasks.filter { $0.status == st } }
            else if str("status")?.lowercased() != "all" {
                // Open work by default; done tasks only make the list long.
                tasks = all.filter { $0.status != .done }
                let done = all.count - tasks.count
                if done > 0 { footer = "\n(\(done) done not shown; task_list status \"done\" or \"all\" lists them.)" }
            }
            // A long board (status all on a busy project) overflowed the agent's tool output limit. The newest
            // tasks are the ones that matter; older ones are named, not listed.
            let cap = max(1, (a["limit"] as? Int) ?? (a["limit"] as? Double).map { Int($0) } ?? 100)
            if tasks.count > cap {
                let older = tasks.count - cap
                tasks = Array(tasks.sorted { $0.number < $1.number }.suffix(cap))
                footer += "\n(\(older) older tasks not shown; pass limit for more, or task_get for one.)"
            }
            let text = (tasks.isEmpty ? "No open tasks on the board." : tasks.map(taskLine).joined(separator: "\n")) + footer
            send(c, .toolResult(requestID: rid, ok: true, contentJSON: Self.structuredTextContent(text, tasksStructured(tasks))))
        case "task_get":
            // No id: the caller's one task in progress, as task_complete does.
            let mine = coord.store.tasks.values.filter { $0.projectID == pid && $0.assignee == sid && $0.status == .inProgress }
            let ref = str("id") ?? (mine.count == 1 ? mine.first?.id : nil) ?? ""
            guard let t = coord.store.resolveTask(ref, in: pid) else {
                if str("id") == nil { toolResult(c, rid, ok: false, "Pass id: you have \(mine.count) tasks in progress.") }
                else { fail(.notFound(ref)) }
                break
            }
            var lines = [taskLine(t)]
            if !t.body.isEmpty { lines.append("Body: " + t.body) }
            if let n = t.note { lines.append("Note: " + n) }
            if let h = t.handoff { lines.append("Handoff: " + h) }
            if let v = t.verification {
                let who = v.verifier.map { " (\($0))" } ?? ""
                switch v.state {
                case .running: lines.append("Verifier\(who): checking now.")
                case .passed: lines.append("Verifier\(who): passed.")
                case .failed: lines.append("Verifier\(who): failed \(v.failures) time(s): " + v.problems.joined(separator: "; "))
                case .error: lines.append("Verifier\(who): did not finish: " + v.problems.joined(separator: "; "))
                }
            }
            if t.trivial == true { lines.append("Trivial: no scout handoff or verifier.") }
            ok(lines.joined(separator: "\n"))
        case "task_create":
            guard let title = str("title") else { toolResult(c, rid, ok: false, "title is required"); break }
            var t = coord.store.createTask(project: pid, title: title, body: str("body") ?? "", blockedBy: strs("blocked_by"), createdBy: sid, now: now)
            if (a["trivial"] as? Bool) == true { t.trivial = true }
            upsertBoardTask(t)
            ok("Created " + taskLine(t))
        case "task_claim":
            taskResult(coord.store.claimTask(str("id") ?? "", project: pid, by: sid, now: now, isLive: alive), verb: "Claimed", setSessionTask: true)
        case "task_update":
            let handoff = a["handoff"] as? String, trivial = a["trivial"] as? Bool
            if trivial != nil, !s.isCoordinator { toolResult(c, rid, ok: false, "Only the coordinator marks a task trivial."); break }
            var r: Result<BoardTask, TaskFailure>
            if str("status") != nil || str("note") != nil || (handoff == nil && trivial == nil) {
                r = coord.store.updateTask(str("id") ?? "", project: pid, by: sid, status: str("status"), note: str("note"), now: now,
                                           manager: s.isCoordinator, peerTitle: s.title, isLive: alive)
            } else {
                r = coord.store.resolveTask(str("id") ?? "", in: pid).map { .success($0) } ?? .failure(.notFound(str("id") ?? ""))
            }
            if case .success(let t) = r, let handoff { r = withHandoff(handoff, t, by: s) }
            if case .success(var t) = r, let trivial { t.trivial = trivial ? true : nil; r = .success(t) }
            taskResult(r, verb: "Updated")
            if case .success(let t) = r, t.status == .review || t.status == .done { digestUnblocked(pid) }
        case "task_complete":
            // No id: the caller's one open task. Agents whose schema wasn't loaded left it out, and failed.
            let mine = coord.store.tasks.values.filter { $0.projectID == pid && $0.assignee == sid && $0.status == .inProgress }
            let id = str("id") ?? (mine.count == 1 ? mine.first?.id : nil) ?? ""
            let r = coord.store.completeTask(id, project: pid, by: sid, summary: str("summary") ?? "", now: now,
                                             manager: s.isCoordinator, peerTitle: s.title, isLive: alive)
            if case .success(let t) = r, t.assignee != sid, !s.isCoordinator {
                taskResult(r, verb: "Added your summary as a note (the task is assigned to another agent, who or the coordinator sets its status)")
                break
            }
            // A coordinator's worker: a verifier checks it first and the coordinator hears the verdict.
            if case .success(let t) = r, let checked = beginVerification(of: t, worker: s) {
                coord.extras.toldCoordinator[sid] = Date()
                taskResult(.success(checked), verb: "A verifier on another model is checking it now. If it finds problems you get "
                           + "them as a message; otherwise it marks the task done. Moved to review")
                break
            }
            if case .success(let t) = r {
                coord.extras.toldCoordinator[sid] = Date()
                enqueueDigest(pid, DigestEvent(key: "task:" + t.id, title: s.title, kind: .taskCompleted(t.title)))
                digestUnblocked(pid)
            }
            taskResult(r, verb: "Moved to review")
        case "claim_files":
            let patterns = strs("patterns")
            guard !patterns.isEmpty else { toolResult(c, rid, ok: false, "patterns is required"); break }
            let ttl = TimeInterval(min(max((a["ttl_minutes"] as? Int) ?? 15, 1), 240) * 60)
            let root = workRoot(s)
            let r = coord.store.addClaims(project: pid, session: sid, patterns: patterns, ttl: ttl, now: now,
                                          workRoot: { self.liveWorkRoot($0) }, root: root, roots: [root, Self.resolved(root)])
            if r.changed { broadcastClaims(pid); ensureCoordinationTimer() }
            var text = r.held.isEmpty ? "Nothing claimed." : "Claimed: " + r.held.map(\.pattern).joined(separator: ", ")
            if !r.rejected.isEmpty { text += "\nNot claimed: " + r.rejected.joined(separator: " ") }
            if r.held.contains(where: { $0.pattern == "**" || $0.pattern == "*" }) {
                text += "\nThat claim covers a whole folder level or the whole checkout and blocks every peer's edits there. Claim narrower paths if you can."
            }
            if !r.overlaps.isEmpty {
                text += "\nWarning, these look like they overlap: " + r.overlaps.map { "\(sessions[$0.sessionID]?.title ?? "another agent") holds \($0.pattern)" }.joined(separator: "; ") + ". Coordinate with message_send before editing."
            }
            toolResult(c, rid, ok: !r.held.isEmpty, text)
        case "release_files":
            let root = workRoot(s)
            let patterns = strs("patterns").map { raw in
                (try? CoordinationStore.claimPattern(raw, roots: [root, Self.resolved(root)]).get()) ?? raw
            }
            if coord.store.release(session: sid, patterns: patterns.isEmpty ? nil : patterns) { broadcastClaims(pid) }
            ok("Released.")
        case "message_send":
            let toList = (a["to"] as? [String]) ?? str("to").map { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } } ?? []
            guard !toList.isEmpty, let body = str("body") else { toolResult(c, rid, ok: false, "to and body are required"); break }
            // The label already names the sender; drop a signature at the start ("kernel: …").
            var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            for sig in [s.title + ": ", s.title + " lane: ", s.title + ", "] where text.lowercased().hasPrefix(sig.lowercased()) {
                text = String(text.dropFirst(sig.count)); break
            }
            let fullLength = text.count
            text = String(text.prefix(4000))
            // "all": every other live agent in the project.
            let everyone = toList.contains { $0.lowercased() == "all" || $0.lowercased() == "everyone" }
            var targets: [Session] = everyone
                ? sessions.values.filter { $0.projectID == pid && $0.state != .exited && $0.id != sid }.sorted { $0.title < $1.title }
                : []
            var held: [String] = [], missing: [String] = []
            for ref in toList where !everyone {
                if let peer = resolvePeer(ref, in: pid, excluding: sid) {
                    if !targets.contains(where: { $0.id == peer.id }) { targets.append(peer) }
                } else if pendingSpawnTitles(in: pid).contains(ref.lowercased()) {
                    // Its spawn waits for the user's approval: hold the message until it starts.
                    coord.extras.pendingMessages[Self.leaseKey(pid, ref), default: []].append((from: sid, text: text))
                    held.append(ref)
                } else {
                    missing.append(ref)
                }
            }
            var costly: [String] = []
            var refused: [String] = [], paused: [String] = [], limited: [String] = [], digested: [String] = [], waiting: [String] = []
            targets = targets.filter { peer in
                // Back and forth between two agents: pause the pair and tell the sender.
                if let wait = exchangePause(sid, peer.id, now: now) {
                    paused.append("\(peer.title) (about \(max(1, Int((wait / 60).rounded(.up)))) min)")
                    return false
                }
                // A worker's plain status to its coordinator goes with the next digest (PeerNoteRule).
                if !s.isCoordinator, peer.isCoordinator, coordinatorSession(in: pid)?.id == peer.id {
                    let verdict = PeerNoteRule.classify(text)
                    log("message from \(s.title) to its coordinator: " + (verdict == .digest ? "held for the digest" : "sent now"))
                    if verdict == .digest {
                        enqueueDigest(pid, DigestEvent(key: "note:" + sid, title: s.title, kind: .note(text)))
                        coord.extras.toldCoordinator[sid] = Date()
                        digested.append(peer.title)
                        return false
                    }
                }
                // A coordinator is told once what waking a big, long-idle worker costs (IdleWake.swift).
                if s.isCoordinator, a["urgent"] as? Bool != true, let note = idleWakeNote(for: peer, from: sid, text: text, now: now) {
                    costly.append(note)
                    return false
                }
                let outcome = deliverMessage(text, to: peer.id, fromPeer: sid)
                if case .rateLimited = outcome { refused.append("\(peer.title): \(outcome.message ?? "rate limited")"); return false }
                if case .duplicate = outcome { refused.append("\(peer.title): \(outcome.message ?? "duplicate")"); return false }
                if peer.isCoordinator { coord.extras.toldCoordinator[sid] = Date() }
                if case .heldForLimit(let until) = outcome {
                    limited.append(peer.title + (until.map { " (until about \($0.formatted(date: .omitted, time: .shortened)))" } ?? ""))
                    return false
                }
                // Without hooks a queued message waits for the agent's prompt, not its next tool call:
                // "Sent" there told a coordinator an OpenCode agent had a message it never saw.
                if outcome == .queued, harnessInfos.first(where: { $0.id == peer.harnessID })?.statusStrategy != .hooks {
                    waiting.append(peer.title)
                    return false
                }
                return true
            }
            if !targets.isEmpty || !held.isEmpty || !limited.isEmpty || !digested.isEmpty || !waiting.isEmpty {
                var log = coord.extras.sentLog[sid] ?? []
                log.append((to: (targets.map(\.title) + digested + held + limited + waiting).joined(separator: ", "), text: text))
                coord.extras.sentLog[sid] = Array(log.suffix(5))
            }
            var parts: [String] = []
            if !targets.isEmpty { parts.append("Sent to " + targets.map(\.title).joined(separator: ", ") + ".") }
            if !waiting.isEmpty {
                parts.append("Waiting for " + waiting.joined(separator: ", ") + ": busy now, it gets the message when it is back at its prompt.")
            }
            if !digested.isEmpty {
                parts.append("Queued for " + digested.joined(separator: ", ") + " with its next digest: plain status doesn't wake it. "
                             + "A question, a blocker, a failure or a finished task goes at once.")
            }
            if !held.isEmpty { parts.append("Held for " + held.joined(separator: ", ") + ": its spawn waits for the user's approval; it gets the message when it starts.") }
            if !limited.isEmpty {
                parts.append("Held for " + limited.joined(separator: ", ") + ": its account is at its usage limit. The message is kept, not lost, "
                             + "and goes out once the limit resets. Don't send it again.")
            }
            if !missing.isEmpty {
                parts.append("No live agent matches " + missing.map { "\"\($0)\"" }.joined(separator: ", ") + ". Call peers_list for titles.")
            }
            if !costly.isEmpty { parts.append(costly.joined(separator: " ") + " " + IdleWake.advice) }
            if !refused.isEmpty { parts.append("Not sent to " + refused.joined(separator: "; ") + ".") }
            if !paused.isEmpty {
                parts.append("Paused: you and " + paused.joined(separator: ", ") + " have exchanged \(Self.maxExchanges) messages in 10 minutes."
                             + " Decide on your own, write it on the board with task_update, or ask the user, instead of another round.")
            }
            if fullLength > 4000 { parts.append("The message was cut to 4000 of its \(fullLength) characters.") }
            toolResult(c, rid, ok: !targets.isEmpty || !held.isEmpty || !limited.isEmpty || !digested.isEmpty || !waiting.isEmpty,
                       parts.joined(separator: " "))
        case "inbox_read":
            let msgs = coord.inbox.removeValue(forKey: sid) ?? []
            let text = msgs.map { "From \($0.from): \($0.text)" }.joined(separator: "\n\n")
            ok(msgs.isEmpty ? "Inbox is empty. Messages that reached you directly are not repeated here."
                : text.count > 8000 ? String(text.suffix(8000)) + "\n(older messages cut)" : text)
        case "idea_propose":
            guard let title = str("title") else { toolResult(c, rid, ok: false, "title is required"); break }
            let spawns: [SpawnRequest] = ((a["spawn"] as? [[String: Any]]) ?? []).compactMap { d in
                guard let h = d["harness"] as? String, let t = d["title"] as? String, let p = d["prompt"] as? String else { return nil }
                return SpawnRequest(harnessID: h, title: t, prompt: p)
            }
            let p = Proposal(projectID: pid, sessionID: sid, kind: .idea, title: title, body: str("body") ?? "", tasks: strs("tasks"), spawn: spawns)
            upsertProposal(p)
            ok("Proposed \"\(title)\". Nothing happens until the user approves it.")
        case "propose_instruction_edit":
            guard let path = str("path"), let diff = str("diff"), Self.isSafeRelative(path) else {
                toolResult(c, rid, ok: false, "path (relative to the project root) and diff are required"); break
            }
            guard InstructionWrite.isInstructionFile(relativePath: path, inConfigDir: false) else {
                toolResult(c, rid, ok: false, InstructionWrite.Failure.notInstructionFile(path).description); break
            }
            if let problem = Self.diffConfinementProblem(diff, path: path) { toolResult(c, rid, ok: false, problem); break }
            let p = Proposal(projectID: pid, sessionID: sid, kind: .instructionEdit, title: "Edit \(path)", body: str("rationale") ?? "", path: path, diff: diff)
            upsertProposal(p)
            ok("Proposed an edit to \(path). Nothing is written until the user approves it.")
        case "agent_spawn":
            agentSpawn(c, rid, s, a)
        case "accounts_list":
            ok(accountsText(project: pid, harness: str("harness")))
        case "agent_stop":
            // Destructive, so no guessing: an exact title or id, or a prefix only one live worker has.
            let workers = sessions.values.filter { $0.projectID == pid && $0.id != sid && !$0.isCoordinator && isLive($0) }
            guard let ref = str("id") else { toolResult(c, rid, ok: false, "id is required (an agent's title or id)."); break }
            let target: Session
            switch Self.resolveStrict(ref, among: Array(workers)) {
            case .success(let t): target = t
            case .failure(let e): toolResult(c, rid, ok: false, e.message.replacingOccurrences(of: "No agent matches", with: "No live worker matches")); return true
            }
            // Say what it leaves behind: its open tasks go back to pending and its leases pass on.
            let open = coord.store.openTasks(of: target.id).map { "#\($0.number)" }
            let leases = leasesHeld(by: target.id, project: pid)
            stopAgent(target.id)
            var note = "Stopping \(target.title)."
            if !open.isEmpty { note += " Its task \(open.joined(separator: ", ")) goes back to pending." }
            if !leases.isEmpty { note += " Its lease on \(leases.joined(separator: ", ")) passes to whoever waits for it." }
            ok(note)
        case "lease_acquire":
            guard let name = leaseName(str("name")) else { toolResult(c, rid, ok: false, "name is required (e.g. \"phone\")"); break }
            ok(leaseAcquire(project: pid, session: s, name: name, note: str("note"), expectedMinutes: a["expected_minutes"] as? Int))
        case "lease_release":
            guard let name = leaseName(str("name")) else { toolResult(c, rid, ok: false, "name is required"); break }
            ok(leaseRelease(project: pid, session: sid, name: name, reason: "released it"))
        case "lease_list":
            let lines = leaseLines(project: pid)
            ok(lines.isEmpty ? "No leases held in this project." : lines.joined(separator: "\n"))
        case "changes_list", "changes_diff", "pr_status":
            workspaceTool(c, rid, s, name, str("path"))
        case "pr_comments":
            prCommentsTool(c, rid, s)
        case "verify_recipe":
            let r = Self.verifyRecipeTool(root: s.cwd, action: str("action"), section: str("section"),
                                          entry: str("entry"), content: str("content"))
            toolResult(c, rid, ok: r.ok, r.text)
        default:
            return false
        }
        return true
    }

    /// agent_spawn's optional `model` and `effort`, checked: a short plain model id, and one of the
    /// harness's effort levels. Absent or empty: nil, so the role defaults apply.
    func spawnModelChoice(harness: HarnessID, model: Any?, effort: Any?) -> Result<(model: String?, effort: String?), StartFailure> {
        func text(_ v: Any?) -> String? {
            guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            return s
        }
        var m = text(model)
        let e = text(effort)?.lowercased()
        let info = harnessInfos.first { $0.id == HarnessRetirement.current(harness) }
        // A loose name for a listed model becomes its id, so "Astra 6.3" reaches Codex as gpt-6.3-astra.
        if let name = m, let listed = info?.models, !listed.contains(where: { $0.id == name }),
           let hit = ModelChoice.resolve(name, in: listed) { m = hit.id }
        if let m, !SpawnRequest.isValidModel(m) {
            // Name the harness's own models: Antigravity was told to pick from Claude's aliases.
            let ids = (info?.models ?? []).map(\.id)
            let name = info?.displayName ?? harness
            if !ids.isEmpty {
                return .failure(StartFailure(message: "\"\(m)\" isn't one of \(name)'s models. Use one of: "
                    + ids.prefix(12).joined(separator: ", ") + (ids.count > 12 ? ", …" : "") + "."))
            }
            return .failure(StartFailure(message: HarnessRetirement.current(harness) == "claude"
                ? "model must be a short alias or id such as fable, opus, sonnet or haiku."
                : "model must be a short model id (letters, digits and . _ - : /)."))
        }
        if m != nil, info != nil, info?.models?.isEmpty ?? true {
            return .failure(StartFailure(message: "\(harness) does not take a model choice from JoinerCode."))
        }
        if let e {
            let levels = info?.effortLevels ?? []
            guard levels.contains(e) else {
                return .failure(StartFailure(message: levels.isEmpty ? "\(harness) has no effort setting."
                    : "effort must be one of: \(levels.joined(separator: ", "))."))
            }
        }
        return .success((m, e))
    }

    private func agentSpawn(_ c: Connection, _ rid: String, _ s: Session, _ a: [String: Any]) {
        // Replacing an agent: its name and harness by default, a brief of where it left off, its open tasks.
        var replaced: Session?
        if let ref = (a["replaces"] as? String)?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            switch replaceableSession(ref, in: s.projectID, excluding: s.id) {
            case .success(let old): replaced = old
            case .failure(let e): toolResult(c, rid, ok: false, "Nothing to replace. " + e.message); return
            }
        }
        let accountRef = (a["account"] as? String)?.trimmingCharacters(in: .whitespaces)
        // Harness: given, else the replaced agent's, else the named account's, else the caller's own.
        // Coordinators leave it out often (an account such as "Seat 2" or "auto", or nothing), and failing
        // each of those spawns cost a turn.
        let harness = (a["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? replaced?.harnessID
            ?? accountRef.flatMap(harnessOfAccount) ?? s.harnessID
        guard let title = (a["title"] as? String) ?? replaced?.title, var prompt = a["prompt"] as? String else {
            toolResult(c, rid, ok: false, "title and prompt are required (the title defaults to the replaced agent's)"); return
        }
        var taskID = (a["task_id"] as? String).flatMap { coord.store.resolveTask($0, in: s.projectID)?.id }
        var handover: [TaskID] = []
        if let old = replaced {
            let brief = handoverBrief(from: old)
            prompt += "\n\n" + brief.text
            handover = brief.tasks
            if taskID == nil { taskID = handover.first }
        }
        var accountID: AccountID?
        if let ref = (a["account"] as? String)?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            switch resolveAccount(ref, harness: harness) {
            case .success(let id): accountID = id
            case .failure(let e): toolResult(c, rid, ok: false, e.message); return
            }
        }
        let choice: (model: String?, effort: String?)
        switch spawnModelChoice(harness: harness, model: a["model"], effort: a["effort"]) {
        case .success(let c): choice = c
        case .failure(let e): toolResult(c, rid, ok: false, e.message); return
        }
        // Two live agents with one name make message_send and peers_list ambiguous: "kernel 2".
        var unique = title
        // Titles of spawns still starting and of spawns waiting for approval count as taken too.
        var taken = Set(sessions.values.filter { $0.projectID == s.projectID && $0.state != .exited && $0.id != replaced?.id }
            .map { $0.title.lowercased() })
        taken.formUnion(coord.extras.starting[s.projectID] ?? [])
        taken.formUnion(pendingSpawnTitles(in: s.projectID))
        if let old = replaced { taken.remove(old.title.lowercased()) }
        var n = 2
        while taken.contains(unique.lowercased()) { unique = "\(title) \(n)"; n += 1 }
        // A scout handoff first, unless asked not to or the work is small and already pointed at its files.
        let scout = Self.wantsScout(explicit: a["scout"] as? Bool, prompt: a["prompt"] as? String ?? prompt,
                                    task: taskID.flatMap { coord.store.tasks[$0] }, setting: projects[s.projectID]?.verification)
        let request = SpawnRequest(harnessID: harness, title: unique, prompt: prompt, taskID: taskID,
                                   useWorktree: (a["worktree"] as? Bool) ?? true, accountID: accountID,
                                   model: choice.model, effort: choice.effort, scout: scout)
        // The agent being replaced stops when the spawn starts, so it doesn't count against the limit.
        let workers = workerSlots(in: s.projectID).filter { $0.id != replaced?.id }
        let starting = coord.extras.starting[s.projectID]?.count ?? 0
        guard workers.count + starting < Self.maxLiveWorkers else {
            // Say which ones sit idle, so the coordinator can reuse or stop one instead of waiting.
            // Names are what agent_stop accepts. Nothing was stopped: the check comes before the stop.
            let idle = workers.filter { ($0.state == .done || $0.state == .ready) && !workerIsBusy($0) }.map { peerName($0) }.sorted()
            let hint = idle.isEmpty ? "Wait for one to finish."
                : "Idle now: \(idle.joined(separator: ", ")). Give one of them the work with message_send, or stop one with agent_stop first."
            toolResult(c, rid, ok: false, "This project already has \(workers.count) live workers (limit \(Self.maxLiveWorkers)). " + hint); return
        }
        let replacement = replaced.map { PendingReplacement(title: unique, oldSession: $0.id, tasks: handover) }
        if startsWithoutAsking(s.projectID, workersAfterStart: workers.count + starting + 1) {
            // Approved already: stop the old agent in the same step, so its tasks, leases and name are
            // free for the new one.
            if let r = replacement {
                stopAgent(r.oldSession)
                if !r.tasks.isEmpty { coord.extras.handoverTasks[Self.leaseKey(s.projectID, unique)] = r.tasks }
            }
            Task { [self] in
                let r = await spawnWorker(project: s.projectID, request: request, spawnedBy: s.id)
                queue.async {
                    switch r {
                    case .success(let id):
                        self.toolResult(c, rid, ok: true, "Started \"\(title)\" (session \(id)) without asking: "
                                        + "this project starts agents at once.")
                    case .failure(let e): self.toolResult(c, rid, ok: false, e.message)
                    }
                }
            }
            return
        }
        // Waiting for the user: the old agent keeps working until the proposal is approved.
        let p = Proposal(projectID: s.projectID, sessionID: s.id, kind: .idea, title: "Start \(title)", body: prompt, spawn: [request])
        if let r = replacement { coord.store.replacements[p.id] = [r] }
        upsertProposal(p)
        toolResult(c, rid, ok: true, "Proposed starting \"\(title)\". The user has to approve it before the agent starts "
                   + "(your digest says when they approve or dismiss it; peers_list shows it once it runs)"
                   + (replaced.map { "; \($0.title) keeps running until then." } ?? ".")
                   + (projects[s.projectID]?.autoApproveAgents == true
                      ? " This project starts agents without asking only up to \(autoStartLimit(s.projectID)) live workers." : ""))
    }

    /// The project's "Start agents without asking" limit: its own (1 to `maxLiveWorkers`), else the cap.
    func autoStartLimit(_ project: ProjectID) -> Int {
        min(max(projects[project]?.autoApproveWorkerLimit ?? Self.maxLiveWorkers, 1), Self.maxLiveWorkers)
    }

    /// A coordinator's spawn starts at once (no proposal) when the project says so and the new worker
    /// stays within its limit. Ideas, ship and instruction proposals always ask.
    func startsWithoutAsking(_ project: ProjectID, workersAfterStart: Int) -> Bool {
        if coord.store.autoApprove.contains(project) { return true }
        guard projects[project]?.autoApproveAgents == true else { return false }
        return workersAfterStart <= autoStartLimit(project)
    }

    /// `verify_recipe`: the project's `.joiner/verify.md`, in the caller's own checkout.
    static func verifyRecipeTool(root: String, action: String?, section: String?, entry: String?,
                                 content: String?) -> (ok: Bool, text: String) {
        let path = VerifyRecipe.relativePath
        switch action ?? "read" {
        case "read":
            if let text = VerifyRecipe.read(root: root) { return (true, text) }
            return (true, "No recipe yet at \(path). Here's the starter: fill it in as you build and check the app, "
                + "then save it with action save (or add lines one at a time with action add).\n\n" + VerifyRecipe.template)
        case "add":
            guard let raw = section, let sec = VerifyRecipe.Section(rawValue: raw) else {
                return (false, "section is required: " + VerifyRecipe.Section.allCases.map(\.rawValue).joined(separator: ", ") + ".")
            }
            guard let entry else { return (false, "entry is required: one line, such as \"Settings: open joinercode://settings\".") }
            do {
                return try VerifyRecipe.add(root: root, section: sec, entry: entry)
                    ? (true, "Added to \(path) under \(sec.heading.dropFirst(3)).")
                    : (true, "\(path) already has that line.")
            } catch { return (false, error.description) }
        case "save":
            do {
                try VerifyRecipe.save(root: root, content: content ?? "")
                return (true, "Saved \(path). Commit it with your change so the next agent has it.")
            } catch { return (false, error.description) }
        default:
            return (false, "action must be read, add or save.")
        }
    }

    private func workspaceTool(_ c: Connection, _ rid: String, _ s: Session, _ name: String, _ path: String?) {
        let cwd = s.cwd, base = s.worktree?.baseRef, branch = s.worktree?.branch
        if name == "changes_diff", !(path.map(Self.isSafeRelative) ?? false) {
            toolResult(c, rid, ok: false, "path must be relative to your checkout."); return
        }
        Task { [self] in
            var ok = true
            var text = ""
            do {
                switch name {
                case "changes_list":
                    let changes = try await workspace.listChanges(cwd: cwd, base: base)
                    text = changes.isEmpty ? "No changes." : changes.map {
                        let k = [FileChangeKind.added: "A", .modified: "M", .deleted: "D", .renamed: "R"][$0.kind] ?? "M"
                        return "\(k) \($0.path)" + ($0.binary ? " (binary)" : " +\($0.insertions) -\($0.deletions)")
                    }.joined(separator: "\n")
                case "changes_diff":
                    let diff = try await workspace.fileDiff(cwd: cwd, base: base, path: path ?? "")
                    text = diff.count > 60_000 ? String(diff.prefix(60_000)) + "\n[diff truncated]" : (diff.isEmpty ? "No changes in that file." : diff)
                default:
                    guard let branch else { ok = false; text = "You are not on your own branch, so there is no pull request to check."; break }
                    if let pr = await workspace.prStatus(cwd: cwd, branch: branch) {
                        text = "PR #\(pr.number) \(pr.state.rawValue): checks \(pr.checksPassed)/\(pr.checksTotal) passed"
                            + (pr.failing.isEmpty ? "" : ", failing: " + pr.failing.joined(separator: ", "))
                            + (pr.autoMerge ? ", auto-merge on" : "") + "\n" + pr.url
                    } else { text = "No pull request for branch \(branch)." }
                }
            } catch { ok = false; text = "\(error)" }
            let (flag, out) = (ok, text)
            queue.async { self.toolResult(c, rid, ok: flag, out) }
        }
    }

    private func peersText(for me: Session) -> String {
        let peers = sessions.values.filter { $0.projectID == me.projectID && $0.state != .exited }.sorted { $0.startedAt < $1.startedAt }
        let now = Date()
        var out: [String] = []
        for p in peers {
            var line = "- \(p.title)\(p.id == me.id ? " (you)" : "")\(p.isCoordinator ? " [coordinator]" : "") [\(p.harnessID), \(p.state.rawValue)] id \(p.id)"
            var extra: [String] = []
            if let was = p.formerTitles?.first { extra.append("was: " + was) }
            if let act = p.activity ?? p.lastMessage { extra.append("doing: " + String(act.prefix(120)).replacingOccurrences(of: "\n", with: " ")) }
            if let t = p.taskID.flatMap({ coord.store.tasks[$0] }) { extra.append("task: #\(t.number) \(t.title)") }
            let claims = coord.store.claims(of: p.id, now: now).map(\.pattern)
            if me.isCoordinator, !p.isCoordinator, let w = idleWake(of: p, now: now) { extra.append(w.short) }
            if !claims.isEmpty { extra.append("claims: " + claims.joined(separator: ", ")) }
            if let m = mergeOverlapText(for: p.id) { extra.append("merge conflicts: " + m) }
            if let d = system?.devices.first(where: { $0.holderSessionID == p.id }) { extra.append("device: \(d.name)") }
            if let j = system?.heavyJobs.first(where: { $0.sessionID == p.id }) { extra.append("heavy job: \(j.kind.rawValue) (\(j.phase.rawValue))") }
            let held = leasesHeld(by: p.id, project: p.projectID)
            if !held.isEmpty { extra.append("holds: " + held.joined(separator: ", ")) }
            if let wt = p.worktree { extra.append("branch: \(wt.branch)") }
            if let ch = p.changes { extra.append("changes: \(ch.filesChanged) files +\(ch.insertions) -\(ch.deletions)") }
            if !extra.isEmpty { line += "\n    " + extra.joined(separator: "; ") }
            out.append(line)
        }
        let pending = pendingSpawnTitles(in: me.projectID)
        if !pending.isEmpty {
            out.append("Waiting for the user's approval to start: " + pending.sorted().joined(separator: ", ")
                       + " (message_send to them is held until they start)")
        }
        let leases = leaseLines(project: me.projectID)
        if !leases.isEmpty { out.append("Leases:\n" + leases.map { "  " + $0 }.joined(separator: "\n")) }
        return out.isEmpty ? "No other agents." : out.joined(separator: "\n")
    }
}
