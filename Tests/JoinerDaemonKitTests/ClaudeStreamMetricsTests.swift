import Testing
import Foundation
import Synchronization
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// The numbers a terminal session's status line gave
/// (model, context, window, cost, the coordinator's tokens, the account's windows) come from the stream.
@Suite(.serialized) struct ClaudeStreamMetricsTests {
    func feed(_ lines: [String]) -> ChatStreamParser {
        var p = ChatStreamParser()
        _ = p.feed(Data((lines.joined(separator: "\n") + "\n").utf8))
        return p
    }

    // MARK: The parser, on the captured lines

    @Test func aTurnGivesModelTokensWindowAndCost() {
        var p = feed([ClaudeCapture.initLine] + ClaudeCapture.turn)
        let u = p.lastUsage
        #expect(u.model == "claude-haiku-5-5")
        #expect(u.inputTokens == 12 && u.cacheReadTokens == 3000 && u.cacheCreationTokens == 500 && u.outputTokens == 9)
        #expect(u.contextWindow == 200_000)
        #expect(u.costUSD == 0.0125)
        #expect(p.takeResultErrors().isEmpty)
        #expect(p.takeTurnEnds() == 1)
    }

    @Test func theWindowComesFromTheMainModelsEntry() {
        // A session also bills a small model (titles); its entry must not set the window.
        let result = #"{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.5,"modelUsage":{"claude-haiku-5-5":{"contextWindow":200000},"claude-opus-5-5":{"contextWindow":1000000}}}"#
        let opus = #"{"type":"system","subtype":"init","session_id":"c","model":"claude-opus-5-5"}"#
        #expect(feed([opus, result]).lastUsage.contextWindow == 1_000_000)
        let haiku = #"{"type":"system","subtype":"init","session_id":"c","model":"claude-haiku-5-5"}"#
        #expect(feed([haiku, result]).lastUsage.contextWindow == 200_000)
    }

    @Test func aLoginFailureIsAResultErrorAndAnInterruptIsNot() {
        var p = feed([ClaudeCapture.initLine, ClaudeCapture.status, ClaudeCapture.authAssistant, ClaudeCapture.authResult])
        #expect(p.takeResultErrors() == ["Not logged in · Please run /login"])
        #expect(p.takeTurnEnds() == 1)
        // A zero cost is no report.
        #expect(p.lastUsage.costUSD == nil)
        var q = feed([ClaudeCapture.interruptResult])
        #expect(q.takeResultErrors().isEmpty)
    }

    @Test func rateLimitEventsBecomeTheAccountsWindows() {
        let five = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":0.42,"resetsAt":1796880000}}"#
        let week = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","utilization":71,"resetsAt":1797400000}}"#
        let unknown = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour"}}"#
        var p = feed([five, week, unknown])
        let w = p.takeRateLimits()
        #expect(w.count == 2)
        #expect(w[0].windowLabel == "5h" && w[0].fraction == 0.42)
        #expect(w[0].resetsAt == Date(timeIntervalSince1970: 1_796_880_000))
        #expect(w[1].windowLabel == "weekly" && w[1].fraction == 0.71)
        #expect(p.takeRateLimits().isEmpty)
    }

    @Test func theClaudeDriverReportsUsageOnceAndTheResultError() async throws {
        let driver = ClaudePipeDriver(executable: "/bin/sh", arguments: ["-c", "cat >/dev/null"], environment: ["PATH": "/usr/bin:/bin"])
        let lines = [ClaudeCapture.initLine, ClaudeCapture.status, ClaudeCapture.authAssistant, ClaudeCapture.authResult]
        driver.handleStdout(Data((lines.joined(separator: "\n") + "\n").utf8))
        driver.stop()
        var seen: [DriverEvent] = []
        for await e in driver.events { seen.append(e) }
        #expect(seen.contains(.error(message: "Not logged in · Please run /login", retryAfter: nil)))
        // The error comes before the turn's end, so the daemon ends the session before it would go idle.
        let err = seen.firstIndex(of: .error(message: "Not logged in · Please run /login", retryAfter: nil))
        let end = seen.firstIndex(of: .turnCompleted)
        #expect(err != nil && end != nil && (err ?? 0) < (end ?? 0))
        #expect(seen.filter { if case .usage = $0 { return true }; return false }.count == 1)
    }

    // MARK: Codex

    @Test func codexReportsItsWindowAndTheAccountsLimits() async {
        let d = CodexStdioDriver(executable: "/usr/bin/true", environment: [:])
        d.handleJSONLine(Data(#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"inputTokens":1000,"cachedInputTokens":600,"outputTokens":20},"modelContextWindow":272000}}}"#.utf8))
        d.handleJSONLine(Data(#"{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":12.5,"windowDurationMins":300,"resetsAt":1796880000},"secondary":{"usedPercent":40,"windowDurationMins":10080}}}}"#.utf8))
        d.stop()
        var seen: [DriverEvent] = []
        for await e in d.events { seen.append(e) }
        guard case .usage(let u)? = seen.first else { Issue.record("no usage"); return }
        #expect(u.contextWindow == 272_000 && u.cacheReadTokens == 600 && u.inputTokens == 400)
        guard seen.count > 1, case .rateLimits(let w) = seen[1] else { Issue.record("no limits"); return }
        #expect(w.map(\.windowLabel) == ["5h", "weekly"])
        #expect(w[0].fraction == 0.125 && w[1].fraction == 0.4)
    }

    // MARK: Into the session's metrics

    @Test func usageReportsMergeAndContextOnlyReportsKeepTheTokens() {
        let tokens = ChatStreamUsage(inputTokens: 10, outputTokens: 2, cacheReadTokens: 90, cacheCreationTokens: 0)
        var contextOnly = ChatStreamUsage()
        contextOnly.contextTokens = 5000; contextOnly.contextWindow = 128_000; contextOnly.costUSD = 0.2
        let merged = tokens.merged(with: contextOnly)
        #expect(merged.inputTokens == 10 && merged.cacheReadTokens == 90)
        #expect(merged.contextTokens == 5000 && merged.contextWindow == 128_000 && merged.costUSD == 0.2)
        let next = merged.merged(with: ChatStreamUsage(inputTokens: 1, outputTokens: 1, cacheReadTokens: 0, cacheCreationTokens: 0))
        #expect(next.inputTokens == 1 && next.cacheReadTokens == 0 && next.contextWindow == 128_000)
    }

    @Test func metricsComeFromTheUsage() {
        var u = ChatStreamUsage(inputTokens: 12, outputTokens: 9, cacheReadTokens: 3000, cacheCreationTokens: 500)
        u.contextWindow = 200_000; u.costUSD = 0.0125; u.model = "claude-haiku-5-5"
        var m = SessionMetrics(costUSD: 1)
        let now = Date()
        Daemon.applyChatUsage(u, to: &m, costBase: 1, subscription: true, now: now)
        #expect(m.model == "claude-haiku-5-5")
        #expect(m.contextTokens == 3512 && m.contextWindow == 200_000)
        #expect(abs((m.contextPercent ?? 0) - 1.756) < 0.001)
        #expect(m.costUSD == 1.0125)
        #expect(m.cacheTTLSeconds == 3600 && m.lastRequestAt == now)
        // An agent that reports the context itself (ACP) is taken at its word; its cost is the session's.
        var acp = ChatStreamUsage(); acp.contextTokens = 64_000; acp.contextWindow = 128_000; acp.costUSD = 0.5
        Daemon.applyChatUsage(acp, to: &m, costBase: nil, subscription: nil, now: now)
        #expect(m.contextTokens == 64_000 && m.contextPercent == 50 && m.costUSD == 0.5)
    }

    @Test func aChatTurnFillsTheSessionsNumbersAndCostAddsUpAcrossRuns() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        let id = try #require(await r.start())
        #expect(r.waitFor { r.session(id)?.canResumeConversation == true })
        r.send(c, id, "finish")
        #expect(r.waitFor { r.session(id)?.state == .done })
        #expect(r.waitFor { r.session(id)?.metrics?.costUSD == 0.0125 })
        let m = try #require(r.session(id)?.metrics)
        #expect(m.model == "claude-haiku-5-5")
        #expect(m.contextTokens == 3512 && m.contextWindow == 200_000)
        #expect(m.contextPercent != nil)
        #expect(m.cacheHitPercent != nil)

        // A restart: the new process reports its own running cost, added to the first run's.
        let runs = r.session(id)?.runs ?? 1
        c.send(.restartSession(id: id, whenIdle: false), id: "restart")
        #expect(r.reply(c, "restart")?.ok == true)
        #expect(r.waitFor { (r.session(id)?.runs ?? 1) > runs && r.d.queue.sync { r.d.chat.sessions[id] != nil } })
        r.send(c, id, "finish")
        #expect(r.waitFor { r.session(id)?.metrics?.costUSD == 0.025 })
    }

    @Test func aCoordinatorsChatTurnsCountAgainstItsDailyBudget() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let c = try r.client()
        let id = try #require(await r.start())
        // Coordinators stay in the terminal unless the gate is on; make this chat session one.
        r.d.queue.sync { if var s = r.d.sessions[id] { s.role = .coordinator; r.d.sessions[id] = s } }
        r.send(c, id, "finish")
        #expect(r.waitFor { r.session(id)?.state == .done })
        let perTurn: Int = 12 + 3000 + 500 + 9
        let project = r.project.id
        func used() -> Int { r.d.queue.sync { r.d.coord.extras.ledgers[project]?.used ?? 0 } }
        #expect(used() == perTurn)
        r.send(c, id, "finish")
        #expect(r.waitFor { used() == 2 * perTurn })
    }

    @Test func reportedWindowsReachTheAccount() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let id = try #require(await r.start())
        let w = UsageSnapshot(windowLabel: "5h", fraction: 0.3, resetsAt: Date(timeIntervalSince1970: 1_796_880_000))
        r.d.queue.sync { r.d.chatRateLimits(id, [w]) }
        #expect(r.d.queue.sync { r.d.accounts[r.account.id]?.usage?.fraction } == 0.3)
    }
}
