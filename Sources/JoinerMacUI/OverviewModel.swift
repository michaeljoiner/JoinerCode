import Foundation
import JoinerProtocol
import JoinerCore

// What the Inbox shows, as plain values: everything waiting on the owner, in the shared
// `NeedsYouOrder`. Built from the store by `AppModel.inboxSnapshot`, and from fixtures by the tests.

/// The agent a card belongs to.
struct OverviewAgent: Identifiable, Equatable {
    var session: Session
    var projectID: ProjectID
    var projectName: String
    /// The tab name ("Coordinator" for a coordinator).
    var title: String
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

struct OverviewSnapshot: Equatable {
    var needs: [OverviewNeed] = []
    /// The projects the cards belong to, for their icons.
    var projects: [ProjectID: Project] = [:]

    static let empty = OverviewSnapshot()
}

extension OverviewSnapshot {
    /// Builds the snapshot. `attention` is what the Mac shows (limit notices and dismissed items
    /// already filtered out). `lastMessage` reads a session's latest message (the store keeps it live).
    @MainActor
    static func build(projects: [Project], sessions: [Session], attention: [Attention], proposals: [Proposal],
                      title: (Session) -> String, lastMessage: (Session) -> String?,
                      dismissable: (Attention, Session) -> Bool,
                      waitingDismissed: [SessionID: String] = [:]) -> OverviewSnapshot {
        let projectByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let mine = sessions.filter { projectByID[$0.projectID] != nil }
        let sessionByID = Dictionary(mine.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        func agent(_ s: Session) -> OverviewAgent {
            OverviewAgent(session: s, projectID: s.projectID, projectName: projectByID[s.projectID]?.name ?? "",
                          title: s.isCoordinator ? "Coordinator" : title(s))
        }

        // Needs you, in the one order every client uses (`NeedsYouOrder`): questions and permission
        // requests, then proposals, then failures and other trouble, then idle prompts and go-aheads.
        // Oldest first inside a group.
        var ranked: [(need: OverviewNeed, group: Int, at: Date)] = []
        let shown = attention.filter { sessionByID[$0.sessionID] != nil }
        for a in shown {
            guard let s = sessionByID[a.sessionID] else { continue }
            ranked.append((.attention(a, agent(s), dismissable: dismissable(a, s)), NeedsYouOrder.group(a.kind), a.createdAt))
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
            ranked.append((.spawns(ps, projectID: first.projectID, projectName: projectByID[first.projectID]?.name ?? "",
                                   from: first.sessionID.flatMap { sessionByID[$0] }.map(agent)),
                           NeedsYouOrder.proposalGroup, first.createdAt))
        }
        for p in open where !(p.kind == .idea && !p.spawn.isEmpty) {
            ranked.append((.proposal(p, projectName: projectByID[p.projectID]?.name ?? "",
                                     from: p.sessionID.flatMap { sessionByID[$0] }.map(agent)),
                           NeedsYouOrder.proposalGroup, p.createdAt))
        }
        let withItem = Set(shown.map(\.sessionID))
        let asking = Set(open.compactMap(\.sessionID))
        for s in mine where (s.state == .done || s.state == .ready) && !withItem.contains(s.id) && !asking.contains(s.id) {
            guard let m = lastMessage(s), WaitsOnOwner.matchesCached(m), waitingDismissed[s.id] != m else { continue }
            // A go-ahead is an idle prompt the agent wrote in prose.
            ranked.append((.waiting(agent(s), message: m), NeedsYouOrder.group(.idle), s.updatedAt))
        }
        let needs = ranked.sorted {
            NeedsYouOrder.precedes(group: $0.group, createdAt: $0.at, id: $0.need.id, group: $1.group, createdAt: $1.at, id: $1.need.id)
        }.map(\.need)
        let used = Set(needs.map(\.projectID))
        return OverviewSnapshot(needs: needs, projects: projectByID.filter { used.contains($0.key) })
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

    @MainActor private static var known: [String: Bool] = [:]

    /// `matches`, remembered: the Inbox and its badge ask again about the same idle agents' messages on
    /// every change.
    @MainActor static func matchesCached(_ text: String) -> Bool {
        let tail = String(text.suffix(400))
        if let hit = known[tail] { return hit }
        if known.count > 500 { known.removeAll() }
        let result = matches(tail)
        known[tail] = result
        return result
    }

    static func matches(_ text: String) -> Bool {
        // The ask sits at the end of a turn; only the last part of a long message counts.
        let tail = String(text.suffix(400))
        let range = NSRange(tail.startIndex..., in: tail)
        return regexes.contains { $0.firstMatch(in: tail, range: range) != nil }
    }
}

extension AppModel {
    /// Everything waiting on the owner as the Inbox lists it. The sidebar badge counts this too, so
    /// the number always equals the cards.
    var inboxSnapshot: OverviewSnapshot {
        OverviewSnapshot.build(
            projects: visibleProjects, sessions: store.sessions, attention: visibleAttention, proposals: store.proposals,
            title: { displayTitle($0) }, lastMessage: { [store] in store.live($0.id).lastMessage },
            dismissable: { a, s in Self.attentionDismissable(a, session: s) }, waitingDismissed: dismissedWaiting)
    }

    var inboxCount: Int { inboxSnapshot.needs.count }
}
