import Testing
import Foundation
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

// Usage ledger: transcript reading, dedupe, attribution, pruning, units and report rollups.
// Every transcript here is a small fixture written by the test.

private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "usage-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private let base = Date(timeIntervalSince1970: 1_793_000_000)   // 2026-10-26, within retention of `now`
private let now = base.addingTimeInterval(86_400 * 3)

private func stamp(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: d)
}

/// One assistant line, the way Claude Code writes them.
private func assistant(req: String, model: String = "claude-opus-5-5", at: Date = base, input: Int = 10, w5: Int? = nil,
                       w1: Int? = nil, written: Int = 0, read: Int = 0, out: Int = 5, ttl: String? = nil) -> String {
    var usage: [String: Any] = ["input_tokens": input, "cache_creation_input_tokens": written,
                                "cache_read_input_tokens": read, "output_tokens": out]
    if w5 != nil || w1 != nil { usage["cache_creation"] = ["ephemeral_5m_input_tokens": w5 ?? 0, "ephemeral_1h_input_tokens": w1 ?? 0] }
    var obj: [String: Any] = ["type": "assistant", "requestId": req, "timestamp": stamp(at), "uuid": UUID().uuidString,
                              "message": ["id": "msg_" + req, "model": model, "role": "assistant",
                                          "content": [["type": "text", "text": "hi"]], "usage": usage]]
    if let ttl { obj["promptCacheRequested"] = ttl }
    let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    return String(decoding: d, as: UTF8.self)
}

private func userLine(_ text: String = "a tool result") -> String {
    #"{"type":"user","message":{"role":"user","content":"\#(text)"},"timestamp":"\#(stamp(base))"}"#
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

private func ledger(session: SessionID = "s1", role: String = UsageRole.worker, project: ProjectID = "p1",
                    title: String = "Agent one") -> UsageLedger {
    var l = UsageLedger()
    l.sessions[session] = UsageSessionInfo(title: title, project: project, role: role, harness: "claude", updatedAt: now)
    return l
}

private func total(_ l: UsageLedger) -> UsageTokens { l.buckets.values.reduce(UsageTokens()) { $0 + $1.tokens } }

struct UsageTranscriptTests {
    @Test func streamedLinesCountOnceWithFinalUsage() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [
            assistant(req: "r1", input: 100, read: 1000, out: 2),
            userLine(),
            assistant(req: "r1", input: 100, read: 1000, out: 50),
            assistant(req: "r1", input: 100, read: 1000, out: 80),
            assistant(req: "r2", input: 7, out: 3),
        ])
        var l = ledger()
        let r = UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        let t = total(l)
        #expect(t.requests == 2)
        #expect(t.input == 107)
        #expect(t.cacheRead == 1000)
        #expect(t.output == 83)
        #expect(r.lines == 5)
    }

    @Test func syntheticAndErrorLinesAreSkipped() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", model: "<synthetic>", input: 9), assistant(req: "r2", input: 1)])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(total(l).requests == 1)
    }

    @Test func cacheWriteSplitsFiveMinuteAndOneHour() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [
            assistant(req: "r1", w5: 300, w1: 700, written: 1000),
            // No split object: the requested TTL decides, 5 minutes by default.
            assistant(req: "r2", written: 40, ttl: "1h"),
            assistant(req: "r3", written: 60),
        ])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        let t = total(l)
        #expect(t.cacheWrite5m == 360)
        #expect(t.cacheWrite1h == 740)
    }

    @Test func subagentRequestsBelongToTheParentSession() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let main = dir.appending(path: "projects/x/conv1.jsonl")
        try write(main, [assistant(req: "m1", input: 10)])
        try write(dir.appending(path: "projects/x/conv1/subagents/agent-a.jsonl"), [assistant(req: "a1", model: "claude-haiku-5-5", input: 20)])
        try write(dir.appending(path: "projects/x/conv1/subagents/agent-b.jsonl"), [assistant(req: "b1", input: 30)])
        let subs = UsageTranscript.subagentFiles(of: main.path)
        #expect(subs.count == 2)

        let svc = UsageService(url: dir.appending(path: "usage.json"), saveDelay: 3600) { _ in }
        svc.note(session: "s1", info: UsageSessionInfo(title: "Lead", project: "p1", role: UsageRole.coordinator, harness: "claude", updatedAt: now),
                 path: main.path, now: now)
        let l = svc.snapshot()
        #expect(Set(l.buckets.keys.map(\.session)) == ["s1"])
        let byRole = Dictionary(grouping: l.buckets, by: { $0.key.role }).mapValues { $0.reduce(0) { $0 + $1.value.tokens.input } }
        #expect(byRole[UsageRole.coordinator] == 10)
        #expect(byRole[UsageRole.subagent] == 50)

        // A subagent hook's transcript path maps to the parent's.
        let cfg = dir.path
        #expect(Daemon.usageMainTranscript(dir.appending(path: "projects/x/conv1/subagents/agent-a.jsonl").path, configDir: cfg) == main.path)
        #expect(Daemon.usageMainTranscript("/etc/passwd.jsonl", configDir: cfg) == nil)
        #expect(Daemon.usageMainTranscript(dir.appending(path: "projects/../../x.jsonl").path, configDir: cfg) == nil)
    }

    @Test func incrementalReadsResumeFromTheOffset() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", input: 10, out: 1)])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        let first = l.cursors[f.path]?.offset ?? 0
        #expect(first > 0)

        // A half-written line is left for next time.
        let partial = assistant(req: "r2", input: 5)
        try write(f, [assistant(req: "r1", input: 10, out: 9)], append: true)
        let h = try FileHandle(forWritingTo: f); h.seekToEndOfFile(); h.write(Data(partial.prefix(30).utf8)); try h.close()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(total(l).requests == 1)
        #expect(total(l).output == 9)   // the streamed continuation added only what grew

        let h2 = try FileHandle(forWritingTo: f); h2.seekToEndOfFile(); h2.write(Data((partial.dropFirst(30) + "\n").utf8)); try h2.close()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(total(l).requests == 2)
        #expect(total(l).input == 15)

        // Nothing new: nothing changes.
        let again = UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(!again.changed)
        #expect(total(l).requests == 2)
    }

    @Test func truncatedFileIsReadAgainWithoutDoubleCounting() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", at: base, input: 10), assistant(req: "r2", at: base.addingTimeInterval(60), input: 20)])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(total(l).requests == 2)
        // Truncated in place to one new line: read again from the start.
        try Data((assistant(req: "r3", at: base.addingTimeInterval(120), input: 40) + "\n").utf8).write(to: f)
        let r = UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(r.restarted)
        #expect(total(l).requests == 3)
        #expect(total(l).input == 70)

        // Replaced by a new file (new inode) holding an old request and a new one: only the new one counts.
        try Data([assistant(req: "r3", at: base.addingTimeInterval(120), input: 40),
                  assistant(req: "r4", at: base.addingTimeInterval(180), input: 80), userLine(), userLine(), userLine()]
            .map { $0 + "\n" }.joined().utf8).write(to: f, options: .atomic)
        let r2 = UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(r2.restarted)
        #expect(total(l).requests == 4)
        #expect(total(l).input == 150)
    }

    @Test func aStoppedReadLeavesACursorTheNextReadFinishesExactlyOnce() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "big.jsonl")
        // About 3 MB: several 1 MB pieces, with requests streamed over two lines each.
        var lines: [String] = []
        for i in 0..<5000 {
            let at = base.addingTimeInterval(Double(i))
            lines.append(assistant(req: "r\(i)", at: at, input: 1, out: 1))
            lines.append(assistant(req: "r\(i)", at: at, input: 1, out: 2))
            lines.append(userLine(String(repeating: "x", count: 200)))
        }
        try write(f, lines)
        var l = ledger()
        var calls = 0
        let first = UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now,
                                         shouldStop: { calls += 1; return calls > 1 })
        #expect(first.more)
        let partial = total(l)
        #expect(partial.requests > 0 && partial.requests < 5000)
        let offset = l.cursors[f.path]?.offset ?? 0
        let data = try Data(contentsOf: f)
        #expect(offset > 0 && Int(offset) < data.count && data[Int(offset) - 1] == 0x0A)

        // In budgeted slices, like the catch-up.
        var slices = 0
        while UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now, maxBytes: 1 << 20).more { slices += 1 }
        #expect(slices >= 1)
        let t = total(l)
        #expect(t.requests == 5000)
        #expect(t.input == 5000)
        #expect(t.output == 10_000)
    }

    @Test func nothingIsScheduledAfterStop() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", at: Date().addingTimeInterval(-60))])
        let svc = UsageService(url: dir.appending(path: "usage.json"), saveDelay: 3600) { _ in }
        svc.saveNow()
        svc.note(session: "s1", info: UsageSessionInfo(title: "A", project: "p", role: UsageRole.worker, harness: "claude", updatedAt: Date()),
                 path: f.path)
        svc.start(known: [:])
        #expect(svc.snapshot().buckets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "usage.json").path))
    }

    @Test func compactionsAreCounted() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [#"{"type":"system","subtype":"compact_boundary","timestamp":"\#(stamp(base))","compactMetadata":{"trigger":"auto"}}"#])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(l.events.filter { $0.kind == .compaction }.count == 1)
    }
}

struct UsageLedgerTests {
    @Test func pruneDropsOldBucketsEventsAndCursors() {
        var l = ledger()
        let old = UsageBucketKey(hour: UsageLedger.hour(now.addingTimeInterval(-36 * 86_400)), session: "s1", role: UsageRole.worker,
                                 project: "p1", harness: "claude", model: "claude-opus-5-5")
        var fresh = old; fresh.hour = UsageLedger.hour(now.addingTimeInterval(-86_400))
        l.buckets[old] = UsageBucket(tokens: UsageTokens(requests: 1))
        l.buckets[fresh] = UsageBucket(tokens: UsageTokens(requests: 2))
        l.events = [UsageEvent(kind: .compaction, session: "s1", at: now.addingTimeInterval(-40 * 86_400)),
                    UsageEvent(kind: .compaction, session: "s1", at: now.addingTimeInterval(-3600))]
        l.cursors["/old.jsonl"] = UsageFileCursor(session: "s1", subagent: false, touched: now.addingTimeInterval(-40 * 86_400))
        l.cursors["/new.jsonl"] = UsageFileCursor(session: "s1", subagent: false, touched: now)
        l.sessions["s1"]?.files = ["/old.jsonl", "/new.jsonl"]
        l.sessions["gone"] = UsageSessionInfo(title: "x", project: "p", role: UsageRole.worker, harness: "claude",
                                              updatedAt: now.addingTimeInterval(-50 * 86_400))
        l.prune(now: now)
        #expect(l.buckets.keys.map(\.hour) == [fresh.hour])
        #expect(l.events.count == 1)
        #expect(Array(l.cursors.keys) == ["/new.jsonl"])
        #expect(l.sessions["s1"]?.files == ["/new.jsonl"])
        #expect(l.sessions["gone"] == nil)
    }

    @Test func requestsOlderThanRetentionAreNotAdded() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", at: now.addingTimeInterval(-40 * 86_400)), assistant(req: "r2", at: base)])
        var l = ledger()
        UsageTranscript.read(f.path, session: "s1", subagent: false, into: &l, now: now)
        #expect(total(l).requests == 1)
    }

    @Test func limitStopsOpenAndClose() {
        var l = ledger()
        let opened = l.limitChanged(session: "s1", limited: true, now: base)
        let again = l.limitChanged(session: "s1", limited: true, now: base.addingTimeInterval(10))
        let closed = l.limitChanged(session: "s1", limited: false, now: base.addingTimeInterval(7200))
        let closedAgain = l.limitChanged(session: "s1", limited: false, now: base.addingTimeInterval(7300))
        #expect(opened && !again && closed && !closedAgain)
        #expect(l.events.count == 1)
        #expect(l.events[0].endedAt == base.addingTimeInterval(7200))
    }

    @Test func weightedUnitsPerModel() {
        let m = UsageTokens(requests: 1, input: 1_000_000, cacheWrite5m: 1_000_000, cacheWrite1h: 1_000_000,
                            cacheRead: 1_000_000, output: 1_000_000)
        // input + 1.25 input + 2 input + cache read + output
        #expect(abs(UsagePricing.units(m, model: "claude-fable-5-2") - (8 + 10 + 16 + 0.20 + 40)) < 1e-9)
        #expect(abs(UsagePricing.units(m, model: "claude-opus-5-5") - (4 + 5 + 8 + 0.20 + 20)) < 1e-9)
        #expect(abs(UsagePricing.units(m, model: "claude-sonnet-5-5[1m]") - (2 + 2.5 + 4 + 0.10 + 10)) < 1e-9)
        #expect(abs(UsagePricing.units(m, model: "claude-haiku-5-5-20261001") - (0.10 + 0.125 + 0.20 + 0.01 + 0.50)) < 1e-9)
        // Unknown: Opus prices, marked.
        #expect(abs(UsagePricing.units(m, model: "mystery-1") - (4 + 5 + 8 + 0.20 + 20)) < 1e-9)
        #expect(!UsagePricing.price(for: "mystery-1").known)
        #expect(UsagePricing.price(for: "Opus 5.5").known)
        #expect(UsagePricing.displayName("claude-opus-5-5") == "Opus 5.5")
        #expect(UsagePricing.displayName("claude-mystery-1") == "mystery-1")
    }

    @Test func reportRollsUpByDayModelRoleProjectBandAndSession() {
        var l = UsageLedger()
        l.sessions["lead"] = UsageSessionInfo(title: "Lead", project: "p1", role: UsageRole.coordinator, harness: "claude", updatedAt: now)
        l.sessions["w"] = UsageSessionInfo(title: "Worker", project: "p2", role: UsageRole.worker, harness: "claude", updatedAt: now)
        let utc = TimeZone(identifier: "UTC")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = utc
        let day0 = cal.startOfDay(for: base)
        func put(_ session: String, _ role: String, _ project: String, _ model: String, hoursAfter: Int, _ t: UsageTokens, band: Int, peak: Int) {
            let k = UsageBucketKey(hour: UsageLedger.hour(day0) + hoursAfter, session: session, role: role, project: project,
                                   harness: "claude", model: model)
            var b = UsageBucket(tokens: t, peakContext: peak)
            b.bands[band] = t
            l.buckets[k] = b
        }
        let small = UsageTokens(requests: 2, input: 100_000, cacheRead: 0, output: 1000)
        let big = UsageTokens(requests: 1, input: 0, cacheRead: 600_000, output: 1000)
        put("lead", UsageRole.coordinator, "p1", "claude-opus-5-5", hoursAfter: 1, small, band: 0, peak: 50_000)
        put("lead", UsageRole.subagent, "p1", "claude-haiku-5-5", hoursAfter: 2, small, band: 0, peak: 60_000)
        put("w", UsageRole.worker, "p2", "claude-fable-5-2", hoursAfter: 26, big, band: 3, peak: 600_000)
        l.events = [UsageEvent(kind: .limitStop, session: "w", at: day0.addingTimeInterval(27 * 3600), endedAt: day0.addingTimeInterval(30 * 3600)),
                    UsageEvent(kind: .compaction, session: "lead", at: day0.addingTimeInterval(3 * 3600))]

        let req = UsageReportRequest(from: day0, to: day0.addingTimeInterval(2 * 86_400), timeZoneID: "UTC")
        let r = l.report(req, projectNames: ["p1": "Alpha"], sessionTitles: ["w": "Worker renamed"], now: now)
        #expect(r.days.count == 2)
        #expect(r.days[0].models.map(\.label).sorted() == ["Haiku 5.5", "Opus 5.5"])
        #expect(r.days[1].models.map(\.label) == ["Fable 5.2"])
        #expect(r.days[1].limitStops == 1)
        #expect(r.days[1].stalledSeconds == 3 * 3600)
        #expect(r.days[0].compactions == 1)
        #expect(r.totals.tokens.requests == 5)
        #expect(Set(r.roles.map(\.id)) == [UsageRole.coordinator, UsageRole.subagent, UsageRole.worker])
        #expect(r.projects.first { $0.id == "p1" }?.label == "Alpha")
        #expect(r.projects.first { $0.id == "p2" }?.label == "Removed project")
        #expect(r.bands.count == 4)
        #expect(r.bands[3].tokens.requests == 1)
        let fableUnits = UsagePricing.units(big, model: "claude-fable-5-2")
        #expect(abs(r.bands[3].units - fableUnits) < 1e-9)
        #expect(abs((r.unitsAbove300kShare ?? 0) - fableUnits / r.totals.units) < 1e-9)
        // Subagent requests roll into the parent session.
        let lead = r.topSessions.first { $0.id == "lead" }
        #expect(lead?.tokens.requests == 4)
        #expect(lead?.role == UsageRole.coordinator)
        #expect(lead?.peakContext == 60_000)
        #expect(r.topSessions.first { $0.id == "w" }?.name == "Worker renamed")
        #expect(r.limitStops.count == 1)

        // A range of one day leaves the other out.
        let one = l.report(UsageReportRequest(from: day0, to: day0.addingTimeInterval(86_400), timeZoneID: "UTC"),
                           projectNames: [:], sessionTitles: [:], now: now)
        #expect(one.totals.tokens.requests == 4)
        #expect(one.limitStops.isEmpty)
    }

    @Test func ledgerFileRoundTrips() throws {
        var l = ledger()
        var b = UsageBucket(tokens: UsageTokens(requests: 1, input: 2, cacheWrite5m: 3, cacheWrite1h: 4, cacheRead: 5, output: 6), peakContext: 14)
        b.bands[1] = b.tokens
        l.buckets[UsageBucketKey(hour: 10, session: "s1", role: UsageRole.worker, project: "p1", harness: "claude", model: "m")] = b
        l.cursors["/a.jsonl"] = UsageFileCursor(session: "s1", subagent: true, offset: 99, inode: 5, touched: now)
        l.events = [UsageEvent(kind: .limitStop, session: "s1", at: now)]
        let data = try JoinerWire.encoder.encode(UsageLedgerFile(l))
        let back = try JoinerWire.decoder.decode(UsageLedgerFile.self, from: data).ledger
        #expect(back == l)
    }

    @Test func pruneKeepsFilesNotReadYet() {
        var l = ledger()
        l.sessions["s1"]?.files = ["/unread.jsonl", "/stale.jsonl", "/fresh.jsonl"]
        l.cursors["/stale.jsonl"] = UsageFileCursor(session: "s1", subagent: false, touched: now.addingTimeInterval(-40 * 86_400))
        l.cursors["/fresh.jsonl"] = UsageFileCursor(session: "s1", subagent: false, touched: now)
        l.prune(now: now)
        #expect(l.sessions["s1"]?.files == ["/unread.jsonl", "/fresh.jsonl"])
    }

    /// Two Claude sessions whose transcripts the locator finds under `<config>/projects/<cwd folder>/`.
    private func knownSessions(_ dir: URL, count: Int, requestsEach: Int) throws -> [SessionID: (info: UsageSessionInfo, locator: UsageLocator?)] {
        let cfg = dir.appending(path: "config").path
        var known: [SessionID: (info: UsageSessionInfo, locator: UsageLocator?)] = [:]
        for i in 0..<count {
            let cwd = dir.appending(path: "proj\(i)").path
            let cid = "conv-\(i)"
            let folder = String(cwd.unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" })
            let file = URL(fileURLWithPath: cfg).appending(path: "projects/\(folder)/\(cid).jsonl")
            try write(file, (0..<requestsEach).map { assistant(req: "s\(i)-r\($0)", at: Date().addingTimeInterval(-600), input: 1) })
            known["s\(i)"] = (UsageSessionInfo(title: "A\(i)", project: "p", role: UsageRole.worker, harness: "claude", updatedAt: Date()),
                              UsageLocator(configDir: cfg, cwd: cwd, conversationID: cid))
        }
        return known
    }

    private func waitForCatchUp(_ svc: UsageService) {
        let deadline = Date().addingTimeInterval(10)
        while svc.isCatchingUp && Date() < deadline { svc.drain() }
    }

    @Test func startCatchesUpKnownSessionsAndSaves() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let known = try knownSessions(dir, count: 2, requestsEach: 3)
        let lines = Mutex<[String]>([])
        let url = dir.appending(path: "usage.json")
        let svc = UsageService(url: url, saveDelay: 3600) { line in lines.withLock { $0.append(line) } }
        svc.start(known: known)
        waitForCatchUp(svc)
        let l = svc.snapshot()
        #expect(total(l).requests == 6)
        #expect(l.sessions["s0"]?.files.count == 1)
        svc.saveNow()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(lines.withLock { $0 }.contains { $0.hasPrefix("usage: catch-up finished: 2 files read, 6 requests counted") })
    }

    @Test func periodicPruneDuringCatchUpKeepsQueuedFiles() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let known = try knownSessions(dir, count: 4, requestsEach: 2)
        let svc = UsageService(url: dir.appending(path: "usage.json"), saveDelay: 3600) { _ in }
        svc.start(known: known)
        // A hook two hours on runs the hourly prune while files are still queued.
        svc.note(session: "other", info: UsageSessionInfo(title: "O", project: "p", role: UsageRole.worker, harness: "claude", updatedAt: Date()),
                 path: nil, now: Date().addingTimeInterval(7200))
        waitForCatchUp(svc)
        let l = svc.snapshot()
        #expect(total(l).requests == 8)
        #expect((0..<4).allSatisfy { l.sessions["s\($0)"]?.files.count == 1 })
    }

    @Test func servicePersistsAndReloads() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appending(path: "a.jsonl")
        try write(f, [assistant(req: "r1", at: Date().addingTimeInterval(-60), input: 10)])
        let url = dir.appending(path: "usage.json")
        let info = UsageSessionInfo(title: "A", project: "p", role: UsageRole.worker, harness: "claude", updatedAt: Date())
        let svc = UsageService(url: url, saveDelay: 3600) { _ in }
        svc.note(session: "s1", info: info, path: f.path)
        svc.drain()   // stop wins over work still queued, so let the read finish first
        svc.saveNow()
        #expect(FileManager.default.fileExists(atPath: url.path))
        let again = UsageService(url: url, saveDelay: 3600) { _ in }
        again.start(known: [:])
        again.drain()
        let l = again.snapshot()
        #expect(total(l).requests == 1)
        #expect(l.cursors[f.path]?.offset ?? 0 > 0)
    }
}

struct UsageProtocolTests {
    @Test func reportAndRequestDecode() throws {
        let req = Command.usageReport(UsageReportRequest(from: base, to: now, timeZoneID: "Europe/London"))
        let env = CommandEnvelope(requestID: "r", command: req)
        let back = try JoinerWire.decoder.decode(CommandEnvelope.self, from: JoinerWire.encoder.encode(env))
        guard case .usageReport(let r) = back.command else { Issue.record("wrong case"); return }
        #expect(r.timeZoneID == "Europe/London")
        #expect(r.from == base)

        // A request without the optional time zone (the shape a minimal client sends).
        let json = #"{"requestID":"x","command":{"usageReport":{"_0":{"from":"2026-11-01T00:00:00Z","to":"2026-11-02T00:00:00Z"}}}}"#
        let minimal = try JoinerWire.decoder.decode(CommandEnvelope.self, from: Data(json.utf8))
        guard case .usageReport(let m) = minimal.command else { Issue.record("wrong case"); return }
        #expect(m.timeZoneID == nil)

        var l = ledger()
        l.buckets[UsageBucketKey(hour: UsageLedger.hour(base), session: "s1", role: UsageRole.worker, project: "p1", harness: "claude",
                                 model: "x-unknown")] = UsageBucket(tokens: UsageTokens(requests: 1, input: 10))
        let report = l.report(UsageReportRequest(from: base.addingTimeInterval(-3600), to: now), projectNames: [:], sessionTitles: [:], now: now)
        let decoded = try JoinerWire.decoder.decode(UsageReport.self, from: JoinerWire.encoder.encode(report))
        #expect(decoded == report)
        #expect(decoded.models.first?.estimated == true)
    }

    @Test func oldEnvelopesStillDecode() throws {
        // Commands and events from builds without usage still decode the same way.
        let old = #"{"requestID":"y","command":{"listTranscripts":{"projectID":"p","query":null}}}"#
        let env = try JoinerWire.decoder.decode(CommandEnvelope.self, from: Data(old.utf8))
        guard case .listTranscripts(let pid, _) = env.command else { Issue.record("wrong case"); return }
        #expect(pid == "p")
    }
}
