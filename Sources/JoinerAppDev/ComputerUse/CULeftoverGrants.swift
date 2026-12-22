import JoinerProtocol
import Foundation
import SQLite3

/// Rows in Privacy & Security that belong to joinerd from older builds, when it ran as a bare binary
/// (or someone added the binary by path). macOS keys them by file path, so they never match the helper
/// app and can't be cleared with tccutil, only with the minus button. Finding them needs Full Disk
/// Access (the privacy databases are unreadable otherwise); without it the list is nil, not empty.
public enum CULeftoverGrants {
    public struct Row: Hashable, Sendable {
        public var service: String
        public var path: String
    }

    static let databases = [
        NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
        "/Library/Application Support/com.apple.TCC/TCC.db",
    ]

    /// The services Settings talks about, by the names System Settings uses.
    static var serviceNames: [String: String] { [
        "kTCCServiceAccessibility": DaemonAccess.Panes.control,
        "kTCCServiceScreenCapture": DaemonAccess.Panes.screen,
        "kTCCServiceSystemPolicyAllFiles": "Full Disk Access",
        "kTCCServicePostEvent": DaemonAccess.Panes.control,
        "kTCCServiceListenEvent": "Input Monitoring",
    ] }

    /// Path rows for a joinerd binary. Nil when no database could be read.
    public static func find() -> [Row]? {
        var rows: Set<Row> = []
        var readAny = false
        for db in databases {
            guard let found = read(db) else { continue }
            readAny = true
            rows.formUnion(found)
        }
        return readAny ? rows.sorted { ($0.service, $0.path) < ($1.service, $1.path) } : nil
    }

    static func read(_ path: String) -> [Row]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT service, client FROM access WHERE client_type = 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        var out: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let s = sqlite3_column_text(stmt, 0), let c = sqlite3_column_text(stmt, 1) else { continue }
            let service = String(cString: s), client = String(cString: c)
            guard isJoinerd(client), let name = serviceNames[service] else { continue }
            out.append(Row(service: name, path: client))
        }
        return out
    }

    /// A joinerd binary by path, as older builds ran it (`…/Helpers/joinerd`, a SwiftPM build, a copy).
    static func isJoinerd(_ client: String) -> Bool {
        (client as NSString).lastPathComponent == "joinerd"
    }

    /// One line for Settings and agents, nil when there is nothing to remove.
    public static func note(_ rows: [Row]?) -> String? {
        guard let rows, !rows.isEmpty else { return nil }
        let services = Array(Set(rows.map(\.service))).sorted().joined(separator: ", ")
        return "Old joinerd rows to remove with the minus button (they're from older builds and don't count): \(services)."
    }
}
