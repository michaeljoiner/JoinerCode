import Foundation
import Darwin

/// Non-blocking writer for one fd. Tries a direct write first, queues the rest, and flushes from a
/// DispatchSourceWrite that only runs while data is pending. Confined to `queue`.
///
/// The backlog is drained by advancing an offset instead of re-copying what is left after every
/// partial write. A unix socket takes about 8 KB per write, so re-copying turned a 4 MB attach
/// replay into roughly 1 GB of memmove on the daemon queue.
final class FDWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    /// Most bytes queued before the writer gives up on the reader (see `onOverflow`).
    var maxPending: Int
    /// Bytes not yet written start at `sent`.
    private var pending = Data()
    private var sent = 0
    private var source: DispatchSourceWrite?
    private var active = false
    private(set) var closed = false
    var onFailure: (() -> Void)?
    var onDrain: (() -> Void)?
    /// When set, a backlog past `maxPending` doesn't close the writer: the backlog is dropped, writes
    /// are discarded until this runs (once, on `queue`, after the current call returns), and then the
    /// writer carries on. The owner sends a fresh replay from here. Without it, an overflow fails.
    /// The replay must come from a source that already holds every byte dropped meanwhile (the
    /// daemon appends to the output ring before it fans out), and it should start with ESC, since
    /// the reader may have been left inside a sequence the dropped backlog would have finished.
    var onOverflow: (() -> Void)?
    /// Dropping writes until `onOverflow` has run.
    private var resyncing = false
    private var deadlineToken = 0

    /// Once at least this much of `pending` is written, the rest is compacted on the next append.
    private static let compactAfter = 256 * 1024

    /// A cap for a terminal attacher: a few seconds of heavy output. Past it, the attacher gets a
    /// fresh replay instead of the backlog.
    static let attachMaxPending = 2 * 1024 * 1024

    init(fd: Int32, queue: DispatchQueue, maxPending: Int = 16 * 1024 * 1024) {
        self.fd = fd; self.queue = queue; self.maxPending = maxPending
    }

    /// A writer dropped without `close()` must not release a suspended source: libdispatch traps on that.
    deinit {
        if let s = source {
            if !active { s.resume() }
            s.cancel()
        }
    }

    var isIdle: Bool { pending.count == sent }

    /// Bytes queued but not written yet.
    var pendingCount: Int { pending.count - sent }

    func write(_ data: Data) {
        guard !closed, !resyncing, !data.isEmpty else { return }
        if isIdle {
            let n = rawWrite(data, from: 0)
            if n < 0 { fail(); return }
            if n == data.count { return }
            // Keep the caller's buffer (copy on write) and remember how far it got.
            pending = data; sent = n
        } else {
            if sent >= Self.compactAfter && sent * 2 >= pending.count {
                pending = Data(pending.dropFirst(sent)); sent = 0
            }
            pending.append(data)
        }
        if pendingCount > maxPending { overflow(); return }
        activate()
    }

    /// Closes the writer (and calls `onFailure`) if it still has data pending `seconds` from now.
    /// For a writer that closes once drained, so a reader that stopped reading can't hold it open.
    func failIfPending(after seconds: Double) {
        guard !closed else { return }
        deadlineToken += 1
        let token = deadlineToken
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, !self.closed, self.deadlineToken == token, !self.isIdle else { return }
            self.fail()
        }
    }

    private func overflow() {
        guard onOverflow != nil else { fail(); return }
        pending = Data(); sent = 0
        if active { active = false; source?.suspend() }
        resyncing = true
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.resyncing = false
            self.onOverflow?()
        }
    }

    /// Writes `data` starting at byte `start` (relative to its first byte). Returns bytes written
    /// from `start`, or -1 on a hard error.
    private func rawWrite(_ data: Data, from start: Int) -> Int {
        var offset = start
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while offset < raw.count {
                let n = Darwin.write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { return true }
                    return false
                }
                offset += n
            }
            return true
        }
        return ok ? offset - start : -1
    }

    private func activate() {
        if source == nil {
            let s = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [weak self] in self?.flush() }
            source = s
        }
        if !active { active = true; source?.resume() }
    }

    private func flush() {
        guard !closed else { return }
        let n = rawWrite(pending, from: sent)
        if n < 0 { fail(); return }
        sent += n
        if isIdle {
            pending = Data(); sent = 0
            if active { active = false; source?.suspend() }
            onDrain?()
        }
    }

    private func fail() {
        let f = onFailure
        close()
        f?()
    }

    func close() {
        guard !closed else { return }
        closed = true
        pending = Data(); sent = 0
        if let s = source {
            if !active { s.resume() }
            s.cancel()
            source = nil
        }
        active = false
    }
}
