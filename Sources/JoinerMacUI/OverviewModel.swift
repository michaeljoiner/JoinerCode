import Foundation
import JoinerProtocol

// What the Overview shows, as plain values, in the order a person opening it asks:
// what needs me, what is working, what finished, is the machine OK. Built from the store by
// `OverviewView`, and from fixtures by the snapshot test.

/// One agent as an Overview row shows it.
struct OverviewAgent: Identifiable, Equatable {
    var session: Session
    var projectID: ProjectID
    var projectName: String
    /// The tab name ("Coordinator" for a coordinator).
    var title: String
    /// The account label, or the harness name when it has none.
    var account: String
    var glyph: String
    /// Its task's verifier line ("Verifying", "Verification failed: ..."), when there is one.
    var verification: String?

    var id: SessionID { session.id }
}

/// Something that waits on the user, with the action it takes when one exists.
enum OverviewNeed: Identifiable, Equatable {
    /// A prompt, question, error or note the agent raised.
    case attention(Attention, OverviewAgent, dismissable: Bool)
    /// Agents a coordinator (or agent) asked to start, waiting for approval. One item per asker.
    case spawns([Proposal], projectID: ProjectID, projectName: String, from: OverviewAgent?)
    /// Any other proposal: a ship, an instruction edit, a notice.
    case proposal(Proposal, projectName: String, from: OverviewAgent?)
    /// An agent whose turn ended on a request for the user's go-ahead.
    case waiting(OverviewAgent, message: String)

    var id: String {
        switch self {
        case .attention(let a, _, _): "a:" + a.id
        case .spawns(let ps, let pid, _, let from): "s:" + pid + ":" + (from?.id ?? ps.first?.id ?? "")
        case .proposal(let p, _, _): "p:" + p.id
        case .waiting(let a, _): "w:" + a.id
        }
    }

    var projectID: ProjectID {
        switch self {
        case .attention(_, let a, _), .waiting(let a, _): a.projectID
        case .spawns(_, let pid, _, _): pid
        case .proposal(let p, _, _): p.projectID
        }
    }
}

/// A project as the Overview's project strip shows it.
struct OverviewProject: Identifiable, Equatable {
    var project: Project
    /// "2 working · 1 done", "Last run 3 days ago".
    var summary: String
    var busy: Bool
    var id: ProjectID { project.id }
}

struct OverviewSnapshot: Equatable {
    var needs: [OverviewNeed] = []
    /// Working, starting, waiting for a slot, or at a prompt it raised no item for.
    var working: [OverviewAgent] = []
    /// Turn over: done, ready, at its usage limit, stopped on an error, parked. Newest first.
    var resting: [OverviewAgent] = []
    /// Ended agents, newest first.
    var ended: [OverviewAgent] = []
    var projects: [OverviewProject] = []
    /// Accounts with usage to show. Accounts with none are counted, not listed.
    var accounts: [Account] = []
    var idleAccounts = 0
    var hasProjects: Bool { !projects.isEmpty }

    static let empty = OverviewSnapshot()
}

extension OverviewSnapshot {
    /// Builds the snapshot. `attention` is what the Mac shows (limit notices and dismissed items
    /// already filtered out). `lastMessage` reads a session's latest message (the store keeps it live).
    @MainActor
    static func build(projects: [Project], sessions: [Session], attention: [Attention], proposals: [Proposal],
                      accounts: [Account], harnesses: [HarnessInfo],
                      title: (Session) -> String, lastMessage: (Session) -> String?,
                      dismissable: (Attention, Session) -> Bool, tasks: [BoardTask] = [],
                      waitingDismissed: [SessionID: String] = [:], now: Date = .now) -> OverviewSnapshot {
        let projectByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let order = Dictionary(projects.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let harnessByID = Dictionary(harnesses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let accountByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let mine = sessions.filter { projectByID[$0.projectID] != nil }
        let sessionByID = Dictionary(mine.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // A verifier line per assignee; a running check wins over an old failed one.
        var verifying: [SessionID: String] = [:]
        for t in tasks.sorted(by: { $0.isVerifying != $1.isVerifying ? !$0.isVerifying : $0.updatedAt < $1.updatedAt }) {
            if let a = t.assignee, let line = t.verificationLine { verifying[a] = line }
        }
        func agent(_ s: Session) -> OverviewAgent {
            let h = harnessByID[s.harnessID]
            return OverviewAgent(session: s, projectID: s.projectID, projectName: projectByID[s.projectID]?.name ?? "",
                                 title: s.isCoordinator ? "Coordinator" : title(s),
                                 account: s.accountID.flatMap { accountByID[$0]?.label } ?? h?.shortName ?? s.harnessID,
                                 glyph: h?.glyph ?? "terminal", verification: verifying[s.id])
        }
        // An agent whose finished task is being verified still counts as working.
        let checking = Set(tasks.filter(\.isVerifying).compactMap(\.assignee))

        // Needs you: blocking prompts first, then errors and notes, then approvals, then go-aheads.
        var needs: [OverviewNeed] = []
        let shown = attention.filter { sessionByID[$0.sessionID] != nil }
        func weight(_ a: Attention) -> Int {
            switch a.kind {
            case .permission, .question: 0
            case .error, .resources, .limit: 1
            case .idle: 2
            }
        }
        for a in shown.sorted(by: { weight($0) != weight($1) ? weight($0) < weight($1) : $0.createdAt < $1.createdAt }) {
            guard let s = sessionByID[a.sessionID] else { continue }
            needs.append(.attention(a, agent(s), dismissable: dismissable(a, s)))
        }
        let open = proposals.filter { $0.state == .open && projectByID[$0.projectID] != nil }
            .sorted { $0.createdAt < $1.createdAt }
        var spawnGroups: [String: [Proposal]] = [:]
        var groupOrder: [String] = []
        for p in open where p.kind == .idea && !p.spawn.isEmpty {
            let key = p.projectID + "|" + (p.sessionID ?? "")
            if spawnGroups[key] == nil { groupOrder.append(key) }
            spawnGroups[key, default: []].append(p)
        }
        for key in groupOrder {
            guard let ps = spawnGroups[key], let first = ps.first else { continue }
            needs.append(.spawns(ps, projectID: first.projectID, projectName: projectByID[first.projectID]?.name ?? "",
                                 from: first.sessionID.flatMap { sessionByID[$0] }.map(agent)))
        }
        for p in open where !(p.kind == .idea && !p.spawn.isEmpty) {
            needs.append(.proposal(p, projectName: projectByID[p.projectID]?.name ?? "",
                                   from: p.sessionID.flatMap { sessionByID[$0] }.map(agent)))
        }
        let withItem = Set(shown.map(\.sessionID))
        let asking = Set(open.compactMap(\.sessionID))
        var waitingIDs: Set<SessionID> = []
        for s in mine where (s.state == .done || s.state == .ready) && !withItem.contains(s.id) && !asking.contains(s.id) {
            guard let m = lastMessage(s), WaitsOnOwner.matches(m), waitingDismissed[s.id] != m else { continue }
            needs.append(.waiting(agent(s), message: m))
            waitingIDs.insert(s.id)
        }

        // Working, by project order, the coordinator first in each.
        func projectRank(_ s: Session) -> Int { order[s.projectID] ?? Int.max }
        let working = mine.filter {
            ([.working, .starting, .waitingForResources, .needsInput].contains($0.state) || ($0.state != .exited && checking.contains($0.id)))
                && !withItem.contains($0.id) && !waitingIDs.contains($0.id)
        }
            .sorted {
                projectRank($0) != projectRank($1) ? projectRank($0) < projectRank($1)
                    : $0.isCoordinator != $1.isCoordinator ? $0.isCoordinator : $0.startedAt < $1.startedAt
            }
        let resting = mine.filter {
            [.done, .ready, .rateLimited, .error, .parked].contains($0.state) && !withItem.contains($0.id) && !waitingIDs.contains($0.id)
                && !checking.contains($0.id)
        }.sorted { $0.updatedAt > $1.updatedAt }
        let ended = mine.filter { $0.state == .exited }.sorted { $0.updatedAt > $1.updatedAt }

        // Projects: busy ones first (in the user's order), then the rest by last run.
        let byProject = Dictionary(grouping: mine, by: \.projectID)
        let summaries = projects.map { p -> OverviewProject in
            let live = (byProject[p.id] ?? []).filter { $0.state != .exited }
            let busy = !live.isEmpty
            return OverviewProject(project: p, summary: summary(live, lastActive: p.lastActiveAt, now: now), busy: busy)
        }
        let busy = summaries.filter(\.busy)
        let quiet = summaries.filter { !$0.busy }.sorted { $0.project.lastActiveAt > $1.project.lastActiveAt }

        let used = accounts.filter { $0.usage?.fraction != nil || $0.weeklyUsage?.fraction != nil }
            .sorted { ($0.usage?.fraction ?? $0.weeklyUsage?.fraction ?? 0) > ($1.usage?.fraction ?? $1.weeklyUsage?.fraction ?? 0) }
        return OverviewSnapshot(needs: needs, working: working.map(agent), resting: resting.map(agent),
                                ended: ended.map(agent), projects: busy + quiet,
                                accounts: used, idleAccounts: accounts.count - used.count)
    }

    /// "2 working · 1 done", "1 at limit", "Last run 3 days ago".
    static func summary(_ live: [Session], lastActive: Date, now: Date) -> String {
        guard !live.isEmpty else {
            let s = max(0, Int(now.timeIntervalSince(lastActive)))
            let age = s < 60 ? "just now" : s < 3600 ? "\(s / 60)m ago" : s < 86_400 ? "\(s / 3600)h ago"
                : s / 86_400 == 1 ? "yesterday" : "\(s / 86_400) days ago"
            return "Last run \(age)"
        }
        func n(_ states: Set<SessionState>) -> Int { live.filter { states.contains($0.state) }.count }
        let parts = [(n([.needsInput]), "needs you"), (n([.working, .starting, .waitingForResources]), "working"),
                     (n([.done, .ready, .parked]), "idle"), (n([.rateLimited]), "at limit"), (n([.error]), "stopped")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.joined(separator: " \u{00B7} ")
    }
}

/// An agent's last message asks the user for a go-ahead: "awaiting the owner's go for phone install",
/// "waiting on your approval", "say go and I'll install it". Kept narrow: a question the agent asks
/// in passing ("want me to also…?") is not a request to act.
enum WaitsOnOwner {
    private static let patterns: [String] = [
        #"\b(await(s|ing)?|waiting (for|on))\b[^.;\n]{0,24}\b(you|your|owner'?s?|the owner)\b"#,
        #"\byour (go|go-ahead|ok|okay|approval|confirmation|sign-?off|say-so)\b"#,
        #"\b(owner'?s?|user'?s?) (go|go-ahead|ok|okay|approval|confirmation|sign-?off)\b"#,
        #"\bsay (go|the word)\b"#,
        #"\bonce you (approve|confirm|say)\b"#,
        #"\bneeds? (your|the owner'?s?) (approval|go|go-ahead|ok|okay)\b"#,
    ]
    private static let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func matches(_ text: String) -> Bool {
        // The ask sits at the end of a turn; only the last part of a long message counts.
        let tail = String(text.suffix(400))
        let range = NSRange(tail.startIndex..., in: tail)
        return regexes.contains { $0.firstMatch(in: tail, range: range) != nil }
    }
}
