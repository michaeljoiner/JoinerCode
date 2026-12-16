import Foundation
import Observation
import JoinerProtocol

// Row models built once per store change, so lists don't filter `store.sessions` in every body.
// Read a project's agents with `model.agents(in:)`: each project has its own observed box, so a view
// redraws only when its project's agents change (not when another project's do). Counts for the
// whole fleet are in `model.tally`.

/// Counts across every session and attention item.
struct SessionTally: Equatable, Sendable {
    /// Attention items that block an agent (`.idle` notes excluded), as the menu bar and dock show.
    var needYou = 0
    /// Working or starting.
    var working = 0
    var done = 0
    /// `SessionState.isActive`.
    var active = 0
}

/// One project's agents as the sidebar and the tab bar show them.
///
/// The sessions are copies from the last structural change: their metrics, activity, last message,
/// memory and `updatedAt` can be stale. Views showing those read `store.live(id)`.
struct ProjectAgents: Equatable, Sendable {
    /// Every session in the project, oldest first.
    var all: [Session] = []
    /// The live coordinator, if any.
    var coordinator: Session?
    /// Live sessions other than the coordinator, in the user's tab order. An ended session with an open
    /// failure card stays here (marked failed) until the card is answered or dismissed.
    var workers: [Session] = []
    /// Ended sessions, oldest first. The History row lists these.
    var ended: [Session] = []
    /// Sessions with an open failure card (`Attention.failure`) that hasn't been dismissed.
    var failed: Set<SessionID> = []
    /// Attention items on this project's agents (`.idle` notes excluded).
    var needYou = 0
    /// Working or starting.
    var working = 0

    static let empty = ProjectAgents()
}

/// Holds one project's `ProjectAgents`; observed on its own.
@MainActor
@Observable
final class ProjectAgentsBox {
    private(set) var value = ProjectAgents.empty
    /// `value` with the per-session live fields cleared: what decides whether views must redraw.
    @ObservationIgnored private var shape = ProjectAgents.empty

    func update(_ new: ProjectAgents) {
        let newShape = Self.shape(of: new)
        guard newShape != shape else { return }
        shape = newShape
        value = new
    }

    private static func shape(of a: ProjectAgents) -> ProjectAgents {
        var c = a
        c.all = a.all.map(rowShape)
        c.coordinator = a.coordinator.map(rowShape)
        c.workers = a.workers.map(rowShape)
        c.ended = a.ended.map(rowShape)
        return c
    }

    /// Matches `SessionLive.shape` in JoinerCore: those fields are observed per session.
    private static func rowShape(_ s: Session) -> Session {
        var c = s
        c.metrics = nil; c.activity = nil; c.lastMessage = nil; c.residentBytes = nil
        c.updatedAt = .distantPast
        return c
    }
}

/// What the rows are built from; a rebuild is skipped when none of it changed.
struct RowInputs: Equatable {
    var sessions: [Session]
    var attention: [Attention]
    var dismissed: [AttentionID: SessionState]
    var projects: [ProjectID]
    var tabOrder: [ProjectID: [SessionID]]
}

extension AppModel {
    /// A project's agents, rebuilt once per change. Reading it subscribes the caller to that project only.
    func agents(in project: ProjectID) -> ProjectAgents {
        rowBoxes[project]?.value ?? .empty
    }

    /// Returns false when nothing it depends on changed (and nothing was rebuilt).
    @discardableResult
    func rebuildRows() -> Bool {
        let inputs = RowInputs(sessions: store.sessions, attention: store.attention, dismissed: dismissedAttention,
                               projects: store.projects.map(\.id), tabOrder: tabOrder)
        guard inputs != rowInputs else { return false }
        rowInputs = inputs

        let projectOf = Dictionary(inputs.sessions.map { ($0.id, $0.projectID) }, uniquingKeysWith: { a, _ in a })
        let stateOf = Dictionary(inputs.sessions.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        var needYouByProject: [ProjectID: Int] = [:]
        var failedIDs: Set<SessionID> = []
        var t = SessionTally()
        // Limit notices and dismissed items don't count (AppModel+Attention.swift).
        for a in inputs.attention where a.kind != .idle
            && Self.attentionShows(a, state: stateOf[a.sessionID], dismissed: inputs.dismissed) {
            t.needYou += 1
            if let p = projectOf[a.sessionID] { needYouByProject[p, default: 0] += 1 }
            if a.failure != nil { failedIDs.insert(a.sessionID) }
        }
        for s in inputs.sessions {
            if s.state == .working || s.state == .starting { t.working += 1 }
            if s.state == .done { t.done += 1 }
            if s.state.isActive { t.active += 1 }
        }
        if t != tally { tally = t }

        let grouped = Dictionary(grouping: inputs.sessions, by: \.projectID)
        let ids = Set(inputs.projects).union(grouped.keys)
        for gone in rowBoxes.keys where !ids.contains(gone) { rowBoxes[gone] = nil }
        for id in ids {
            let all = (grouped[id] ?? []).sorted { $0.startedAt < $1.startedAt }
            let rows = Self.splitRows(all, failed: failedIDs)
            let live = rows.live
            var row = ProjectAgents()
            row.all = all
            row.coordinator = live.first { $0.isCoordinator }
            row.workers = orderedTabs(live.filter { !$0.isCoordinator }, in: id)
            row.ended = rows.ended
            row.failed = failedIDs.intersection(all.map(\.id))
            row.needYou = needYouByProject[id] ?? 0
            row.working = live.filter { $0.state == .working || $0.state == .starting }.count
            let box: ProjectAgentsBox
            if let b = rowBoxes[id] { box = b } else { box = ProjectAgentsBox(); rowBoxes[id] = box }
            box.update(row)
        }
        return true
    }

    /// Live rows and History rows. An ended session with an open failure card stays with the live ones
    /// (5.3.2), so the failure is seen where the agent was.
    nonisolated static func splitRows(_ all: [Session], failed: Set<SessionID>) -> (live: [Session], ended: [Session]) {
        var live: [Session] = [], ended: [Session] = []
        for s in all {
            if s.state != .exited || failed.contains(s.id) { live.append(s) } else { ended.append(s) }
        }
        return (live, ended)
    }

    /// The status mark of a session's sidebar row.
    func statusMark(for s: Session) -> StatusMark {
        StatusMark.of(s.state, failureCard: agents(in: s.projectID).failed.contains(s.id))
    }
}
