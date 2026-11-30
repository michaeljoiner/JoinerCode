import Foundation
import Darwin
import JoinerProtocol

/// A conversation served by the harness itself rather than a file the daemon tails: OpenCode's live
/// message cache, agy's conversation database. `open` names turns that can still change (a text part
/// being written, a running tool), so a forward page starts no later than the oldest of them.
public struct ReadableServedTurns: Sendable {
    public var turns: [ReadableTurn]
    public var open: Set<String>
    public init(turns: [ReadableTurn], open: Set<String> = []) { self.turns = turns; self.open = open }
}

/// What a launcher can offer the Readable view beyond `subagentTurns`. Optional: the daemon checks
/// `launcher as? ReadableServing`, like `DirectPromptLauncher`.
public protocol ReadableServing: Sendable {
    /// The main conversation's turns, nil when this launcher doesn't serve this session's harness.
    func readableTurns(session: Session, conversationID: String) async throws -> ReadableServedTurns?
    /// A file whose writes mean the conversation changed (agy's database), watched while a reader looks.
    func readableWatchPath(session: Session, conversationID: String) -> String?
    /// The unix socket of the session's own `codex app-server`, when it was started with one.
    func readableCodexAppServer(session: Session) -> String?
}

public extension ReadableServing {
    func readableTurns(session: Session, conversationID: String) async throws -> ReadableServedTurns? { nil }
    func readableWatchPath(session: Session, conversationID: String) -> String? { nil }
    func readableCodexAppServer(session: Session) -> String? { nil }
}

extension ReadableServedTurns {
    /// A page of the served turns, with the same rules as a tailed transcript: the newest 200 for a
    /// first page, from `after` (or the oldest open turn) for a forward page, and up to 150 before a
    /// turn for `ReadableCursor.before`. A forward page more than `limit` turns long is the newest
    /// window instead, with `hasEarlier`.
    func page(after: String?, limit: Int = 200) -> ReadableTurnsPage {
        let cursor = turns.last?.id
        if let before = ReadableCursor.beforeID(after) {
            guard let i = turns.firstIndex(where: { $0.id == before }) else {
                return ReadableTurnsPage(available: true, cursor: cursor, hasEarlier: false)
            }
            let from = max(0, i - ReadableCursor.earlierLimit)
            return ReadableTurnsPage(available: true, turns: Array(turns[from..<i]), cursor: cursor, hasEarlier: from > 0)
        }
        guard !turns.isEmpty else { return ReadableTurnsPage(available: true, hasEarlier: after == nil ? false : nil) }
        var start = max(0, turns.count - limit)
        var known = false
        if let after, let i = turns.firstIndex(where: { $0.id == after }) {
            known = true
            start = i
            if !open.isEmpty, let j = turns.firstIndex(where: { open.contains($0.id) }), j < start { start = j }
            // Too far behind: the newest window instead of everything since.
            if turns.count - start > limit { start = turns.count - limit; known = false }
        }
        // An unknown `after` gets a fresh window, flagged like a first page (see `ReadableTurnLog.page`).
        return ReadableTurnsPage(available: true, turns: Array(turns[start...]), cursor: cursor,
                                 hasEarlier: known ? nil : start > 0)
    }
}

/// Watches one file for writes (agy's conversation database) and calls `changed`, coalesced, while
/// a reader holds the lease. No polling: a vnode source, reopened a few times if the file is
/// replaced or not created yet. Queue-confined (the daemon queue).
final class ReadableFileWatch: @unchecked Sendable {
    let path: String
    private let queue: DispatchQueue
    private let changed: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var reopenAttempts = 0
    var leaseUntil = Date.distantPast

    init(path: String, queue: DispatchQueue, changed: @escaping () -> Void) {
        self.path = path; self.queue = queue; self.changed = changed
    }

    var leaseActive: Bool { leaseUntil > Date() }

    func renewLease() {
        leaseUntil = Date().addingTimeInterval(ReadableSource.leaseSeconds)
        if source == nil { reopenAttempts = 0; attach() }
    }

    func stop() { source?.cancel(); source = nil }

    private func attach() {
        guard source == nil else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { scheduleReopen(); return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete],
                                                          queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.leaseActive else { self.stop(); return }
            if s.data.contains(.rename) || s.data.contains(.delete) {
                self.stop()
                self.reopenAttempts = 0
                self.scheduleReopen()
            }
            self.changed()
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
    }

    private func scheduleReopen() {
        guard leaseActive, reopenAttempts < 8 else { return }
        reopenAttempts += 1
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.source == nil, self.leaseActive else { return }
            self.attach()
        }
    }
}
