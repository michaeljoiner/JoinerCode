import Testing
import Foundation
import SQLite3
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Past conversations across harnesses, from temp fixtures shaped like each harness's own storage.
@Suite struct TranscriptCatalogTests {
    /// A project folder and a Claude config dir under one temp parent (real paths, so folder names match).
    struct Env {
        let base: URL
        let root: String
        let claude: String
        let codex: String
        let pi: String
        let opencodeDB: String
        init() throws {
            let raw = FileManager.default.temporaryDirectory.appending(path: "tb\(UInt32.random(in: 0..<10_000_000))")
            try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
            base = raw.resolvingSymlinksInPath()
            root = base.appending(path: "proj").path
            claude = base.appending(path: "claude").path
            codex = base.appending(path: "codex").path
            pi = base.appending(path: "pi").path
            opencodeDB = base.appending(path: "oc/opencode/opencode.db").path
            for d in [root, claude, codex, pi, base.appending(path: "oc/opencode").path] {
                try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
            }
        }
        var locations: TranscriptLocations {
            TranscriptLocations(claude: [.init(path: claude, accountID: nil)], codex: [.init(path: codex, accountID: nil)],
                                opencode: [.init(path: opencodeDB, accountID: nil)], pi: [.init(path: pi, accountID: nil)])
        }
        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    static func line(_ obj: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// A Claude transcript: a title line, two prompts, one reply and a file snapshot for the first prompt.
    @discardableResult
    static func writeClaude(_ env: Env, id: String, cwd: String? = nil, title: String? = nil, prompts: [String],
                            reply: String = "Done.", at: String = "2026-10-01T10:00:00.000Z", folder: String? = nil) throws -> String {
        let cwd = cwd ?? env.root
        let dir = env.claude + "/projects/" + (folder ?? TranscriptCatalog.claudeFolder(cwd))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        if let title { lines.append(line(["type": "custom-title", "customTitle": title, "sessionId": id])) }
        for (i, p) in prompts.enumerated() {
            lines.append(line(["type": "file-history-snapshot", "messageId": "\(id)-u\(i)", "snapshot": [String: Any]()]))
            lines.append(line(["type": "user", "uuid": "\(id)-u\(i)", "sessionId": id, "cwd": cwd, "timestamp": at,
                               "message": ["role": "user", "content": p]]))
            lines.append(line(["type": "assistant", "uuid": "\(id)-a\(i)", "sessionId": id, "timestamp": at,
                               "message": ["role": "assistant", "content": [["type": "text", "text": "\(reply) #\(i)"]]]]))
        }
        let path = dir + "/" + id + ".jsonl"
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    @Test func claudeListTitlesSearchAndProjectScope() throws {
        let env = try Env(); defer { env.cleanup() }
        try Self.writeClaude(env, id: "11111111-aaaa", title: "Fix the login bug", prompts: ["please fix login", "now add a zebra test"])
        try Self.writeClaude(env, id: "22222222-bbbb", prompts: ["Refactor the router into smaller pieces"], at: "2026-10-02T10:00:00.000Z")
        // Another project and a worktree of this one.
        try Self.writeClaude(env, id: "33333333-cccc", cwd: "/somewhere/else", prompts: ["unrelated"])
        let wt = env.root + "/.joiner/worktrees/feature"
        try Self.writeClaude(env, id: "44444444-dddd", cwd: wt, prompts: ["from a worktree"], at: "2026-10-03T10:00:00.000Z")

        let all = TranscriptCatalog.list(env.locations, root: env.root, query: nil)
        #expect(all.map(\.conversationID) == ["44444444-dddd", "22222222-bbbb", "11111111-aaaa"])   // newest first, own project only
        #expect(all.first { $0.conversationID == "11111111-aaaa" }?.title == "Fix the login bug")
        #expect(all.first { $0.conversationID == "22222222-bbbb" }?.title == "Refactor the router into smaller pieces")
        #expect(all.allSatisfy { $0.harnessID == "claude" && $0.canResume })

        // Search matches titles and message text, with an excerpt.
        let byText = TranscriptCatalog.list(env.locations, root: env.root, query: "zebra")
        #expect(byText.map(\.conversationID) == ["11111111-aaaa"])
        #expect(byText.first?.snippet?.contains("zebra") == true)
        #expect(TranscriptCatalog.list(env.locations, root: env.root, query: "LOGIN").map(\.conversationID) == ["11111111-aaaa"])
        #expect(TranscriptCatalog.list(env.locations, root: env.root, query: "nothing-like-this").isEmpty)
    }

    @Test func claudeCheckpointsAndRewindCopy() throws {
        let env = try Env(); defer { env.cleanup() }
        let id = "55555555-eeee"
        let path = try Self.writeClaude(env, id: id, prompts: ["first ask", "second ask", "third ask"])
        let points = TranscriptCatalog.claudeCheckpoints(path)
        #expect(points.map(\.text) == ["first ask", "second ask", "third ask"])
        #expect(points.allSatisfy { $0.hasFileSnapshot })
        #expect(points[1].id == "\(id)-u1")

        // Rewind to before the second prompt: only the first exchange stays, under a new session id.
        let dir = (path as NSString).deletingLastPathComponent
        let newID = "66666666-ffff"
        let copy = try TranscriptCatalog.copyClaude(path, to: dir, newID: newID, cutBefore: points[1].id, oldID: id)
        let text = try String(contentsOfFile: copy, encoding: .utf8)
        #expect(text.contains("first ask") && !text.contains("second ask") && !text.contains("third ask"))
        #expect(!text.contains(id) || !text.contains("\"sessionId\":\"\(id)\""))
        #expect(text.contains("\"sessionId\":\"\(newID)\""))
        // The original is untouched; an unknown prompt or an existing target is refused.
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("third ask"))
        #expect(throws: (any Error).self) { try TranscriptCatalog.copyClaude(path, to: dir, newID: "77777777-aaaa", cutBefore: "nope", oldID: id) }
        #expect(throws: (any Error).self) { try TranscriptCatalog.copyClaude(path, to: dir, newID: newID, cutBefore: points[1].id, oldID: id) }
        #expect(throws: (any Error).self) { try TranscriptCatalog.copyClaude(path, to: dir, newID: "../escape", cutBefore: nil, oldID: id) }
        // The copy reads as a conversation in the list.
        let ids = TranscriptCatalog.list(env.locations, root: env.root, query: nil).map(\.conversationID)
        #expect(ids.contains(newID) && ids.contains(id))
        #expect(TranscriptCatalog.claudePath(env.locations.claude, conversationID: "../../etc/passwd") == nil)
    }

    @Test func codexFromStateAndHistoryDatabases() throws {
        let env = try Env(); defer { env.cleanup() }
        var db: OpaquePointer?
        #expect(sqlite3_open(env.codex + "/state_5.sqlite", &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, first_user_message TEXT, created_at INTEGER, updated_at INTEGER,
            created_at_ms INTEGER, updated_at_ms INTEGER, source TEXT, archived INTEGER DEFAULT 0);
        INSERT INTO threads VALUES ('thr-1', 'Add readme', '\(env.root)', 'add a readme', 1793000000, 1793000100, 1793000000000, 1793000100000, 'cli', 0);
        INSERT INTO threads VALUES ('thr-2', 'Elsewhere', '/other/place', 'x', 1793000000, 1793000200, 1793000000000, 1793000200000, 'cli', 0);
        INSERT INTO threads VALUES ('thr-3', 'Archived one', '\(env.root)', 'y', 1793000000, 1793000300, 1793000000000, 1793000300000, 'cli', 1);
        INSERT INTO threads VALUES ('thr-4', 'Sub agent', '\(env.root)', 'z', 1793000000, 1793000400, 1793000000000, 1793000400000, '{"subagent":1}', 0);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        _ = try ReadableCodexHistoryTests.makeDB(URL(fileURLWithPath: env.codex), thread: "thr-1", items: ReadableCodexHistoryTests.items)

        let list = TranscriptCatalog.list(env.locations, root: env.root, query: nil)
        #expect(list.map(\.id) == ["codex:thr-1"])   // other folders, archived threads and sub agents are left out
        #expect(list.first?.title == "Add readme" && list.first?.harnessID == "codex")
        // Search reaches message text in the history database.
        let hit = TranscriptCatalog.list(env.locations, root: env.root, query: "Writing it now")
        #expect(hit.first?.snippet?.contains("Writing it now") == true)
        #expect(TranscriptCatalog.list(env.locations, root: env.root, query: "absent phrase").isEmpty)
        // Opening reads the same items the live Reader uses.
        let turns = try #require(CodexHistory.turns(codexHome: env.codex, threadID: "thr-1", limit: 1000))
        #expect(turns.first?.text == "add a readme")
    }

    @Test func openCodeSessionsAndTurns() throws {
        let env = try Env(); defer { env.cleanup() }
        var db: OpaquePointer?
        #expect(sqlite3_open(env.opencodeDB, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, time_archived INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
        CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, data TEXT);
        INSERT INTO session VALUES ('ses_1', NULL, '\(env.root)', 'Port the parser', 1793000000000, 1793000100000, NULL);
        INSERT INTO session VALUES ('ses_2', 'ses_1', '\(env.root)', 'child', 1793000000000, 1793000200000, NULL);
        INSERT INTO session VALUES ('ses_3', NULL, '/other', 'Elsewhere', 1793000000000, 1793000300000, NULL);
        INSERT INTO message VALUES ('m1', 'ses_1', 1793000001000, '{"role":"user"}');
        INSERT INTO message VALUES ('m2', 'ses_1', 1793000002000, '{"role":"assistant"}');
        INSERT INTO part VALUES ('p1', 'm1', 'ses_1', '{"type":"text","text":"port the parser to swift"}');
        INSERT INTO part VALUES ('p2', 'm2', 'ses_1', '{"type":"text","text":"Porting with a quokka approach"}');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let list = TranscriptCatalog.list(env.locations, root: env.root, query: nil)
        #expect(list.map(\.id) == ["opencode:ses_1"])   // no child sessions, no other folders
        #expect(list.first?.messageCount == 2)
        #expect(TranscriptCatalog.list(env.locations, root: env.root, query: "quokka").first?.snippet?.contains("quokka") == true)
        let turns = try #require(TranscriptCatalog.opencodeTurns(env.locations.opencode, sessionID: "ses_1"))
        #expect(turns.map(\.kind) == [.owner, .agent])
        #expect(turns[0].text == "port the parser to swift")
        #expect(TranscriptCatalog.opencodeTurns(env.locations.opencode, sessionID: "missing") == nil)
    }

    @Test func piSessionsAreReadOnlyAndPathChecked() throws {
        let env = try Env(); defer { env.cleanup() }
        let dir = env.pi + "/sessions/--proj--"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/2026-10-01_abc.jsonl"
        let lines = [
            Self.line(["type": "session", "id": "abc", "cwd": env.root, "timestamp": "2026-10-01T10:00:00.000Z"]),
            Self.line(["type": "message", "id": "1", "message": ["role": "user", "content": "explain the okapi module"]]),
            Self.line(["type": "message", "id": "2", "message": ["role": "assistant", "content": [["type": "text", "text": "It is a module."]]]]),
        ]
        try (lines.joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        let list = TranscriptCatalog.list(env.locations, root: env.root, query: nil)
        #expect(list.count == 1 && list[0].harnessID == "pi" && !list[0].canResume && list[0].title == "explain the okapi module")
        #expect(TranscriptCatalog.list(env.locations, root: env.root, query: "okapi").count == 1)
        #expect(TranscriptCatalog.piPathAllowed(file, env.locations.pi))
        #expect(!TranscriptCatalog.piPathAllowed("/etc/passwd", env.locations.pi))
        #expect(!TranscriptCatalog.piPathAllowed(env.pi + "/sessions/../../secret.jsonl", env.locations.pi))
        #expect(!TranscriptCatalog.piPathAllowed(env.pi + "/auth.jsonl", env.locations.pi))
    }

    @Test func transcriptIDsSplitOnTheFirstColon() {
        #expect(Daemon.splitTranscriptID("claude:abc")?.conversation == "abc")
        #expect(Daemon.splitTranscriptID("pi:/a/b:c.jsonl")?.conversation == "/a/b:c.jsonl")
        #expect(Daemon.splitTranscriptID("nocolon") == nil)
        #expect(Daemon.splitTranscriptID(":x") == nil)
    }
}

/// The daemon commands, over its socket: list, read, open (resume and fork) and rewind.
@Suite struct TranscriptCommandTests {
    struct Started: Decodable { var sessionID: String }

    func request(_ c: TestClient, _ command: Command) -> (ok: Bool, error: String?, payload: String?) {
        let id = UUID().uuidString
        c.send(command, id: id)
        var out: (Bool, String?, String?) = (false, nil, nil)
        _ = c.waitEvent(timeout: 10) { e in
            guard case .reply(let rid, let ok, let error, let payload) = e, rid == id else { return false }
            out = (ok, error, payload); return true
        }
        return out
    }

    func setUp(_ env: TranscriptCatalogTests.Env, rewind: (@Sendable (String, String, String, String?) -> String?)? = nil)
        throws -> (Daemon, TestClient, Project) {
        let (d, path) = try makeDaemon { _ in ("/bin/cat", []) }
        d.queue.sync {
            d.coord.extras.transcriptLocations = env.locations
            d.coord.extras.rewindRunner = rewind
        }
        let project = Project(name: "Proj", kind: .other, rootPath: env.root)
        let c = try TestClient(path: path)
        c.send(.hello(ClientHello(client: .cli, clientVersion: "t")))
        _ = c.waitEvent { if case .snapshot = $0 { return true }; return false }
        c.send(.upsertProject(project))
        return (d, c, project)
    }

    @Test func listReadAndCheckpointsOverTheSocket() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        try TranscriptCatalogTests.writeClaude(env, id: "aaaaaaaa-0001", title: "Wire it up", prompts: ["hello there", "and the zebra"])
        let (d, c, project) = try setUp(env); defer { d.stop() }

        let list = request(c, .listTranscripts(projectID: project.id, query: nil))
        let rows = try JoinerWire.decoder.decode([TranscriptSummary].self, from: Data((list.payload ?? "[]").utf8))
        #expect(list.ok && rows.map(\.id) == ["claude:aaaaaaaa-0001"] && rows[0].title == "Wire it up")
        let found = request(c, .listTranscripts(projectID: project.id, query: "zebra"))
        #expect(try JoinerWire.decoder.decode([TranscriptSummary].self, from: Data((found.payload ?? "[]").utf8)).count == 1)
        #expect(!request(c, .listTranscripts(projectID: "nope", query: nil)).ok)

        let turns = request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:aaaaaaaa-0001", after: nil))
        let page = try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data((turns.payload ?? "{}").utf8))
        #expect(page.available && page.turns.first?.text == "hello there" && page.turns.contains { $0.kind == .agent })
        let missing = request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:gone-0000", after: nil))
        let gone = try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data((missing.payload ?? "{}").utf8))
        #expect(!gone.available)
        let escape = request(c, .transcriptTurns(projectID: project.id, transcriptID: "claude:../../x", after: nil))
        #expect(try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data((escape.payload ?? "{}").utf8)).available == false)

        let points = request(c, .transcriptCheckpoints(projectID: project.id, transcriptID: "claude:aaaaaaaa-0001"))
        #expect(try JoinerWire.decoder.decode([TranscriptCheckpoint].self, from: Data((points.payload ?? "[]").utf8)).count == 2)
        // Harnesses without checkpoints answer with an empty list.
        let none = request(c, .transcriptCheckpoints(projectID: project.id, transcriptID: "codex:x"))
        #expect(none.ok && none.payload == "[]")
    }

    @Test func openStartsASessionOnTheConversationAndReusesAnOpenTab() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        try TranscriptCatalogTests.writeClaude(env, id: "bbbbbbbb-0002", title: "Resume me", prompts: ["go"])
        let (d, c, project) = try setUp(env); defer { d.stop() }

        let r = request(c, .openTranscript(projectID: project.id, transcriptID: "claude:bbbbbbbb-0002", fork: false))
        let started = try JoinerWire.decoder.decode(Started.self, from: Data((r.payload ?? "{}").utf8))
        #expect(r.ok && !started.sessionID.isEmpty)
        let session = d.queue.sync { d.sessions[started.sessionID] }
        #expect(session?.harnessID == "claude" && session?.title == "Resume me" && session?.cwd == env.root)
        #expect(d.queue.sync { d.status.conversationIDs[started.sessionID] } == "bbbbbbbb-0002")

        // Asking again goes to the same tab; the list marks it live.
        let again = request(c, .openTranscript(projectID: project.id, transcriptID: "claude:bbbbbbbb-0002", fork: false))
        #expect(try JoinerWire.decoder.decode(Started.self, from: Data((again.payload ?? "{}").utf8)).sessionID == started.sessionID)
        let list = request(c, .listTranscripts(projectID: project.id, query: nil))
        let rows = try JoinerWire.decoder.decode([TranscriptSummary].self, from: Data((list.payload ?? "[]").utf8))
        #expect(rows.first?.sessionID == started.sessionID)

        // A fork is always a new tab, and does not claim the original's conversation id.
        let fork = request(c, .openTranscript(projectID: project.id, transcriptID: "claude:bbbbbbbb-0002", fork: true))
        let forked = try JoinerWire.decoder.decode(Started.self, from: Data((fork.payload ?? "{}").utf8))
        #expect(fork.ok && forked.sessionID != started.sessionID)
        #expect(d.queue.sync { d.sessions[forked.sessionID]?.title } == "Fork: Resume me")
        #expect(d.queue.sync { d.status.conversationIDs[forked.sessionID] } == nil)

        #expect(!request(c, .openTranscript(projectID: project.id, transcriptID: "claude:cccccccc-9999", fork: false)).ok)
        #expect(!request(c, .openTranscript(projectID: project.id, transcriptID: "bad", fork: false)).ok)
    }

    @Test func rewindCopiesTheConversationAndRestoresFilesWhenAsked() throws {
        let env = try TranscriptCatalogTests.Env(); defer { env.cleanup() }
        let path = try TranscriptCatalogTests.writeClaude(env, id: "dddddddd-0003", title: "Rewind me", prompts: ["one", "two", "three"])
        let calls = CallRecorder()
        let (d, c, project) = try setUp(env) { id, message, cwd, _ in calls.add("\(id)|\(message)|\(cwd)"); return nil }
        defer { d.stop() }

        let r = request(c, .rewindTranscript(projectID: project.id, transcriptID: "claude:dddddddd-0003",
                                             checkpointID: "dddddddd-0003-u1", restoreFiles: true))
        let started = try JoinerWire.decoder.decode(Started.self, from: Data((r.payload ?? "{}").utf8))
        #expect(r.ok)
        #expect(calls.all == ["dddddddd-0003|dddddddd-0003-u1|\(env.root)"])
        // A new conversation file holds only what came before the chosen prompt.
        let newID = d.queue.sync { d.status.conversationIDs[started.sessionID] }
        #expect(newID != nil && newID != "dddddddd-0003")
        let copy = (path as NSString).deletingLastPathComponent + "/\(newID ?? "-").jsonl"
        let text = try String(contentsOfFile: copy, encoding: .utf8)
        #expect(text.contains("\"one\"") && !text.contains("\"two\""))
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("\"three\""))
        #expect(d.queue.sync { d.sessions[started.sessionID]?.title } == "Rewound: Rewind me")

        // Conversation only: no file restore is attempted.
        _ = request(c, .rewindTranscript(projectID: project.id, transcriptID: "claude:dddddddd-0003",
                                         checkpointID: "dddddddd-0003-u2", restoreFiles: false))
        #expect(calls.all.count == 1)
        // A failed file restore stops before anything is copied or started.
        let (d2, c2, p2) = try setUp(env) { _, _, _, _ in "Claude couldn't restore the files at that point." }
        defer { d2.stop() }
        let before = (try? FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent))?.count ?? 0
        let bad = request(c2, .rewindTranscript(projectID: p2.id, transcriptID: "claude:dddddddd-0003",
                                                checkpointID: "dddddddd-0003-u1", restoreFiles: true))
        #expect(!bad.ok && bad.error?.contains("restore") == true)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent))?.count ?? 0) == before)
        // Only Claude conversations can rewind.
        #expect(!request(c2, .rewindTranscript(projectID: p2.id, transcriptID: "codex:x", checkpointID: "y", restoreFiles: false)).ok)
    }
}

final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
