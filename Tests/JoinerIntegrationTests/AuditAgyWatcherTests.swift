import Foundation
import SQLite3
import Synchronization
import Testing
import JoinerProtocol
@testable import JoinerIntegration

@Suite struct AuditAgyWatcherTests {
    /// agy's WAL file did not exist when the watcher started (SQLite removes it when the last connection
    /// closes). The watcher used to give up for good; it now waits on the folder and attaches when it appears.
    @Test func attachesOnceTheWALAppears() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agy-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let started = Mutex<[String]>([])
        let watcher = AgySubagentWatcher(directory: dir.path, conversationID: { "root" }, emit: { signals in
            for s in signals { if case .started(let id, _, _, _, _) = s { started.withLock { $0.append(id) } } }
        })
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(1500))   // the first check found nothing to read

        // Kept open so the WAL file stays, the way agy keeps its database open.
        var db: OpaquePointer?
        #expect(sqlite3_open(dir.appending(path: "conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, parent_conversation_id text NOT NULL DEFAULT '',
          agent_name text NOT NULL DEFAULT '', status text NOT NULL DEFAULT '', killed numeric NOT NULL DEFAULT false,
          step_count integer NOT NULL DEFAULT 0);
        INSERT INTO conversation_summaries VALUES ('kid','root','research','CASCADE_RUN_STATUS_RUNNING',0,1);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        for _ in 0..<40 where started.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(started.withLock { $0 } == ["kid"])
    }
}
