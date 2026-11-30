import Testing
import Foundation
import SQLite3
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcripts, Pi sessions and Codex history rows only; nothing is copied from a real conversation.

private func j(_ obj: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}
private func claudeUser(_ uuid: String, _ text: String) -> Data {
    j(["type": "user", "uuid": uuid, "timestamp": "2026-10-19T10:00:00.000Z", "message": ["role": "user", "content": text]])
}
private func claudeAgent(_ uuid: String, _ text: String) -> Data {
    j(["type": "assistant", "uuid": uuid, "timestamp": "2026-10-19T10:00:01.000Z",
       "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
}
private func tempDir(_ tag: String) throws -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "\(tag)\(UInt32.random(in: 0..<1_000_000))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@Suite struct ReadableEarlierTests {
    /// 60 exchanges; a 2 KB window holds only the last few, the rest is read back in 1 KB steps.
    @Test func pagesBackPastTheTailWindow() throws {
        let dir = try tempDir("rpe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        var data = Data()
        for i in 0..<60 {
            data.append(claudeUser("u\(i)", "question \(i)")); data.append(0x0A)
            data.append(claudeAgent("a\(i)", "answer \(i)")); data.append(0x0A)
        }
        try data.write(to: file)
        let q = DispatchQueue(label: "t")
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: q, onChange: { _ in })
        src.windowSize = 2048
        src.chunkSize = 1024
        src.refresh()
        let first = src.page(after: nil)
        #expect(first.hasEarlier == true)
        #expect(first.turns.last?.text == "answer 59")
        let oldest = try #require(first.turns.first)
        #expect(oldest.text != "question 0")

        var seen = first.turns.map(\.text)
        var before = oldest.id
        var pages = 0
        while pages < 100 {
            pages += 1
            let p = src.earlier(before: before, limit: 7)
            #expect(p.turns.count <= 7)
            seen = p.turns.map(\.text) + seen
            guard let f = p.turns.first, p.hasEarlier == true else { break }
            before = f.id
        }
        // Every turn exactly once, in order.
        let expected = (0..<60).flatMap { ["question \($0)", "answer \($0)"] }
        #expect(seen == expected)
        #expect(src.earlier(before: "u0", limit: 7).turns.isEmpty)
    }

    @Test func holdsEarlierFromMemoryFirst() throws {
        let dir = try tempDir("rpm")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        var data = Data()
        for i in 0..<10 { data.append(claudeUser("u\(i)", "q\(i)")); data.append(0x0A) }
        try data.write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        #expect(src.page(after: nil).hasEarlier == false)
        let p = src.earlier(before: "u5", limit: 3)
        #expect(p.turns.map(\.text) == ["q2", "q3", "q4"])
        #expect(p.hasEarlier == true)
        #expect(src.earlier(before: "u2", limit: 3).hasEarlier == false)
    }

    @Test func cursorRoundTrips() {
        #expect(ReadableCursor.beforeID(ReadableCursor.before("abc")) == "abc")
        #expect(ReadableCursor.beforeID("abc") == nil)
        #expect(ReadableCursor.beforeID(nil) == nil)
    }
}

@Suite struct ReadableLiveStepTests {
    @Test func preToolUseShowsUntilTheTranscriptHasIt() {
        var steps = ReadableLiveSteps()
        let pre: [String: Any] = ["tool_use_id": "toolu_1", "tool_name": "Bash",
                                  "tool_input": ["command": "swift build", "description": "Build the package"]]
        let turn = ReadableLiveSteps.turn(fromPreToolUse: pre)
        #expect(turn?.text == "Ran swift build")
        #expect(turn?.call?.summary == "Build the package")
        steps.start(turn!)
        #expect(steps.unwritten(known: { _ in false }).map(\.id) == ["toolu_1"])

        let post: [String: Any] = ["tool_use_id": "toolu_1", "tool_response": ["stdout": "Build complete!", "stderr": "", "interrupted": false]]
        let r = ReadableLiveSteps.result(fromPostToolUse: post, event: "PostToolUse")
        steps.finish("toolu_1", output: r.output, failed: r.failed)
        #expect(steps.steps.first?.turn.call?.output == "Build complete!")
        #expect(steps.steps.first?.turn.text == "Ran swift build, passed")

        steps.prune(known: { $0 == "toolu_1" })
        #expect(steps.isEmpty)
    }

    @Test func staleStepsAreDropped() {
        var steps = ReadableLiveSteps()
        let t0 = Date(timeIntervalSince1970: 1000)
        steps.start(ReadableTurn(id: "x", kind: .tool, text: "Read a", tool: "Read"), now: t0)
        steps.prune(known: { _ in false }, now: t0.addingTimeInterval(60))
        #expect(!steps.isEmpty)
        steps.prune(known: { _ in false }, now: t0.addingTimeInterval(ReadableLiveSteps.maxAge + 1))
        #expect(steps.isEmpty)
    }

    @Test func liveStepsJoinThePage() throws {
        let dir = try tempDir("rpl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        var data = claudeUser("u1", "go"); data.append(0x0A)
        try data.write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        src.liveSteps.start(ReadableTurn(id: "toolu_9", kind: .tool, text: "Read a.swift", tool: "Read"))
        let p = src.pageWithLiveSteps(after: nil)
        #expect(p.turns.map(\.id) == ["u1", "toolu_9"])
    }

    /// A reader that asks from a live step (its newest turn) gets what follows the log's newest turn,
    /// not the whole last page.
    @Test func pageAfterALiveStepStartsAtTheLogsNewestTurn() throws {
        let dir = try tempDir("rpl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "t.jsonl")
        var data = Data()
        for i in 1...5 { data.append(claudeUser("u\(i)", "message \(i)")); data.append(0x0A) }
        try data.write(to: file)
        let src = ReadableSource(sessionID: "s", conversationID: "c", path: file.path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        src.liveSteps.start(ReadableTurn(id: "toolu_9", kind: .tool, text: "Read a.swift", tool: "Read"))
        #expect(src.pageWithLiveSteps(after: "toolu_9").turns.map(\.id) == ["u5", "toolu_9"])
        #expect(src.pageWithLiveSteps(after: "live-msg-0").turns.map(\.id) == ["u5", "toolu_9"])
        // The cursor a page carries is the log's newest turn, never a live step.
        #expect(src.pageWithLiveSteps(after: nil).cursor == "u5")
        // An id nobody knows still gets the last page (a different conversation).
        #expect(src.pageWithLiveSteps(after: "nope").turns.count == 6)
    }
}

@Suite struct ReadablePiTests {
    static let tinyPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    private func entry(_ id: String, _ message: [String: Any]) -> Data {
        j(["type": "message", "id": id, "parentId": NSNull(), "timestamp": "2026-10-29T10:00:00.000Z", "message": message])
    }

    private func lines() -> [Data] {
        [
            j(["type": "session", "version": 3, "id": "uuid-1", "timestamp": "2026-10-29T10:00:00.000Z", "cwd": "/tmp/p"]),
            entry("s0", ["role": "system", "content": "", "timestamp": 1_793_000_000_000]),
            entry("m1", ["role": "user", "content": [["type": "text", "text": "fix the timer"],
                                                     ["type": "image", "data": Self.tinyPNG, "mimeType": "image/png"]],
                         "timestamp": 1_793_000_001_000]),
            entry("m2", ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "Look at the timer first."],
                ["type": "text", "text": "Reading the file."],
                ["type": "toolCall", "id": "call_1", "name": "read", "arguments": ["path": "/tmp/p/Timer.swift"]],
                ["type": "toolCall", "id": "call_2", "name": "bash", "arguments": ["command": "swift test"]],
                ["type": "toolCall", "id": "call_3", "name": "edit", "arguments": ["path": "/tmp/p/Timer.swift",
                    "edits": [["oldText": "let a = 1", "newText": "let a = 2"]]]],
            ], "stopReason": "toolUse", "timestamp": 1_793_000_002_000]),
            entry("m3", ["role": "toolResult", "toolCallId": "call_1", "toolName": "read",
                         "content": [["type": "text", "text": "let a = 1"]], "isError": false, "timestamp": 1_793_000_003_000]),
            entry("m4", ["role": "toolResult", "toolCallId": "call_2", "toolName": "bash",
                         "content": [["type": "text", "text": "1 test failed"]], "isError": true, "timestamp": 1_793_000_004_000]),
            entry("m5", ["role": "toolResult", "toolCallId": "call_3", "toolName": "edit",
                         "content": [["type": "text", "text": "Successfully replaced 1 block(s) in Timer.swift."]],
                         "details": ["diff": "", "patch": "--- a\n+++ b\n@@ -3,1 +3,1 @@\n-let a = 1\n+let a = 2\n"],
                         "isError": false, "timestamp": 1_793_000_005_000]),
            entry("m6", ["role": "assistant", "content": [["type": "text", "text": "Fixed."]], "stopReason": "stop",
                         "timestamp": 1_793_000_006_000]),
            entry("m7", ["role": "bashExecution", "command": "ls", "output": "Timer.swift\n", "exitCode": 0,
                         "cancelled": false, "truncated": false, "timestamp": 1_793_000_007_000]),
        ]
    }

    @Test func buildsTurnsLikeClaude() {
        var p = PiTurnParser()
        var offset: UInt64 = 0
        for l in lines() { p.feed(line: l, offset: offset); offset += UInt64(l.count + 1) }
        let t = p.turns
        #expect(t.map(\.kind) == [.owner, .tool, .agent, .tool, .tool, .tool, .agent, .tool])
        #expect(t[0].text == "fix the timer" && t[0].images?.first?.width == 1)
        #expect(t[1].tool == "Thinking" && t[1].call?.output == "Look at the timer first.")
        #expect(t[3].tool == "Read" && t[3].call?.path == "/tmp/p/Timer.swift" && t[3].call?.output == nil)
        #expect(t[4].tool == "Bash" && t[4].failed && t[4].text == "Ran swift test, failed")
        #expect(t[5].tool == "Edit" && t[5].call?.patch?.first?.oldStart == 3)
        #expect(t[5].call?.patch?.first?.lines == ["-let a = 1", "+let a = 2"])
        #expect(t[6].text == "Fixed.")
        #expect(t[7].text == "Ran ls" && t[7].call?.output == "Timer.swift")
        #expect(p.endsWithAnswer == false)
    }

    @Test func imagesAreReadBackFromTheLine() throws {
        var p = PiTurnParser()
        let l = lines()[2]
        p.feed(line: l, offset: 0)
        let img = try #require(p.turns.first?.images?.first)
        let loc = try #require(ReadableImageID.location(img.id))
        #expect(PiTurnParser.image(in: l, index: loc.index)?.data == Self.tinyPNG)
    }

    @Test func routesPi() {
        #expect(ReadableHarness("pi") == .pi)
    }
}

@Suite struct ReadableCodexHistoryTests {
    /// A database with the real table shape and a few synthetic items.
    static func makeDB(_ dir: URL, thread: String, items: [[String: Any]], start: Int64 = 1) throws -> String {
        let path = dir.appending(path: "thread_history_1.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw DBError.open }
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE IF NOT EXISTS thread_items (thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, item_id TEXT NOT NULL,
            rollout_ordinal INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, item_json TEXT NOT NULL, item_type TEXT NOT NULL DEFAULT '',
            updated_at_ordinal INTEGER NOT NULL DEFAULT 0, started_at_ms INTEGER, completed_at_ms INTEGER,
            PRIMARY KEY (thread_id, turn_id, item_id));
        CREATE UNIQUE INDEX IF NOT EXISTS idx_thread_items_page ON thread_items(thread_id, rollout_ordinal);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw DBError.open }
        try insert(db, thread: thread, items: items, start: start)
        return path
    }

    static func insert(_ db: OpaquePointer?, thread: String, items: [[String: Any]], start: Int64) throws {
        for (i, item) in items.enumerated() {
            let json = String(decoding: j(item), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
            let ord = start + Int64(i)
            let sql = "INSERT OR REPLACE INTO thread_items VALUES ('\(thread)', 't1', '\(item["id"] ?? ord)', \(ord), \(1_793_000_000_000 + ord * 1000), '\(json)', '\(item["type"] ?? "")', \(ord), NULL, NULL)"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw DBError.insert }
        }
    }
    enum DBError: Error { case open, insert }

    nonisolated(unsafe) static let items: [[String: Any]] = [
        ["type": "userMessage", "id": "item-1", "content": [["type": "text", "text": "add a readme"],
                                                            ["type": "image", "url": "data:image/png;base64," + ReadablePiTests.tinyPNG]]],
        ["type": "reasoning", "id": "rs_1", "summary": ["**Planning the readme**"], "content": []],
        ["type": "agentMessage", "id": "msg_1", "text": "Writing it now.", "phase": "commentary"],
        ["type": "commandExecution", "id": "exec-1", "command": "/bin/zsh -lc \"ls -la\"", "cwd": "/tmp",
         "status": "completed", "commandActions": [["type": "unknown", "command": "ls -la"]], "aggregatedOutput": "README.md\n", "exitCode": 0],
        ["type": "fileChange", "id": "exec-2", "status": "completed", "changes": [
            ["path": "/tmp/p/README.md", "kind": ["type": "add"], "diff": "# Hi\nThere\n"],
            ["path": "/tmp/p/a.swift", "kind": ["type": "update", "move_path": NSNull()], "diff": "@@ -4,2 +4,2 @@\n-let a = 1\n+let a = 2\n x\n"]]],
        ["type": "mcpToolCall", "id": "exec-3", "server": "xcode", "tool": "build", "status": "failed",
         "arguments": ["scheme": "App"], "error": ["message": "no such scheme"]],
        ["type": "commandExecution", "id": "exec-4", "command": "swift test", "status": "inProgress", "aggregatedOutput": NSNull()],
        ["type": "subAgentActivity", "id": "call_1", "kind": "interacted"],
        ["type": "agentMessage", "id": "msg_2", "text": "Done.", "phase": "final"],
    ]

    @Test func mapsThreadItems() throws {
        let dir = try tempDir("cxh")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try Self.makeDB(dir, thread: "th-1", items: Self.items)
        #expect(CodexHistory.databasePath(home: dir.path) == path)
        #expect(CodexHistory.hasThread(db: path, threadID: "th-1"))
        #expect(!CodexHistory.hasThread(db: path, threadID: "th-2"))

        let turns = try #require(CodexHistory.turns(codexHome: dir.path, threadID: "th-1"))
        #expect(turns.map(\.kind) == [.owner, .tool, .agent, .tool, .tool, .tool, .tool, .agent])
        #expect(turns[0].text == "add a readme" && turns[0].images?.first?.id == "o1-0" && turns[0].images?.first?.width == 1)
        #expect(turns[1].tool == "Thinking")
        #expect(turns[3].text == "Ran ls -la" && turns[3].call?.input == "ls -la" && turns[3].call?.output == "README.md")
        #expect(turns[4].text == "Edited 2 files +3 -1")
        #expect(turns[4].call?.patch?.first?.lines == ["+# Hi", "+There"])
        #expect(turns[4].call?.patch?.last?.oldStart == 4)
        #expect(turns[5].failed && turns[5].tool == "mcp__xcode__build" && turns[5].text == "Used xcode build, failed")
        #expect(turns[6].text == "Ran swift test" && turns[6].call?.output == nil)
        #expect(CodexHistory.image(db: path, threadID: "th-1", imageID: "o1-0")?.data == ReadablePiTests.tinyPNG)
    }

    @Test func sourceTailsUpdatesAndPagesBack() throws {
        let dir = try tempDir("cxs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let many = (0..<400).map { ["type": "agentMessage", "id": "m\($0)", "text": "line \($0)"] as [String: Any] }
        let path = try Self.makeDB(dir, thread: "th", items: many + [Self.items[6]])
        let src = CodexHistorySource(sessionID: "s", threadID: "th", dbPath: path, queue: DispatchQueue(label: "t"), onChange: { _ in })
        src.refresh()
        var page = src.page(after: nil)
        #expect(page.turns.count == 200)
        #expect(page.hasEarlier == true)
        #expect(page.turns.last?.text == "Ran swift test")

        // The running command finishes and a new message lands.
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        var done = Self.items[6]; done["status"] = "completed"; done["aggregatedOutput"] = "All tests passed"; done["exitCode"] = 0
        try Self.insert(db, thread: "th", items: [done], start: 401)
        try Self.insert(db, thread: "th", items: [["type": "agentMessage", "id": "end", "text": "All green."]], start: 402)
        sqlite3_close(db)
        src.refresh()
        page = src.page(after: page.cursor)
        #expect(page.turns.map(\.text) == ["Ran swift test, passed", "All green."])

        // Back to the start, 150 at a time.
        var before = try #require(src.page(after: nil).turns.first?.id)
        var count = 0
        while true {
            let p = src.earlier(before: before, limit: 150)
            count += p.turns.count
            guard let f = p.turns.first, p.hasEarlier == true else { break }
            before = f.id
        }
        #expect(count == 402 - 200)
    }

    @Test func commandFromShellWrapper() {
        #expect(CodexThreadItems.command(["command": "/bin/zsh -lc \"echo \\\"hi\\\"\""]) == "echo \"hi\"")
        #expect(CodexThreadItems.command(["command": "git status"]) == "git status")
    }
}
