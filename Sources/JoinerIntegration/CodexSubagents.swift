import Foundation
import Darwin
import Synchronization
import JoinerHarness
import JoinerProtocol

/// Codex's subagents for one session, from `thread_spawn_edges` in its state database. The session's
/// own thread is found by working directory and start time once Codex creates it (after the first
/// prompt), then reported through `onThread` so the daemon can resume and read it.
///
/// Event driven: vnode watches on the database and its WAL, coalesced to one query a second, and
/// only while the session runs. Queue-confined.
final class CodexSubagentWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "joinerd.codex-subagents")
    private let home: String
    private let cwd: String
    private let startedAt: Date
    private let onThread: @Sendable (String) -> Void
    private let emit: @Sendable ([SubagentSignal]) -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var root: String?
    private var known: [String: CodexState.Child] = [:]
    private var stopped = false
    private let token = UUID()

    /// Thread ids each live watcher has bound to its session, so another session in the same folder
    /// skips them.
    private static let claims = Mutex<[UUID: String]>([:])

    init(home: String, cwd: String, startedAt: Date, threadID: String? = nil,
         onThread: @escaping @Sendable (String) -> Void, emit: @escaping @Sendable ([SubagentSignal]) -> Void) {
        self.home = home; self.cwd = cwd; self.startedAt = startedAt; self.root = threadID
        self.onThread = onThread; self.emit = emit
    }

    func start() { queue.async { self.attach(); self.schedule() } }

    func stop() {
        queue.async {
            self.stopped = true
            _ = Self.claims.withLock { $0.removeValue(forKey: self.token) }
            self.sources.forEach { $0.cancel() }; self.sources = []
            self.pending?.cancel(); self.pending = nil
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
        let signals = Self.signals(for: CodexState.children(of: root, home: home), root: root, known: &known)
        if !signals.isEmpty { emit(signals) }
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
