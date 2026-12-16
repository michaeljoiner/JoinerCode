import Foundation
import Darwin
import Synchronization
import JoinerHarness
import JoinerDaemonKit
import JoinerProtocol

/// Codex's subagents for one session, from `thread_spawn_edges` in its state database. The session's
/// own thread is found by working directory and start time once Codex creates it (after the first
/// prompt), then reported through `onThread` so the daemon can resume and read it.
///
/// It also follows the thread's rollout file for turn starts and ends (`onTurn`): Codex's terminal UI
/// has no hooks, so without this a terminal Codex session stays working after its first turn.
///
/// Event driven: vnode watches on the database, its WAL and the rollout, coalesced to one query a
/// second, and only while the session runs. Queue-confined.
final class CodexSubagentWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "joinerd.codex-subagents")
    private let home: String
    private let cwd: String
    private let startedAt: Date
    private let onThread: @Sendable (String) -> Void
    private let emit: @Sendable ([SubagentSignal]) -> Void
    private let onTurn: @Sendable (TurnEvent) -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var rollout: DispatchSourceFileSystemObject?
    private var rolloutHandle: FileHandle?
    private var rolloutPartial = Data()
    private var pending: DispatchWorkItem?
    private var root: String?
    private var known: [String: CodexState.Child] = [:]
    private var stopped = false
    private let token = UUID()

    /// Thread ids each live watcher has bound to its session, so another session in the same folder
    /// skips them.
    private static let claims = Mutex<[UUID: String]>([:])

    init(home: String, cwd: String, startedAt: Date, threadID: String? = nil,
         onThread: @escaping @Sendable (String) -> Void, emit: @escaping @Sendable ([SubagentSignal]) -> Void,
         onTurn: @escaping @Sendable (TurnEvent) -> Void = { _ in }) {
        self.home = home; self.cwd = cwd; self.startedAt = startedAt; self.root = threadID
        self.onThread = onThread; self.emit = emit; self.onTurn = onTurn
    }

    func start() { queue.async { self.attach(); self.schedule() } }

    func stop() {
        queue.async {
            self.stopped = true
            _ = Self.claims.withLock { $0.removeValue(forKey: self.token) }
            self.sources.forEach { $0.cancel() }; self.sources = []
            self.pending?.cancel(); self.pending = nil
            self.detachRollout()
        }
    }

    private func attach() {
        guard !stopped, sources.isEmpty, let db = CodexState.databasePath(home: home) else {
            // No database yet (first run of Codex): look again shortly.
            if !stopped, sources.isEmpty { queue.asyncAfter(deadline: .now() + 5) { self.attach() } }
            return
        }
        for path in [db, db + "-wal"] {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                              queue: queue)
            s.setEventHandler { [weak self] in
                guard let self else { return }
                if s.data.contains(.delete) || s.data.contains(.rename) {
                    // The WAL was checkpointed away or the database replaced: watch again.
                    self.sources.forEach { $0.cancel() }; self.sources = []
                    self.queue.asyncAfter(deadline: .now() + 2) { self.attach() }
                }
                self.schedule()
            }
            s.setCancelHandler { close(fd) }
            sources.append(s)
            s.resume()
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
        guard !stopped else { return }
        if let id = root, Self.claims.withLock({ $0[token] }) == nil {
            // Resumed with a known id: claim it.
            Self.claims.withLock { $0[token] = id }
        }
        if root == nil {
            let taken = Self.claims.withLock { Set($0.filter { $0.key != token }.values) }
            // Claimed atomically: another watcher may have taken the same thread since `taken` was read.
            let token = token
            if let id = CodexState.threadID(home: home, cwd: cwd, startedAfter: startedAt, excluding: taken),
               Self.claims.withLock({ c -> Bool in
                   guard !c.contains(where: { $0.key != token && $0.value == id }) else { return false }
                   c[token] = id
                   return true
               }) {
                root = id
                onThread(id)
            }
        }
        guard let root else { return }
        if rollout == nil { attachRollout(thread: root) }
        let signals = Self.signals(for: CodexState.children(of: root, home: home), root: root, known: &known)
        if !signals.isEmpty { emit(signals) }
    }

    // MARK: Turns, from the rollout

    /// A turn of the session's own thread starting or ending, from its rollout.
    enum TurnEvent: Equatable, Sendable {
        case started
        /// `message` is Codex's last reply of the turn, trimmed for a card; nil when it had none or
        /// the turn was interrupted.
        case finished(message: String?)
    }

    /// Opens the rollout once Codex has written it. What is already there only counts when its last
    /// turn finished (a resumed thread doesn't carry on an unfinished turn); after that, every turn
    /// start and end as the file grows.
    private func attachRollout(thread: String) {
        guard !stopped, rollout == nil, let path = Daemon.codexRolloutPath(home: home, conversationID: thread),
              let handle = FileHandle(forReadingAtPath: path) else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { try? handle.close(); return }
        rolloutHandle = handle
        rolloutPartial = Data()
        if let last = readRollout().last, case .finished = last { onTurn(last) }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                          queue: queue)
        s.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            if s.data.contains(.delete) || s.data.contains(.rename) {
                // Moved or archived: the next database change finds it again.
                self.detachRollout()
                return
            }
            for e in self.readRollout() { self.onTurn(e) }
        }
        s.setCancelHandler { close(fd) }
        rollout = s
        s.resume()
    }

    private func detachRollout() {
        rollout?.cancel(); rollout = nil
        try? rolloutHandle?.close(); rolloutHandle = nil
        rolloutPartial = Data()
    }

    /// The turn events in what was appended since the last read. A line still being written waits.
    private func readRollout() -> [TurnEvent] {
        guard let handle = rolloutHandle, let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        var buffer = rolloutPartial + data
        guard let lastNewline = buffer.lastIndex(of: UInt8(ascii: "\n")) else { rolloutPartial = buffer; return [] }
        rolloutPartial = Data(buffer[buffer.index(after: lastNewline)...])
        buffer = Data(buffer[..<lastNewline])
        return buffer.split(separator: UInt8(ascii: "\n")).compactMap { Self.turnEvent(Data($0)) }
    }

    private static let turnMarkers = ["\"task_started\"", "\"task_complete\"", "\"turn_aborted\""].map { Data($0.utf8) }

    /// One rollout line as a turn event: `event_msg` lines of type task_started, task_complete (with
    /// `last_agent_message`) and turn_aborted (codex-cli 0.177.3, 2026-12-11). Pure, for tests.
    static func turnEvent(_ line: Data) -> TurnEvent? {
        guard turnMarkers.contains(where: { line.range(of: $0) != nil }),
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "event_msg", let payload = obj["payload"] as? [String: Any] else { return nil }
        switch payload["type"] as? String {
        case "task_started": return .started
        case "task_complete": return .finished(message: (payload["last_agent_message"] as? String).flatMap(cardText))
        case "turn_aborted": return .finished(message: nil)
        default: return nil
        }
    }

    /// Trimmed and capped the way Claude's Stop hook message is (280 characters).
    static func cardText(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.count > 280 ? String(t.prefix(279)) + "…" : t
    }

    /// Started for new children, finished when a child's edge closes. Pure, for tests.
    static func signals(for rows: [CodexState.Child], root: String, known: inout [String: CodexState.Child]) -> [SubagentSignal] {
        var out: [SubagentSignal] = []
        for r in rows {
            let old = known[r.id]
            if old == nil {
                out.append(.started(id: r.id, title: r.name, kind: r.role, parentID: r.parent == root ? nil : r.parent,
                                    at: r.createdAt))
            }
            if !r.running, old?.running != false {
                out.append(.finished(id: r.id, failed: r.failed))
            }
            known[r.id] = r
        }
        return out
    }
}
