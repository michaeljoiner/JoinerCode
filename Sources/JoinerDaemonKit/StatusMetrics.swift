import Foundation
import JoinerProtocol

/// What one Claude Code statusLine payload says. Every field is optional: early in a session
/// Claude sends nulls and missing keys.
public struct StatusLineSample: Sendable, Equatable {
    public var claudeSessionID: String?
    public var model: String?
    public var effort: String?
    public var contextPercent: Double?
    public var contextTokens: Int?
    public var contextWindow: Int?
    public var cacheHitPercent: Double?
    public var costUSD: Double?
    public var linesAdded: Int?
    public var linesRemoved: Int?
    public var hasRateLimits = false

    public init() {}

    public static func parse(_ payload: Data) -> StatusLineSample? {
        guard let obj = HookJSON.object(payload) else { return nil }
        var s = StatusLineSample()
        s.claudeSessionID = (obj["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let m = obj["model"] as? [String: Any] {
            s.model = nonEmpty(m["display_name"] as? String) ?? nonEmpty(m["id"] as? String)
        } else if let m = obj["model"] as? String { s.model = nonEmpty(m) }
        s.effort = nonEmpty((obj["effort"] as? [String: Any])?["level"] as? String)
        if let c = obj["cost"] as? [String: Any] {
            s.costUSD = number(c["total_cost_usd"])
            s.linesAdded = number(c["total_lines_added"]).map { Int($0) }
            s.linesRemoved = number(c["total_lines_removed"]).map { Int($0) }
        }
        if let w = obj["context_window"] as? [String: Any] {
            s.contextWindow = number(w["context_window_size"]).map { Int($0) }
            var tokens: Int?
            if let u = w["current_usage"] as? [String: Any] {
                let input = number(u["input_tokens"]) ?? 0
                let created = number(u["cache_creation_input_tokens"]) ?? 0
                let read = number(u["cache_read_input_tokens"]) ?? 0
                let total = input + created + read
                if total > 0 {
                    tokens = Int(total)
                    s.cacheHitPercent = min(max(read / total * 100, 0), 100)
                }
            }
            s.contextTokens = tokens ?? number(w["total_input_tokens"]).map { Int($0) }
            if let pct = number(w["used_percentage"]) {
                s.contextPercent = min(max(pct, 0), 100)
            } else if let t = s.contextTokens, let size = s.contextWindow, size > 0 {
                s.contextPercent = min(Double(t) / Double(size) * 100, 100)
            }
        }
        if let limits = obj["rate_limits"] as? [String: Any], !limits.isEmpty { s.hasRateLimits = true }
        return s
    }

    /// Merges the sample into `m`. Values missing from the sample keep their previous value.
    /// `lastRequestAt` moves only when cost, tokens or cache numbers changed (a new API response):
    /// Claude also redraws the status line on mode changes and timers, and those must not count.
    public func apply(to m: inout SessionMetrics, now: Date) {
        let before = (m.costUSD, m.contextTokens, m.cacheHitPercent)
        defer { if (m.costUSD, m.contextTokens, m.cacheHitPercent) != before { m.lastRequestAt = now } }
        if let v = model { m.model = v }
        if let v = effort { m.effort = v }
        if let v = contextPercent { m.contextPercent = v }
        if let v = contextTokens { m.contextTokens = v }
        if let v = contextWindow { m.contextWindow = v }
        if let v = cacheHitPercent { m.cacheHitPercent = v }
        if let v = costUSD { m.costUSD = v }
        if let v = linesAdded { m.linesAdded = v }
        if let v = linesRemoved { m.linesRemoved = v }
        if hasRateLimits { m.cacheTTLSeconds = 3600 } else if m.cacheTTLSeconds == nil { m.cacheTTLSeconds = 300 }
    }

    private static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }
    private static func nonEmpty(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }
    private func number(_ v: Any?) -> Double? { Self.number(v) }
    private func nonEmpty(_ s: String?) -> String? { Self.nonEmpty(s) }
}

/// Tracks compaction events for one session. Pure, so the rules are testable.
public struct CompactionTracker: Sendable, Equatable {
    public static let maxEvents = 20
    /// A compaction after this long without activity counts as an idle compaction (the cache had expired).
    public static let idleThreshold: TimeInterval = 50 * 60

    /// Set after PostCompact or SessionStart(source=compact); the next statusLine fills `afterPercent`.
    public private(set) var awaitingAfter = false
    private var completedAt: Date?

    public init() {}

    public static func trigger(_ raw: String?, idleFor: TimeInterval) -> CompactionEvent.Trigger {
        if raw == "manual" { return .manual }
        return idleFor > idleThreshold ? .idle : .auto
    }

    public mutating func preCompact(trigger raw: String?, idleFor: TimeInterval, metrics: inout SessionMetrics, now: Date) {
        let t = Self.trigger(raw, idleFor: idleFor)
        metrics.compactions.append(CompactionEvent(at: now, trigger: t, beforePercent: metrics.contextPercent))
        trim(&metrics)
        awaitingAfter = false
    }

    public mutating func compactFinished(metrics: inout SessionMetrics, now: Date) {
        // PostCompact and SessionStart(compact) both arrive for one compaction; the second is a no-op.
        if awaitingAfter { return }
        if let done = completedAt, now.timeIntervalSince(done) < 30 { return }
        if let last = metrics.compactions.last, last.afterPercent == nil, now.timeIntervalSince(last.at) < 900 {
            awaitingAfter = true
            return
        }
        metrics.compactions.append(CompactionEvent(at: now, trigger: .auto, beforePercent: nil))
        trim(&metrics)
        awaitingAfter = true
    }

    /// Call with each statusLine sample after merging it.
    public mutating func statusLine(metrics: inout SessionMetrics, now: Date = .now) {
        guard awaitingAfter, let pct = metrics.contextPercent, !metrics.compactions.isEmpty else { return }
        metrics.compactions[metrics.compactions.count - 1].afterPercent = pct
        awaitingAfter = false
        completedAt = now
    }

    private func trim(_ m: inout SessionMetrics) {
        if m.compactions.count > Self.maxEvents { m.compactions.removeFirst(m.compactions.count - Self.maxEvents) }
    }
}

/// The one-line status text `joiner statusline` prints, for example `Opus 5.5 · ctx 62% · 94% cached`.
public enum StatusLineText {
    public static func line(_ payload: Data) -> String {
        guard let s = StatusLineSample.parse(payload) else { return "JoinerCode" }
        var parts: [String] = []
        parts.append(s.model ?? "JoinerCode")
        if let c = s.contextPercent { parts.append("ctx \(Int(c.rounded()))%") }
        if let h = s.cacheHitPercent { parts.append("\(Int(h.rounded()))% cached") }
        return parts.joined(separator: " \u{00B7} ")
    }
}
