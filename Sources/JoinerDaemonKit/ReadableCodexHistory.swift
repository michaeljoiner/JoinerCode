import Foundation
import Darwin
import SQLite3
import JoinerProtocol

// Codex 0.15x keeps conversations in SQLite instead of rollout files: `<CODEX_HOME>/thread_history_<n>.sqlite`,
// table `thread_items(thread_id, turn_id, item_id, rollout_ordinal, created_at_ms, item_json, item_type,
// updated_at_ordinal, ...)` with a unique index on `(thread_id, rollout_ordinal)`. `item_json` is the
// app-server v2 `ThreadItem`: userMessage, agentMessage, reasoning, commandExecution, fileChange,
// mcpToolCall, webSearch, imageView, imageGeneration, plan, contextCompaction, collabAgentToolCall, ...
// (checked against codex-cli 0.157.1 on 2026-10-29). Items are upserted in place: a command is
// written `inProgress` and rewritten `completed` with its output.

/// Reading Codex's thread history. Public so the Codex subagent watcher can turn a child thread
/// into readable turns too.
public enum CodexHistory {
    /// The newest `thread_history_<n>.sqlite` in a Codex home (default `~/.codex`).
    public static func databasePath(home: String?) -> String? {
        let base = NSString(string: home ?? "~/.codex").expandingTildeInPath
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
        let best = names.compactMap { n -> (Int, String)? in
            guard n.hasPrefix("thread_history_"), n.hasSuffix(".sqlite"),
                  let v = Int(n.dropFirst("thread_history_".count).dropLast(".sqlite".count)) else { return nil }
            return (v, n)
        }.max { $0.0 < $1.0 }
        return best.map { base + "/" + $0.1 }
    }

    /// True when the database has any item for the thread.
    public static func hasThread(db path: String, threadID: String) -> Bool {
        guard let db = CodexHistoryDB(path: path) else { return false }
        return db.exists(threadID)
    }

    /// The newest `limit` turns of a thread, or the `limit` before `beforeOrdinal`, oldest first.
    /// Nil when the database can't be read. Image ids are `CodexHistorySource` ids
    /// ("o<ordinal>-<n>"); fetch them with `image(db:threadID:imageID:)`.
    public static func turns(codexHome: String?, threadID: String, limit: Int = 200, beforeOrdinal: Int64? = nil) -> [ReadableTurn]? {
        guard let path = databasePath(home: codexHome), let db = CodexHistoryDB(path: path) else { return nil }
        let rows = beforeOrdinal.map { db.items(threadID, before: $0, limit: limit) } ?? db.latest(threadID, limit: limit)
        return rows.compactMap { CodexThreadItems.turn($0)?.turn }
    }

    /// One image from a thread's items, by the id a turn carries.
    public static func image(db path: String, threadID: String, imageID: String) -> ReadableImageData? {
        guard let (ordinal, index) = CodexThreadItems.imageLocation(imageID), let db = CodexHistoryDB(path: path),
              let json = db.itemJSON(threadID, ordinal: ordinal),
              let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        let refs = CodexThreadItems.imageRefs(obj)
        guard refs.indices.contains(index) else { return nil }
        return refs[index].data()
    }
}

/// One row of `thread_items`.
struct CodexItemRow {
    var ordinal: Int64
    var createdMs: Int64
    var json: Data
    /// The app-server item id (`msg_…`, `exec-…`), the same one live notifications name. Empty when unknown.
    var itemID: String = ""
}

/// A short-lived read-only connection. Opened per read so nothing stays locked between refreshes.
final class CodexHistoryDB {
    private var db: OpaquePointer?

    init?(path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var h: OpaquePointer?
        if sqlite3_open_v2(path, &h, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, Self.usable(h) {
            db = h
        } else {
            sqlite3_close(h); h = nil
            // A WAL database with no -wal/-shm beside it can't be opened read-only (SQLite can't
            // create them). Nothing is writing then, so a one-off immutable read is safe.
            guard !FileManager.default.fileExists(atPath: path + "-wal"),
                  let uri = URL(fileURLWithPath: path).absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  sqlite3_open_v2(uri + "?mode=ro&immutable=1", &h, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
                  Self.usable(h) else { sqlite3_close(h); return nil }
            db = h
        }
        sqlite3_busy_timeout(db, 250)
    }

    deinit { sqlite3_close(db) }

    private static func usable(_ h: OpaquePointer?) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        return sqlite3_prepare_v2(h, "SELECT 1 FROM thread_items LIMIT 1", -1, &stmt, nil) == SQLITE_OK
            && [SQLITE_ROW, SQLITE_DONE].contains(sqlite3_step(stmt))
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func rows(_ sql: String, _ thread: String, _ ints: [Int64]) -> [CodexItemRow] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(stmt, 1, thread, -1, Self.transient)
        for (i, v) in ints.enumerated() { sqlite3_bind_int64(stmt, Int32(i + 2), v) }
        var out: [CodexItemRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let n = Int(sqlite3_column_bytes(stmt, 2))
            guard let p = sqlite3_column_blob(stmt, 2) else { continue }
            let item = sqlite3_column_count(stmt) > 3 ? sqlite3_column_text(stmt, 3).map { String(cString: $0) } : nil
            out.append(CodexItemRow(ordinal: sqlite3_column_int64(stmt, 0), createdMs: sqlite3_column_int64(stmt, 1),
                                    json: Data(bytes: p, count: n), itemID: item ?? ""))
        }
        return out
    }

    func exists(_ thread: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM thread_items WHERE thread_id = ?1 LIMIT 1", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, thread, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// Newest first in SQL, returned oldest first.
    func latest(_ thread: String, limit: Int) -> [CodexItemRow] {
        rows("SELECT rollout_ordinal, created_at_ms, item_json, item_id FROM thread_items WHERE thread_id = ?1 ORDER BY rollout_ordinal DESC LIMIT ?2",
             thread, [Int64(limit)]).reversed()
    }

    func items(_ thread: String, before ordinal: Int64, limit: Int) -> [CodexItemRow] {
        rows("SELECT rollout_ordinal, created_at_ms, item_json, item_id FROM thread_items WHERE thread_id = ?1 AND rollout_ordinal < ?2 ORDER BY rollout_ordinal DESC LIMIT ?3",
             thread, [ordinal, Int64(limit)]).reversed()
    }

    func items(_ thread: String, from ordinal: Int64, limit: Int) -> [CodexItemRow] {
        rows("SELECT rollout_ordinal, created_at_ms, item_json, item_id FROM thread_items WHERE thread_id = ?1 AND rollout_ordinal >= ?2 ORDER BY rollout_ordinal ASC LIMIT ?3",
             thread, [ordinal, Int64(limit)])
    }

    /// The rows at these ordinals (running ones, read again to see whether they finished).
    func items(_ thread: String, ordinals: [Int64]) -> [CodexItemRow] {
        guard !ordinals.isEmpty else { return [] }
        let marks = (0..<ordinals.count).map { "?\($0 + 2)" }.joined(separator: ", ")
        return rows("SELECT rollout_ordinal, created_at_ms, item_json, item_id FROM thread_items WHERE thread_id = ?1 AND rollout_ordinal IN (\(marks)) ORDER BY rollout_ordinal ASC",
                    thread, ordinals)
    }

    /// Where an item sits in the thread, by its app-server id.
    func ordinal(_ thread: String, itemID: String) -> Int64? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT rollout_ordinal FROM thread_items WHERE thread_id = ?1 AND item_id = ?2 ORDER BY rollout_ordinal DESC LIMIT 1",
                                 -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, thread, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, itemID, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
    }

    func itemJSON(_ thread: String, ordinal: Int64) -> Data? {
        rows("SELECT rollout_ordinal, created_at_ms, item_json, item_id FROM thread_items WHERE thread_id = ?1 AND rollout_ordinal = ?2",
             thread, [ordinal]).first?.json
    }
}

/// `ThreadItem` JSON to `ReadableTurn`, named like Claude Code's tools so the readers render it alike.
/// A turn's id is its item id (what the app-server's live notifications name, so a streamed turn and
/// the row that lands later are the same turn); rows without one fall back to "o<ordinal>".
enum CodexThreadItems {
    static func id(_ ordinal: Int64) -> String { "o\(ordinal)" }
    static func ordinal(_ id: String) -> Int64? { id.hasPrefix("o") ? Int64(id.dropFirst()) : nil }

    static func imageLocation(_ id: String) -> (Int64, Int)? {
        let parts = id.split(separator: "-")
        guard parts.count == 2, let o = ordinal(String(parts[0])), let n = Int(parts[1]), n >= 0 else { return nil }
        return (o, n)
    }

    /// An image in an item: inline base64 (pastes, generated images, MCP screenshots) or a file it names.
    enum ImageRef {
        case base64(mediaType: String, data: String)
        case file(String)

        func data() -> ReadableImageData? {
            switch self {
            case .base64(let t, let d): return ReadableImageData(mediaType: t, data: d)
            case .file(let p):
                guard let size = (try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? Int, size <= 30 << 20,
                      let d = FileManager.default.contents(atPath: p) else { return nil }
                return ReadableImageData(mediaType: mediaType(path: p), data: d.base64EncodedString())
            }
        }

        var image: (mediaType: String, size: (Int, Int)?) {
            switch self {
            case .base64(let t, let d): return (t, ClaudeTurnParser.imageSize(base64: d))
            case .file(let p): return (mediaType(path: p), nil)
            }
        }
    }

    static func mediaType(path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        default: "image/png"
        }
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic"]

    /// Images in the order `turn` numbers them.
    static func imageRefs(_ item: [String: Any]) -> [ImageRef] {
        switch item["type"] as? String {
        case "userMessage":
            return ((item["content"] as? [[String: Any]]) ?? []).compactMap { c in
                switch c["type"] as? String {
                case "image": return (c["url"] as? String).flatMap(ReadableImageID.dataURL).map { .base64(mediaType: $0.mediaType, data: $0.base64) }
                case "localImage": return (c["path"] as? String).map(ImageRef.file)
                default: return nil
                }
            }
        case "imageView":
            guard let p = item["path"] as? String, imageExtensions.contains((p as NSString).pathExtension.lowercased()) else { return [] }
            return [.file(p)]
        case "imageGeneration":
            guard let r = item["result"] as? String, !r.isEmpty else { return [] }
            return [.base64(mediaType: r.hasPrefix("/9j/") ? "image/jpeg" : "image/png", data: r)]
        case "mcpToolCall":
            let content = ((item["result"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            return content.compactMap { c in
                guard c["type"] as? String == "image", let d = c["data"] as? String else { return nil }
                return .base64(mediaType: (c["mimeType"] as? String) ?? "image/png", data: d)
            }
        default:
            return []
        }
    }

    private static func images(_ item: [String: Any], ordinal: Int64) -> [ReadableImage]? {
        let refs = imageRefs(item)
        guard !refs.isEmpty else { return nil }
        return refs.enumerated().map { i, r in
            let info = r.image
            return ReadableImage(id: "\(id(ordinal))-\(i)", mediaType: info.mediaType, width: info.size?.0, height: info.size?.1)
        }
    }

    /// The turn for one row, and whether its tool is still running.
    static func turn(_ row: CodexItemRow) -> (turn: ReadableTurn, running: Bool)? {
        guard let obj = (try? JSONSerialization.jsonObject(with: row.json)) as? [String: Any] else { return nil }
        return turn(obj, ordinal: row.ordinal, at: Date(timeIntervalSince1970: TimeInterval(row.createdMs) / 1000),
                    itemID: row.itemID.isEmpty ? nil : row.itemID)
    }

    /// The turn id for an item: its item id, else the ordinal form.
    static func turnID(item: [String: Any], itemID: String?, ordinal: Int64) -> String {
        if let i = itemID, !i.isEmpty { return i }
        if let i = item["id"] as? String, !i.isEmpty { return i }
        return id(ordinal)
    }

    static func turn(_ item: [String: Any], ordinal: Int64, at: Date, itemID: String? = nil) -> (turn: ReadableTurn, running: Bool)? {
        let tid = turnID(item: item, itemID: itemID, ordinal: ordinal)
        let status = item["status"] as? String
        let running = status == "inProgress"
        let failedStatus = status == "failed" || status == "declined"
        func str(_ k: String) -> String? { (item[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func tool(_ name: String, _ text: String, _ call: ReadableToolCall, failed: Bool = false, detail: String? = nil) -> (ReadableTurn, Bool) {
            (ReadableTurn(id: tid, kind: .tool, text: text, detail: detail, failed: failed, at: at, tool: name,
                          images: images(item, ordinal: ordinal), call: call), running)
        }
        switch item["type"] as? String {
        case "userMessage":
            let text = ((item["content"] as? [[String: Any]]) ?? []).compactMap { c in
                c["type"] as? String == "text" ? c["text"] as? String : nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let pics = images(item, ordinal: ordinal)
            guard !text.isEmpty || pics != nil else { return nil }
            return (ReadableTurn(id: tid, kind: .owner, text: text, at: at, images: pics), false)

        case "agentMessage", "plan":
            guard let text = str("text")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return (ReadableTurn(id: tid, kind: .agent, text: text, at: at), false)

        case "reasoning":
            var text = ((item["summary"] as? [String]) ?? []).joined(separator: "\n\n")
            if text.isEmpty { text = ((item["content"] as? [String]) ?? []).joined(separator: "\n\n") }
            return ReadableThinking.turn(id: tid, text: text, at: at).map { ($0, false) }

        case "commandExecution":
            let command = Self.command(item)
            var call = ToolSummary.call(name: "Bash", input: ["command": command])
            var line = ToolSummary.line(name: "Bash", input: ["command": command], result: nil)
            let output = (item["aggregatedOutput"] as? String) ?? ""
            let exit = item["exitCode"] as? Int
            let failed = failedStatus || (exit.map { $0 != 0 } ?? false)
            var detail: String?
            if !running {
                ToolSummary.fill(&call, tool: "Bash", output: output, extra: nil)
                line = ToolSummary.amend(line, tool: "Bash", result: .init(isError: failed, output: output))
                if failed { let d = ToolSummary.detail(output); detail = d.isEmpty ? (status == "declined" ? "Declined" : nil) : d }
            }
            return tool("Bash", line, call, failed: failed, detail: detail)

        case "fileChange":
            let changes = (item["changes"] as? [[String: Any]]) ?? []
            var hunks: [ReadablePatchHunk] = []
            var added = 0, removed = 0
            for c in changes {
                let kind = ((c["kind"] as? [String: Any])?["type"] as? String) ?? "update"
                let diff = (c["diff"] as? String) ?? ""
                let h = fileHunks(kind: kind, diff: diff)
                added += h.reduce(0) { $0 + $1.lines.filter { $0.hasPrefix("+") }.count }
                removed += h.reduce(0) { $0 + $1.lines.filter { $0.hasPrefix("-") }.count }
                hunks += h
            }
            let paths = changes.compactMap { $0["path"] as? String }
            let what = paths.count == 1 ? ToolSummary.shortPath(paths[0]) : "\(paths.count) files"
            let capped = ToolSummary.capped(hunks)
            let call = ReadableToolCall(path: paths.first, patch: capped.isEmpty ? nil : capped)
            return tool("Edit", "Edited \(what) +\(added) -\(removed)" + (failedStatus ? ", failed" : ""), call, failed: failedStatus)

        case "mcpToolCall":
            let name = "mcp__\((item["server"] as? String) ?? "mcp")__\((item["tool"] as? String) ?? "tool")"
            let args = (item["arguments"] as? [String: Any]) ?? [:]
            var call = ToolSummary.call(name: name, input: args)
            let result = item["result"] as? [String: Any]
            let error = (item["error"] as? [String: Any])?["message"] as? String
            let output = error ?? ClaudeTurnParser.resultText(result?["content"])
            if !running { ToolSummary.fill(&call, tool: name, output: output, extra: nil) }
            let failed = failedStatus || error != nil
            return tool(name, ToolSummary.line(name: name, input: args, result: running ? nil : .init(isError: failed, output: output)),
                        call, failed: failed, detail: failed ? ToolSummary.detail(output) : nil)

        case "dynamicToolCall", "functionCallOutput":
            let name = (item["tool"] as? String) ?? (item["name"] as? String) ?? "tool"
            let args = (item["arguments"] as? [String: Any]) ?? [:]
            var call = ToolSummary.call(name: name, input: args)
            let output = (item["output"] as? String) ?? ((item["contentItems"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !running { ToolSummary.fill(&call, tool: name, output: output, extra: nil) }
            let failed = failedStatus || item["success"] as? Bool == false
            return tool(name, ToolSummary.line(name: name, input: args, result: running ? nil : .init(isError: failed, output: output)),
                        call, failed: failed, detail: failed ? ToolSummary.detail(output) : nil)

        case "webSearch":
            let action = item["action"] as? [String: Any]
            let query = str("query") ?? (action?["query"] as? String) ?? ((action?["queries"] as? [String]) ?? []).joined(separator: "\n")
            return tool("WebSearch", ToolSummary.line(name: "WebSearch", input: [:], result: nil),
                        ReadableToolCall(input: query.isEmpty ? nil : query))

        case "imageView":
            let path = str("path") ?? ""
            return tool("Read", ToolSummary.line(name: "Read", input: ["file_path": path], result: nil), ReadableToolCall(path: path))

        case "imageGeneration":
            return tool("ImageGeneration", running ? "Generating an image" : "Generated an image",
                        ReadableToolCall(input: str("revisedPrompt").map { ToolSummary.cut($0, ToolSummary.maxInput) }),
                        failed: failedStatus)

        case "collabAgentToolCall":
            let what = (item["tool"] as? String) ?? ""
            let text = switch what {
            case "spawnAgent": "Started a subagent"
            case "sendInput": "Sent a subagent a message"
            case "wait": "Waited for subagents"
            case "closeAgent": "Closed a subagent"
            default: "Used subagents"
            }
            var call = ReadableToolCall(input: str("prompt").map { ToolSummary.cut($0, ToolSummary.maxInput) })
            if what == "spawnAgent" { call.subagentID = (item["receiverThreadIds"] as? [String])?.first }
            return tool("Agent", text, call, failed: failedStatus)

        case "contextCompaction":
            return tool("Compact", "Compacted the conversation", ReadableToolCall())

        default:
            return nil   // subAgentActivity, sleep, review mode markers and anything new
        }
    }

    /// The command as typed: Codex runs `/bin/zsh -lc "<cmd>"` and lists the plain command in `commandActions`.
    static func command(_ item: [String: Any]) -> String {
        if let actions = item["commandActions"] as? [[String: Any]], actions.count == 1,
           let c = actions[0]["command"] as? String, !c.isEmpty { return c }
        let raw = (item["command"] as? String) ?? ""
        for shell in ["/bin/zsh -lc ", "/bin/bash -lc ", "zsh -lc ", "bash -lc ", "/bin/sh -c "] where raw.hasPrefix(shell) {
            var rest = raw.dropFirst(shell.count)
            if rest.count >= 2, let f = rest.first, (f == "\"" || f == "'"), rest.last == f {
                rest = rest.dropFirst().dropLast()
                if f == "\"" { return rest.replacingOccurrences(of: "\\\"", with: "\"") }
            }
            return String(rest)
        }
        return raw
    }

    /// Hunks for one changed file: a unified diff for updates, the whole text for adds and deletes.
    static func fileHunks(kind: String, diff: String) -> [ReadablePatchHunk] {
        guard kind == "update" || diff.hasPrefix("@@") else {
            var lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if diff.hasSuffix("\n") { lines.removeLast() }
            let mark = kind == "delete" ? "-" : "+"
            return lines.isEmpty ? [] : [ReadablePatchHunk(oldStart: kind == "delete" ? 1 : 0, newStart: kind == "delete" ? 0 : 1,
                                                           lines: lines.map { mark + $0 })]
        }
        var hunks: [ReadablePatchHunk] = []
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = String(raw)
            if l.hasPrefix("@@") {
                // "@@ -12,3 +12,4 @@"
                let nums = l.split(separator: " ").dropFirst().prefix(2).map { Int($0.dropFirst().split(separator: ",").first ?? "") ?? 0 }
                hunks.append(ReadablePatchHunk(oldStart: nums.first ?? 0, newStart: nums.count > 1 ? nums[1] : 0, lines: []))
            } else if !hunks.isEmpty, let f = l.first, "+- ".contains(f), !l.hasPrefix("+++"), !l.hasPrefix("---") {
                hunks[hunks.count - 1].lines.append(l)
            }
        }
        return hunks.filter { !$0.lines.isEmpty }
    }
}

/// Tails one Codex thread in the history database for the Readable view. Confined to `queue` (see
/// `ReadableTurnSource`); released when its lease runs out. Watches the
/// database's `-wal` file (and the database itself, for checkpoints) with vnode sources, never polls.
///
/// When the session's TUI runs against its own `codex app-server` (`appServerSocket`), the source is
/// also a second client of that server while a reader looks, and lays the live items (text as it is
/// written, command output as it prints) over the rows until the database holds them complete.
final class CodexHistorySource: ReadableTurnSource, @unchecked Sendable {
    static let firstPage = 300
    /// How often a page is pushed while deltas stream in.
    static let liveEmitInterval: TimeInterval = 0.12
    /// New rows read per query, and queries per refresh.
    static let newRowsLimit = 2000
    static let newRowsQueries = 4
    /// A row still "inProgress" after this long (a killed Codex, an interrupted turn) stops being read again.
    static let runningMaxAge: TimeInterval = 600
    static let maxRunning = 200

    let sessionID: SessionID
    let threadID: String
    let dbPath: String
    var conversationID: String { threadID }
    let queue: DispatchQueue
    private let onChange: (SessionID) -> Void
    var onExpire: (@Sendable () -> Void)?
    let lease = ReadableLease()

    private var log = ReadableTurnLog()
    private var started = false
    /// Newest ordinal read, and the oldest one in the first read (for `hasEarlier`).
    private var lastOrdinal: Int64 = -1
    private var firstOrdinal: Int64?
    /// Rows still running, by ordinal: their turn id and when this source first saw them running.
    private var running: [Int64: (id: String, since: Date)] = [:]
    private var runningIDs: Set<String> = []
    /// Where each turn this source has served sits in the thread, for paging back.
    private var ordinals: [String: Int64] = [:]
    private var ordinalByItem: [String: Int64] = [:]
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var emitWork: DispatchWorkItem?
    private var lastEmit = Date.distantPast
    private var lastRevision = 0
    private var forceEmit = false
    var liveSteps = ReadableLiveSteps()

    /// The session's own app-server, when it has one (`ReadableServing.readableCodexAppServer`).
    var appServerSocket: String? {
        didSet {
            guard appServerSocket != oldValue else { return }
            live?.stop(); live = nil
            overlay = CodexLiveOverlay(threadID: threadID)
            if leaseActive { connectLive() }
        }
    }
    private(set) var overlay: CodexLiveOverlay
    private var live: CodexAppServerClient?
    private var liveEmitWork: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = 0.5
    private var reconnectAttempts = 0

    init(sessionID: SessionID, threadID: String, dbPath: String, queue: DispatchQueue, onChange: @escaping (SessionID) -> Void) {
        self.sessionID = sessionID; self.threadID = threadID; self.dbPath = dbPath; self.queue = queue; self.onChange = onChange
        overlay = CodexLiveOverlay(threadID: threadID)
    }

    var leaseActive: Bool { lease.active }
    var exists: Bool { FileManager.default.fileExists(atPath: dbPath) || appServerSocket != nil }

    func renewLease() {
        lease.renew(on: queue) { [weak self] in
            guard let self else { return }
            self.stop()
            self.onExpire?()
        }
        if watchers.isEmpty { attach() }
        if live == nil { reconnectAttempts = 0; connectLive() }
    }

    func liveStepsChanged() {
        forceEmit = true
        changed()
    }

    func refresh() {
        guard let db = CodexHistoryDB(path: dbPath) else { return }
        if !started {
            let rows = db.latest(threadID, limit: Self.firstPage)
            started = true
            firstOrdinal = rows.first?.ordinal
            for r in rows { apply(r) }
        } else {
            // Running rows again, by ordinal (they are rewritten when they finish), so one that never
            // finishes can't hold the new rows back.
            dropStaleRunning()
            for r in db.items(threadID, ordinals: running.keys.sorted()) { apply(r) }
            for _ in 0..<Self.newRowsQueries {
                let rows = db.items(threadID, from: lastOrdinal + 1, limit: Self.newRowsLimit)
                for r in rows { apply(r) }
                if rows.count < Self.newRowsLimit { break }
            }
        }
        settleOverlay()
    }

    private func stopRunning(_ ordinal: Int64) {
        guard let r = running.removeValue(forKey: ordinal) else { return }
        runningIDs.remove(r.id)
    }

    private func dropStaleRunning(now: Date = Date()) {
        for (o, r) in running where now.timeIntervalSince(r.since) > Self.runningMaxAge { stopRunning(o) }
        while running.count > Self.maxRunning, let oldest = running.keys.min() { stopRunning(oldest) }
    }

    private func apply(_ row: CodexItemRow) {
        lastOrdinal = max(lastOrdinal, row.ordinal)
        if firstOrdinal == nil { firstOrdinal = row.ordinal }
        if !row.itemID.isEmpty {
            // An item rewritten under a new ordinal leaves its old one behind.
            if let old = ordinalByItem[row.itemID], old != row.ordinal { stopRunning(old) }
            ordinalByItem[row.itemID] = row.ordinal
        }
        guard let (turn, isRunning) = CodexThreadItems.turn(row) else { stopRunning(row.ordinal); return }
        // A row rewritten after its turn was trimmed from the log stays out: appending it would put an
        // old turn after the newest ones.
        if !log.contains(turn.id), log.trimmed, let oldest = log.turns.first.flatMap({ ordinals[$0.id] }), row.ordinal < oldest {
            stopRunning(row.ordinal)
            return
        }
        ordinals[turn.id] = row.ordinal
        if isRunning {
            if running[row.ordinal] == nil { running[row.ordinal] = (turn.id, Date()) }
            runningIDs.insert(turn.id)
        } else {
            stopRunning(row.ordinal)
            runningIDs.remove(turn.id)
        }
        if log.contains(turn.id) {
            guard log.turn(turn.id) != turn else { return }
            log.update(turn.id, resolved: !isRunning) { $0 = turn }
        } else {
            log.append(turn, pendingTool: isRunning)
        }
    }

    func page(after: String?) -> ReadableTurnsPage {
        // A client whose newest turn is a live one asks from it; the rows' page starts at their newest.
        let rowsAfter = after.map { log.contains($0) || !overlay.holds($0) ? $0 : (log.turns.last?.id ?? $0) }
        var p = log.page(after: rowsAfter, limit: 200)
        // A first page, or a fresh window for a cursor no longer held.
        if p.hasEarlier == false, let first = log.turns.first.flatMap({ ordinal(of: $0.id) }) {
            p.hasEarlier = log.trimmed || (firstOrdinal.map { $0 < first } ?? false) || hasRows(before: first)
        }
        return overlay.isEmpty ? p : withLive(p, after: after)
    }

    /// The page with live items laid over it: a row still being written is replaced by its live
    /// version, and items the database doesn't have yet follow the rows. A forward page starts no
    /// later than the oldest row a live item still changes.
    private func withLive(_ base: ReadableTurnsPage, after: String?) -> ReadableTurnsPage {
        var p = base
        let live = overlay.turns(row: { id in self.log.turn(id).map { ($0, self.runningIDs.contains(id)) } })
        guard !live.isEmpty else { return p }
        var turns = p.turns
        if let first = turns.first, let firstIndex = log.turns.firstIndex(where: { $0.id == first.id }) {
            let open = live.compactMap { t in log.turns.firstIndex { $0.id == t.id } }.filter { $0 < firstIndex }
            if let lowest = open.min(), base.hasEarlier == nil { turns = Array(log.turns[lowest..<firstIndex]) + turns }
        }
        var index = Dictionary(turns.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        for t in live {
            if let i = index[t.id] { turns[i] = t; continue }
            if log.contains(t.id) { continue }   // an older row, outside this page
            index[t.id] = turns.count
            turns.append(t)
        }
        p.turns = turns
        p.cursor = turns.last?.id ?? p.cursor
        return p
    }

    private var earliestKnown: (ordinal: Int64, more: Bool)?

    private func hasRows(before ordinal: Int64) -> Bool {
        if let e = earliestKnown, e.ordinal == ordinal { return e.more }
        let more = CodexHistoryDB(path: dbPath).map { !$0.items(threadID, before: ordinal, limit: 1).isEmpty } ?? false
        earliestKnown = (ordinal, more)
        return more
    }

    /// A served turn's ordinal: remembered, the "o<n>" form, or looked up by item id.
    private func ordinal(of id: String) -> Int64? {
        if let o = ordinals[id] { return o }
        if id.hasPrefix("o"), let o = CodexThreadItems.ordinal(id) { return o }
        return CodexHistoryDB(path: dbPath)?.ordinal(threadID, itemID: id)
    }

    func holds(_ id: String) -> Bool { log.contains(id) }

    func earlier(before id: String, limit: Int) -> ReadableTurnsPage {
        guard let ordinal = ordinal(of: id), let db = CodexHistoryDB(path: dbPath) else {
            return ReadableTurnsPage(available: true, cursor: log.turns.last?.id, hasEarlier: false)
        }
        // One extra row says whether there is more.
        var rows = db.items(threadID, before: ordinal, limit: limit + 1)
        let more = rows.count > limit
        if more { rows.removeFirst() }
        let turns = rows.compactMap { r -> ReadableTurn? in
            guard let t = CodexThreadItems.turn(r)?.turn else { return nil }
            if ordinals.count < 20_000 { ordinals[t.id] = r.ordinal }
            return t
        }
        return ReadableTurnsPage(available: true, turns: turns, cursor: log.turns.last?.id, hasEarlier: more)
    }

    func imageLoader(_ id: String) -> (@Sendable () -> ReadableImageData?)? {
        guard CodexThreadItems.imageLocation(id) != nil else { return nil }
        let (path, thread) = (dbPath, threadID)
        return { CodexHistory.image(db: path, threadID: thread, imageID: id) }
    }

    func stop() {
        lease.cancel()
        for w in watchers { w.cancel() }
        watchers = []
        emitWork?.cancel(); emitWork = nil
        liveEmitWork?.cancel(); liveEmitWork = nil
        live?.stop(); live = nil
    }

    // MARK: Live items

    /// Applies one app-server notification (also the seam tests use). True when a page would change.
    @discardableResult
    func applyLive(method: String, params: [String: Any]) -> Bool {
        let changed = overlay.apply(method: method, params: params)
        if changed { liveChanged() }
        return changed
    }

    /// Drops live items the database now holds complete.
    private func settleOverlay() {
        guard !overlay.isEmpty else { return }
        overlay.settle(rowDone: { id in self.log.contains(id) && !self.runningIDs.contains(id) })
    }

    private func connectLive() {
        guard live == nil, let path = appServerSocket, leaseActive else { return }
        let client = CodexAppServerClient(path: path, threadID: threadID, queue: queue)
        client.onNotification = { [weak self] method, params in
            guard let self else { return }
            guard self.leaseActive else { self.live?.stop(); self.live = nil; return }
            self.applyLive(method: method, params: params)
        }
        client.onSubscribed = { [weak self] in
            guard let self else { return }
            self.reconnectAttempts = 0; self.reconnectDelay = 0.5
            // Whatever was in flight while disconnected is the database's to show now.
            if self.overlay.finishAll() { self.liveChanged() }
        }
        client.onClose = { [weak self, weak client] in
            guard let self, let client, self.live === client else { return }
            self.live = nil
            if self.overlay.finishAll() { self.liveChanged() }
            self.scheduleReconnect()
        }
        live = client
        client.start()
    }

    /// Backs off from 0.5 s to 8 s, a few times, and only while a reader looks.
    private func scheduleReconnect() {
        guard leaseActive, appServerSocket != nil, reconnectAttempts < 8 else { return }
        reconnectAttempts += 1
        let wait = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 8)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.connectLive() }
    }

    private func liveChanged() {
        guard liveEmitWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.liveEmitWork = nil
            guard self.leaseActive else { return }
            self.onChange(self.sessionID)
        }
        liveEmitWork = w
        queue.asyncAfter(deadline: .now() + Self.liveEmitInterval, execute: w)
    }

    // MARK: Watching

    /// The -wal file takes every commit; the database file changes on checkpoints. When there is no
    /// -wal yet, the folder is watched until one appears.
    private func attach() {
        for w in watchers { w.cancel() }
        watchers = []
        let wal = dbPath + "-wal"
        let hasWAL = FileManager.default.fileExists(atPath: wal)
        var paths = [dbPath]
        if hasWAL { paths.append(wal) } else { paths.append((dbPath as NSString).deletingLastPathComponent) }
        for p in paths {
            let fd = open(p, O_EVTONLY)
            guard fd >= 0 else { continue }
            let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: queue)
            let isFolder = p != dbPath && p != wal
            s.setEventHandler { [weak self] in
                guard let self else { return }
                let ev = s.data
                if isFolder {
                    if FileManager.default.fileExists(atPath: wal) { self.attach() }
                    return
                }
                if ev.contains(.rename) || ev.contains(.delete) {
                    // Checkpoints can remove the -wal; watch again shortly.
                    self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.leaseActive else { return }
                        self.attach()
                    }
                }
                self.changed()
            }
            s.setCancelHandler { close(fd) }
            watchers.append(s)
            s.resume()
        }
    }

    private func changed() {
        guard emitWork == nil else { return }
        let wait = max(0, lastEmit.addingTimeInterval(ReadableSource.minEmitInterval).timeIntervalSinceNow)
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.emitWork = nil
            guard self.leaseActive else { self.stop(); return }
            self.lastEmit = Date()
            let before = self.overlay.count
            self.refresh()
            if self.log.revision != self.lastRevision || self.overlay.count != before || self.forceEmit {
                self.lastRevision = self.log.revision
                self.forceEmit = false
                self.onChange(self.sessionID)
            }
        }
        emitWork = w
        queue.asyncAfter(deadline: .now() + wait, execute: w)
    }
}
