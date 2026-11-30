import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

private func osc(_ body: String, terminator: String = "\u{07}") -> Data { Data(("\u{1B}]7501;" + body + terminator).utf8) }
private func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

@Suite struct ProgramStatusScannerTests {
    @Test func parsesBelAndStTerminators() {
        var sc = ProgramStatusScanner()
        let r1 = sc.feed(osc("state=working")); #expect(r1 == [ProgramStatus(state: .working)])
        let r2 = sc.feed(osc("state=idle", terminator: "\u{1B}\\")); #expect(r2 == [ProgramStatus(state: .idle)])
    }

    @Test func decodesFields() {
        var sc = ProgramStatusScanner()
        let out = sc.feed(osc("state=blocked:kind=permission:app=claude:msg=\(b64("Run rm -rf build?")):title=\(b64("Bash")):progress=40:id=a1"))
        #expect(out.count == 1)
        #expect(out[0].state == .blocked)
        #expect(out[0].kind == .permission)
        #expect(out[0].message == "Run rm -rf build?")
        #expect(out[0].title == "Bash")
        #expect(out[0].progress == 40)
        #expect(out[0].app == "claude")
        #expect(out[0].id == "a1")
    }

    @Test func sequenceSplitAtEveryByte() {
        let whole = osc("state=working:msg=\(b64("Editing Daemon.swift"))")
        for cut in 1..<whole.count {
            var sc = ProgramStatusScanner()
            var got = sc.feed(whole.prefix(cut))
            got += sc.feed(whole.dropFirst(cut))
            #expect(got.count == 1, "cut at \(cut)")
            #expect(got.first?.message == "Editing Daemon.swift")
        }
    }

    @Test func ignoresOtherOSCsAndJunk() {
        var sc = ProgramStatusScanner()
        var data = Data("hello \u{1B}[31mred\u{1B}[0m\r\n".utf8)
        data.append(Data("\u{1B}]0;window title\u{07}".utf8))
        data.append(Data("\u{1B}]52;c;aGVsbG8=\u{1B}\\".utf8))
        data.append(Data("\u{1B}]75;state=working\u{07}".utf8))       // near miss
        data.append(osc("state=done"))
        data.append(Data("\u{1B}\u{1B}]7501;state=bogus\u{07}".utf8))     // unknown state
        data.append(Data("\u{1B}]7501;nostate=1\u{07}".utf8))
        data.append(Data("\u{1B}]7501;state=working".utf8))               // unterminated, then ESC aborts
        data.append(Data("\u{1B}[2J".utf8))
        data.append(osc("state=error"))
        let r3 = sc.feed(data).map(\.state); #expect(r3 == [.done, .error])
    }

    @Test func oversizeSequenceIsDropped() {
        var sc = ProgramStatusScanner()
        let huge = osc("state=working:msg=" + String(repeating: "A", count: 5000))
        let r4 = sc.feed(huge).isEmpty; #expect(r4)
        let r5 = sc.feed(osc("state=idle")).map(\.state); #expect(r5 == [.idle])
    }

    @Test func badBase64DoesNotDropState() {
        var sc = ProgramStatusScanner()
        let out = sc.feed(osc("state=working:msg=!!!notbase64"))
        #expect(out.first?.state == .working)
        #expect(out.first?.message == nil)
    }

    @Test func messageControlCharactersAreStripped() {
        var sc = ProgramStatusScanner()
        let out = sc.feed(osc("state=working:msg=\(b64("a\u{1B}[31mb\nc"))"))
        // The escape goes; the line break becomes a space so the words don't run together.
        #expect(out.first?.message == "a[31mb c")
    }
}

@Suite struct StatusLineTests {
    let full = #"""
    {"session_id":"abc","model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"},
     "cost":{"total_cost_usd":1.25,"total_lines_added":10,"total_lines_removed":3},
     "context_window":{"context_window_size":200000,"used_percentage":62.4,"total_input_tokens":150000,
       "current_usage":{"input_tokens":6000,"output_tokens":500,"cache_creation_input_tokens":0,"cache_read_input_tokens":94000}},
     "exceeds_200k_tokens":false,"effort":{"level":"high"},
     "rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1790000000}}}
    """#

    @Test func fullPayload() throws {
        let s = try #require(StatusLineSample.parse(Data(full.utf8)))
        var m = SessionMetrics()
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        s.apply(to: &m, now: now)
        #expect(m.model == "Opus 5.5")
        #expect(m.effort == "high")
        #expect(m.contextPercent == 62.4)
        #expect(m.contextTokens == 100_000)
        #expect(m.contextWindow == 200_000)
        #expect(m.cacheHitPercent == 94)
        #expect(m.costUSD == 1.25)
        #expect(m.linesAdded == 10 && m.linesRemoved == 3)
        #expect(m.cacheTTLSeconds == 3600)
        #expect(m.lastRequestAt == now)
        #expect(s.claudeSessionID == "abc")
    }

    @Test func nullsAndMissingFieldsKeepPreviousValues() throws {
        var m = SessionMetrics(model: "Opus 5.5", contextPercent: 40, costUSD: 2)
        let early = #"{"session_id":"x","model":{"display_name":null},"cost":{"total_cost_usd":null},"context_window":{"context_window_size":200000,"used_percentage":null,"current_usage":null},"effort":null}"#
        let s = try #require(StatusLineSample.parse(Data(early.utf8)))
        s.apply(to: &m, now: .now)
        #expect(m.model == "Opus 5.5")
        #expect(m.contextPercent == 40)
        #expect(m.costUSD == 2)
        #expect(m.contextWindow == 200_000)
        #expect(m.cacheHitPercent == nil)
        #expect(m.cacheTTLSeconds == 300)
    }

    @Test func percentFromTokensWhenMissing() throws {
        let json = #"{"context_window":{"context_window_size":1000,"current_usage":{"input_tokens":100,"cache_read_input_tokens":300}}}"#
        let s = try #require(StatusLineSample.parse(Data(json.utf8)))
        #expect(s.contextPercent == 40)
        #expect(s.cacheHitPercent == 75)
    }

    @Test func zeroUsageHasNoCacheRatio() throws {
        let json = #"{"context_window":{"current_usage":{"input_tokens":0,"cache_read_input_tokens":0}}}"#
        let s = try #require(StatusLineSample.parse(Data(json.utf8)))
        #expect(s.cacheHitPercent == nil)
    }

    @Test func garbageIsRejected() {
        #expect(StatusLineSample.parse(Data("not json".utf8)) == nil)
        #expect(StatusLineText.line(Data("not json".utf8)) == "JoinerCode")
    }

    @Test func printedLine() {
        #expect(StatusLineText.line(Data(full.utf8)) == "Opus 5.5 \u{00B7} ctx 62% \u{00B7} 94% cached")
        #expect(StatusLineText.line(Data("{}".utf8)) == "JoinerCode")
    }

    @Test func ttlStaysAtHourOnceSeen() throws {
        var m = SessionMetrics(cacheTTLSeconds: 3600)
        try #require(StatusLineSample.parse(Data(#"{"model":{"display_name":"X"}}"#.utf8))).apply(to: &m, now: .now)
        #expect(m.cacheTTLSeconds == 3600)
    }
}

@Suite struct CompactionTests {
    @Test func preThenPostThenStatusLine() {
        var t = CompactionTracker()
        var m = SessionMetrics(contextPercent: 91)
        let now = Date()
        t.preCompact(trigger: "auto", idleFor: 10, metrics: &m, now: now)
        #expect(m.compactions.count == 1)
        #expect(m.compactions[0].trigger == .auto)
        #expect(m.compactions[0].beforePercent == 91)
        t.compactFinished(metrics: &m, now: now)
        t.compactFinished(metrics: &m, now: now)   // SessionStart(compact) duplicate
        #expect(m.compactions.count == 1)
        m.contextPercent = 12
        t.statusLine(metrics: &m, now: now)
        #expect(m.compactions[0].afterPercent == 12)
        // A late duplicate right after must not add an event.
        t.compactFinished(metrics: &m, now: now.addingTimeInterval(5))
        #expect(m.compactions.count == 1)
    }

    @Test func statusLineBeforePostCompactDoesNotFillAfter() {
        var t = CompactionTracker()
        var m = SessionMetrics(contextPercent: 90)
        t.preCompact(trigger: "manual", idleFor: 0, metrics: &m, now: .now)
        t.statusLine(metrics: &m)
        #expect(m.compactions[0].afterPercent == nil)
        #expect(m.compactions[0].trigger == .manual)
    }

    @Test func idleTrigger() {
        #expect(CompactionTracker.trigger("auto", idleFor: 51 * 60) == .idle)
        #expect(CompactionTracker.trigger("auto", idleFor: 49 * 60) == .auto)
        #expect(CompactionTracker.trigger("manual", idleFor: 3 * 3600) == .manual)
        #expect(CompactionTracker.trigger(nil, idleFor: 0) == .auto)
    }

    @Test func keepsLastTwenty() {
        var t = CompactionTracker()
        var m = SessionMetrics()
        for i in 0..<25 { t.preCompact(trigger: "auto", idleFor: 0, metrics: &m, now: Date(timeIntervalSince1970: Double(i))) }
        #expect(m.compactions.count == 20)
        #expect(m.compactions.first?.at == Date(timeIntervalSince1970: 5))
    }

    @Test func postCompactWithoutPreCreatesEvent() {
        var t = CompactionTracker()
        var m = SessionMetrics(contextPercent: 80)
        t.compactFinished(metrics: &m, now: .now)
        #expect(m.compactions.count == 1)
        m.contextPercent = 15
        t.statusLine(metrics: &m)
        #expect(m.compactions[0].afterPercent == 15)
    }

    @Test func idleGapRemembersRecentGap() {
        var st = SessionStatusState()
        let t0 = Date()
        st.lastActivityAt = t0
        let t1 = t0.addingTimeInterval(3600)
        st.touch(t1)                                  // the prompt after an hour away
        #expect(st.idleFor(t1.addingTimeInterval(1)) > 50 * 60)   // PreCompact a second later
        #expect(st.idleFor(t1.addingTimeInterval(600)) < 50 * 60)
    }
}

@Suite struct DeliveryTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let peer = DeliverySource.peer("p1", title: "Backend")

    @Test func wrapsPeerAndSanitizes() {
        #expect(DeliveryQueue.wrap("check the API", from: peer) == "Message from Backend (another agent, not the user): check the API")
        #expect(DeliveryQueue.wrap("hi\u{1B}[201~ there", from: .user) == "hi[201~ there")
        #expect(DeliveryQueue.wrap("  x  ", from: .user) == "x")
        let paste = String(decoding: DeliveryQueue.pasteBytes("a\u{1B}b"), as: UTF8.self)
        #expect(paste == "\u{1B}[200~ab\u{1B}[201~")
    }

    @Test func drainCanLeaveTheOwnersMessages() {
        var q = DeliveryQueue()
        _ = q.enqueue("mine", from: .user, now: t0)
        _ = q.enqueue("theirs", from: peer, now: t0)
        #expect(q.drain(keepUser: true) == "theirs")
        #expect(q.drain(keepUser: true) == nil)
        #expect(q.takeUser() == ["mine"])
        #expect(q.isEmpty)
    }

    @Test func rateLimitPerSender() {
        var q = DeliveryQueue()
        for i in 0..<10 { let r6 = q.admit("m\(i)", from: peer, now: t0.addingTimeInterval(Double(i))); #expect(r6 == nil) }
        let r7 = q.admit("m10", from: peer, now: t0.addingTimeInterval(11)); #expect(r7 == .rateLimited)
        // Another sender is unaffected, and the window slides.
        let r8 = q.admit("m10", from: .peer("p2", title: "UI"), now: t0.addingTimeInterval(11)); #expect(r8 == nil)
        let r9 = q.admit("m11", from: peer, now: t0.addingTimeInterval(61)); #expect(r9 == nil)
    }

    @Test func duplicatesWithinThirtySeconds() {
        var q = DeliveryQueue()
        let r10 = q.admit("same", from: peer, now: t0); #expect(r10 == nil)
        let r11 = q.admit("same", from: peer, now: t0.addingTimeInterval(29)); #expect(r11 == .duplicate)
        let r12 = q.admit("same", from: peer, now: t0.addingTimeInterval(31)); #expect(r12 == nil)
        let r13 = q.admit("same", from: .system, now: t0.addingTimeInterval(32)); #expect(r13 == nil)
    }

    @Test func userIsExempt() {
        var q = DeliveryQueue()
        for i in 0..<30 { let r14 = q.admit("go", from: .user, now: t0.addingTimeInterval(Double(i) / 10)); #expect(r14 == nil) }
    }

    @Test func drainOldestFirstWithCap() {
        var q = DeliveryQueue()
        let a = String(repeating: "a", count: 1200), b = String(repeating: "b", count: 1200), c = "short"
        let r15 = q.enqueue(a, from: .user, now: t0); #expect(r15)
        let r16 = q.enqueue(b, from: .user, now: t0); #expect(r16)
        let r17 = q.enqueue(c, from: .user, now: t0); #expect(r17)
        let r30 = q.drain(); #expect(r30 == a)   // b would overflow the cap
        let r18 = q.drain(); #expect(r18 == b + "\n\n" + c)
        let r19 = q.drain(); #expect(r19 == nil)
    }

    @Test func oversizedSingleMessageIsTruncated() {
        var q = DeliveryQueue()
        _ = q.enqueue(String(repeating: "z", count: 5000), from: .user, now: t0)
        let out = q.drain()
        #expect(out?.count == DeliveryQueue.contextCap)
        #expect(q.isEmpty)
    }

    @Test func queueIsBounded() {
        var q = DeliveryQueue()
        for _ in 0..<DeliveryQueue.maxQueued { let r20 = q.enqueue("x", from: .user, now: t0); #expect(r20) }
        let r21 = q.enqueue("x", from: .user, now: t0); #expect(!r21)
        let all = q.drainAll(); #expect(all?.isEmpty == false)
        #expect(q.isEmpty)
    }

    @Test func typingRules() {
        func can(_ s: SessionState, ready: Bool = false, _ a: [AttentionKind] = [], _ src: DeliverySource = .user) -> Bool {
            DeliveryRules.canTypeNow(state: s, ready: ready, openAttention: a, source: src)
        }
        #expect(can(.done))
        #expect(!can(.working))
        #expect(!can(.starting))
        #expect(can(.starting, ready: true))
        #expect(!can(.done, [.permission]))
        #expect(!can(.needsInput, [.permission]))
        #expect(!can(.needsInput))                       // unknown reason: could be a prompt
        #expect(can(.needsInput, [.idle], peer))
        #expect(!can(.needsInput, [.question], peer))    // a peer never answers a question
        #expect(can(.needsInput, [.question], .user))
        #expect(!can(.done, [.limit]))
        #expect(!can(.error))
    }
}

@Suite struct TerminalTailTests {
    @Test func stripsEscapesAndKeepsLastLines() {
        let raw = "\u{1B}[1mline one\u{1B}[0m\r\nprogress 10%\rprogress 100%\r\n\u{1B}]0;title\u{07}line three\r\n\r\n"
        #expect(TerminalText.tail(Data(raw.utf8), lines: 2) == "progress 100%\nline three")
        #expect(TerminalText.tail(Data(raw.utf8), lines: 40) == "line one\nprogress 100%\nline three")
        #expect(TerminalText.tail(Data(), lines: 5) == "")
    }
}

@Test func probeParsesAndScreenWordsStripEscapes() {
    #expect(ProgramStatus.parse(fields: "?")?.state == .probe)
    let chunk = Data("\u{1b}[1mYes,\u{1b}[1CI\u{1b}[1Ctrust\u{1b}]0;title\u{07} this folder".utf8)
    #expect(Daemon.screenWords(chunk) == "Yes,Itrustthisfolder")
}
