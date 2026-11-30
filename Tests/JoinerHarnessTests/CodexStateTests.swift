import Testing
import Foundation
@testable import JoinerHarness

@Suite struct CodexStateTests {
    /// A Codex home with the parts of `state_5.sqlite` CodexState reads (codex-cli 0.157.1 schema).
    func makeHome(_ sql: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appending(path: "codex\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let schema = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
          agent_nickname TEXT, agent_role TEXT, created_at_ms INTEGER);
        CREATE TABLE thread_spawn_edges (parent_thread_id TEXT NOT NULL, child_thread_id TEXT NOT NULL PRIMARY KEY,
          status TEXT NOT NULL);
        """
        // An older schema version next to it must be ignored.
        for (name, body) in [("state_4.sqlite", schema), ("state_5.sqlite", schema + sql)] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            p.arguments = [dir.appending(path: name).path, body]
            try p.run(); p.waitUntilExit()
        }
        return dir.path
    }

    @Test func picksNewestSchemaVersion() throws {
        let home = try makeHome("")
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(CodexState.databasePath(home: home) == home + "/state_5.sqlite")
        #expect(CodexState.databasePath(home: home + "/missing") == nil)
    }

    @Test func findsTheSessionsThreadByDirectoryAndTime() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let ms = Int64(start.timeIntervalSince1970 * 1000)
        let home = try makeHome("""
        INSERT INTO threads VALUES ('old','',0,0,'cli','/p','old',NULL,NULL,\(ms - 60_000));
        INSERT INTO threads VALUES ('other-dir','',0,0,'cli','/q','x',NULL,NULL,\(ms + 1000));
        INSERT INTO threads VALUES ('mine','',0,0,'cli','/p','x',NULL,NULL,\(ms + 2000));
        INSERT INTO threads VALUES ('kid','',0,0,'{"subagent":{}}','/p','k','Turing','explorer',\(ms + 1500));
        INSERT INTO threads VALUES ('later-new','',0,0,'cli','/p','y',NULL,NULL,\(ms + 9000));
        INSERT INTO thread_spawn_edges VALUES ('mine','kid','open');
        """)
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(CodexState.threadID(home: home, cwd: "/p", startedAfter: start) == "mine")
        #expect(CodexState.threadID(home: home, cwd: "/nowhere", startedAfter: start) == nil)
    }

    @Test func readsChildrenAndGrandchildren() throws {
        let home = try makeHome("""
        INSERT INTO threads VALUES ('kid','',0,0,'{}','/p','Explore','Turing','explorer',1000);
        INSERT INTO threads VALUES ('grandkid','',0,0,'{}','/p','Check','', 'worker',2000);
        INSERT INTO threads VALUES ('stranger','',0,0,'{}','/p','x','Dirac',NULL,3000);
        INSERT INTO thread_spawn_edges VALUES ('root','kid','open');
        INSERT INTO thread_spawn_edges VALUES ('kid','grandkid','closed');
        INSERT INTO thread_spawn_edges VALUES ('elsewhere','stranger','open');
        """)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let rows = CodexState.children(of: "root", home: home)
        #expect(rows.map(\.id) == ["kid", "grandkid"])
        #expect(rows[0].name == "Turing" && rows[0].role == "explorer" && rows[0].running && rows[0].parent == "root")
        #expect(rows[1].name == "Worker" && !rows[1].running && !rows[1].failed && rows[1].parent == "kid")
    }
}
