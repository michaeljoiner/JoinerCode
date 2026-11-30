import Foundation
import JoinerProtocol

// Structured copies of the list-style coordination tools (`peers_list`, `task_list`). The text stays
// what the agent reads; the object rides in the first text block's `_meta["joiner/structured"]`, which
// the MCP bridge lifts into `structuredContent` (same convention as the tool router's `ToolOutput`).

extension Daemon {
    /// An MCP content array with one text block that carries `object` as its structured result.
    static func structuredTextContent(_ text: String, _ object: [String: Any]) -> String {
        var item: [String: Any] = ["type": "text", "text": text]
        if JSONSerialization.isValidJSONObject(object) { item["_meta"] = ["joiner/structured": object] }
        guard let d = try? JSONSerialization.data(withJSONObject: [item], options: [.sortedKeys]) else { return textContent(text) }
        return String(decoding: d, as: UTF8.self)
    }

    /// `peers_list` as data: every live agent in `me`'s project, oldest first. Must run on the daemon queue.
    func peersStructured(for me: Session) -> [String: Any] {
        let peers = sessions.values.filter { $0.projectID == me.projectID && $0.state != .exited }.sorted { $0.startedAt < $1.startedAt }
        let now = Date()
        let list: [[String: Any]] = peers.map { p in
            var o: [String: Any] = [
                "id": p.id, "title": p.title, "harness": p.harnessID, "state": p.state.rawValue,
                "you": p.id == me.id, "coordinator": p.isCoordinator,
                "claims": coord.store.claims(of: p.id, now: now).map(\.pattern),
            ]
            if let act = p.activity ?? p.lastMessage { o["doing"] = String(act.prefix(120)).replacingOccurrences(of: "\n", with: " ") }
            if let t = p.taskID.flatMap({ coord.store.tasks[$0] }) { o["task"] = ["id": t.id, "number": t.number, "title": t.title] }
            if let d = system?.devices.first(where: { $0.holderSessionID == p.id }) { o["device"] = d.name }
            if let j = system?.heavyJobs.first(where: { $0.sessionID == p.id }) { o["heavyJob"] = j.kind.rawValue }
            if let wt = p.worktree { o["branch"] = wt.branch }
            if let ch = p.changes { o["changes"] = ["files": ch.filesChanged, "insertions": ch.insertions, "deletions": ch.deletions] }
            return o
        }
        return ["peers": list]
    }

    /// Characters of a task's note task_list shows; notes were 45% of the list.
    static let listNoteLimit = 120

    /// `task_list` as data, in the same order as the text.
    func tasksStructured(_ tasks: [BoardTask]) -> [String: Any] {
        let list: [[String: Any]] = tasks.map { t in
            // No task or assignee ids: every board tool takes the number, and the ids made up a sixth of a
            // 29.5K-character list (Nov 15, 72 open tasks) that coordinators reread all day.
            var o: [String: Any] = [
                "number": t.number, "title": t.title, "status": Self.wireStatus(t.status),
            ]
            let blockers = coord.store.unfinishedBlockers(of: t)
            if !blockers.isEmpty { o["blockedBy"] = blockers }
            if let a = t.assignee { o["assignee"] = sessions[a]?.title ?? a }
            // The list stays small; task_get has the whole note.
            if let n = t.note { o["note"] = n.count > Self.listNoteLimit ? String(n.prefix(Self.listNoteLimit)) + "… (task_get for the rest)" : n }
            return o
        }
        return ["tasks": list]
    }

    /// The status spelling agents use in `task_update` (`in_progress`, not the Swift case name).
    static func wireStatus(_ s: TaskStatus) -> String {
        switch s {
        case .pending: "pending"
        case .inProgress: "in_progress"
        case .review: "review"
        case .done: "done"
        }
    }
}
