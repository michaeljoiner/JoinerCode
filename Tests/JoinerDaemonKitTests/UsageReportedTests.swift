import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Usage of agents other than Claude Code: what their chat drivers report (`UsageLedger.addReported`),
// Codex rollout files, the "By agent" rows, and units only for models with a list price.

private let now = Date(timeIntervalSince1970: 1_796_000_000)

private func info(_ harness: HarnessID, title: String = "Agent", project: ProjectID = "p1") -> UsageSessionInfo {
    UsageSessionInfo(title: title, project: project, role: UsageRole.worker, harness: harness, updatedAt: now)
}

private func total(_ l: UsageLedger) -> UsageTokens { l.buckets.values.reduce(UsageTokens()) { $0 + $1.tokens } }

private func report(_ l: UsageLedger) -> UsageReport {
    l.report(UsageReportRequest(from: now.addingTimeInterval(-86_400), to: now.addingTimeInterval(3600), timeZoneID: "UTC"),
             projectNames: ["p1": "Repo"], sessionTitles: [:], now: now)
}

private func t(_ input: Int, read: Int = 0, out: Int) -> UsageTokens { UsageTokens(input: input, cacheRead: read, output: out) }

private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "usage-reported-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private func stamp(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: d)
}

/// Rollout lines the way codex-cli 0.175 writes them (`input_tokens` includes the cache reads).
private func turnContext(_ model: String, at: Date) -> String {
    #"{"timestamp":"\#(stamp(at))","type":"turn_context","payload":{"model":"\#(model)","cwd":"/tmp"}}"#
}

private func tokenCount(at: Date, total: (Int, Int, Int), last: (Int, Int, Int)) -> String {
    func u(_ v: (Int, Int, Int)) -> String {
        #"{"input_tokens":\#(v.0),"cached_input_tokens":\#(v.1),"cache_write_input_tokens":0,"output_tokens":\#(v.2),"reasoning_output_tokens":0,"total_tokens":\#(v.0 + v.2)}"#
    }
    return #"{"timestamp":"\#(stamp(at))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\#(u(total)),"last_token_usage":\#(u(last)),"last_usage_includes_reasoning":true,"model_context_window":272000},"rate_limits":null}}"#
}

private func message(_ text: String, at: Date) -> String {
    #"{"timestamp":"\#(stamp(at))","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(text)"}]}}"#
}

private func write(_ url: URL, _ lines: [String], append: Bool = false) throws {
    let text = lines.map { $0 + "\n" }.joined()
    if append, let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(Data(text.utf8)); try h.close()
    } else {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}

@Suite struct UsageReportedLedgerTests {
    @Test func turnDeltasCountWithTheirAgentAndNoUnitsForOtherVendorsModels() {
        var l = UsageLedger()
        let first = l.addReported(.delta(t(100, read: 300, out: 5)), session: "a1", info: info("agy"), thread: nil,
                                  model: "gemini-4-neon-high", context: 1200, at: now, now: now)
        #expect(first)
        l.addReported(.delta(t(50, out: 10)), session: "a1", info: info("agy"), thread: nil, model: "gemini-4-neon-high",
                      context: nil, at: now, now: now)
        // A Claude model run through OpenCode has a real list price.
        l.addReported(.delta(t(1000, out: 100)), session: "o1", info: info("opencode2"), thread: nil, model: "claude-sonnet-5-5",
                      context: nil, at: now, now: now)
        #expect(total(l) == UsageTokens(requests: 3, input: 1150, cacheRead: 300, output: 115))

        let r = report(l)
        let agents = r.agents ?? []
        #expect(agents.map(\.id) == ["opencode2", "agy"])
        #expect(agents.map(\.label) == ["OpenCode 2", "Antigravity"])
        let agy = agents.first { $0.id == "agy" }
        #expect(agy?.units == 0 && agy?.unpriced == true && agy?.tokens.requests == 2)
        let opencode = agents.first { $0.id == "opencode2" }
        #expect(opencode?.unpriced == nil && (opencode?.units ?? 0) > 0)
        #expect(r.models.first { $0.id == "gemini-4-neon-high" }?.estimated == nil)
        #expect(r.totals.unpriced == true && r.hasUnpriced)
        #expect(r.totals.units == opencode?.units)
        // A session with nothing priced still names its model, and its agent.
        let top = r.topSessions.first { $0.id == "a1" }
        #expect(top?.model == "gemini-4-neon-high" && top?.agent == "Antigravity")
        // The context the driver gave picks the band.
        #expect(l.buckets.values.contains { $0.peakContext == 1200 })
    }

    @Test func claudeSessionsAreNeverCountedFromReports() {
        var l = UsageLedger()
        let added = l.addReported(.delta(t(100, out: 5)), session: "c1", info: info("claude"), thread: nil, model: "claude-opus-5-5",
                                  context: nil, at: now, now: now)
        #expect(!added)
        #expect(l.buckets.isEmpty && l.sessions["c1"] == nil)
    }

    @Test func emptyAndExpiredReportsAddNothing() {
        var l = UsageLedger()
        let empty = l.addReported(.delta(UsageTokens()), session: "a", info: info("pi"), thread: nil, model: "m", context: nil, at: now, now: now)
        let expired = l.addReported(.delta(t(5, out: 1)), session: "a", info: info("pi"), thread: nil, model: "m", context: nil,
                                    at: now.addingTimeInterval(-UsageLedger.retention - 3600), now: now)
        #expect(!empty && !expired)
        #expect(l.buckets.isEmpty)
    }

    @Test func runningTotalsCountOnlyWhatGrew() {
        var l = UsageLedger()
        func add(_ total: UsageTokens, _ last: UsageTokens, at: TimeInterval, thread: String = "th") -> Bool {
            l.addReported(.cumulative(total: total, last: last), session: "x1", info: info("codex"), thread: thread,
                          model: "gpt-6-luna", context: nil, at: now.addingTimeInterval(at), now: now.addingTimeInterval(at))
        }
        // First report: `last` (a resumed thread's total holds turns counted before, or never seen).
        #expect(add(t(500, read: 100, out: 20), t(200, read: 100, out: 10), at: 0))
        #expect(total(l) == UsageTokens(requests: 1, input: 200, cacheRead: 100, output: 10))
        // The same totals again (a rate-limit refresh): nothing.
        #expect(!add(t(500, read: 100, out: 20), t(200, read: 100, out: 10), at: 1))
        // Growth counts the difference.
        #expect(add(t(700, read: 400, out: 25), t(200, read: 300, out: 5), at: 2))
        #expect(total(l) == UsageTokens(requests: 2, input: 400, cacheRead: 400, output: 15))
        // An older line read after (a rollout behind the driver): nothing.
        #expect(!add(t(500, read: 100, out: 20), t(200, read: 100, out: 10), at: 1.5))
        // A new process that counts from zero: its `last`.
        #expect(add(t(50, out: 2), t(50, out: 2), at: 10))
        #expect(total(l) == UsageTokens(requests: 3, input: 450, cacheRead: 400, output: 17))
        // Another thread of the same session has its own running total.
        #expect(add(t(9, out: 1), t(9, out: 1), at: 11, thread: "other"))
        #expect(total(l).requests == 4)
    }

    @Test func runningTotalsPersistAndExpire() throws {
        var l = UsageLedger()
        l.addReported(.cumulative(total: t(10, out: 1), last: t(10, out: 1)), session: "x1", info: info("codex"), thread: "TH",
                      model: "gpt-6-luna", context: nil, at: now, now: now)
        #expect(l.runningTotals[UsageLedger.runningKey(session: "x1", thread: "th")] != nil)
        let data = try JoinerWire.encoder.encode(UsageLedgerFile(l))
        let back = try JoinerWire.decoder.decode(UsageLedgerFile.self, from: data).ledger
        #expect(back == l)
        // A file from before running totals still decodes.
        var obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj["totals"] = nil
        let old = try JoinerWire.decoder.decode(UsageLedgerFile.self, from: JSONSerialization.data(withJSONObject: obj)).ledger
        #expect(old.runningTotals.isEmpty && old.buckets == l.buckets)

        l.prune(now: now.addingTimeInterval(UsageLedger.retention + 86_400))
        #expect(l.runningTotals.isEmpty && l.buckets.isEmpty)
    }

    @Test func claudeOnlyReportsHaveNoUnpricedMark() {
        var l = UsageLedger()
        l.sessions["c1"] = info("claude")
        l.buckets[UsageBucketKey(hour: UsageLedger.hour(now), session: "c1", role: UsageRole.worker, project: "p1", harness: "claude",
                                 model: "claude-opus-5-5")] = UsageBucket(tokens: UsageTokens(requests: 1, input: 10, output: 2))
        let r = report(l)
        #expect(r.totals.unpriced == nil && !r.hasUnpriced)
        #expect(r.agents?.map(\.label) == ["Claude Code"])
    }
}

@Suite struct UsageCodexRolloutTests {
    @Test func rolloutThreadComesFromTheFileName() {
        #expect(UsageTranscript.codexThread(ofRollout: "/h/sessions/2026/12/08/rollout-2026-12-08T22-34-07-01A25982-6613-77c2-bd80-98acc8d21f1d.jsonl")
                == "01a25982-6613-77c2-bd80-98acc8d21f1d")
        #expect(UsageTranscript.codexThread(ofRollout: "/h/x.jsonl") == nil)
    }

    @Test func aRolloutCountsEachRequestOnceWithItsModel() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let thread = "01a25982-6613-77c2-bd80-98acc8d21f1d"
        let f = dir.appending(path: "rollout-2026-12-08T22-34-07-\(thread).jsonl")
        let a = now.addingTimeInterval(-600)
        try write(f, [
            turnContext("gpt-6-luna", at: a),
            message("private words never leave the file", at: a),
            tokenCount(at: a.addingTimeInterval(1), total: (16805, 7168, 88), last: (16805, 7168, 88)),
            tokenCount(at: a.addingTimeInterval(2), total: (33725, 23808, 93), last: (16920, 16640, 5)),
            // Written again when the rate limits refresh.
            tokenCount(at: a.addingTimeInterval(3), total: (33725, 23808, 93), last: (16920, 16640, 5)),
        ])
        var l = UsageLedger()
        l.sessions["x1"] = info("codex")
        let r = UsageTranscript.read(f.path, session: "x1", subagent: false, into: &l, format: .codexRollout(thread: thread), now: now)
        #expect(r.requests == 2)
        #expect(total(l) == UsageTokens(requests: 2, input: 33725 - 23808, cacheRead: 23808, output: 93))
        #expect(Set(l.buckets.keys.map(\.model)) == ["gpt-6-luna"])
        #expect(Set(l.buckets.keys.map(\.harness)) == ["codex"])

        // The driver reports the next request first; the rollout line for it then adds nothing.
        let next = (40000, 30000, 100)
        let driver = l.addReported(.cumulative(total: t(next.0 - next.1, read: next.1, out: next.2), last: t(6275 - 6192, read: 6192, out: 7)),
                                   session: "x1", info: info("codex"), thread: thread, model: "gpt-6-luna", context: nil,
                                   at: a.addingTimeInterval(10), now: now)
        #expect(driver)
        try write(f, [tokenCount(at: a.addingTimeInterval(9.9), total: next, last: (6275, 6192, 7))], append: true)
        let again = UsageTranscript.read(f.path, session: "x1", subagent: false, into: &l, format: .codexRollout(thread: thread), now: now)
        #expect(again.requests == 0)
        #expect(total(l) == UsageTokens(requests: 3, input: next.0 - next.1, cacheRead: next.1, output: next.2))
        // Nothing of the conversation is kept: only counts, the model and the cursor.
        let saved = String(decoding: try JoinerWire.encoder.encode(UsageLedgerFile(l)), as: UTF8.self)
        #expect(!saved.contains("private words"))
    }

    @Test func theServiceReadsACodexSessionsRolloutByItsThread() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let thread = "01a2598b-0434-7931-b8b9-62df67acfb31"
        let home = dir.appending(path: "codex")
        let f = home.appending(path: "sessions/2026/12/09/rollout-2026-12-09T06-43-30-\(thread).jsonl")
        let a = Date().addingTimeInterval(-120)
        try write(f, [turnContext("gpt-6-luna", at: a), tokenCount(at: a, total: (100, 40, 5), last: (100, 40, 5))])
        let svc = UsageService(url: dir.appending(path: "usage.json"), saveDelay: 3600) { _ in }
        let loc = UsageLocator(configDir: home.path, cwd: "/tmp", conversationID: thread, codex: true)
        #expect(loc.resolve() == f.path)
        svc.note(session: "x1", info: info("codex"), path: nil, locator: loc)
        svc.drain()
        #expect(total(svc.snapshot()) == UsageTokens(requests: 1, input: 60, cacheRead: 40, output: 5))
        // Read again from its cursor after the next turn; a second note doesn't add the file twice.
        try write(f, [tokenCount(at: a.addingTimeInterval(5), total: (300, 140, 9), last: (200, 100, 4))], append: true)
        svc.note(session: "x1", info: info("codex"), path: nil, locator: loc)
        svc.drain()
        let l = svc.snapshot()
        #expect(total(l) == UsageTokens(requests: 2, input: 160, cacheRead: 140, output: 9))
        #expect(l.sessions["x1"]?.files == [f.path])
    }
}

@Suite struct UsageDriverReportTests {
    private func collect(_ driver: any ChatDriver, count: Int) async -> [DriverEvent] {
        var out: [DriverEvent] = []
        for await e in driver.events { out.append(e); if out.count == count { break } }
        return out
    }

    @Test func codexReportsItsRunningTotalAndModel() async {
        let d = CodexStdioDriver(executable: "/usr/bin/true", environment: [:])
        d.handleJSONLine(Data(#"{"id":1,"result":{"thread":{"id":"th-1"},"model":"gpt-6-luna"}}"#.utf8))
        d.handleJSONLine(Data(#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"total":{"inputTokens":900,"cachedInputTokens":600,"outputTokens":30},"last":{"inputTokens":100,"cachedInputTokens":60,"outputTokens":5}}}}"#.utf8))
        let events = await collect(d, count: 2)
        guard case .usage(let u) = events[1] else { Issue.record("no usage"); return }
        #expect(u.inputTokens == 40 && u.cacheReadTokens == 60)
        #expect(u.ledger == DriverLedgerUsage(amount: .cumulative(total: t(300, read: 600, out: 30), last: t(40, read: 60, out: 5)),
                                              model: "gpt-6-luna"))
    }

    @Test func piSumsEveryMessageOfTheTurn() async {
        let d = PiRPCDriver(executable: "/usr/bin/true", arguments: [], environment: [:])
        for l in [
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            #"{"type":"message_update","usage":{"input":10,"output":1,"cacheRead":0,"cacheWrite":0},"assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"a"}}"#,
            #"{"type":"message_end","message":{"role":"assistant","model":"kimi-k3","usage":{"input":10,"output":4,"cacheRead":0,"cacheWrite":20,"cacheWrite1h":20}}}"#,
            #"{"type":"message_start","message":{"role":"assistant"}}"#,
            // A provider that reports usage only at the end.
            #"{"type":"message_end","message":{"role":"assistant","model":"kimi-k3","usage":{"input":5,"output":2,"cacheRead":30,"cacheWrite":0}}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ] { d.handleLine(Data(l.utf8)) }
        let events = await collect(d, count: 3)
        guard case .usage(let u) = events[1] else { Issue.record("no usage: \(events)"); return }
        // The meter: the last message. The ledger: both.
        #expect(u.inputTokens == 5 && u.cacheReadTokens == 30)
        #expect(u.ledger == DriverLedgerUsage(amount: .delta(UsageTokens(requests: 2, input: 15, cacheWrite1h: 20, cacheRead: 30, output: 6)),
                                              model: "kimi-k3", context: 35))
    }

    @Test func acpThoughtsCountOnlyWhenTheTotalSaysTheyAreSeparate() {
        let apart = ACPProtocolParser.ledgerUsage(["inputTokens": 100, "outputTokens": 10, "thoughtTokens": 40, "totalTokens": 150], model: "m")
        #expect(apart.amount == .delta(UsageTokens(requests: 1, input: 100, output: 50)))
        let inside = ACPProtocolParser.ledgerUsage(["inputTokens": 100, "outputTokens": 50, "thoughtTokens": 40, "totalTokens": 150], model: "")
        #expect(inside.amount == .delta(UsageTokens(requests: 1, input: 100, output: 50)) && inside.model == nil)
    }
}

/// Through the daemon: a driver's report reaches the ledger for every harness but Claude, and a Codex
/// session that stops working has its rollout read.
@Suite(.serialized) struct UsageDaemonReportTests {
    @Test func driverReportsReachTheLedgerExceptClaudes() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let claude = try #require(await r.start())
        let agy = Session(id: "agy-1", projectID: r.project.id, harnessID: "agy", title: "Agy", cwd: r.project.rootPath, state: .working)
        var u = ChatStreamUsage(inputTokens: 100, outputTokens: 5, cacheReadTokens: 300, cacheCreationTokens: 0)
        u.ledger = DriverLedgerUsage(amount: .delta(UsageTokens(requests: 1, input: 100, cacheRead: 300, output: 5)), model: "gemini-4-neon")
        r.d.queue.sync {
            r.d.sessions[agy.id] = agy
            r.d.chat.sessions[agy.id] = ChatSessionState(kind: .acp)
            r.d.chatUsage(agy.id, u)
            r.d.chatUsage(claude, u)
            // The same report again is a new turn for a delta reporter.
            r.d.chatUsage(agy.id, u)
        }
        r.d.usage.drain()
        let l = r.d.usage.snapshot()
        #expect(l.buckets.keys.allSatisfy { $0.session == agy.id && $0.harness == "agy" && $0.model == "gemini-4-neon" })
        #expect(total(l) == UsageTokens(requests: 2, input: 200, cacheRead: 600, output: 10))
        r.d.queue.sync { r.d.chat.sessions[agy.id] = nil }
    }

    @Test func aCodexTurnEndingReadsItsRollout() async throws {
        let r = try FakeClaudeRig()
        defer { r.stop() }
        let thread = "01a2598b-0434-7931-b8b9-62df67acfb31"
        let home = r.dir.appending(path: "codex-home")
        let f = home.appending(path: "sessions/2026/12/09/rollout-2026-12-09T06-43-30-\(thread).jsonl")
        let a = Date().addingTimeInterval(-60)
        try write(f, [turnContext("gpt-6-luna", at: a), tokenCount(at: a, total: (100, 40, 5), last: (100, 40, 5))])
        var s = Session(id: "codex-1", projectID: r.project.id, harnessID: "codex", title: "Codex", cwd: r.project.rootPath, state: .working)
        r.d.queue.sync {
            r.d.readable.defaultCodexHome = home.path
            r.d.sessions[s.id] = s
            r.d.status.conversationIDs[s.id] = thread
            s.state = .done
            r.d.commit(s)
        }
        r.d.usage.drain()
        let l = r.d.usage.snapshot()
        #expect(total(l) == UsageTokens(requests: 1, input: 60, cacheRead: 40, output: 5))
        #expect(l.buckets.keys.allSatisfy { $0.harness == "codex" && $0.model == "gpt-6-luna" })
    }
}
