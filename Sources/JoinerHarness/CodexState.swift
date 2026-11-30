import Foundation
import SQLite3

/// Read-only queries on Codex's thread index (`$CODEX_HOME/state_<n>.sqlite`, checked with codex-cli
/// 0.157.1). Codex writes no hook or file JoinerCode can point at, so the session's thread is found by
/// its working directory and start time, and subagents through `thread_spawn_edges`.
public enum CodexState {
    public static func defaultHome() -> String {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex").path
    }

    /// The newest `state_<n>.sqlite` under `home` (the number is a schema version).
    public static func databasePath(home: String) -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        let best = names.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let n = Int(name.dropFirst(6).dropLast(7)) else { return nil }
            return (n, name)
        }.max { $0.0 < $1.0 }
        return best.map { "\(home)/\($0.1)" }
    }

    /// The top-level thread Codex started in `cwd` at or after `startedAfter` (oldest first, so a
    /// later `/new` doesn't steal it). Subagent threads are skipped, and so are threads in `excluding`
    /// (already bound to other live sessions: two agents started in one folder a moment apart must
    /// not both take the older thread).
    public static func threadID(home: String, cwd: String, startedAfter: Date, excluding: Set<String> = []) -> String? {
        guard let path = databasePath(home: home) else { return nil }
        let ms = Int64((startedAfter.timeIntervalSince1970 - 5) * 1000)
        let sql = """
        SELECT id FROM threads
        WHERE cwd = ?1 AND COALESCE(created_at_ms, created_at * 1000) >= ?2
          AND source NOT LIKE '{%'
          AND id NOT IN (SELECT child_thread_id FROM thread_spawn_edges)
        ORDER BY COALESCE(created_at_ms, created_at * 1000) ASC LIMIT \(excluding.count + 1)
        """
        return query(path, sql, bind: { stmt in
            bindText(stmt, 1, URL(fileURLWithPath: cwd).standardizedFileURL.path)
            sqlite3_bind_int64(stmt, 2, ms)
        }) { stmt in text(stmt, 0) }.first { !excluding.contains($0) }
    }

    public struct Child: Equatable, Sendable {
        public var id: String
        public var parent: String
        /// Codex's name for it ("Turing"), or its role.
        public var name: String
        public var role: String?
        public var running: Bool
        public var failed: Bool
        public var createdAt: Date

        public init(id: String, parent: String, name: String, role: String?, running: Bool, failed: Bool, createdAt: Date) {
            self.id = id; self.parent = parent; self.name = name; self.role = role
            self.running = running; self.failed = failed; self.createdAt = createdAt
        }
    }

    /// Children and grandchildren of `root`, oldest first.
    public static func children(of root: String, home: String) -> [Child] {
        guard let path = databasePath(home: home) else { return [] }
        let sql = """
        WITH RECURSIVE tree(id) AS (
            SELECT child_thread_id FROM thread_spawn_edges WHERE parent_thread_id = ?1
            UNION SELECT e.child_thread_id FROM thread_spawn_edges e JOIN tree t ON e.parent_thread_id = t.id
        )
        SELECT e.child_thread_id, e.parent_thread_id, e.status, t.agent_nickname, t.agent_role, t.title,
               COALESCE(t.created_at_ms, t.created_at * 1000, 0)
        FROM thread_spawn_edges e LEFT JOIN threads t ON t.id = e.child_thread_id
        WHERE e.child_thread_id IN (SELECT id FROM tree)
        ORDER BY 7 ASC LIMIT 60
        """
        return query(path, sql, bind: { bindText($0, 1, root) }) { stmt in
            let status = text(stmt, 2).lowercased()
            let nick = text(stmt, 3), role = text(stmt, 4), title = text(stmt, 5)
            let name = !nick.isEmpty ? nick : !role.isEmpty ? role.prefix(1).uppercased() + role.dropFirst()
                : !title.isEmpty ? title : "Subagent"
            return Child(id: text(stmt, 0), parent: text(stmt, 1), name: name, role: role.isEmpty ? nil : role,
                         running: status == "open" || status == "running",
                         failed: status.contains("fail") || status.contains("error"),
                         createdAt: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 6)) / 1000))
        }
    }

    // MARK: SQLite

    private static func query<T>(_ path: String, _ sql: String, bind: (OpaquePointer?) -> Void,
                                 row: (OpaquePointer?) -> T) -> [T] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(row(stmt)) }
        return out
    }

    private static func bindText(_ stmt: OpaquePointer?, _ i: Int32, _ s: String) {
        sqlite3_bind_text(stmt, i, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private static func text(_ stmt: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
    }
}
