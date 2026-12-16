import Testing
import Foundation
import Darwin
import Synchronization
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic turns only.

private func owner(_ id: String, _ text: String = "question") -> ReadableTurn { ReadableTurn(id: id, kind: .owner, text: text) }
private func agent(_ id: String, _ text: String) -> ReadableTurn { ReadableTurn(id: id, kind: .agent, text: text) }
private func tool(_ id: String, output: String? = nil) -> ReadableTurn {
    ReadableTurn(id: id, kind: .tool, text: "Bash ls", tool: "Bash", call: ReadableToolCall(input: "ls", output: output))
}
private func bytes(_ page: ReadableTurnsPage) throws -> Int { try JoinerWire.encoder.encode(page).count }
private func roundTrip(_ page: ReadableTurnsPage) throws -> ReadableTurnsPage {
    try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: JoinerWire.encoder.encode(page))
}

@Suite struct ReadableDeltaTests {
    @Test func requestParsing() {
        let plain = ReadableRequest("abc")
        #expect(plain.after == "abc" && !plain.delta && plain.since == nil)
        let first = ReadableRequest(ReadableCursor.delta(since: nil, after: nil))
        #expect(first.delta && first.after == nil && first.since == nil)
        let back = ReadableRequest(ReadableCursor.delta(since: "k2.17", after: ReadableCursor.before("x:y")))
        #expect(back.delta && back.since == "k2.17" && ReadableCursor.beforeID(back.after) == "x:y")
        let out = ReadableRequest(ReadableCursor.output("t#1"))
        #expect(out.outputOf == "t#1" && out.after == nil && !out.delta)
        #expect(ReadableRequest(nil).after == nil)
    }

    /// Phones ask for a short first page; the cap rides in the `since` slot so older daemons ignore it.
    @Test func firstPageLimit() throws {
        let raw = ReadableCursor.delta(since: nil, after: nil, limit: 3)
        #expect(raw == "delta:~3:")
        let r = ReadableRequest(raw)
        #expect(r.delta && r.limit == 3 && r.since == nil && r.after == nil)
        // Only a first page carries it.
        #expect(ReadableCursor.delta(since: "e.4", after: nil, limit: 3) == ReadableCursor.delta(since: "e.4", after: nil))
        #expect(ReadableCursor.delta(since: nil, after: "t1", limit: 3) == ReadableCursor.delta(since: nil, after: "t1"))
        #expect(ReadableRequest("delta:~x:").limit == nil && ReadableRequest("delta:~0:").limit == nil)

        var log = ReadableTurnLog()
        for i in 0..<10 { log.append(agent("a\(i)", "text \(i)")) }
        let sid = "limit-\(UUID().uuidString)"
        defer { ReadableDeltas.drop(sid) }
        let first = ReadableDeltas.shape(log.page(after: nil, limit: 200), r, sid: sid, conversationID: "c", forward: true)
        #expect(first.turns.map(\.id) == ["a7", "a8", "a9"])
        #expect(first.hasEarlier == true && first.cursor == "a9" && first.revision != nil)
        // The turns left out come back with `before`.
        let back = ReadableRequest(ReadableCursor.delta(since: nil, after: ReadableCursor.before("a7")))
        let older = ReadableDeltas.shape(ReadableTurnsPage(available: true, turns: Array(log.turns(before: "a7", limit: 150) ?? []),
                                                           cursor: "a9", hasEarlier: false),
                                         back, sid: sid, conversationID: "c", forward: false)
        #expect(older.turns.count == 7)
        // The next forward page is a delta against the three held.
        log.append(agent("a10", "new"))
        let next = try roundTrip(ReadableDeltas.shape(log.page(after: first.cursor, limit: 200),
                                                      ReadableRequest(ReadableCursor.delta(since: first.revision, after: first.cursor)),
                                                      sid: sid, conversationID: "c", forward: true))
        #expect(next.expanded(holding: first.turns)?.turns.map(\.id) == ["a9", "a10"])
        // A page that fits needs no cut, and a plain reader is never cut.
        let small = ReadableDeltas.shape(ReadableTurnsPage(available: true, turns: [agent("x", "y")], cursor: "x", hasEarlier: false),
                                         ReadableRequest(ReadableCursor.delta(since: nil, after: nil, limit: 3)),
                                         sid: sid + "b", conversationID: "c", forward: true)
        #expect(small.turns.count == 1 && small.hasEarlier == false)
        ReadableDeltas.drop(sid + "b")
        let plain = ReadableDeltas.shape(log.page(after: nil, limit: 200), ReadableRequest(nil), sid: sid, conversationID: "c", forward: true)
        #expect(plain.turns.count == 11)
    }

    @Test func deltaSendsOnlyChangedTurnsAndAddedText() throws {
        var log = ReadableTurnLog()
        log.append(owner("u1"))
        log.append(agent("a1", "Hello"))
        let tracker = ReadableDeltaTracker(conversationID: "c")
        let first = tracker.serve(log.page(after: nil, limit: 200), since: nil)
        #expect(first.order == nil && first.turns.map(\.id) == ["u1", "a1"])
        var held = first.turns

        log.update("a1") { $0.text += " world" }
        log.append(tool("t1", output: "ok"))
        let delta = try roundTrip(tracker.serve(log.page(after: first.cursor, limit: 200), since: first.revision))
        #expect(delta.order == ["a1", "t1"])
        #expect(delta.turns.map(\.id) == ["a1", "t1"])
        #expect(delta.turns[0].text == " world" && delta.turns[0].textFrom == 5)
        let whole = try #require(delta.expanded(holding: held))
        #expect(whole.turns.map(\.text) == ["Hello world", "Bash ls"])
        held = [held[0]] + whole.turns

        // Nothing changed: the page names the cursor turn and sends nothing.
        let quiet = tracker.serve(log.page(after: delta.cursor, limit: 200), since: delta.revision)
        #expect(quiet.turns.isEmpty && quiet.order == ["t1"])
        #expect(quiet.expanded(holding: held)?.turns.map(\.id) == ["t1"])
    }

    @Test func aDeltaThatDoesNotFitAsksAgain() {
        var log = ReadableTurnLog()
        log.append(agent("a1", "Hello"))
        let tracker = ReadableDeltaTracker(conversationID: "c")
        let first = tracker.serve(log.page(after: nil, limit: 200), since: nil)
        log.update("a1") { $0.text += "!" }
        let delta = tracker.serve(log.page(after: "a1", limit: 200), since: first.revision)
        // Held text that isn't what the delta builds on, or a turn not held at all: no guess.
        #expect(delta.expanded(holding: [agent("a1", "Hi")]) == nil)
        #expect(delta.expanded(holding: []) == nil)
        // A rewrite (not growth) goes whole.
        log.update("a1") { $0.text = "Bye" }
        let rewrite = tracker.serve(log.page(after: "a1", limit: 200), since: delta.revision)
        #expect(rewrite.turns.first?.text == "Bye" && rewrite.turns.first?.textFrom == nil)
        // A revision from another tracker (a restarted daemon) gets whole turns.
        let other = ReadableDeltaTracker(conversationID: "c").serve(log.page(after: "a1", limit: 200), since: rewrite.revision)
        #expect(other.order == nil && other.turns.first?.text == "Bye")
    }

    /// A reader asking with a plain cursor (an older Mac or iPhone build) gets whole turns, output
    /// uncut, and no delta fields.
    @Test func oldClientGetsWholeTurns() throws {
        var log = ReadableTurnLog()
        let long = String(repeating: "line of output\n", count: 400)
        log.append(tool("t1", output: long))
        let page = log.page(after: nil, limit: 200)
        let shaped = ReadableDeltas.shape(page, ReadableRequest(nil), sid: "old-client", conversationID: "c", forward: true)
        #expect(shaped == page)
        #expect(shaped.revision == nil && shaped.order == nil && shaped.turns[0].call?.outputCut == nil)
        #expect(shaped.turns[0].call?.output == long)
        // What an older reader decodes: no unknown keys it would have to know.
        let json = String(decoding: try JoinerWire.encoder.encode(shaped), as: UTF8.self)
        #expect(!json.contains("revision") && !json.contains("order") && !json.contains("outputCut") && !json.contains("textFrom"))
    }

    /// An older daemon reads a delta request as a cursor it doesn't know: it answers as for a first
    /// page (newest window, `hasEarlier` set, no `revision`), which a new reader takes as the cue to go
    /// back to plain cursors.
    @Test func oldDaemonAnswersADeltaRequestAsAFirstPage() {
        var log = ReadableTurnLog()
        for i in 0..<250 { log.append(owner("u\(i)")) }
        let p = log.page(after: ReadableCursor.delta(since: "x.1", after: "u240"), limit: 200)
        #expect(p.turns.count == 200 && p.hasEarlier == true && p.revision == nil)
    }

    @Test func catchUpIsCappedToTheNewestWindow() {
        var log = ReadableTurnLog()
        for i in 0..<300 { log.append(owner("u\(i)")) }
        let far = log.page(after: "u10", limit: 200)
        #expect(far.turns.count == 200 && far.turns.first?.id == "u100" && far.hasEarlier == true)
        let near = log.page(after: "u250", limit: 200)
        #expect(near.turns.first?.id == "u250" && near.hasEarlier == nil)

        let served = ReadableServedTurns(turns: (0..<300).map { owner("s\($0)") })
        let sFar = served.page(after: "s5")
        #expect(sFar.turns.count == 200 && sFar.turns.first?.id == "s100" && sFar.hasEarlier == true)
        #expect(served.page(after: "s290").turns.count == 10)
    }

    /// Two calls at once; the earlier one's result arrives after the later one became the cursor.
    @Test func aToolBeforeTheCursorThatResolvesIsSent() {
        var log = ReadableTurnLog()
        let now = Date()
        log.append(tool("t1"), pendingTool: true, now: now)
        log.append(tool("t2"), pendingTool: true, now: now)
        log.update("t2", resolved: true, now: now) { $0.call?.output = "fast" }
        _ = log.page(after: nil, limit: 200, now: now)
        log.update("t1", resolved: true, now: now.addingTimeInterval(1)) { $0.call?.output = "slow" }
        let p = log.page(after: "t2", limit: 200, now: now.addingTimeInterval(1.2))
        #expect(p.turns.map(\.id) == ["t1", "t2"])
        #expect(p.turns.first?.call?.output == "slow")
        // Long after, the cursor alone again.
        #expect(log.page(after: "t2", limit: 200, now: now.addingTimeInterval(60)).turns.map(\.id) == ["t2"])
    }

    @Test func longOutputIsCutAndFetchedWhole() throws {
        let long = (0..<300).map { "output line \($0)" }.joined(separator: "\n")
        var log = ReadableTurnLog()
        log.append(tool("t1", output: long))
        log.append(tool("t2", output: "short"))
        let sid = "delta-output-test"
        defer { ReadableDeltas.drop(sid) }
        let request = ReadableRequest(ReadableCursor.delta(since: nil, after: nil))
        let page = try roundTrip(ReadableDeltas.shape(log.page(after: nil, limit: 200), request, sid: sid, conversationID: "c",
                                                      forward: true))
        let cut = try #require(page.turns.first?.call)
        #expect(cut.outputCut == true && cut.output?.count == ReadableWire.previewChars && long.hasPrefix(cut.output ?? "x"))
        #expect(page.turns[1].call?.outputCut == nil && page.turns[1].call?.output == "short")

        let request2 = ReadableRequest(ReadableCursor.output("t1"))
        let full = try roundTrip(ReadableDeltas.output(try #require(request2.outputOf), sid: sid, conversationID: "c") { nil })
        #expect(full.turns.count == 1 && full.turns[0].call?.output == long && full.turns[0].call?.outputCut == nil)
        // Not served to this reader, but the source has it.
        let fallback = ReadableDeltas.output("t9", sid: sid, conversationID: "c") { tool("t9", output: "kept") }
        #expect(fallback.turns.first?.call?.output == "kept")
        #expect(ReadableDeltas.output("gone", sid: sid, conversationID: "c") { nil }.turns.isEmpty)
    }

    /// A 2,000-token reply streamed in 100 refetches of 20 tokens: bytes on the wire with whole turns
    /// (what a plain cursor gets) against deltas.
    @Test func streamedReplyBytes() throws {
        let tokens = (0..<2000).map { i in i % 12 == 11 ? "word.\n" : "word\(i % 7) " }
        var log = ReadableTurnLog()
        log.append(owner("u1", "Explain the timer."))
        log.append(ReadableTurn(id: "a1", kind: .agent, text: "", streaming: true))
        let tracker = ReadableDeltaTracker(conversationID: "c")
        var legacyCursor: String? = log.page(after: nil, limit: 200).cursor
        var first = tracker.serve(log.page(after: nil, limit: 200), since: nil)
        var held = first.turns
        var cursor = first.cursor, revision = first.revision
        var legacy = 0, delta = 0
        for step in 0..<100 {
            let chunk = tokens[(step * 20)..<(step * 20 + 20)].joined()
            log.update("a1") { $0.text += chunk }
            let whole = log.page(after: legacyCursor, limit: 200)
            legacy += try bytes(whole)
            legacyCursor = whole.cursor
            let d = tracker.serve(log.page(after: cursor, limit: 200), since: revision)
            delta += try bytes(d)
            let page = try #require(d.expanded(holding: held))
            for t in page.turns { if let i = held.firstIndex(where: { $0.id == t.id }) { held[i] = t } else { held.append(t) } }
            cursor = d.cursor; revision = d.revision
        }
        first = log.page(after: nil, limit: 200)
        #expect(held.last?.text == first.turns.last?.text)
        print("Streamed 2,000-token reply in 100 refetches: whole turns \(legacy) bytes, deltas \(delta) bytes")
        #expect(delta * 10 < legacy)
    }
}

@Suite struct CodexSocketWaitTests {
    private static func socketPath() -> String {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcw\(UInt32.random(in: 0..<1_000_000))").path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/s.sock"
    }

    private static func listen(_ path: String) -> Int32 {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        Darwin.listen(s, 4)
        return s
    }

    @Test func wakesWhenTheSocketAppears() async throws {
        let path = Self.socketPath()
        defer { unlink(path); try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let fd = Mutex<Int32>(-1)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { fd.withLock { $0 = Self.listen(path) } }
        let start = Date()
        let ok = await Task.detached { CodexAppServerProcess.waitForSocket(path, timeout: 5) }.value
        #expect(ok)
        #expect(Date().timeIntervalSince(start) < 2)
        fd.withLock { if $0 >= 0 { close($0) } }
    }

    @Test func givesUpAtTheTimeoutOrWhenTheServerIsGone() async {
        let path = Self.socketPath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        var start = Date()
        let late = await Task.detached { CodexAppServerProcess.waitForSocket(path, timeout: 0.3) }.value
        #expect(!late)
        let waited = Date().timeIntervalSince(start)
        #expect(waited >= 0.29 && waited < 2)
        start = Date()
        let gone = await Task.detached { CodexAppServerProcess.waitForSocket(path, timeout: 5, alive: { false }) }.value
        #expect(!gone && Date().timeIntervalSince(start) < 1)
    }
}
