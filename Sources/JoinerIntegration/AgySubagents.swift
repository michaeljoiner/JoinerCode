import Foundation
import Darwin
import SQLite3
import JoinerProtocol

/// Antigravity's subagents for one session. agy keeps a summary row per conversation in
/// `~/.gemini/antigravity-cli/conversation_summaries.db`; a subagent's row names its parent in
/// `parent_conversation_id`. Its steps are binary protobuf, so only status, kind and step count are
/// shown (no transcript).
///
/// Event driven: a vnode watch on the database's WAL file, coalesced to one query a second, and only
/// while the session's process runs. Queue-confined.
final class AgySubagentWatcher: @unchecked Sendable {
    static let directory = folder(home: FileManager.default.homeDirectoryForCurrentUser.path)

    /// `<home>/.gemini/antigravity-cli`. An account runs agy with its own HOME, so its files live there.
    static func folder(home: String) -> String { home + "/.gemini/antigravity-cli" }

    private let directory: String

    private let queue = DispatchQueue(label: "joinerd.agy-subagents")
    private let conversationID: @Sendable () -> String?
    private let emit: @Sendable ([SubagentSignal]) -> Void
    private var source: DispatchSourceFileSystemObject?
    /// While the WAL file doesn't exist: a watch on the folder (or its parent) that retries the attach.
    private var folderSource: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var known: [String: Row] = [:]
    private var stopped = false
    private var reopenAttempts = 0

    struct Row: Equatable {
        var id: String
        var parent: String
        var agent: String
        var running: Bool
        var killed: Bool
        var steps: Int
    }

    /// Told each new conversation id agy names (the first message of a session started without a
    /// prompt, `/clear`), so phones stuck on "hasn't started yet" get the Reader without reopening.
    private let onConversation: (@Sendable (String) -> Void)?
    private var reportedConversation: String?

    init(directory: String = AgySubagentWatcher.directory, conversationID: @escaping @Sendable () -> String?,
         onConversation: (@Sendable (String) -> Void)? = nil,
         emit: @escaping @Sendable ([SubagentSignal]) -> Void) {
        self.directory = directory; self.conversationID = conversationID; self.onConversation = onConversation; self.emit = emit
    }

    func start() { queue.async { self.attach(); self.schedule() } }

    func stop() {
        queue.async {
            self.stopped = true
            self.source?.cancel(); self.source = nil
            self.folderSource?.cancel(); self.folderSource = nil
            self.pending?.cancel(); self.pending = nil
        }
    }

    private func attach() {
        guard !stopped, source == nil else { return }
        let fd = open(directory + "/conversation_summaries.db-wal", O_EVTONLY)
        // SQLite removes the WAL when its last connection closes, and agy may not have made the folder
        // yet: watch the folder (or its parent) and try again when something is created in it.
        guard fd >= 0 else { watchFolder(); return }
        folderSource?.cancel(); folderSource = nil
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                          queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            if s.data.contains(.delete) || s.data.contains(.rename) {
                // Checkpointed away; the next write recreates it (the folder watch catches that).
                self.source?.cancel(); self.source = nil
                self.attach()
            }
            self.schedule()
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
    }

    private func watchFolder() {
        guard !stopped, folderSource == nil else { return }
        let parent = (directory as NSString).deletingLastPathComponent
        let own = open(directory, O_EVTONLY)
        let fd = own >= 0 ? own : open(parent, O_EVTONLY)
        guard fd >= 0 else { return }
        let onParent = own < 0
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .link], queue: queue)
        s.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            if onParent {
                // Waiting for the folder itself: once it exists, watch it instead.
                guard FileManager.default.fileExists(atPath: self.directory) else { return }
                self.folderSource?.cancel(); self.folderSource = nil
                self.watchFolder()
            }
            self.attach()   // cancels the folder watch once the WAL is open
            if self.source != nil { self.schedule() }
        }
        s.setCancelHandler { close(fd) }
        folderSource = s
        s.resume()
        // Created between the failed open and this watch: no event will come for it.
        if FileManager.default.fileExists(atPath: directory + "/conversation_summaries.db-wal") {
            attach()
            if source != nil { schedule() }
        }
    }

    private func schedule() {
        guard !stopped, pending == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.check()
        }
        pending = w
        queue.asyncAfter(deadline: .now() + 1, execute: w)
    }

    private func check() {
        guard !stopped, let root = conversationID(), !root.isEmpty else { return }
        if root != reportedConversation {
            reportedConversation = root
            onConversation?(root)
        }
        let rows = Self.children(of: root, dbPath: directory + "/conversation_summaries.db")
        var signals: [SubagentSignal] = []
        for r in rows {
            let old = known[r.id]
            if old == nil {
                let title = r.agent.isEmpty ? "Subagent" : r.agent.prefix(1).uppercased() + r.agent.dropFirst()
                signals.append(.started(id: r.id, title: title, kind: r.agent.isEmpty ? nil : r.agent,
                                        parentID: r.parent == root ? nil : r.parent, at: Date()))
            }
            if r.steps != old?.steps, r.steps > 0 {
                signals.append(.activity(id: r.id, line: r.steps == 1 ? "1 step" : "\(r.steps) steps", callID: nil))
            }
            if !r.running, old?.running != false {
                signals.append(.finished(id: r.id, failed: r.killed))
            }
            known[r.id] = r
        }
        if !signals.isEmpty { emit(signals) }
    }

    /// Children and grandchildren of `root` (depth-first ids), read-only.
    static func children(of root: String, dbPath: String) -> [Row] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        let sql = """
        WITH RECURSIVE tree(id) AS (
            SELECT conversation_id FROM conversation_summaries WHERE parent_conversation_id = ?1
            UNION SELECT c.conversation_id FROM conversation_summaries c JOIN tree t ON c.parent_conversation_id = t.id
        )
        SELECT conversation_id, parent_conversation_id, agent_name, status, killed, step_count
        FROM conversation_summaries WHERE conversation_id IN (SELECT id FROM tree) LIMIT 60
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, root, -1, transient)
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        var out: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let status = text(3)
            out.append(Row(id: text(0), parent: text(1), agent: text(2),
                           running: status.hasSuffix("_RUNNING") || status.hasSuffix("_BUSY") || status.hasSuffix("_CANCELING"),
                           killed: sqlite3_column_int(stmt, 4) != 0, steps: Int(sqlite3_column_int(stmt, 5))))
        }
        return out
    }
}
