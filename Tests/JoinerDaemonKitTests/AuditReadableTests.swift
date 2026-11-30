import Testing
import Foundation
import SQLite3
import JoinerProtocol
@testable import JoinerDaemonKit

// Audit fixes in the Reader pipeline. Synthetic transcripts and rows only.

private func json(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}
private func user(_ uuid: String, _ text: String) -> Data {
    json(["type": "user", "uuid": uuid, "timestamp": "2026-10-19T10:00:00.000Z", "message": ["role": "user", "content": text]])
}
private func agent(_ uuid: String, _ text: String) -> Data {
    json(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:01.000Z",
          "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
}
private func toolUse(_ uuid: String, _ id: String) -> Data {
    json(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:01.000Z",
          "message": ["role": "assistant", "content": [["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "ls"]]]]])
}
private func lines(_ ls: [Data]) -> Data {
    var d = Data()
    for l in ls { d.append(l); d.append(0x0A) }
    return d
}
private func tempDir(_ tag: String) throws -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "\(tag)\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@Suite struct AuditReadableLeaseTests {
    @Test func sourceStopsAndSaysSoWhenItsLeaseLapses() throws {
        let dir = try tempDir("arl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        try lines([user("u1", "hello")]).write(to: file)
        let q = DispatchQueue(label: "lease-test")
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: q, onChange: { _ in })
        src.lease.duration = 0.3
        let expired = DispatchSemaphore(value: 0)
        src.onExpire = { expired.signal() }
        q.sync { src.renewLease(); src.refresh() }
        #expect(src.leaseActive)
        // A renewal before the end moves the expiry.
        Thread.sleep(forTimeInterval: 0.2)
        q.sync { src.renewLease() }
        #expect(expired.wait(timeout: .now() + 0.2) == .timedOut)
        #expect(expired.wait(timeout: .now() + 3) == .success)
        #expect(!src.leaseActive)
    }

    @Test func stoppedSourceNeverExpires() throws {
        let q = DispatchQueue(label: "lease-test-2")
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: "/nonexistent/t.jsonl", queue: q, onChange: { _ in })
        src.lease.duration = 0.1
        let expired = DispatchSemaphore(value: 0)
        src.onExpire = { expired.signal() }
        q.sync { src.renewLease(); src.stop() }
        #expect(expired.wait(timeout: .now() + 0.5) == .timedOut)
    }
}

@Suite struct AuditReadablePagingTests {
    /// A tool call that never got its result stops holding pages back once the owner spoke again.
    @Test func unresolvedToolDoesNotPinLaterPages() {
        var p = ClaudeTurnParser()
        p.feed(line: user("u1", "run it"))
        p.feed(line: toolUse("a1", "toolu_1"))   // interrupted: no tool_result ever comes
        p.feed(line: user("u2", "never mind, say hi"))
        p.feed(line: agent("a2", "hi"))
        let page = p.page(after: "a2#0")
        #expect(page.turns.map(\.id) == ["a2#0"])
    }

    @Test func runningToolStillHoldsItsPageUntilABarrier() {
        var p = ClaudeTurnParser()
        p.feed(line: user("u1", "run it"))
        p.feed(line: toolUse("a1", "toolu_1"))
        p.feed(line: agent("a2", "still waiting"))
        #expect(p.page(after: "a2#0").turns.first?.id == "toolu_1")
    }

    @Test func oldPendingToolExpires() {
        var log = ReadableTurnLog()
        let at = Date()
        log.append(ReadableTurn(id: "t1", kind: .tool, text: "Ran ls", at: at, tool: "Bash"), pendingTool: true,
                   now: Date().addingTimeInterval(-(ReadableTurnLog.pendingMaxAge + 60)))
        log.append(ReadableTurn(id: "x1", kind: .agent, text: "a", at: at))
        log.append(ReadableTurn(id: "x2", kind: .tool, text: "Ran pwd", at: at, tool: "Bash"), pendingTool: true)
        log.append(ReadableTurn(id: "x3", kind: .agent, text: "b", at: at))
        // t1 is too old to hold the page; x2 is recent and still does.
        #expect(log.page(after: "x3", limit: 200).turns.map(\.id) == ["x2", "x3"])
    }

    /// A cursor trimmed out of the log gets a fresh window flagged like a first page, sharing no id
    /// with anything at or before the cursor.
    @Test func unknownCursorGetsAFreshWindow() {
        var log = ReadableTurnLog()
        for i in 0..<1100 { log.append(ReadableTurn(id: "t\(i)", kind: .owner, text: "\(i)", at: Date())) }
        #expect(log.trimmed)
        let p = log.page(after: "t5", limit: 200)
        #expect(p.hasEarlier == true)
        #expect(p.turns.count == 200 && p.turns.last?.id == "t1099")
        #expect(log.page(after: "t1050", limit: 200).hasEarlier == nil)

        let served = ReadableServedTurns(turns: (0..<300).map { ReadableTurn(id: "s\($0)", kind: .owner, text: "", at: Date()) })
        #expect(served.page(after: "gone").hasEarlier == true)
        #expect(served.page(after: "s299").hasEarlier == nil)
    }

    @Test func sourceFlagsFreshWindowForUnknownCursor() throws {
        let dir = try tempDir("aru")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        try lines((0..<20).map { user("u\($0)", "q\($0)") }).write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.windowSize = 200   // only the last few lines are held; the rest is on disk
        src.refresh()
        let p = src.page(after: "trimmed-away")
        #expect(p.hasEarlier == true)
        #expect(p.turns.last?.text == "q19")
    }

    /// After the dedup set's old limit is crossed, a repeated agent line must not merge its text twice.
    @Test func repeatedAgentLineMergesOnce() {
        var p = ClaudeTurnParser()
        for i in 0..<4998 { p.feed(line: user("u\(i)", "q")) }
        p.feed(line: agent("a1", "hi"))
        p.feed(line: agent("a2", "there"))
        p.feed(line: agent("a3", "more"))
        p.feed(line: agent("a2", "there"))   // a resumed transcript repeats it
        #expect(p.turns.last?.text == "hi\n\nthere\n\nmore")
    }

    /// A transcript replaced by another file of the same size is read again from the start.
    @Test func sameSizeReplacementIsReread() throws {
        let dir = try tempDir("arr")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        try lines([user("u1", "one")]).write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        #expect(src.page(after: nil).turns.map(\.text) == ["one"])
        let other = dir.appending(path: "new.jsonl")
        try lines([user("u2", "two")]).write(to: other)
        #expect(rename(other.path, file.path) == 0)
        src.refresh()
        #expect(src.page(after: nil).turns.map(\.text) == ["two"])
    }
}

@Suite struct AuditReadableCodexTests {
    private func item(_ id: String, _ text: String) -> [String: Any] { ["type": "agentMessage", "id": id, "text": text] }

    private func insert(_ path: String, thread: String, items: [[String: Any]], start: Int64) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw ReadableCodexHistoryTests.DBError.open }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        try ReadableCodexHistoryTests.insert(db, thread: thread, items: items, start: start)
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// A row stuck "inProgress" (Codex killed mid-command) must not stop newer rows from showing.
    @Test func stuckRunningRowDoesNotFreezeTheFeed() throws {
        let dir = try tempDir("arc")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try ReadableCodexHistoryTests.makeDB(dir, thread: "th", items: [
            ["type": "userMessage", "id": "u1", "content": [["type": "text", "text": "build it"]]],
            ["type": "commandExecution", "id": "exec-1", "command": "swift build", "status": "inProgress"],
        ])
        let src = CodexHistorySource(sessionID: "s", threadID: "th", dbPath: path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        #expect(src.page(after: nil).turns.map(\.id) == ["u1", "exec-1"])
        try insert(path, thread: "th", items: (0..<(CodexHistorySource.newRowsLimit + 100)).map { item("m\($0)", "n\($0)") }, start: 3)
        src.refresh()
        #expect(src.page(after: nil).turns.last?.text == "n\(CodexHistorySource.newRowsLimit + 99)")
        // The running row, trimmed out of the log by now, finishes: it isn't appended after the newest
        // turns, and paging back reads it from the database as it is now.
        try insert(path, thread: "th", items: [["type": "commandExecution", "id": "exec-1", "command": "swift build",
                                                 "status": "completed", "aggregatedOutput": "ok\n", "exitCode": 0]], start: 2)
        src.refresh()
        #expect(!src.holds("exec-1"))
        #expect(src.page(after: nil).turns.last?.text == "n\(CodexHistorySource.newRowsLimit + 99)")
        let back = src.earlier(before: "m0", limit: 5).turns
        #expect(back.map(\.id) == ["u1", "exec-1"] && back.last?.failed != true)
    }

    /// The search's row limit applies to this project's threads only.
    @Test func searchIsLimitedToTheProjectsThreadsInSQL() throws {
        let dir = try tempDir("ars")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try ReadableCodexHistoryTests.makeDB(dir, thread: "other", items: [])
        try insert(path, thread: "other", items: (0..<2001).map { item("o\($0)", "zebra \($0)") }, start: 1)
        try insert(path, thread: "mine", items: [item("m1", "a zebra here")], start: 1)
        let hits = TranscriptCatalog.codexSearch(home: dir.path, ids: ["mine"], query: "zebra")
        #expect(hits["mine"] != nil)
    }

    @Test func liveCommandOutputRebuildsOnlyWhenItChanges() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/started", params: ["threadId": "th", "item": ["id": "exec-1", "type": "commandExecution",
                                                                                 "command": "ls", "status": "inProgress"]])
        _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-1", "delta": "one\n"])
        let a = o.turns(row: { _ in nil })
        #expect(o.turns(row: { _ in nil }) == a)
        _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-1", "delta": "two\n"])
        let b = o.turns(row: { _ in nil })
        #expect(a.first?.call?.output?.contains("two") != true)
        #expect(b.first?.call?.output?.contains("two") == true)
        _ = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "msg-1", "delta": "Hel"])
        _ = o.apply(method: "item/agentMessage/delta", params: ["threadId": "th", "itemId": "msg-1", "delta": "lo"])
        #expect(o.turns(row: { _ in nil }).last?.text == "Hello")
        _ = o.apply(method: "turn/completed", params: ["threadId": "th"])
        #expect(o.turns(row: { _ in nil }).allSatisfy { $0.streaming != true })
    }

    /// Output past what a turn shows isn't kept, and the turn looks the same as with all of it.
    @Test func longStreamedOutputIsBoundedButShowsTheSame() {
        var o = CodexLiveOverlay(threadID: "th")
        _ = o.apply(method: "item/started", params: ["threadId": "th", "item": ["id": "exec-1", "type": "commandExecution",
                                                                                 "command": "yes", "status": "inProgress"]])
        let chunk = String(repeating: "yes\n", count: 2048)
        var all = ""
        for _ in 0..<(3 * CodexLiveOverlay.maxStreamed / chunk.utf8.count + 2) {
            all += chunk
            _ = o.apply(method: "item/commandExecution/outputDelta", params: ["threadId": "th", "itemId": "exec-1", "delta": chunk])
        }
        var full = ReadableToolCall()
        ToolSummary.fill(&full, tool: "Bash", output: all, extra: nil)
        let shown = o.turns(row: { _ in nil }).first?.call
        #expect(shown?.output == full.output && shown?.truncated == full.truncated)
    }
}

@Suite struct AuditReadableBrowserTests {
    @Test func foldedMatchFindsEveryCase() {
        let hay = Array("Hello hello HELLO".utf8)
        let hits = hay.withUnsafeBytes { TranscriptCatalog.foldedMatches($0, Array("hello".utf8)) }
        #expect(hits == [0, 6, 12])
    }

    @Test func searchFindsTheNewestHitAndHonoursTheBudget() throws {
        let dir = try tempDir("arb")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        try lines([user("u1", "the first Zebra"), agent("a1", "nothing"), agent("a2", "the last ZEBRA")]).write(to: file)
        let size = TranscriptCatalog.fileSize(file.path)
        #expect(TranscriptCatalog.claudeSearch(file.path, size: size, query: "zebra")?.contains("last") == true)
        #expect(TranscriptCatalog.claudeSearch(file.path, size: size, query: "zebra", budget: .init(0)) == nil)
        #expect(TranscriptCatalog.claudeSearch(file.path, size: size, query: "giraffe") == nil)
    }

    @Test func findsOneConversationWithoutListing() throws {
        let dir = try tempDir("arf")
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = "/Users/someone/proj-\(UInt32.random(in: 0..<1_000_000))"
        let folder = dir.appending(path: "projects/" + TranscriptCatalog.claudeFolder(root))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var line = json(["type": "user", "uuid": "u1", "cwd": root, "timestamp": "2026-10-19T10:00:00.000Z",
                         "message": ["role": "user", "content": "fix the login"]])
        line.append(0x0A)
        try line.write(to: folder.appending(path: "abc-123.jsonl"))
        var loc = TranscriptLocations()
        loc.claude = [.init(path: dir.path, accountID: nil)]
        let found = TranscriptCatalog.find(loc, root: root, harnessID: "claude", conversationID: "abc-123")
        #expect(found?.title == "fix the login")
        #expect(TranscriptCatalog.find(loc, root: "/elsewhere", harnessID: "claude", conversationID: "abc-123") == nil)
        // Listed again unchanged, the summary comes from the cache and is the same.
        #expect(TranscriptCatalog.list(loc, root: root, query: nil).first?.title == "fix the login")
    }
}

@Suite struct AuditReadablePathTests {
    @Test func codexSocketLivesInAPrivateFolder() {
        let p = CodexRemoteLaunch.socketPath(id: "8B22E051-CECC-469B-8138-E45B6883E48D")
        #expect(p.hasSuffix("/jc-cx-8b22e051.sock") && p.utf8.count < 104)
        var st = stat()
        #expect(lstat((p as NSString).deletingLastPathComponent, &st) == 0)
        #expect(st.st_mode & S_IFMT == S_IFDIR && st.st_mode & 0o777 == 0o700 && st.st_uid == getuid())
    }

    @Test func piLivePathMustBeTheFileInTheDaemonsSessionFolder() throws {
        let support = try tempDir("arp")
        defer { try? FileManager.default.removeItem(at: support) }
        let sessionDir = support.appending(path: "sessions/S1")
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let real = sessionDir.appending(path: "pi-session.jsonl")
        try Data().write(to: real)
        let dir = sessionDir.path
        // The daemon derives the folder from its state file's folder, as the launcher does.
        var config = Daemon.Configuration()
        config.stateURL = support.appending(path: "state.json")
        #expect(Daemon(configuration: config).launcherSessionDirectory("S1") == dir)

        #expect(Daemon.piSessionPathAllowed(real.path, sessionID: "S1", sessionDirectory: dir))
        // Right shape, outside the daemon's session root.
        let elsewhere = try tempDir("arp-out")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let fake = elsewhere.appending(path: "sessions/S1")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        try Data().write(to: fake.appending(path: "pi-session.jsonl"))
        #expect(!Daemon.piSessionPathAllowed(fake.appending(path: "pi-session.jsonl").path, sessionID: "S1", sessionDirectory: dir))
        #expect(!Daemon.piSessionPathAllowed("/x/sessions/S1/pi-session.jsonl", sessionID: "S1", sessionDirectory: dir))
        // A link inside the root that points outside it.
        let secret = elsewhere.appending(path: "secret.jsonl")
        try Data("x".utf8).write(to: secret)
        let link = sessionDir.appending(path: "link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        #expect(!Daemon.piSessionPathAllowed(link.path, sessionID: "S1", sessionDirectory: dir))
        // The expected name itself made a link out of the folder.
        let other = try tempDir("arp-2")
        defer { try? FileManager.default.removeItem(at: other) }
        let s2 = other.appending(path: "sessions/S2")
        try FileManager.default.createDirectory(at: s2, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: s2.appending(path: "pi-session.jsonl"), withDestinationURL: secret)
        #expect(!Daemon.piSessionPathAllowed(s2.appending(path: "pi-session.jsonl").path, sessionID: "S2", sessionDirectory: s2.path))
        // Another session's folder, and paths that aren't absolute.
        #expect(!Daemon.piSessionPathAllowed(real.path, sessionID: "S2", sessionDirectory: support.appending(path: "sessions/S2").path))
        #expect(!Daemon.piSessionPathAllowed("/etc/passwd", sessionID: "S1", sessionDirectory: dir))
        #expect(!Daemon.piSessionPathAllowed("pi-session.jsonl", sessionID: "S1", sessionDirectory: dir))
    }
}
