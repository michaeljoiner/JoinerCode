import Foundation
import JoinerProtocol

extension Daemon {
    /// What the tournaments say about one harness: candidates that passed their checks and what they cost.
    struct HarnessPassStats: Equatable {
        var passes = 0
        var costUSD = 0.0
        var costPerPass: Double? { passes > 0 ? costUSD / Double(passes) : nil }
    }

    /// Passes per harness over the runs. A candidate passes when it was not ruled out and passed its checks.
    static func tournamentPassStats(_ runs: [TournamentRunSummary]) -> [HarnessID: HarnessPassStats] {
        var out: [HarnessID: HarnessPassStats] = [:]
        for run in runs where run.status != "running" {
            for cand in run.ranked {
                var stats = out[cand.slot.harnessID, default: HarnessPassStats()]
                stats.costUSD += cand.estimatedCostUSD
                if cand.testPassed, cand.failureReason == nil { stats.passes += 1 }
                out[cand.slot.harnessID] = stats
            }
        }
        return out
    }

    /// A telemetry source's name for a harness (OTLP `gen_ai.system`, `service.name`) as the daemon's harness id.
    static func harnessID(forTelemetryKey key: String, known: Set<HarnessID>) -> HarnessID? {
        let k = key.lowercased()
        if known.contains(k) { return k }
        let aliases = ["anthropic": "claude", "claude-code": "claude", "openai": "codex"]
        if let a = aliases[k] { return a }
        return known.first { k.hasPrefix($0) }
    }

    private static func percent(_ rate: Double?) -> Double? { rate.map { min(100, max(0, $0 * 100)) } }

    private static func row(key: String, kind: String, harness: HarnessID?, _ t: TelemetryTotals) -> TelemetryReportRow {
        TelemetryReportRow(key: key, kind: kind, harnessID: harness, cacheHitPercent: percent(t.cacheHitRate),
                           harnessTaxPercent: percent(t.harnessTax), costUSD: t.costUSD, meanTurnLatencyMs: t.meanLatencyMs,
                           turns: t.calls, inputTokens: t.input, outputTokens: t.output, cacheReadTokens: t.cacheRead)
    }

    /// The wire report from the receiver's totals. `sessionAliases` maps a telemetry session id (the harness's
    /// own) to the daemon's session id; `sessionHarness` gives a daemon session's harness. With `only` set the
    /// report holds that session's rows alone.
    static func buildTelemetryReport(_ report: TelemetryReport, sessionAliases: [String: SessionID],
                                     sessionHarness: [SessionID: HarnessID], knownHarnesses: Set<HarnessID>,
                                     tournaments: [TournamentRunSummary], only: SessionID?) -> JoinerProtocol.TelemetryReport {
        var rows: [TelemetryReportRow] = []
        // A session can be known under its own id and the harness's; its counts are one row.
        var merged: [SessionID: TelemetryTotals] = [:]
        for (key, t) in report.bySession {
            let id = sessionHarness[key] != nil ? key : (sessionAliases[key] ?? key)
            if let only, id != only { continue }
            var m = merged[id, default: TelemetryTotals()]
            m.calls += t.calls; m.input += t.input; m.output += t.output; m.cacheRead += t.cacheRead
            m.cacheCreation += t.cacheCreation; m.overhead += t.overhead; m.costUSD += t.costUSD; m.latencyMs += t.latencyMs
            merged[id] = m
        }
        for (id, totals) in merged.sorted(by: { $0.key < $1.key }) {
            rows.append(row(key: id, kind: "session", harness: sessionHarness[id], totals))
        }
        guard only == nil else { return JoinerProtocol.TelemetryReport(rows: rows) }
        let passStats = tournamentPassStats(tournaments)
        var seen: Set<HarnessID> = []
        for (key, totals) in report.byHarness.sorted(by: { $0.key < $1.key }) {
            let hid = harnessID(forTelemetryKey: key, known: knownHarnesses)
            var r = row(key: key, kind: "harness", harness: hid, totals)
            if let hid, let s = passStats[hid], !seen.contains(hid) {
                r.passes = s.passes; r.costPerPass = s.costPerPass
                seen.insert(hid)
            }
            rows.append(r)
        }
        // Harnesses that only have tournament results still get a row, so the cost per pass is visible.
        for (hid, s) in passStats.sorted(by: { $0.key < $1.key }) where !seen.contains(hid) {
            rows.append(TelemetryReportRow(key: hid, kind: "harness", harnessID: hid, costUSD: s.costUSD,
                                           passes: s.passes, costPerPass: s.costPerPass))
        }
        return JoinerProtocol.TelemetryReport(rows: rows)
    }

    /// telemetryReport: per-session and per-harness cache hit, harness tax, cost, latency and cost per pass.
    func handleTelemetryReport(_ c: Connection, _ rid: String, _ sessionID: SessionID?) {
        if let sessionID, sessions[sessionID] == nil { reply(c, rid, false, "no such session"); return }
        var aliases: [String: SessionID] = [:]
        for (sid, theirs) in status.claudeSessionIDSnapshot(sessions.keys) ?? [:] { aliases[theirs] = sid }
        let report = Self.buildTelemetryReport(
            OTLPReceiver.shared.report(), sessionAliases: aliases,
            sessionHarness: sessions.mapValues(\.harnessID), knownHarnesses: Set(harnessInfos.map(\.id)),
            tournaments: tournamentStore().list(), only: sessionID)
        let json = try? Self.encodeCheckpointPayload(report)
        reply(c, rid, json != nil, json == nil ? "could not encode the report" : nil, payload: json)
    }
}
