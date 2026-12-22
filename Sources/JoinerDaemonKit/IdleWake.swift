import Foundation
import JoinerProtocol

/// What a message to a worker costs once its prompt cache has expired: its whole context is stored again.
/// From Dec 10 to 21, 165 such wake-ups after more than an hour stored about 104k tokens each, 17% of all
/// stored context.
struct IdleWake: Sendable, Equatable {
    var idle: TimeInterval
    var tokens: Int
    /// List price of storing the context again, in dollars.
    var cost: Double
    /// False when the model isn't in the price table (`UsagePricing`): the cost is then left out.
    var priced: Bool

    /// Below this a fresh agent, which starts at about 40k tokens, saves nothing worth a decision.
    static let minTokens = 60_000

    static let advice = "Starting fresh is usually cheaper: agent_spawn with replaces and a short brief gives a new agent its open tasks "
        + "and last words. For a quick follow-up that needs what it already knows, send the same message again and it goes through."

    /// Nil while the cache is alive, the context is small, or the harness reports neither.
    static func check(_ m: SessionMetrics?, now: Date) -> IdleWake? {
        guard let m, let last = m.lastRequestAt, let tokens = m.contextTokens, tokens >= minTokens else { return nil }
        let ttl = m.cacheTTLSeconds ?? 3600
        let idle = now.timeIntervalSince(last)
        guard idle > TimeInterval(ttl) else { return nil }
        let p = UsagePricing.price(for: m.model ?? "")
        let perMillion = ttl >= 3600 ? p.price.cacheWrite1h : p.price.cacheWrite5m
        return IdleWake(idle: idle, tokens: tokens, cost: Double(tokens) / 1_000_000 * perMillion, priced: p.known)
    }

    private var idleText: String {
        let minutes = Int(idle / 60)
        return minutes < 120 ? "\(minutes) min" : minutes < 48 * 60 ? "\(minutes / 60) h" : "\(minutes / 1440) days"
    }
    private var costText: String {
        "about \(tokens / 1000)k tokens" + (priced ? String(format: " ($%.2f at list price)", cost) : "")
    }

    /// For `peers_list`.
    var short: String { "idle \(idleText), waking it re-stores \(costText)" }

    func note(title: String) -> String {
        "Not sent to \(title) yet: it has been idle \(idleText), so its cache is gone and waking it stores \(costText) again."
    }
}

extension Daemon {
    /// Only an agent sitting at its prompt: a busy one gets the message on its next tool call anyway.
    func idleWake(of s: Session, now: Date) -> IdleWake? {
        guard s.state == .done || s.state == .ready, !workerIsBusy(s) else { return nil }
        return IdleWake.check(s.metrics, now: now)
    }

    /// The reply for a coordinator's message to `peer` when waking it is costly, or nil to send it. The same
    /// message again within half an hour goes through. The owner's own messages never come this way.
    func idleWakeNote(for peer: Session, from sender: SessionID, text: String, now: Date) -> String? {
        guard let wake = idleWake(of: peer, now: now) else { return nil }
        let key = sender + "|" + peer.id
        if let told = coord.extras.idleWakeTold[key], told.text == text, now.timeIntervalSince(told.at) < 30 * 60 {
            coord.extras.idleWakeTold[key] = nil
            log("idle wake: \(peer.title) woken anyway, \(wake.tokens) tokens")
            return nil
        }
        coord.extras.idleWakeTold[key] = (text, now)
        log("idle wake: told the coordinator that waking \(peer.title) costs \(wake.tokens) tokens")
        return wake.note(title: peer.title)
    }
}
