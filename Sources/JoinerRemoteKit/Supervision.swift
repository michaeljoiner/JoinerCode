import Foundation

// Small, pure pieces of the phone's connection supervision, kept apart from the sockets so they can
// be tested: backoff timing, dead-link detection, a hard deadline for calls that may never return,
// and a grace period before "disconnected" reaches the UI.

/// Delay schedule between connection attempts: immediate-ish first retry, then exponential with
/// jitter, capped at 8 seconds (the Mac is on the owner's own tailnet; a long cap only makes a
/// recovered Mac wait to be noticed). A session that dies soon after its welcome counts as a failure, so a link that
/// connects and drops in a loop backs off instead of hammering the Mac.
public struct ReconnectBackoff: Sendable, Equatable {
    public var first: Double = 0.25
    public var base: Double = 0.5
    public var cap: Double = 8
    /// A session shorter than this does not clear the failure count.
    public var stableAfter: Double = 10
    public private(set) var attempt = 0

    public init() {}

    /// The attempt could not reach a welcome.
    public mutating func failed() { attempt = min(attempt + 1, 32) }

    /// A session got as far as a welcome and then ended after `lasted` seconds.
    public mutating func sessionEnded(lasted: Double) {
        if lasted >= stableAfter { attempt = 0 } else { attempt = min(attempt + 1, 32) }
    }

    /// Something changed that makes a retry worthwhile right now (network path, foreground).
    public mutating func reset() { attempt = 0 }

    /// Seconds to wait before the next attempt. `random` is in 0...1 (injectable for tests).
    public func delay(random: Double = .random(in: 0...1)) -> Double {
        let ceiling = attempt == 0 ? first : min(cap, base * pow(2, Double(attempt - 1)))
        return ceiling * (0.5 + 0.5 * min(max(random, 0), 1))
    }
}

/// Tracks whether an established connection is still carrying traffic. Any inbound frame counts as
/// proof of life. A probe (ping) sets a deadline; the link is dead when the deadline passes with
/// nothing received.
public struct LinkLiveness: Sendable, Equatable {
    public private(set) var deadline: ContinuousClock.Instant?

    public init() {}

    public mutating func inbound() { deadline = nil }

    /// Records that a probe went out. An earlier outstanding deadline is kept.
    public mutating func probeSent(at now: ContinuousClock.Instant, timeout: Duration) {
        let d = now + timeout
        if let existing = deadline, existing <= d { return }
        deadline = d
    }

    public func isDead(at now: ContinuousClock.Instant) -> Bool {
        guard let deadline else { return false }
        return now >= deadline
    }
}

/// Runs `body` but gives up waiting after `timeout`, even when `body` ignores cancellation (the
/// embedded Tailscale dial does). A result that arrives after the deadline goes to `late` so the
/// caller can release it. Cancelling the caller also ends the wait at once.
public func withHardTimeout<T: Sendable>(
    _ timeout: Duration,
    late: @escaping @Sendable (T) -> Void = { _ in },
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let gate = HardTimeoutGate<T>(late: late)
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            gate.install(cont)
            let work = Task {
                do { gate.finish(.success(try await body())) } catch { gate.finish(.failure(error)) }
            }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { gate.finish(.failure(RemoteError.timedOut)) }
            }
            gate.attach(work: work, timer: timer)
        }
    } onCancel: {
        gate.finish(.failure(CancellationError()))
    }
}

private final class HardTimeoutGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    private var done = false
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private let late: @Sendable (T) -> Void

    init(late: @escaping @Sendable (T) -> Void) { self.late = late }

    func install(_ c: CheckedContinuation<T, Error>) {
        let early = lock.withLock { () -> Bool in
            if done { return true }
            cont = c
            return false
        }
        if early { c.resume(throwing: CancellationError()) }
    }

    func attach(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let finished = lock.withLock { () -> Bool in
            if done { return true }
            self.work = work; self.timer = timer
            return false
        }
        if finished { work.cancel(); timer.cancel() }
    }

    func finish(_ result: Result<T, Error>) {
        let (c, w, t, wasDone) = lock.withLock { () -> (CheckedContinuation<T, Error>?, Task<Void, Never>?, Task<Void, Never>?, Bool) in
            let was = done
            done = true
            let c = cont; cont = nil
            return (c, work, timer, was)
        }
        if wasDone {
            if case .success(let v) = result { late(v) }
            return
        }
        t?.cancel()
        // Only a timeout or cancellation abandons the work; a normal finish leaves nothing to stop.
        if case .failure = result { w?.cancel() }
        c?.resume(with: result)
    }
}

/// Holds "disconnected" back for `grace` so a brief blip never reaches the UI. "Connected" passes
/// straight through. The first value is always passed through at once.
public func gracedConnectionStates(_ source: AsyncStream<Bool>, grace: Duration) -> AsyncStream<Bool> {
    AsyncStream { out in
        let state = GraceState()
        let pump = Task {
            for await up in source {
                if up {
                    state.cancelPending()
                    out.yield(true)
                } else if state.isFirst {
                    out.yield(false)
                } else {
                    state.cancelPending()
                    state.setPending(Task {
                        try? await Task.sleep(for: grace)
                        if !Task.isCancelled { out.yield(false) }
                    })
                }
                state.markSeen()
            }
            state.cancelPending()
            out.finish()
        }
        out.onTermination = { _ in pump.cancel(); state.cancelPending() }
    }
}

private final class GraceState: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Task<Void, Never>?
    private var seen = false

    var isFirst: Bool { lock.withLock { !seen } }
    func markSeen() { lock.withLock { seen = true } }
    func setPending(_ t: Task<Void, Never>) { lock.withLock { pending = t } }
    func cancelPending() { lock.withLock { () -> Task<Void, Never>? in let p = pending; pending = nil; return p }?.cancel() }
}

/// Which host to try first, and how to try several without waiting out each dead one in turn.
public enum HostRace {
    /// Pause between starting one host's attempt and the next one's (happy eyeballs).
    public static let stagger: Duration = .milliseconds(300)

    /// `hosts` with the one that answered last time moved to the front. A host that is no longer
    /// listed is ignored. Everything else keeps the Mac's order.
    public static func ordered(_ hosts: [String], lastGood: String?) -> [String] {
        guard let lastGood, let i = hosts.firstIndex(of: lastGood), i != 0 else { return hosts }
        var out = hosts
        out.remove(at: i)
        out.insert(lastGood, at: 0)
        return out
    }

    private static func key(_ macID: String) -> String { "joinercode.lastGoodHost.\(macID)" }

    public static func lastGood(macID: String, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(macID))
    }

    public static func remember(_ host: String, macID: String, defaults: UserDefaults = .standard) {
        if defaults.string(forKey: key(macID)) != host { defaults.set(host, forKey: key(macID)) }
    }
}

/// Starts `attempt` for each item, the first at once and each later one `stagger` after the one
/// before, and returns the first that succeeds. The others are cancelled; one that succeeds anyway
/// is handed to `release`. Nil when every attempt failed.
public func raceStaggered<Item: Sendable, T: Sendable>(
    _ items: [Item],
    stagger: Duration = HostRace.stagger,
    release: @escaping @Sendable (T) -> Void = { _ in },
    attempt: @escaping @Sendable (Item) async throws -> T
) async -> (item: Item, value: T)? {
    await withTaskGroup(of: (Item, T)?.self) { group in
        for (i, item) in items.enumerated() {
            group.addTask {
                if i > 0 {
                    try? await Task.sleep(for: stagger * i)
                    if Task.isCancelled { return nil }
                }
                guard let value = try? await attempt(item) else { return nil }
                return (item, value)
            }
        }
        var winner: (item: Item, value: T)?
        for await result in group {
            guard let result else { continue }
            if winner == nil {
                winner = (result.0, result.1)
                group.cancelAll()
            } else {
                release(result.1)
            }
        }
        return winner
    }
}
