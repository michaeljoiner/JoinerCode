import Testing
import Foundation
import SQLite3
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcripts only: long past conversations paged back to their first turn, images in the
// transcript browser, and search inside one conversation.

private func j(_ obj: [String: Any]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

/// A Claude transcript of `exchanges` prompt and reply pairs (two turns each). Replies are padded so the
/// file is bigger than the first read window and paging back has to read the file in chunks.
@discardableResult
private func writeLongClaude(_ env: TranscriptCatalogTests.Env, id: String, exchanges: Int, pad: Int = 3500,
                             extra: (Int) -> [String] = { _ in [] }) throws -> String {
    let dir = env.claude + "/projects/" + TranscriptCatalog.claudeFolder(env.root)
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/" + id + ".jsonl"
    FileManager.default.createFile(atPath: path, contents: nil)
    let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? h.close() }
    let filler = String(repeating: "x", count: pad)
    var buf = ""
    for i in 0..<exchanges {
        buf += j(["type": "user", "uuid": "u\(i)", "sessionId": id, "cwd": env.root, "timestamp": "2026-10-01T10:00:00.000Z",
                  "message": ["role": "user", "content": "prompt number \(i)"]]) + "\n"
        buf += j(["type": "assistant", "uuid": "a\(i)", "sessionId": id, "timestamp": "2026-10-01T10:00:01.000Z",
                  "message": ["role": "assistant", "content": [["type": "text", "text": "reply \(i) " + filler]]]]) + "\n"
        for l in extra(i) { buf += l + "\n" }
        if buf.utf8.count > 1 << 20 { h.write(Data(buf.utf8)); buf = "" }
    }
    h.write(Data(buf.utf8))
    return path
}

private func decodePage(_ payload: String?) throws -> ReadableTurnsPage {
    try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data((payload ?? "").utf8))
}

/// Pages back from the newest page to the start, as the Reader's "Show earlier" does. Returns every
/// turn in order and how many pages it took.
private func pageToStart(_ fetch: (String?) throws -> ReadableTurnsPage) throws -> (turns: [ReadableTurn], pages: Int, endedClean: Bool) {
    var page = try fetch(nil)
    var turns = page.turns
    var pages = 1
    var more = page.hasEarlier == true
    while more, pages < 200, let oldest = turns.first?.id {
        page = try fetch(ReadableCursor.before(oldest))
        let known = Set(turns.map(\.id))
        let older = page.turns.filter { !known.contains($0.id) }
        guard !older.isEmpty else { return (turns, pages, false) }
        turns = older + turns
        more = page.hasEarlier == true
        pages += 1
    }
    return (turns, pages, !more)
}

@Suite(.serialized) struct TranscriptHistoryTests {
    let commands = TranscriptCommandTests()

    @Test func claudeBrowserPagesBackToTheFirstOf5000Turns() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        try writeLongClaude(env, id: "long-0001", exchanges: 2500)
        let (d, c, project) = try commands.setUp(env); defer { d.stop() }
        let result = try pageToStart { after in
            let r = commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:long-0001", after: after))
            #expect(r.ok)
            return try decodePage(r.payload)
        }
        #expect(result.endedClean)
        #expect(result.turns.count == 5000)
        #expect(result.turns.first?.id == "u0" && result.turns.first?.text == "prompt number 0")
        #expect(result.turns.last?.id == "a2499#0")   // agent text is "<uuid>#<block>"
        #expect(Set(result.turns.map(\.id)).count == 5000)
        // In order: each prompt is followed by its reply.
        #expect(result.turns.enumerated().allSatisfy { i, t in t.id == (i % 2 == 0 ? "u\(i / 2)" : "a\(i / 2)#0") })
        // A forward refresh after paging back still answers from the newest turn.
        let fwd = try decodePage(commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:long-0001",
                                                                      after: "a2499#0")).payload)
        #expect(fwd.turns.map(\.id) == ["a2499#0"])
    }

    @Test func codexBrowserPagesBackToTheFirstOf5000Items() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        let path = try ReadableCodexHistoryTests.makeDB(URL(fileURLWithPath: env.codex), thread: "thr-long", items: [])
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        var items: [[String: Any]] = []
        for i in 0..<2500 {
            items.append(["type": "userMessage", "id": "item-u\(i)", "content": [["type": "text", "text": "ask \(i)"]]])
            items.append(["type": "agentMessage", "id": "msg-\(i)", "text": "answer \(i)", "phase": "final"])
        }
        try ReadableCodexHistoryTests.insert(db, thread: "thr-long", items: items, start: 1)
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        sqlite3_close(db)

        let (d, c, project) = try commands.setUp(env); defer { d.stop() }
        let result = try pageToStart { after in
            let r = commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "codex:thr-long", after: after))
            #expect(r.ok)
            return try decodePage(r.payload)
        }
        #expect(result.endedClean)
        #expect(result.turns.count == 5000)
        #expect(result.turns.first?.text == "ask 0" && result.turns.last?.text == "answer 2499")
        #expect(Set(result.turns.map(\.id)).count == 5000)
    }

    @Test func transcriptImagesLoadFromClaudeAndCodex() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        let png = ReadablePiTests.tinyPNG
        let dir = env.claude + "/projects/" + TranscriptCatalog.claudeFolder(env.root)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lines = [
            j(["type": "user", "uuid": "u0", "sessionId": "img-0001", "cwd": env.root, "timestamp": "2026-10-01T10:00:00.000Z",
               "message": ["role": "user", "content": [["type": "text", "text": "look at this"],
                                                       ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": png]]]]]),
            j(["type": "assistant", "uuid": "a0", "sessionId": "img-0001", "timestamp": "2026-10-01T10:00:01.000Z",
               "message": ["role": "assistant", "content": [["type": "text", "text": "Nice."]]]]),
        ]
        try (lines.joined(separator: "\n") + "\n").write(toFile: dir + "/img-0001.jsonl", atomically: true, encoding: .utf8)
        _ = try ReadableCodexHistoryTests.makeDB(URL(fileURLWithPath: env.codex), thread: "thr-img", items: ReadableCodexHistoryTests.items)

        let (d, c, project) = try commands.setUp(env); defer { d.stop() }
        for tid in ["claude:img-0001", "codex:thr-img"] {
            let page = try decodePage(commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: tid, after: nil)).payload)
            let image = try #require(page.turns.compactMap(\.images).first?.first)
            // The Mac asks with the browser feed's id as the session.
            let r = commands.request(c, .readableImage(sessionID: "transcript:" + tid, subagentID: nil, imageID: image.id))
            #expect(r.ok, "\(tid): \(r.error ?? "")")
            let data = try JoinerWire.decoder.decode(ReadableImageData.self, from: Data((r.payload ?? "").utf8))
            #expect(data.data == png && data.mediaType == "image/png")
        }
        // Unknown ids and conversations say the image is gone instead of failing quietly.
        #expect(!commands.request(c, .readableImage(sessionID: "transcript:claude:img-0001", subagentID: nil, imageID: "1-2-0")).ok)
        #expect(!commands.request(c, .readableImage(sessionID: "transcript:claude:../x", subagentID: nil, imageID: "0-10-0")).ok)
    }

    @Test func searchFindsOldTurnsAndJumpLoadsThroughThem() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        // The needle sits in prompt 7 and in a tool's output whose result line follows its call.
        try writeLongClaude(env, id: "srch-0001", exchanges: 2500, pad: 2000) { i in
            guard i == 1200 else { return [] }
            return [
                j(["type": "assistant", "uuid": "t-call", "sessionId": "srch-0001", "timestamp": "2026-10-01T10:00:02.000Z",
                   "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "ls"]]]]]),
                j(["type": "user", "uuid": "t-result", "sessionId": "srch-0001",
                   "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_1", "content": "found the Zebracorn file"]]]]),
            ]
        }
        let (d, c, project) = try commands.setUp(env); defer { d.stop() }
        func search(_ q: String, limit: Int? = nil) throws -> ConversationSearchResult {
            let r = commands.request(c, .searchConversation(ConversationSearchRequest(projectID: project.id, transcriptID: "claude:srch-0001",
                                                                                      query: q, limit: limit)))
            #expect(r.ok, "\(r.error ?? "")")
            return try JoinerWire.decoder.decode(ConversationSearchResult.self, from: Data((r.payload ?? "").utf8))
        }
        let zebra = try search("zebracorn")
        #expect(zebra.hits.map(\.turnID) == ["toolu_1"])
        #expect(zebra.hits.first?.snippet.contains("Zebracorn") == true)
        #expect(zebra.truncated == nil && zebra.partial == nil)

        let seven = try search("prompt number 7")   // 7, 70..79, 700..799: 111 turns, the newest 100 kept
        #expect(seven.hits.count == 100 && seven.truncated == true && seven.hits.first?.turnID == "u700")
        let few = try search("prompt number 7", limit: 5)
        #expect(few.truncated == true && few.hits.map(\.turnID) == ["u795", "u796", "u797", "u798", "u799"])
        #expect(try search("no such words anywhere").hits.isEmpty)
        #expect(!commands.request(c, .searchConversation(ConversationSearchRequest(projectID: project.id, transcriptID: "claude:srch-0001",
                                                                                   query: "x"))).ok)

        // Jump: the reader holds the newest page; load everything back to prompt 1500.
        let first = try decodePage(commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:srch-0001", after: nil)).payload)
        let oldest = try #require(first.turns.first?.id)
        var expected: [String] = []
        for i in 0..<2500 { expected += ["u\(i)", "a\(i)#0"]; if i == 1200 { expected.append("toolu_1") } }
        let hit = try #require(expected.firstIndex(of: "u1500"))
        let jump = try decodePage(commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:srch-0001",
                                                                       after: ConversationJump.cursor(to: "u1500", before: oldest))).payload)
        #expect(jump.turns.first?.id == expected[hit - ConversationJump.context])   // a little before the hit
        #expect(jump.hasEarlier == true)
        // With the page held it reads as one stretch of the conversation, no gap.
        #expect(jump.turns.map(\.id) + first.turns.map(\.id) == Array(expected[(hit - ConversationJump.context)...]))
        // Further back than one load takes: the newest `maxTurns` of the gap, without the hit.
        let far = try decodePage(commands.request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:srch-0001",
                                                                      after: ConversationJump.cursor(to: "u10", before: oldest))).payload)
        #expect(far.turns.count == ConversationJump.maxTurns && far.hasEarlier == true && !far.turns.contains { $0.id == "u10" })
        // Too far back for one load: the newest `limit` turns of the gap come back, without the hit.
        let capped = ConversationJump.fill(hit: "nope", before: "x", limit: 10) { _, _ in
            ReadableTurnsPage(available: true, turns: (0..<6).map { _ in ReadableTurn(id: UUID().uuidString, kind: .agent, text: "") }, hasEarlier: true)
        }
        #expect(capped.turns.count == 10 && capped.hasEarlier == true)
    }

    @Test func searchLimitsAndCodexDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "srch\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try ReadableCodexHistoryTests.makeDB(dir, thread: "th", items: ReadableCodexHistoryTests.items)
        let m = try #require(ConversationSearch.Matcher("WRITING it"))
        let hits = try #require(ConversationSearch.codex(db: db, threadID: "th", matcher: m, limit: 10))
        #expect(hits.hits.map(\.turnID) == ["msg_1"])
        let readmeMatcher = try #require(ConversationSearch.Matcher("readme"))
        let readme = try #require(ConversationSearch.codex(db: db, threadID: "th", matcher: readmeMatcher, limit: 10))
        #expect(readme.hits.count >= 2)   // the prompt and the file change

        // Too short, and a quote in the query still matches (it isn't part of the byte prefilter).
        #expect(ConversationSearch.Matcher(" a ") == nil)
        #expect(ConversationSearch.Matcher.prefilterKey("say \"Hi there\"") == Array("hi there".utf8))
        #expect(ConversationSearch.Matcher.prefilterKey("é") == nil)

        // A byte budget stops the search early and says so.
        let file = dir.appending(path: "t.jsonl").path
        var text = ""
        for i in 0..<400 {
            text += j(["type": "user", "uuid": "u\(i)", "timestamp": "2026-10-01T10:00:00.000Z",
                       "message": ["role": "user", "content": "needle \(i) " + String(repeating: "y", count: 1000)]]) + "\n"
        }
        try text.write(toFile: file, atomically: true, encoding: .utf8)
        let matcher = try #require(ConversationSearch.Matcher("needle"))
        let all = ConversationSearch.file(file, parser: ClaudeTurnParser(), matcher: matcher, limit: 500, chunk: 64 << 10)
        #expect(all.hits.count == 400 && all.hits.first?.turnID == "u0" && all.partial == nil)
        let some = ConversationSearch.file(file, parser: ClaudeTurnParser(), matcher: matcher, limit: 500, chunk: 64 << 10, bytes: 128 << 10)
        #expect(some.partial == true && some.hits.count < 400 && some.hits.last?.turnID == "u399")
    }

    @Test func jumpCursorRoundTrips() {
        let c = ConversationJump.cursor(to: "abc", before: "def")
        #expect(ConversationJump.parse(c)?.hit == "abc" && ConversationJump.parse(c)?.before == "def")
        #expect(ConversationJump.parse("abc") == nil && ConversationJump.parse(nil) == nil)
        #expect(ConversationJump.parse(ReadableCursor.before("x")) == nil)
        // A request that wraps it (delta readers) hands it through as the plain cursor.
        #expect(ReadableRequest(c).after == c)
    }
}
