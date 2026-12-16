import Testing
import Foundation
@testable import JoinerIntegration
import JoinerHarness
import JoinerProtocol

@Suite struct AgySubagentTests {
    @Test func readsChildrenAndGrandchildren() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agy\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appending(path: "conversation_summaries.db").path
        let sql = """
        CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, parent_conversation_id text NOT NULL DEFAULT '',
          agent_name text NOT NULL DEFAULT '', status text NOT NULL DEFAULT '', killed numeric NOT NULL DEFAULT false,
          step_count integer NOT NULL DEFAULT 0);
        INSERT INTO conversation_summaries VALUES ('root','','','CASCADE_RUN_STATUS_RUNNING',0,5);
        INSERT INTO conversation_summaries VALUES ('kid','root','research','CASCADE_RUN_STATUS_RUNNING',0,3);
        INSERT INTO conversation_summaries VALUES ('grandkid','kid','browser','CASCADE_RUN_STATUS_IDLE',1,2);
        INSERT INTO conversation_summaries VALUES ('other','elsewhere','research','CASCADE_RUN_STATUS_IDLE',0,9);
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, sql]
        try p.run(); p.waitUntilExit()
        let rows = AgySubagentWatcher.children(of: "root", dbPath: db).sorted { $0.id < $1.id }
        #expect(rows.map(\.id) == ["grandkid", "kid"])
        #expect(rows[1].running && rows[1].steps == 3 && rows[1].agent == "research")
        #expect(!rows[0].running && rows[0].killed && rows[0].parent == "kid")
    }
}

@Suite struct CodexSubagentSignalTests {
    @Test func startsOnceAndFinishesWhenTheEdgeCloses() {
        func child(_ id: String, parent: String = "root", running: Bool) -> CodexState.Child {
            CodexState.Child(id: id, parent: parent, name: "Turing", role: "explorer", running: running, failed: false,
                             createdAt: Date(timeIntervalSince1970: 1))
        }
        var known: [String: CodexState.Child] = [:]
        let first = CodexSubagentWatcher.signals(for: [child("a", running: true), child("b", parent: "a", running: true)],
                                                 root: "root", known: &known)
        #expect(first == [.started(id: "a", title: "Turing", kind: "explorer", parentID: nil, at: Date(timeIntervalSince1970: 1)),
                          .started(id: "b", title: "Turing", kind: "explorer", parentID: "a", at: Date(timeIntervalSince1970: 1))])
        #expect(CodexSubagentWatcher.signals(for: [child("a", running: true)], root: "root", known: &known).isEmpty)
        let done = CodexSubagentWatcher.signals(for: [child("a", running: false)], root: "root", known: &known)
        #expect(done == [.finished(id: "a", failed: false)])
        #expect(CodexSubagentWatcher.signals(for: [child("a", running: false)], root: "root", known: &known).isEmpty)
    }
}

@Suite struct AgyTranscriptTests {
    /// Protobuf encoding helpers: length-delimited and varint fields.
    static func bytes(_ field: Int, _ body: Data) -> Data {
        var d = varint(UInt64(field << 3 | 2)); d += varint(UInt64(body.count)); d += body; return d
    }
    static func str(_ field: Int, _ s: String) -> Data { bytes(field, Data(s.utf8)) }
    static func num(_ field: Int, _ v: UInt64) -> Data { varint(UInt64(field << 3)) + varint(v) }
    static func varint(_ v: UInt64) -> Data {
        var v = v, d = Data()
        while v >= 0x80 { d.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        d.append(UInt8(v)); return d
    }

    @Test func decodesPromptReplyThinkingAndToolCalls() {
        let meta = Self.bytes(1, Self.num(1, 1_791_406_457))
        let prompt = AgyTranscript.turns(idx: 0, type: .userInput, metadata: meta,
                                         payload: Self.bytes(19, Self.str(2, "Make one 4:5 image")))
        #expect(prompt.map(\.kind) == [.owner] && prompt[0].text == "Make one 4:5 image")
        #expect(prompt[0].at == Date(timeIntervalSince1970: 1_791_406_457))

        let model = AgyTranscript.turns(idx: 1, type: .modelTurn, metadata: meta,
                                        payload: Self.bytes(20, Self.str(1, "Done.") + Self.str(3, "Checking the brief")))
        #expect(model.map(\.kind) == [.tool, .agent])
        #expect(model[0].tool == "Thinking" && model[0].call?.output == "Checking the brief")
        #expect(model[1].text == "Done.")

        let entry = Self.str(1, "toolSummary") + Self.str(2, "Generate waiting image")
        let tool = AgyTranscript.turns(idx: 2, type: .toolCall, metadata: meta,
                                       payload: Self.bytes(5, Self.bytes(4, Self.str(1, "call_1") + Self.str(2, "generate_image")
                                                                         + Self.str(3, #"{"AspectRatio":"4:5"}"#)))
                                                + Self.bytes(140, Self.bytes(1, entry)))
        #expect(tool.count == 1 && tool[0].tool == "generate_image" && tool[0].text == "Generate waiting image")
        #expect(tool[0].call?.input == #"{"AspectRatio":"4:5"}"#)

        let peer = AgyTranscript.turns(idx: 3, type: .message, metadata: meta,
                                       payload: Self.bytes(114, Self.bytes(2, Self.str(1, "Message from Parent Agent")
                                                                            + Self.bytes(10, Self.str(1, "Second image now")))))
        #expect(peer.count == 1 && peer[0].text == "**Message from Parent Agent**\n\nSecond image now")
    }

    @Test func malformedBytesGiveNoTurns() {
        #expect(AgyTranscript.turns(idx: 0, type: .modelTurn, metadata: Data([0xFF]), payload: Data([0x0A, 0x50, 0x01])).isEmpty)
        #expect(AgyTranscript.path(conversationID: "../x") == nil)
    }

    /// `JOINER_AGY_LIVE=1`: decode the newest real agy conversation and print it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_AGY_LIVE"] == "1"))
    func liveNewestConversation() throws {
        let dir = AgySubagentWatcher.directory + "/conversations"
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".db") }
        let newest = try #require(files.max { a, b in
            let da = (try? FileManager.default.attributesOfItem(atPath: "\(dir)/\(a)")[.modificationDate] as? Date) ?? .distantPast
            let db = (try? FileManager.default.attributesOfItem(atPath: "\(dir)/\(b)")[.modificationDate] as? Date) ?? .distantPast
            return da < db
        })
        let turns = AgyTranscript.turns(dbPath: "\(dir)/\(newest)")
        for t in turns.prefix(12) { print("AGY", t.kind, t.tool ?? "-", t.text.prefix(90).replacingOccurrences(of: "\n", with: " ")) }
        #expect(!turns.isEmpty)
    }
}

@Suite struct AgyPastConversationTests {
    @Test func listsTopLevelConversationsForTheProject() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agyp\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appending(path: "conversation_summaries.db").path
        let sql = """
        CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '',
          step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
          parent_conversation_id text NOT NULL DEFAULT '');
        INSERT INTO conversation_summaries VALUES ('aaaa-1','Icons','Icons',10,'2026-11-04 18:52:30.428654+00:00','["file:///work/app"]','');
        INSERT INTO conversation_summaries VALUES ('bbbb-2','','first prompt',6,'2026-11-03 10:00:00+00:00','["file:///work/app/.joiner/worktrees/x"]','');
        INSERT INTO conversation_summaries VALUES ('cccc-3','Kid','Kid',6,'2026-11-04 18:52:27+00:00','["file:///work/app"]','aaaa-1');
        INSERT INTO conversation_summaries VALUES ('dddd-4','Elsewhere','',6,'2026-11-04 18:00:00+00:00','["file:///other"]','');
        INSERT INTO conversation_summaries VALUES ('eeee-5','Empty','',0,'2026-11-04 18:00:00+00:00','["file:///work/app"]','');
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, sql]
        try p.run(); p.waitUntilExit()
        let list = AgyTranscript.summaries(roots: ["/work/app"], directory: dir.path)
        #expect(list.map(\.id) == ["agy:aaaa-1", "agy:bbbb-2"])
        #expect(list[0].title == "Icons" && list[0].canResume && list[0].messageCount == 10)
        #expect(list[1].title == "first prompt")
        #expect(list[0].updatedAt > Date(timeIntervalSince1970: 1_700_000_000))
        #expect(AgyTranscript.summaries(roots: ["/work/app"], directory: dir.path + "/nope").isEmpty)
    }

    /// Codex's terminal UI has no hooks: turn starts and ends come from its rollout (codex-cli 0.177.3 lines).
    @Test func readsCodexTurnsFromTheRollout() {
        func ev(_ s: String) -> CodexSubagentWatcher.TurnEvent? { CodexSubagentWatcher.turnEvent(Data(s.utf8)) }
        #expect(ev(#"{"timestamp":"2026-12-12T04:19:51.070Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"t1","model_context_window":258400}}"#) == .started)
        #expect(ev(#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"  I've reworked all four difficulty levels.\n\nDetails follow.  "}}"#)
                == .finished(message: "I've reworked all four difficulty levels.\n\nDetails follow."))
        #expect(ev(#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null}}"#) == .finished(message: nil))
        #expect(ev(#"{"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#) == .finished(message: nil))
        // Text that merely mentions an event, and other lines, are not turns.
        #expect(ev(#"{"type":"response_item","payload":{"type":"message","content":[{"text":"wrote \"task_complete\" to the log"}]}}"#) == nil)
        #expect(ev(#"{"type":"event_msg","payload":{"type":"token_count"}}"#) == nil)
        #expect(ev("not json task_started") == nil)
        let long = String(repeating: "a", count: 400)
        if case .finished(let m) = ev(#"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"\#(long)"}}"#) {
            #expect(m?.count == 280 && m?.hasSuffix("…") == true)
        } else { Issue.record("long message not read") }
    }
}
