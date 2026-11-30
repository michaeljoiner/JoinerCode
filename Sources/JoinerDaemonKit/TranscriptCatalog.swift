import Foundation
import SQLite3
import Synchronization
import JoinerProtocol

// Past conversations per project, read straight from each harness's own storage. Pure functions over
// paths (no daemon state), run off the daemon queue on request only: no watchers, no timers.
//
// Storage read (checked 2026-10-29):
// - Claude Code 2.1.31x: `<configDir>/projects/<cwd with non-alphanumerics as "-">/<session id>.jsonl`.
//   Titles come from `custom-title` (customTitle), `ai-title` (aiTitle) or `summary` lines; checkpoints
//   are real user prompts, and `file-history-snapshot` (messageId) or `file-history-delta`
//   (snapshotMessageId) lines say Claude kept file backups for that prompt.
// - Codex 0.157: `<CODEX_HOME>/state_<n>.sqlite` table `threads` (id, cwd, title, first_user_message,
//   created_at[_ms], updated_at[_ms], source, archived); items in `thread_history_<n>.sqlite`.
// - OpenCode 1.x: `$XDG_DATA_HOME/opencode/opencode.db` tables `session` (id, parent_id, directory,
//   title, time_created, time_updated, time_archived), `message` and `part` (JSON in `data`).
// - Pi: `<PI_CODING_AGENT_DIR or ~/.pi/agent>/sessions/<folder>/<file>.jsonl`, first line a
//   `{"type":"session","id","cwd","timestamp"}` header.
// - Antigravity keeps protobuf conversation databases that only JoinerIntegration can read; it can add
//   them through `ExternalTranscriptProvider`.

/// Lets the integration layer add conversations DaemonKit can't parse (Antigravity). The launcher may adopt it.
public protocol ExternalTranscriptProvider: Sendable {
    /// Past conversations whose folder is one of `roots` (or under `<root>/.joiner/worktrees/`).
    func transcripts(roots: [String]) -> [TranscriptSummary]
    /// The turns of one of them, nil when it isn't this provider's.
    func transcriptTurns(harnessID: HarnessID, conversationID: String) -> [ReadableTurn]?
}

/// Where each harness keeps its conversations on this Mac.
struct TranscriptLocations: Sendable, Equatable {
    struct Place: Sendable, Equatable {
        var path: String
        var accountID: AccountID?
    }
    /// Claude config dirs.
    var claude: [Place] = []
    /// Codex homes.
    var codex: [Place] = []
    /// OpenCode database files.
    var opencode: [Place] = []
    /// Pi agent dirs (sessions live in `<dir>/sessions`).
    var pi: [Place] = []
}

enum TranscriptCatalog {
    static let maxResults = 300
    static let headBytes = 512 << 10
    static let tailBytes = 512 << 10
    /// Bytes of one Claude or Pi file a search reads at most.
    static let searchBytes = 48 << 20
    /// Bytes one search reads at most across every file (newest files first).
    static let searchBudget = 256 << 20
    /// A search reads a file backwards in pieces this big, newest first.
    static let searchChunk = 4 << 20

    /// What one search may still read.
    final class SearchBudget {
        var bytes: Int
        init(_ bytes: Int = TranscriptCatalog.searchBudget) { self.bytes = bytes }
    }

    // MARK: Caches

    /// A file's summary (without any query applied), kept while its size and modification date stay
    /// the same, so listing again only reads the files that changed.
    private struct CachedSummary: Sendable {
        var modified: Date
        var size: UInt64
        var summary: TranscriptSummary?
        var stored = Date()
    }
    private static let summaries = Mutex<[String: CachedSummary]>([:])
    static let maxCachedSummaries = 4000

    static func cachedSummary(_ path: String, modified: Date, size: UInt64, make: () -> TranscriptSummary?) -> TranscriptSummary? {
        if let hit = summaries.withLock({ $0[path] }), hit.modified == modified, hit.size == size { return hit.summary }
        let made = make()
        summaries.withLock { cache in
            if cache[path] == nil, cache.count >= maxCachedSummaries {
                // The oldest quarter goes, so this sort runs once per a thousand new files.
                for key in cache.sorted(by: { $0.value.stored < $1.value.stored }).prefix(maxCachedSummaries / 4).map(\.key) {
                    cache[key] = nil
                }
            }
            cache[path] = CachedSummary(modified: modified, size: size, summary: made)
        }
        return made
    }

    // MARK: Project matching

    /// The project's folders as conversations record them (as given and with symlinks resolved).
    static func roots(_ root: String) -> [String] {
        let std = URL(fileURLWithPath: root).standardizedFileURL.path
        let real = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        return std == real ? [std] : [std, real]
    }

    /// `cwd` is the project root or one of its JoinerCode worktrees.
    static func matches(cwd: String, roots: [String]) -> Bool {
        let c = URL(fileURLWithPath: cwd).standardizedFileURL.path
        return roots.contains { c == $0 || c.hasPrefix($0 + "/.joiner/worktrees/") }
    }

    /// Claude's folder name for a cwd.
    static func claudeFolder(_ path: String) -> String {
        String(path.unicodeScalars.map { c in (c.isASCII && CharacterSet.alphanumerics.contains(c)) ? Character(c) : "-" })
    }

    static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 200 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func expand(_ p: String) -> String { NSString(string: p).expandingTildeInPath }

    // MARK: Listing

    static func list(_ loc: TranscriptLocations, root: String, query: String?) -> [TranscriptSummary] {
        let rs = roots(root)
        let q = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let needle = (q?.isEmpty ?? true) ? nil : q
        let budget = SearchBudget()
        var all: [TranscriptSummary] = []
        all += claude(loc.claude, roots: rs, query: needle, budget: budget)
        all += codex(loc.codex, roots: rs, query: needle)
        all += opencode(loc.opencode, roots: rs, query: needle)
        all += pi(loc.pi, roots: rs, query: needle, budget: budget)
        var seen = Set<String>()
        return all.sorted { $0.updatedAt > $1.updatedAt }.filter { seen.insert($0.id).inserted }.prefix(maxResults).map { $0 }
    }

    /// Case-insensitive match in a title, with a short excerpt around it.
    static func snippet(_ text: String, _ needle: String) -> String? {
        guard let r = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = text.index(r.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(r.upperBound, offsetBy: 90, limitedBy: text.endIndex) ?? text.endIndex
        var s = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        s = s.trimmingCharacters(in: .whitespaces)
        return (start > text.startIndex ? "…" : "") + s + (end < text.endIndex ? "…" : "")
    }

    static func oneLine(_ s: String, max: Int = 90) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.count > max ? String(line.prefix(max)) + "…" : line
    }

    // MARK: Claude

    struct ClaudeFile: Equatable {
        var path: String
        var accountID: AccountID?
        var modified: Date
        var size: UInt64 = 0
    }

    static func claudeFiles(_ places: [TranscriptLocations.Place], roots: [String]) -> [ClaudeFile] {
        let fm = FileManager.default
        let folders = roots.map(claudeFolder)
        var out: [ClaudeFile] = []
        for place in places {
            let projects = expand(place.path) + "/projects"
            guard let dirs = try? fm.contentsOfDirectory(atPath: projects) else { continue }
            for d in dirs where folders.contains(where: { d == $0 || d.hasPrefix($0 + "--joiner-worktrees-") }) {
                let dir = projects + "/" + d
                for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
                    guard safeID(String(f.dropLast(6))) else { continue }
                    let p = dir + "/" + f
                    let attrs = try? fm.attributesOfItem(atPath: p)
                    out.append(ClaudeFile(path: p, accountID: place.accountID, modified: (attrs?[.modificationDate] as? Date) ?? .distantPast,
                                          size: (attrs?[.size] as? NSNumber)?.uint64Value ?? 0))
                }
            }
        }
        return Array(out.sorted { $0.modified > $1.modified }.prefix(maxResults))
    }

    static func readRange(_ path: String, from: UInt64, count: Int) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: from)
        return try? h.read(upToCount: count)
    }

    static func fileSize(_ path: String) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.uint64Value ?? 0
    }

    static func lines(_ data: Data, dropFirstPartial: Bool, dropLastPartial: Bool) -> [Data] {
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        if dropFirstPartial, !parts.isEmpty { parts.removeFirst() }
        if dropLastPartial, !parts.isEmpty, data.last != 0x0A { parts.removeLast() }
        return parts
    }

    nonisolated(unsafe) static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) static let iso = ISO8601DateFormatter()
    static func date(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        return isoFrac.date(from: s) ?? iso.date(from: s)
    }

    /// A real prompt from a Claude `user` line (not a tool result, meta line or slash command noise).
    static func claudePrompt(_ obj: [String: Any]) -> String? {
        guard obj["type"] as? String == "user", obj["isMeta"] as? Bool != true, obj["isSidechain"] as? Bool != true,
              obj["isCompactSummary"] as? Bool != true, let m = obj["message"] as? [String: Any] else { return nil }
        let raw: String
        if let s = m["content"] as? String { raw = s }
        else if let blocks = m["content"] as? [[String: Any]] {
            guard !blocks.contains(where: { $0["type"] as? String == "tool_result" }) else { return nil }
            raw = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else { return nil }
        let clean = ClaudeTurnParser.cleanOwnerText(raw)
        return clean.isEmpty ? nil : clean
    }

    /// Text of a Claude user prompt or assistant reply line, for search.
    static func claudeText(_ obj: [String: Any]) -> String? {
        if let p = claudePrompt(obj) { return p }
        guard obj["type"] as? String == "assistant", let m = obj["message"] as? [String: Any] else { return nil }
        if let s = m["content"] as? String { return s }
        let t = ((m["content"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return t.isEmpty ? nil : t.joined(separator: "\n")
    }

    static func claudeSummary(_ f: ClaudeFile, query: String?, budget: SearchBudget? = nil) -> TranscriptSummary? {
        let size = f.size > 0 ? f.size : fileSize(f.path)
        guard size > 0, var s = cachedSummary(f.path, modified: f.modified, size: size, make: { claudeBase(f, size: size) }) else { return nil }
        if let q = query {
            if let hit = snippet(s.title, q) { s.snippet = hit }
            else if let hit = claudeSearch(f.path, size: size, query: q, budget: budget) { s.snippet = hit }
            else { return nil }
        }
        return s
    }

    /// What a Claude file's head and tail say: title, first prompt, folder, dates.
    static func claudeBase(_ f: ClaudeFile, size: UInt64) -> TranscriptSummary? {
        let id = String((f.path as NSString).lastPathComponent.dropLast(6))
        let headData = readRange(f.path, from: 0, count: headBytes) ?? Data()
        let whole = size <= UInt64(headBytes)
        var lines = Self.lines(headData, dropFirstPartial: false, dropLastPartial: !whole)
        if !whole {
            let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
            if start >= UInt64(headData.count) {
                lines += Self.lines(readRange(f.path, from: start, count: tailBytes) ?? Data(), dropFirstPartial: start > 0, dropLastPartial: false)
            }
        }
        var custom: String?, ai: String?, summary: String?, firstPrompt: String?, cwd: String?
        var started: Date?, last: Date?
        var prompts = 0, replies = 0
        for line in lines {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            switch obj["type"] as? String {
            case "custom-title": custom = (obj["customTitle"] as? String) ?? custom
            case "ai-title": ai = (obj["aiTitle"] as? String) ?? ai
            case "summary": summary = (obj["summary"] as? String) ?? summary
            case "user", "assistant":
                if cwd == nil, let c = obj["cwd"] as? String { cwd = c }
                if let d = date(obj["timestamp"]) { if started == nil { started = d }; last = d }
                if let p = claudePrompt(obj) { prompts += 1; if firstPrompt == nil { firstPrompt = p } }
                if obj["type"] as? String == "assistant" { replies += 1 }
            default: break
            }
        }
        guard firstPrompt != nil || custom != nil || ai != nil || summary != nil else { return nil }   // nothing said yet
        let title = [custom, ai, summary].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            ?? firstPrompt.map { oneLine($0) } ?? "Untitled conversation"
        return TranscriptSummary(id: "claude:" + id, harnessID: "claude", accountID: f.accountID, conversationID: id, title: title,
                                 cwd: cwd, startedAt: started, updatedAt: max(last ?? .distantPast, f.modified),
                                 messageCount: whole ? prompts + replies : nil, canResume: true)
    }

    /// The newest prompt or reply in the file that contains `query`.
    static func claudeSearch(_ path: String, size: UInt64, query: String, budget: SearchBudget? = nil) -> String? {
        searchLines(path, size: size, query: query, budget: budget) { claudeText($0) }
    }

    /// Reads the last `searchBytes` of a file backwards, a chunk at a time, and returns the snippet of
    /// the newest line whose `text` contains `query`. The raw bytes are searched first (ASCII letters in
    /// either case; JSON escapes rarely sit inside a search word) and only lines with a hit are decoded.
    static func searchLines(_ path: String, size: UInt64, query: String, budget: SearchBudget?,
                            text: ([String: Any]) -> String?) -> String? {
        let needle = Array(query.lowercased().utf8)
        guard !needle.isEmpty, size > 0, let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let floor = size > UInt64(searchBytes) ? size - UInt64(searchBytes) : 0
        var end = size
        while end > floor {
            if let b = budget, b.bytes <= 0 { return nil }
            let begin = max(floor, end > UInt64(searchChunk) ? end - UInt64(searchChunk) : 0)
            guard (try? h.seek(toOffset: begin)) != nil, let data = try? h.read(upToCount: Int(end - begin)), !data.isEmpty else { return nil }
            budget?.bytes -= data.count
            var body = data[...]
            var next = begin
            if begin > 0 {
                // From the first whole line; the piece before it is read again with the next chunk.
                if let nl = body.firstIndex(of: 0x0A) {
                    next = begin + UInt64(body.distance(from: body.startIndex, to: nl) + 1)
                    body = body[body.index(after: nl)...]
                } else {
                    body = body[body.endIndex...]   // one line longer than a chunk: an image, not text
                }
            }
            if let hit = newestHit(body, needle: needle, query: query, text: text) { return hit }
            end = next > begin && next < end ? next : begin
        }
        return nil
    }

    /// The newest line in `body` whose raw bytes hold `needle` and whose text has `query`.
    private static func newestHit(_ body: Data, needle: [UInt8], query: String, text: ([String: Any]) -> String?) -> String? {
        let hits = body.withUnsafeBytes { foldedMatches($0, needle) }
        var below = Int.max
        for at in hits.reversed() where at < below {
            let pos = body.startIndex + at
            let start = body[..<pos].lastIndex(of: 0x0A).map { body.index(after: $0) } ?? body.startIndex
            let end = body[pos...].firstIndex(of: 0x0A) ?? body.endIndex
            below = start - body.startIndex   // other hits in this line are done with it
            guard let obj = (try? JSONSerialization.jsonObject(with: body[start..<end])) as? [String: Any],
                  let t = text(obj), let hit = snippet(t, query) else { continue }
            return hit
        }
        return nil
    }

    /// Where `needle` (lower case) occurs in `buf`, ASCII letters matched in either case.
    static func foldedMatches(_ buf: UnsafeRawBufferPointer, _ needle: [UInt8]) -> [Int] {
        let n = needle.count, m = buf.count
        guard n > 0, m >= n else { return [] }
        @inline(__always) func fold(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b | 0x20 : b }
        var out: [Int] = []
        let first = needle[0]
        var i = 0
        while i <= m - n {
            if fold(buf[i]) == first {
                var k = 1
                while k < n, fold(buf[i + k]) == needle[k] { k += 1 }
                if k == n { out.append(i); i += n; continue }
            }
            i += 1
        }
        return out
    }

    static func claude(_ places: [TranscriptLocations.Place], roots: [String], query: String?,
                       budget: SearchBudget? = nil) -> [TranscriptSummary] {
        claudeFiles(places, roots: roots).compactMap { claudeSummary($0, query: query, budget: budget) }
    }

    /// One conversation's summary, looked up on its own instead of listing everything. Nil when it
    /// isn't there or doesn't belong to the project at `root`.
    static func find(_ loc: TranscriptLocations, root: String, harnessID: String, conversationID id: String) -> TranscriptSummary? {
        let rs = roots(root)
        switch harnessID {
        case "claude":
            guard let f = claudePath(loc.claude, conversationID: id) else { return nil }
            let folder = ((f.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            guard rs.map(claudeFolder).contains(where: { folder == $0 || folder.hasPrefix($0 + "--joiner-worktrees-") }) else { return nil }
            let attrs = try? FileManager.default.attributesOfItem(atPath: f.path)
            return claudeSummary(ClaudeFile(path: f.path, accountID: f.place.accountID,
                                            modified: (attrs?[.modificationDate] as? Date) ?? .distantPast,
                                            size: (attrs?[.size] as? NSNumber)?.uint64Value ?? 0), query: nil)
        case "codex": return codex(loc.codex, roots: rs, query: nil).first { $0.conversationID == id }
        case "opencode": return opencode(loc.opencode, roots: rs, query: nil).first { $0.conversationID == id }
        case "pi": return pi(loc.pi, roots: rs, query: nil).first { $0.conversationID == id }
        default: return nil
        }
    }

    /// The transcript file for a Claude conversation id, and the account dir it was found under.
    static func claudePath(_ places: [TranscriptLocations.Place], conversationID id: String) -> (path: String, place: TranscriptLocations.Place)? {
        guard safeID(id) else { return nil }
        let fm = FileManager.default
        for place in places {
            let projects = expand(place.path) + "/projects"
            for d in (try? fm.contentsOfDirectory(atPath: projects)) ?? [] {
                let p = "\(projects)/\(d)/\(id).jsonl"
                if fm.fileExists(atPath: p) { return (p, place) }
            }
        }
        return nil
    }

    /// Where a Codex thread is kept: the history database of the first home that has it, else a
    /// rollout file (the older format).
    enum CodexStore: Equatable { case database(String), rollout(String) }

    static func codexStore(_ places: [TranscriptLocations.Place], threadID: String) -> CodexStore? {
        guard safeID(threadID) else { return nil }
        for p in places {
            if let db = CodexHistory.databasePath(home: expand(p.path)), CodexHistory.hasThread(db: db, threadID: threadID) {
                return .database(db)
            }
        }
        for p in places {
            if let f = Daemon.codexRolloutPath(home: expand(p.path), conversationID: threadID) { return .rollout(f) }
        }
        return nil
    }

    /// Prompts of a Claude conversation, oldest first, with whether Claude kept file backups for each.
    static func claudeCheckpoints(_ path: String) -> [TranscriptCheckpoint] {
        var prompts: [(String, String, Date)] = []
        var snapshots = Set<String>()
        let size = fileSize(path)
        guard let data = readRange(path, from: 0, count: Int(min(size, UInt64(searchBytes)))) else { return [] }
        for line in lines(data, dropFirstPartial: false, dropLastPartial: false) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            switch obj["type"] as? String {
            case "file-history-snapshot": if let m = obj["messageId"] as? String { snapshots.insert(m) }
            case "file-history-delta": if let m = obj["snapshotMessageId"] as? String { snapshots.insert(m) }
            case "user":
                if let uuid = obj["uuid"] as? String, let p = claudePrompt(obj) {
                    prompts.append((uuid, oneLine(p, max: 140), date(obj["timestamp"]) ?? .distantPast))
                }
            default: break
            }
        }
        return prompts.map { TranscriptCheckpoint(id: $0.0, text: $0.1, at: $0.2, hasFileSnapshot: snapshots.contains($0.0)) }
    }

    /// Copies a Claude conversation into `destDir` under `newID`, keeping only the lines before the
    /// prompt `cutBefore` (all of it when nil). `sessionId` fields are rewritten to the new id so Claude
    /// resumes the copy as its own conversation. Returns the new file's path.
    static func copyClaude(_ path: String, to destDir: String, newID: String, cutBefore: String?, oldID: String) throws -> String {
        guard safeID(newID), safeID(oldID) else { throw CocoaError(.fileWriteInvalidFileName) }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var out = Data()
        var found = cutBefore == nil
        let marker = cutBefore.map { Data("\"uuid\":\"\($0)\"".utf8) }
        let oldField = Data("\"sessionId\":\"\(oldID)\"".utf8), newField = Data("\"sessionId\":\"\(newID)\"".utf8)
        for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            var line = Data(raw)
            if let marker, line.range(of: marker) != nil,
               let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
               obj["type"] as? String == "user", obj["uuid"] as? String == cutBefore {
                found = true
                break
            }
            while let r = line.range(of: oldField) { line.replaceSubrange(r, with: newField) }
            out.append(line); out.append(0x0A)
        }
        guard found else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
        let dest = destDir + "/" + newID + ".jsonl"
        guard !FileManager.default.fileExists(atPath: dest) else { throw CocoaError(.fileWriteFileExists) }
        try out.write(to: URL(fileURLWithPath: dest), options: .withoutOverwriting)
        chmod(dest, 0o600)
        return dest
    }

    // MARK: SQLite

    final class DB {
        private var h: OpaquePointer?
        init?(_ path: String) {
            guard FileManager.default.fileExists(atPath: path),
                  sqlite3_open_v2(path, &h, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(h); return nil }
            sqlite3_busy_timeout(h, 250)
        }
        deinit { sqlite3_close(h) }
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        enum Value { case text(String), int(Int64) }

        func rows(_ sql: String, _ args: [Value], limit: Int = 5000, _ row: (OpaquePointer) -> Void) {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            for (i, a) in args.enumerated() {
                switch a {
                case .text(let s): sqlite3_bind_text(stmt, Int32(i + 1), s, -1, Self.transient)
                case .int(let v): sqlite3_bind_int64(stmt, Int32(i + 1), v)
                }
            }
            var n = 0
            while n < limit, sqlite3_step(stmt) == SQLITE_ROW { row(stmt); n += 1 }
        }

        static func text(_ s: OpaquePointer, _ i: Int32) -> String {
            sqlite3_column_text(s, i).map { String(cString: $0) } ?? ""
        }
        static func int(_ s: OpaquePointer, _ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
    }

    static func likeEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    static func ms(_ v: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(v) / 1000) }

    // MARK: Codex

    static func codexStatePath(home: String) -> String? {
        let base = expand(home)
        let best = ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []).compactMap { n -> (Int, String)? in
            guard n.hasPrefix("state_"), n.hasSuffix(".sqlite"), let v = Int(n.dropFirst(6).dropLast(7)) else { return nil }
            return (v, n)
        }.max { $0.0 < $1.0 }
        return best.map { base + "/" + $0.1 }
    }

    static func codex(_ places: [TranscriptLocations.Place], roots: [String], query: String?) -> [TranscriptSummary] {
        var out: [TranscriptSummary] = []
        for place in places {
            guard let path = codexStatePath(home: place.path), let db = DB(path) else { continue }
            var found: [TranscriptSummary] = []
            for r in roots {
                db.rows("""
                    SELECT id, title, cwd, COALESCE(created_at_ms, created_at * 1000), COALESCE(updated_at_ms, updated_at * 1000),
                           first_user_message
                    FROM threads WHERE archived = 0 AND source NOT LIKE '{%' AND (cwd = ?1 OR cwd LIKE ?2 ESCAPE '\\')
                    ORDER BY 5 DESC LIMIT ?3
                    """, [.text(r), .text(likeEscape(r + "/.joiner/worktrees/") + "%"), .int(Int64(maxResults))]) { s in
                    let id = DB.text(s, 0), first = DB.text(s, 5)
                    guard safeID(id) else { return }
                    let title = DB.text(s, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                    found.append(TranscriptSummary(id: "codex:" + id, harnessID: "codex", accountID: place.accountID, conversationID: id,
                                                   title: title.isEmpty ? (first.isEmpty ? "Untitled conversation" : oneLine(first)) : oneLine(title),
                                                   cwd: DB.text(s, 2), startedAt: ms(DB.int(s, 3)), updatedAt: ms(DB.int(s, 4)),
                                                   snippet: first, canResume: true))
                }
            }
            if let q = query {
                let hits = codexSearch(home: place.path, ids: found.map(\.conversationID), query: q)
                found = found.compactMap { t in
                    var t = t
                    if let s = snippet(t.title, q) ?? (t.snippet.flatMap { snippet($0, q) }) ?? hits[t.conversationID] {
                        t.snippet = s; return t
                    }
                    return nil
                }
            } else {
                for i in found.indices { found[i].snippet = nil }
            }
            out += found
        }
        return out
    }

    /// First matching user or agent message per thread, from the history database.
    static func codexSearch(home: String, ids: [String], query: String) -> [String: String] {
        guard !ids.isEmpty, let path = CodexHistory.databasePath(home: expand(home)), let db = DB(path) else { return [:] }
        var out: [String: String] = [:]
        // Only this project's threads, in SQL, so other projects' hits can't use up the limit.
        let marks = (0..<ids.count).map { "?\($0 + 2)" }.joined(separator: ", ")
        db.rows("""
            SELECT thread_id, item_json FROM thread_items
            WHERE thread_id IN (\(marks)) AND item_type IN ('userMessage', 'agentMessage') AND item_json LIKE ?1 ESCAPE '\\'
            LIMIT 2000
            """, [.text("%" + likeEscape(query) + "%")] + ids.map { .text($0) }) { s in
            let tid = DB.text(s, 0)
            guard out[tid] == nil,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(DB.text(s, 1).utf8))) as? [String: Any],
                  let turn = CodexThreadItems.turn(obj, ordinal: 0, at: .now)?.turn, let hit = snippet(turn.text, query) else { return }
            out[tid] = hit
        }
        return out
    }

    // MARK: OpenCode

    static func opencode(_ places: [TranscriptLocations.Place], roots: [String], query: String?) -> [TranscriptSummary] {
        var out: [TranscriptSummary] = []
        for place in places {
            guard let db = DB(expand(place.path)) else { continue }
            var found: [TranscriptSummary] = []
            for r in roots {
                db.rows("""
                    SELECT id, title, directory, time_created, time_updated,
                           (SELECT count(*) FROM message m WHERE m.session_id = session.id)
                    FROM session WHERE parent_id IS NULL AND time_archived IS NULL
                      AND (directory = ?1 OR directory LIKE ?2 ESCAPE '\\')
                    ORDER BY time_updated DESC LIMIT ?3
                    """, [.text(r), .text(likeEscape(r + "/.joiner/worktrees/") + "%"), .int(Int64(maxResults))]) { s in
                    let id = DB.text(s, 0)
                    guard safeID(id) else { return }
                    let title = DB.text(s, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                    found.append(TranscriptSummary(id: "opencode:" + id, harnessID: "opencode", accountID: place.accountID, conversationID: id,
                                                   title: title.isEmpty ? "Untitled conversation" : oneLine(title), cwd: DB.text(s, 2),
                                                   startedAt: ms(DB.int(s, 3)), updatedAt: ms(DB.int(s, 4)),
                                                   messageCount: Int(DB.int(s, 5)), canResume: true))
                }
            }
            if let q = query {
                var hits: [String: String] = [:]
                let wanted = Set(found.map(\.conversationID))
                db.rows("""
                    SELECT session_id, data FROM part WHERE json_extract(data, '$.type') = 'text' AND data LIKE ?1 ESCAPE '\\' LIMIT 2000
                    """, [.text("%" + likeEscape(q) + "%")]) { s in
                    let sid = DB.text(s, 0)
                    guard wanted.contains(sid), hits[sid] == nil,
                          let obj = (try? JSONSerialization.jsonObject(with: Data(DB.text(s, 1).utf8))) as? [String: Any],
                          let text = obj["text"] as? String, let hit = snippet(text, q) else { return }
                    hits[sid] = hit
                }
                found = found.compactMap { t in
                    var t = t
                    guard let s = snippet(t.title, q) ?? hits[t.conversationID] else { return nil }
                    t.snippet = s; return t
                }
            }
            out += found
        }
        return out
    }

    static func opencodeTurns(_ places: [TranscriptLocations.Place], sessionID: String) -> [ReadableTurn]? {
        guard safeID(sessionID) else { return nil }
        for place in places {
            guard let db = DB(expand(place.path)) else { continue }
            // Newest messages first, so the row limit drops the oldest of a long session, not the newest.
            var infos: [[String: Any]] = []
            var parts: [[[String: Any]]] = []
            var index: [String: Int] = [:]
            db.rows("""
                SELECT m.id, m.data, m.time_created, p.id, p.data FROM message m LEFT JOIN part p ON p.message_id = m.id
                WHERE m.session_id = ?1 ORDER BY m.time_created DESC, m.id DESC, p.id ASC
                """, [.text(sessionID)], limit: 50_000) { s in
                let mid = DB.text(s, 0)
                if index[mid] == nil {
                    var info = ((try? JSONSerialization.jsonObject(with: Data(DB.text(s, 1).utf8))) as? [String: Any]) ?? [:]
                    info["id"] = mid
                    if info["time"] == nil { info["time"] = ["created": Double(DB.int(s, 2))] }
                    index[mid] = infos.count
                    infos.append(info)
                    parts.append([])
                }
                let pid = DB.text(s, 3)
                guard !pid.isEmpty, let i = index[mid],
                      var part = (try? JSONSerialization.jsonObject(with: Data(DB.text(s, 4).utf8))) as? [String: Any] else { return }
                part["id"] = pid
                parts[i].append(part)
            }
            if !infos.isEmpty {
                let messages: [[String: Any]] = zip(infos, parts).reversed().map { ["info": $0.0, "parts": $0.1] }
                return OpenCodeDBTurns.turns(messages)
            }
        }
        return nil
    }

    // MARK: Pi

    static func piFiles(_ places: [TranscriptLocations.Place]) -> [(path: String, place: TranscriptLocations.Place, modified: Date)] {
        let fm = FileManager.default
        var out: [(String, TranscriptLocations.Place, Date)] = []
        for place in places {
            let base = expand(place.path) + "/sessions"
            for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
                let dir = base + "/" + d
                for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
                    let p = dir + "/" + f
                    out.append((p, place, (try? fm.attributesOfItem(atPath: p)[.modificationDate] as? Date) ?? .distantPast))
                }
            }
        }
        return Array(out.sorted { $0.2 > $1.2 }.prefix(maxResults * 2))
    }

    static func pi(_ places: [TranscriptLocations.Place], roots: [String], query: String?,
                   budget: SearchBudget? = nil) -> [TranscriptSummary] {
        var out: [TranscriptSummary] = []
        for f in piFiles(places) {
            let size = fileSize(f.path)
            guard var s = cachedSummary(f.path, modified: f.modified, size: size, make: { piBase(f.path, place: f.place, modified: f.modified, size: size) }),
                  let cwd = s.cwd, matches(cwd: cwd, roots: roots) else { continue }
            if let q = query {
                if let hit = snippet(s.title, q) ?? piSearch(f.path, q, size: size, budget: budget) { s.snippet = hit } else { continue }
            }
            out.append(s)
        }
        return out
    }

    /// What a Pi session file's header and head say.
    static func piBase(_ path: String, place: TranscriptLocations.Place, modified: Date, size: UInt64) -> TranscriptSummary? {
        let head = readRange(path, from: 0, count: headBytes) ?? Data()
        let lines = Self.lines(head, dropFirstPartial: false, dropLastPartial: size > UInt64(headBytes))
        guard let first = lines.first, let header = (try? JSONSerialization.jsonObject(with: first)) as? [String: Any],
              header["type"] as? String == "session", let cwd = header["cwd"] as? String else { return nil }
        var prompt: String?, count = 0
        for line in lines.dropFirst() {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], obj["type"] as? String == "message",
                  let m = obj["message"] as? [String: Any] else { continue }
            count += 1
            if prompt == nil, m["role"] as? String == "user" {
                let c = m["content"]
                let t = (c as? String) ?? PiTurnParser.texts(c)
                if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { prompt = t }
            }
        }
        return TranscriptSummary(id: "pi:" + path, harnessID: "pi", accountID: place.accountID, conversationID: path,
                                 title: prompt.map { oneLine($0) } ?? "Untitled conversation", cwd: cwd,
                                 startedAt: date(header["timestamp"]), updatedAt: modified, messageCount: count,
                                 canResume: false)
    }

    static func piSearch(_ path: String, _ q: String, size: UInt64? = nil, budget: SearchBudget? = nil) -> String? {
        searchLines(path, size: size ?? fileSize(path), query: q, budget: budget) { obj in
            guard let m = obj["message"] as? [String: Any] else { return nil }
            let c = m["content"]
            return (c as? String) ?? PiTurnParser.texts(c)
        }
    }

    /// A Pi path from a client is only read when it is a session file under a known Pi dir.
    static func piPathAllowed(_ path: String, _ places: [TranscriptLocations.Place]) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        guard p == path, p.hasSuffix(".jsonl"), !p.split(separator: "/").contains("..") else { return false }
        return places.contains { p.hasPrefix(URL(fileURLWithPath: expand($0.path)).standardizedFileURL.path + "/sessions/") }
    }
}

/// OpenCode `message` and `part` rows (same shapes as its HTTP API) to readable turns. A smaller copy
/// of JoinerHarness's `OpenCodeTurns`, which DaemonKit can't import.
enum OpenCodeDBTurns {
    static func turns(_ messages: [[String: Any]]) -> [ReadableTurn] {
        var out: [ReadableTurn] = []
        for m in messages {
            guard let info = m["info"] as? [String: Any], let mid = info["id"] as? String else { continue }
            let role = info["role"] as? String
            let at = ((info["time"] as? [String: Any])?["created"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            for (i, part) in ((m["parts"] as? [[String: Any]]) ?? []).enumerated() {
                let pid = (part["id"] as? String) ?? "\(mid)#\(i)"
                switch part["type"] as? String {
                case "text":
                    guard part["synthetic"] as? Bool != true,
                          let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                    if role == "user" {
                        out.append(ReadableTurn(id: pid, kind: .owner, text: text, at: at))
                    } else if let last = out.last, last.kind == .agent {
                        out[out.count - 1].text += "\n\n" + text
                    } else {
                        out.append(ReadableTurn(id: pid, kind: .agent, text: text, at: at))
                    }
                case "tool":
                    guard let tool = part["tool"] as? String else { continue }
                    let state = part["state"] as? [String: Any]
                    let input = state?["input"] as? [String: Any] ?? [:]
                    let failed = state?["status"] as? String == "error"
                    var call = ReadableToolCall()
                    call.input = ((input["command"] as? String) ?? (input["pattern"] as? String) ?? (input["url"] as? String))
                        .map { String($0.prefix(2000)) }
                    call.path = (input["filePath"] as? String) ?? (input["path"] as? String)
                    if tool != "read", let o = state?["output"] as? String, !o.isEmpty {
                        call.output = String(o.prefix(3000)); call.truncated = o.count > 3000 ? true : nil
                    }
                    out.append(ReadableTurn(id: (part["callID"] as? String) ?? pid, kind: .tool, text: line(tool, input, failed: failed),
                                            detail: failed ? (state?["error"] as? String).map { String($0.prefix(400)) } : nil,
                                            failed: failed, at: at, tool: ReadableToolName.canonical(tool), call: call))
                case "reasoning":
                    guard let text = part["text"] as? String,
                          let t = ReadableThinking.turn(id: pid, text: text, at: at) else { continue }
                    out.append(t)
                default: continue
                }
            }
        }
        return out
    }

    static func line(_ tool: String, _ input: [String: Any], failed: Bool) -> String {
        func path(_ k: String) -> String {
            let p = (input[k] as? String) ?? (input["path"] as? String) ?? ""
            let parts = p.split(separator: "/")
            return parts.isEmpty ? "file" : parts.suffix(2).joined(separator: "/")
        }
        var s: String
        switch tool {
        case "bash": s = "Ran " + TranscriptCatalog.oneLine((input["command"] as? String) ?? "", max: 60)
        case "read": s = "Read " + path("filePath")
        case "edit", "write", "patch", "multiedit": s = "Edited " + path("filePath")
        case "glob", "grep", "list": s = "Searched " + TranscriptCatalog.oneLine((input["pattern"] as? String) ?? "", max: 60)
        case "webfetch", "websearch": s = "Searched the web"
        case "task": s = "Ran a subagent"
        case "todowrite", "todoread": s = "Updated the plan"
        default: s = "Used \(tool)"
        }
        return failed ? s + ", failed" : s
    }
}
