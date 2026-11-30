import Foundation
import JoinerProtocol

// Usage limits per account. When a session's account is at its limit, what JoinerCode sends on its
// own (digests, other agents' messages, lease and CI notes) waits instead of waking the agent into
// the limit, and goes out once, coalesced, when the limit lifts. What the user types always goes.
//
// Signals, best first:
// - A stop that reports the limit (Claude's StopFailure, OpenCode's error, the screen heuristics):
//   the session's state becomes `.rateLimited`. The reset time comes from the account's usage
//   windows when one is nearly full (90% or more) with its reset ahead.
// - The status line's usage windows: a window at 100% with its reset ahead holds the account until
//   that reset, even before any session has stopped on it.
// - With no reset time: retries back off (5, 10, 20, 40, then every 60 minutes) while the account
//   keeps stopping on the limit.
// The limit lifts at the reset time (plus a margin, since reset times are approximate), at the next
// try, or when a session on the account finishes a turn (it got answers, so it is not limited).
// One work item per limited account is armed for the release; nothing runs while no account is held.
//
// Model limits: Claude has weekly limits for one model family as well as for the whole account. Its
// stop text names them ("You've hit your Fable limit · resets 9:40pm"; `LimitScope`). Such a hit holds
// only the account's sessions on that family (key "account:X|model:fable"); sessions on other models
// keep getting messages. Every other wording, and every full status line window, holds the whole account:
// the status line's `rate_limits` only has `five_hour` and `seven_day` (and a gateway's `spend_limit`),
// all account-wide. Holds are saved with the coordination state and come back after a restart unless
// they ran out meanwhile.

/// Whether a limit is for one model family, from Claude Code's own words. Claude Code 2.1.325 names its
/// limits "5-hour limit", "weekly limit", "Opus limit", "Sonnet limit", "Fable limit" and "usage credit
/// limit", and words a stop on one as "You've hit your <name>" (on Pro and Enterprise its Sonnet limit
/// is called "weekly limit", which then holds the account; a harmless over-hold).
enum LimitScope {
    static let families = ["fable", "opus", "sonnet", "haiku"]

    /// "fable" for "You've hit your Fable limit · resets 9:40pm"; nil for an account-wide limit.
    static func modelFamily(fromLimitText text: String?) -> String? {
        guard let t = text?.lowercased(),
              let r = t.range(of: #"(hit|reached) your (fable|opus|sonnet|haiku) limit"#, options: .regularExpression) else { return nil }
        let phrase = t[r]
        return families.first { phrase.contains($0) }
    }

    /// The family of a model id, alias or display name ("claude-opus-5-5", "opus", "Opus 5.5").
    static func modelFamily(ofModel model: String?) -> String? {
        guard let m = model?.lowercased() else { return nil }
        return families.first { m.contains($0) }
    }
}

struct UsageLimitTracker {
    /// A usage window at or above this fraction is full.
    static let fullFraction = 0.995
    /// After a stop on the limit, a window at or above this fraction gives the reset time.
    static let nearFullFraction = 0.9
    /// Retries when the reset time is unknown, in order; the last one repeats.
    static let backoff: [TimeInterval] = [5, 10, 20, 40, 60].map { $0 * 60 }
    /// A turn that ends this soon after a limit hit may have had its answers before the limit, so it
    /// doesn't prove the limit lifted.
    static let successGrace: TimeInterval = 120

    struct Limit: Equatable, Codable {
        var since: Date
        var resetsAt: Date?
        var retryAt: Date?
        /// A session stopped on it (rather than only a full usage window).
        var fromStop: Bool

        var until: Date? { resetsAt ?? retryAt }
        var hold: UsageLimitHold { UsageLimitHold(since: since, resetsAt: resetsAt, retryAt: retryAt) }
    }

    private(set) var limits: [String: Limit] = [:]
    /// Unknown-reset retries used per account since its last finished turn.
    private(set) var retries: [String: Int] = [:]
    /// The reset of a full window that a finished turn showed is not blocking (extra usage allowed).
    private var notBlocking: [String: Date] = [:]

    func limit(_ key: String) -> Limit? { limits[key] }

    var isEmpty: Bool { limits.isEmpty }

    /// The latest reset among windows at or above `minFraction` whose reset is still ahead.
    static func reset(from windows: [UsageSnapshot], minFraction: Double, now: Date) -> Date? {
        windows.filter { ($0.fraction ?? 0) >= minFraction }.compactMap(\.resetsAt).filter { $0 > now }.max()
    }

    /// When the held messages go out: the reset plus `margin`, else the next try.
    static func releaseAt(_ l: Limit, margin: TimeInterval) -> Date? {
        l.resetsAt.map { $0.addingTimeInterval(margin) } ?? l.retryAt
    }

    /// A session on the account stopped on its limit. A second report while held changes nothing but
    /// a missing reset time; a report after a release with no known reset waits longer than the last.
    mutating func hit(_ key: String, windows: [UsageSnapshot], now: Date) -> Limit {
        let reset = Self.reset(from: windows, minFraction: Self.nearFullFraction, now: now)
        if var l = limits[key] {
            l.fromStop = true
            if let reset, l.resetsAt == nil { l.resetsAt = reset; l.retryAt = nil }
            limits[key] = l
            return l
        }
        var l = Limit(since: now, resetsAt: reset, retryAt: nil, fromStop: true)
        if reset == nil {
            let n = retries[key, default: 0]
            l.retryAt = now.addingTimeInterval(Self.backoff[min(n, Self.backoff.count - 1)])
            retries[key] = n + 1
        }
        limits[key] = l
        return l
    }

    /// The account's usage windows changed. Returns true when its limit changed.
    mutating func windows(_ key: String, _ windows: [UsageSnapshot], now: Date) -> Bool {
        guard let reset = Self.reset(from: windows, minFraction: Self.fullFraction, now: now) else { return false }
        if let nb = notBlocking[key], abs(nb.timeIntervalSince(reset)) < 120 { return false }
        guard var l = limits[key] else {
            limits[key] = Limit(since: now, resetsAt: reset, retryAt: nil, fromStop: false)
            return true
        }
        if let r = l.resetsAt, r >= reset { return false }
        l.resetsAt = reset; l.retryAt = nil
        limits[key] = l
        return true
    }

    /// A session on the account finished a turn. Returns true when that lifted a limit.
    mutating func turnFinished(_ key: String, now: Date) -> Bool {
        guard let l = limits[key] else { retries[key] = nil; return false }
        guard now.timeIntervalSince(l.since) >= Self.successGrace else { return false }
        if !l.fromStop, let r = l.resetsAt { notBlocking[key] = r }
        limits[key] = nil
        retries[key] = nil
        return true
    }

    /// The release time came. Keeps the retry count, so another hit backs off further.
    @discardableResult
    mutating func release(_ key: String) -> Limit? { limits.removeValue(forKey: key) }

    /// Holds saved before a restart, without those whose release time passed (or that never had one).
    mutating func restore(_ saved: [String: Limit], now: Date) {
        for (key, l) in saved {
            guard let until = l.until, until > now else { continue }
            limits[key] = l
        }
    }
}

/// A message held while its target's account is at its limit.
struct LimitHeldMessage {
    var text: String
    var fromPeer: SessionID?
    var viaInbox: Bool
}

extension Daemon {
    static let maxLimitHeld = 50

    /// Which limit a session shares: its account's, else the harness's default login.
    func limitKey(_ s: Session) -> String {
        s.accountID.map { "account:" + $0 } ?? "harness:" + s.harnessID
    }

    /// The model family a session runs: what its status line reports, else what it was started with.
    func modelFamily(_ s: Session) -> String? {
        LimitScope.modelFamily(ofModel: s.metrics?.model) ?? LimitScope.modelFamily(ofModel: s.model)
    }

    static func modelLimitKey(_ accountKey: String, family: String) -> String { accountKey + "|model:" + family }

    /// Every limit that can hold the session: its account's, and its account's for its model family.
    func limitKeys(_ s: Session) -> [String] {
        let account = limitKey(s)
        return [account] + (modelFamily(s).map { [Self.modelLimitKey(account, family: $0)] } ?? [])
    }

    func usageWindows(_ s: Session) -> [UsageSnapshot] {
        guard let a = s.accountID.flatMap({ accounts[$0] }) else { return [] }
        return [a.usage, a.weeklyUsage].compactMap { $0 }
    }

    /// The limit that holds automatic messages to `s`, nil when it may be woken. The account's own
    /// limit first, then its model family's.
    func usageLimitHold(_ s: Session) -> UsageLimitTracker.Limit? {
        limitKeys(s).lazy.compactMap { self.coord.extras.limits.limit($0) }.first
    }

    /// The limit a stop holds: the model family's when Claude's words name one, else the account's.
    func hitLimitKey(_ s: Session) -> (key: String, family: String?) {
        let texts = [s.lastMessage] + attention.values.filter { $0.sessionID == s.id && $0.kind == .limit }.map(\.detail)
        let family = texts.lazy.compactMap { LimitScope.modelFamily(fromLimitText: $0) }.first
        let account = limitKey(s)
        return (family.map { Self.modelLimitKey(account, family: $0) } ?? account, family)
    }

    // MARK: Signals

    /// The session stopped on its usage limit.
    func noteUsageLimitHit(_ s: Session) {
        let (key, family) = hitLimitKey(s)
        let before = coord.extras.limits.limit(key)
        // The status line's windows are account-wide, so they say nothing about a model's reset.
        let l = coord.extras.limits.hit(key, windows: family == nil ? usageWindows(s) : [], now: Date())
        guard l != before else { return }
        log("\(key): at its usage limit (\(s.title) stopped on it); holding automatic messages "
            + (family.map { "to its \($0) sessions " } ?? "")
            + "until " + (l.resetsAt.map { "the reset at \($0)" } ?? l.retryAt.map { "a retry at \($0)" } ?? "it lifts"))
        armLimitRelease(key)
    }

    /// A status line refreshed the account's usage windows.
    func noteUsageWindows(_ s: Session) {
        let key = limitKey(s)
        guard coord.extras.limits.windows(key, usageWindows(s), now: Date()) else { return }
        log("\(key): a usage window is full; holding automatic messages until it resets")
        armLimitRelease(key)
    }

    /// The session finished a turn, so its account answered.
    /// A turn on one model lifts the account's limit and that model's, never another model's.
    func noteTurnFinished(_ s: Session) {
        for key in limitKeys(s) where coord.extras.limits.turnFinished(key, now: Date()) {
            log("\(key): \(s.title) finished a turn; the usage limit has lifted")
            releaseLimit(key)
        }
    }

    /// One work item per held account, at its release time.
    private func armLimitRelease(_ key: String) {
        coord.extras.limitTimers.removeValue(forKey: key)?.cancel()
        if let l = coord.extras.limits.limit(key),
           let at = UsageLimitTracker.releaseAt(l, margin: coord.extras.limitResetMargin) {
            let w = DispatchWorkItem { [weak self] in self?.releaseLimit(key) }
            coord.extras.limitTimers[key] = w
            queue.asyncAfter(deadline: .now() + max(0.05, at.timeIntervalSinceNow), execute: w)
        }
        publishLimit(key)
        markDirty()
    }

    /// Shows the limit on every running session of the account (`Session.usageLimit`). On the next
    /// queue turn, so a caller still holding a session copy mid-commit doesn't write over it.
    private func publishLimit(_ key: String) {
        queue.async { [weak self] in
            guard let self else { return }
            for var s in self.sessions.values where s.state != .exited && self.limitKeys(s).contains(key) {
                let hold = self.usageLimitHold(s)?.hold
                guard s.usageLimit != hold else { continue }
                s.usageLimit = hold
                self.sessions[s.id] = s
                self.broadcast(.sessionUpserted(s))
                self.markDirty()
            }
        }
    }

    // MARK: Release

    /// The limit lifted (or it is time to try again): what was held goes out once per session,
    /// coordinators first, then the others by title, `limitReleaseSpacing` apart.
    func releaseLimit(_ key: String) {
        coord.extras.limitTimers.removeValue(forKey: key)?.cancel()
        coord.extras.limits.release(key)
        publishLimit(key)
        markDirty()
        let targets = sessions.values.filter { s in
            s.state != .exited && limitKeys(s).contains(key)
                && (coord.extras.limitHeld[s.id]?.isEmpty == false
                    || (s.isCoordinator && coord.digests[s.projectID]?.events.isEmpty == false))
        }.sorted { ($0.isCoordinator ? 0 : 1, $0.title, $0.id) < ($1.isCoordinator ? 0 : 1, $1.title, $1.id) }
        for (i, s) in targets.enumerated() {
            let sid = s.id
            if i == 0 { deliverLimitHeld(sid); continue }
            queue.asyncAfter(deadline: .now() + Double(i) * coord.extras.limitReleaseSpacing) { [weak self] in
                self?.deliverLimitHeld(sid)
            }
        }
    }

    /// Delivers what was held for `sid` as one message (a coordinator's pending digest joins it).
    func deliverLimitHeld(_ sid: SessionID) {
        guard let s = sessions[sid], s.state != .exited else { coord.extras.limitHeld[sid] = nil; return }
        guard usageLimitHold(s) == nil else { return }   // limited again meanwhile: keeps waiting
        var held = coord.extras.limitHeld.removeValue(forKey: sid) ?? []
        let isProjectCoordinator = s.isCoordinator && coordinatorSession(in: s.projectID)?.id == sid
        if isProjectCoordinator, coord.digests[s.projectID]?.events.isEmpty == false {
            // Alone, the digest takes its usual path (spacing, quiet hold, budget).
            guard !held.isEmpty else { flushDigest(s.projectID); return }
            if coordinatorWithinBudget(s), let digest = takeDigest(s.projectID, reason: "usage limit lifted") {
                held.append(LimitHeldMessage(text: digest, fromPeer: nil, viaInbox: true))
            }
        }
        guard let first = held.first else { return }
        if held.count == 1 {
            deliverMessage(first.text, to: sid, fromPeer: first.fromPeer, viaInbox: first.viaInbox)
            return
        }
        let parts = held.map { m -> String in
            DeliveryQueue.wrap(m.text, from: m.fromPeer.map { .peer($0, title: sessions[$0]?.title ?? "another agent") } ?? .system)
        }
        let text = "These messages waited while your account was at its usage limit, oldest first:\n\n" + parts.joined(separator: "\n\n")
        deliverMessage(text, to: sid, fromPeer: nil, viaInbox: held.contains { $0.viaInbox })
    }

    /// Keeps a message for a session whose account is at its limit. An identical one already held
    /// from the same sender is not kept twice.
    func holdForLimit(_ text: String, to sid: SessionID, fromPeer: SessionID?, viaInbox: Bool) {
        var held = coord.extras.limitHeld[sid] ?? []
        guard !held.contains(where: { $0.text == text && $0.fromPeer == fromPeer }) else { return }
        held.append(LimitHeldMessage(text: text, fromPeer: fromPeer, viaInbox: viaInbox))
        if held.count > Self.maxLimitHeld { held.removeFirst(held.count - Self.maxLimitHeld) }
        coord.extras.limitHeld[sid] = held
    }

    // MARK: Restart

    /// What to save: the holds still in force.
    func savedUsageLimits() -> [String: UsageLimitTracker.Limit]? {
        let l = coord.extras.limits.limits
        return l.isEmpty ? nil : l
    }

    /// At load: the saved holds that haven't run out (sessions load after this, so the rows and the
    /// release timers follow in `refreshUsageLimitsAfterLoad`).
    func restoreUsageLimits(_ saved: [String: UsageLimitTracker.Limit]?) {
        guard let saved else { return }
        coord.extras.limits.restore(saved, now: Date())
    }

    /// After a restart: every held account gets its release timer again, and each session shows the
    /// hold that applies to it (or none).
    func refreshUsageLimitsAfterLoad() {
        for key in coord.extras.limits.limits.keys.sorted() {
            log("\(key): usage limit still held after the restart")
            armLimitRelease(key)
        }
        for var s in sessions.values {
            let hold = s.state == .exited ? nil : usageLimitHold(s)?.hold
            guard s.usageLimit != hold else { continue }
            s.usageLimit = hold
            sessions[s.id] = s
            broadcast(.sessionUpserted(s))
            markDirty()
        }
    }
}
