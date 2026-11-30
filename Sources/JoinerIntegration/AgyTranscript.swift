import Foundation
import SQLite3
import Synchronization
import JoinerProtocol
import JoinerDaemonKit

/// Best-effort turns from an Antigravity conversation (`~/.gemini/antigravity-cli/conversations/<id>.db`).
/// Steps are protobuf with no published schema; the field numbers below were read off agy's own files
/// (checked 2026-10-29). Anything unrecognized is skipped, so a schema change shows fewer turns, never
/// wrong ones.
enum AgyTranscript {
    /// Step types seen so far.
    enum StepType: Int32 {
        case userInput = 14       // payload 19.2: the prompt
        case modelTurn = 15       // payload 20.1: reply (markdown), 20.3: thinking
        case message = 101        // payload 114.2.10.1: a message from the parent agent or a peer
        case toolCall = 132       // payload 5.4.2: tool name, 5.4.3: JSON arguments, 140.1: summary
    }

    static func path(conversationID: String, directory: String = AgySubagentWatcher.directory) -> String? {
        let safe = conversationID.filter { $0.isHexDigit || $0 == "-" }
        guard !safe.isEmpty, safe == conversationID else { return nil }
        return "\(directory)/conversations/\(safe).db"
    }

    /// Past top-level conversations whose workspace folder is one of `roots` (or a JoinerCode worktree
    /// under one), newest first, from agy's summary database. Subagent rows (those with a parent) are
    /// skipped. Read-only; empty when the database is missing.
    static func summaries(roots: [String], directory: String = AgySubagentWatcher.directory, limit: Int = 300) -> [TranscriptSummary] {
        var db: OpaquePointer?
        let dbPath = directory + "/conversation_summaries.db"
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        var opened = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        if !opened {
            sqlite3_close(db); db = nil
            opened = sqlite3_open_v2("file:\(dbPath)?mode=ro&immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        }
        guard opened, let db else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        let sql = """
        SELECT conversation_id, title, preview, step_count, CAST(strftime('%s', last_modified_time) AS INTEGER), workspace_uris
        FROM conversation_summaries WHERE parent_conversation_id = '' AND step_count > 0
        ORDER BY last_modified_time DESC LIMIT 2000
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        var out: [TranscriptSummary] = []
        while out.count < limit, sqlite3_step(stmt) == SQLITE_ROW {
            let id = text(0)
            guard path(conversationID: id) != nil else { continue }
            let folders = workspaceFolders(text(5))
            guard let cwd = folders.first(where: { f in roots.contains { f == $0 || f.hasPrefix($0 + "/.joiner/worktrees/") } }) else { continue }
            let title = [text(1), text(2)].first { !$0.isEmpty } ?? "Untitled conversation"
            let updated = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 4)))
            out.append(TranscriptSummary(id: "agy:" + id, harnessID: "agy", conversationID: id,
                                         title: String(title.split(whereSeparator: \.isNewline).first ?? "").prefix(90).description,
                                         cwd: cwd, updatedAt: updated, messageCount: Int(sqlite3_column_int(stmt, 3)),
                                         canResume: true))
        }
        return out
    }

    /// Folders in a `workspace_uris` JSON array of `file://` URIs.
    static func workspaceFolders(_ json: String) -> [String] {
        guard let uris = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String] else { return [] }
        return uris.compactMap { u in
            guard let url = URL(string: u), url.isFileURL else { return nil }
            return url.standardizedFileURL.path
        }
    }

    /// Steps read on a first look at a conversation; older ones come in as a reader pages back.
    static let firstSteps = 400
    /// Newest steps read again on every refetch: agy rewrites a step while it runs (a tool call gets its
    /// summary, a reply grows).
    static let rereadSteps = 8
    /// New steps read per refetch; more than this starts over from the newest `firstSteps`.
    static let newStepsLimit = 2000

    /// The steps read so far of each conversation looked at lately, so a refetch reads only what is new.
    private struct Held: Sendable {
        var steps: [Int: [ReadableTurn]] = [:]
        var newest = -1
        var used = Date()
        var turns: [ReadableTurn] { steps.keys.sorted().flatMap { steps[$0] ?? [] } }
    }
    private static let held = Mutex<[String: Held]>([:])
    static let heldLimit = 4

    /// The newest `firstSteps` steps as turns, oldest first, then on each call only the steps written
    /// since (and the last few again). A reader pages further back with `earlier`.
    static func turns(dbPath: String) -> [ReadableTurn] {
        let known = held.withLock { $0[dbPath].map { (newest: $0.newest, count: $0.steps.count) } }
        if let known, known.newest >= 0 {
            let from = known.newest - rereadSteps
            guard let rows = steps(dbPath: dbPath, sql: "SELECT idx, step_type, status, metadata, step_payload FROM steps WHERE idx > ?1 ORDER BY idx ASC LIMIT ?2",
                                   binds: [Int64(from), Int64(newStepsLimit)]) else { return [] }
            // The database was replaced or cut back, or a big jump: read it again from the newest.
            if rows.isEmpty || rows.count >= newStepsLimit || !rows.contains(where: { $0.idx == known.newest }) {
                held.withLock { $0[dbPath] = nil }
                return turns(dbPath: dbPath)
            }
            return held.withLock { all -> [ReadableTurn] in
                var h = all[dbPath] ?? Held()
                for r in rows { h.steps[r.idx] = r.turns }
                h.newest = max(h.newest, rows.last?.idx ?? h.newest)
                h.used = Date()
                all[dbPath] = h
                return h.turns
            }
        }
        guard let rows = steps(dbPath: dbPath, sql: "SELECT idx, step_type, status, metadata, step_payload FROM steps ORDER BY idx DESC LIMIT ?1",
                               binds: [Int64(firstSteps)]) else { return [] }
        var fresh = Held()
        for r in rows { fresh.steps[r.idx] = r.turns }
        fresh.newest = rows.map(\.idx).max() ?? -1
        let made = fresh
        held.withLock { all in
            if all[dbPath] == nil, all.count >= heldLimit, let oldest = all.min(by: { $0.value.used < $1.value.used })?.key {
                all[oldest] = nil
            }
            all[dbPath] = made
        }
        return made.turns
    }

    /// Up to `limit` steps before the step turn `turnID` came from, as turns, oldest first, with whether
    /// older steps exist. Read straight from the database, nothing kept. Nil for an id that isn't agy's.
    static func earlier(dbPath: String, before turnID: String, limit: Int) -> ReadableTurnsPage? {
        guard let idx = stepIndex(turnID) else { return nil }
        // The step itself too: a reply's thought ("agy-12-t") comes before the reply ("agy-12").
        guard let rows = steps(dbPath: dbPath, sql: "SELECT idx, step_type, status, metadata, step_payload FROM steps WHERE idx <= ?1 ORDER BY idx DESC LIMIT ?2",
                               binds: [Int64(idx), Int64(limit + 2)]) else { return nil }
        let older = rows.filter { $0.idx < idx }
        let more = older.count > limit
        var turns = older.prefix(limit).sorted { $0.idx < $1.idx }.flatMap(\.turns)
        if let own = rows.first(where: { $0.idx == idx }) { turns += own.turns.prefix { $0.id != turnID } }
        return ReadableTurnsPage(available: true, turns: turns, hasEarlier: more)
    }

    /// Every step as turns, for a search. Nothing kept.
    static func allTurns(dbPath: String) -> [ReadableTurn]? {
        steps(dbPath: dbPath, sql: "SELECT idx, step_type, status, metadata, step_payload FROM steps ORDER BY idx ASC", binds: [])?
            .flatMap(\.turns)
    }

    /// "agy-12" and "agy-12-t" come from step 12.
    static func stepIndex(_ turnID: String) -> Int? {
        guard turnID.hasPrefix("agy-") else { return nil }
        var rest = turnID.dropFirst(4)
        if rest.hasSuffix("-t") { rest = rest.dropLast(2) }
        return Int(rest)
    }

    /// Steps of a query as turns, in the query's order. Nil when the database can't be opened.
    private static func steps(dbPath: String, sql: String, binds: [Int64]) -> [(idx: Int, turns: [ReadableTurn])]? {
        // agy's conversation files often refuse a plain read-only open (SQLITE_CANTOPEN while agy has
        // them). A snapshot read (immutable) works and never writes; a step written mid-read is at
        // worst missing until the next refetch, which is fine for a best-effort transcript.
        var db: OpaquePointer?
        var stmt: OpaquePointer?
        for (path, flags) in [(dbPath, SQLITE_OPEN_READONLY),
                              ("file:\(dbPath)?mode=ro&immutable=1", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)] {
            if sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK {
                sqlite3_busy_timeout(db, 200)
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK { break }
            }
            sqlite3_close(db); db = nil
        }
        guard let db, let stmt else { return nil }
        defer { sqlite3_close(db) }
        defer { sqlite3_finalize(stmt) }
        for (i, v) in binds.enumerated() { sqlite3_bind_int64(stmt, Int32(i + 1), v) }
        func blob(_ i: Int32) -> Data {
            guard let p = sqlite3_column_blob(stmt, i) else { return Data() }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, i)))
        }
        var out: [(idx: Int, turns: [ReadableTurn])] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idx = Int(sqlite3_column_int64(stmt, 0))
            let made = StepType(rawValue: sqlite3_column_int(stmt, 1))
                .map { turns(idx: idx, type: $0, metadata: blob(3), payload: blob(4)) } ?? []
            out.append((idx, made))
        }
        return out
    }

    /// Turns for one step. Pure, for tests.
    static func turns(idx: Int, type: StepType, metadata: Data, payload: Data) -> [ReadableTurn] {
        let msg = Proto(payload)
        let at = Proto(metadata).varint([1, 1]).map { Date(timeIntervalSince1970: Double($0)) } ?? .distantPast
        let id = "agy-\(idx)"
        switch type {
        case .userInput:
            guard let text = msg.string([19, 2]) ?? msg.string([19, 3, 1]), !text.isEmpty else { return [] }
            return [ReadableTurn(id: id, kind: .owner, text: text, at: at)]
        case .message:
            guard let text = msg.string([114, 2, 10, 1]), !text.isEmpty else { return [] }
            let from = msg.string([114, 2, 1])
            return [ReadableTurn(id: id, kind: .owner, text: from.map { "**\($0)**\n\n\(text)" } ?? text, at: at)]
        case .modelTurn:
            var out: [ReadableTurn] = []
            if let thought = msg.string([20, 3]), !thought.isEmpty {
                out.append(ReadableTurn(id: id + "-t", kind: .tool, text: "Thought", at: at, tool: "Thinking",
                                        call: ReadableToolCall(output: String(thought.prefix(6000)))))
            }
            if let reply = msg.string([20, 1]), !reply.isEmpty {
                out.append(ReadableTurn(id: id, kind: .agent, text: reply, at: at))
            }
            return out
        case .toolCall:
            guard let name = msg.string([5, 4, 2]), !name.isEmpty else { return [] }
            let args = msg.string([5, 4, 3])
            var call = ReadableToolCall(input: args.map { $0.count > 2000 ? String($0.prefix(2000)) + "…" : $0 })
            call.summary = summary(msg.all([140, 1]))
            return [ReadableTurn(id: id, kind: .tool, text: call.summary ?? name, at: at, tool: name, call: call)]
        }
    }

    /// Field 140.1 is a repeated key/value entry ({1: "toolSummary", 2: "Generate waiting woman image"}).
    /// The summary reads best; the in-progress action ("Generating image") is the fallback.
    static func summary(_ entries: [Data]) -> String? {
        var byKey: [String: String] = [:]
        for e in entries {
            let p = Proto(e)
            guard let key = p.string([1]), let value = p.string([2]), !value.isEmpty else { continue }
            byKey[key] = value
        }
        return byKey["toolSummary"] ?? byKey["toolAction"]
    }
}

/// A minimal protobuf reader: walks length-delimited fields by number. No schema, no allocation
/// beyond the slices it returns.
struct Proto {
    let data: Data
    init(_ data: Data) { self.data = data }

    enum Value { case varint(UInt64), bytes(Data) }

    /// Top-level fields in order, or nil when the bytes aren't a well-formed message.
    func fields() -> [(Int, Value)]? {
        var out: [(Int, Value)] = []
        var i = data.startIndex
        func varint() -> UInt64? {
            var r: UInt64 = 0, shift: UInt64 = 0
            while i < data.endIndex, shift < 64 {
                let b = data[i]; i += 1
                r |= UInt64(b & 0x7F) << shift
                if b < 0x80 { return r }
                shift += 7
            }
            return nil
        }
        while i < data.endIndex {
            guard let key = varint() else { return nil }
            let field = Int(key >> 3)
            guard field > 0 else { return nil }
            switch key & 7 {
            case 0: guard let v = varint() else { return nil }; out.append((field, .varint(v)))
            case 1: guard data.endIndex - i >= 8 else { return nil }; i += 8
            case 5: guard data.endIndex - i >= 4 else { return nil }; i += 4
            case 2:
                guard let n = varint(), n <= UInt64(data.endIndex - i) else { return nil }
                out.append((field, .bytes(data[i..<(i + Int(n))])))
                i += Int(n)
            default: return nil
            }
        }
        return out
    }

    /// Every byte value at `path` (field numbers from the root).
    func all(_ path: [Int]) -> [Data] {
        guard let first = path.first, let fields = fields() else { return [] }
        let hits = fields.compactMap { f, v -> Data? in
            guard f == first, case .bytes(let d) = v else { return nil }
            return d
        }
        if path.count == 1 { return hits }
        return hits.flatMap { Proto(Data($0)).all(Array(path.dropFirst())) }
    }

    func string(_ path: [Int]) -> String? { strings(path).first }

    func strings(_ path: [Int]) -> [String] {
        all(path).compactMap { String(data: $0, encoding: .utf8) }
    }

    func varint(_ path: [Int]) -> UInt64? {
        guard let last = path.last else { return nil }
        let parents = path.count == 1 ? [data] : all(Array(path.dropLast()))
        for p in parents {
            for (f, v) in Proto(Data(p)).fields() ?? [] where f == last {
                if case .varint(let x) = v { return x }
            }
        }
        return nil
    }
}

/// agy's conversations page back past the steps `turns(dbPath:)` serves, and search reads them all.
extension HarnessSessionLauncher: ReadableHistoryProvider {
    public func readableEarlier(session: Session, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage? {
        guard session.harnessID == "agy", let path = AgyTranscript.path(conversationID: conversationID, directory: agyFolder(session)) else { return nil }
        return AgyTranscript.earlier(dbPath: path, before: turnID, limit: limit)
    }

    public func readableAllTurns(session: Session, conversationID: String) -> [ReadableTurn]? {
        guard session.harnessID == "agy", let path = AgyTranscript.path(conversationID: conversationID, directory: agyFolder(session)) else { return nil }
        return AgyTranscript.allTurns(dbPath: path)
    }

    public func transcriptEarlier(harnessID: HarnessID, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage? {
        guard harnessID == "agy", let path = AgyTranscript.path(conversationID: conversationID) else { return nil }
        return AgyTranscript.earlier(dbPath: path, before: turnID, limit: limit)
    }

    public func transcriptAllTurns(harnessID: HarnessID, conversationID: String) -> [ReadableTurn]? {
        guard harnessID == "agy", let path = AgyTranscript.path(conversationID: conversationID) else { return nil }
        return AgyTranscript.allTurns(dbPath: path)
    }
}
