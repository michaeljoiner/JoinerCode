import Foundation
import Darwin
import JoinerProtocol

// Reads the new part of a Claude Code transcript for the usage ledger. Streams the file in 1 MB
// pieces from the saved offset and parses only assistant lines and compaction markers, so memory stays
// small however big the transcript is. A line longer than `maxLine` (pasted images) is skipped.
//
// Transcript lines read (Claude Code 2.1.x, checked 2026-11-11):
// - `{"type":"assistant","requestId":...,"timestamp":...,"message":{"id","model","usage":{input_tokens,
//   cache_creation_input_tokens, cache_creation:{ephemeral_5m_input_tokens, ephemeral_1h_input_tokens},
//   cache_read_input_tokens, output_tokens}}}`. One request streams as several lines with the same
//   requestId; the last carries the final usage. `model: "<synthetic>"` lines are local error notes.
// - `{"type":"system","subtype":"compact_boundary","timestamp":...}` after a compaction.
// Subagent transcripts live in `<session file without .jsonl>/subagents/*.jsonl`.

enum UsageTranscript {
    static let chunk = 1 << 20
    static let maxLine = 8 << 20

    /// What one line says, if anything the ledger wants.
    enum Line: Equatable {
        case request(UsageRequestLine)
        case compaction(Date)
    }

    private static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    static func date(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        return (try? iso.parse(s)) ?? (try? isoPlain.parse(s))
    }

    private static func int(_ v: Any?) -> Int {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return 0 }
        return max(n.intValue, 0)
    }

    private static let assistantMark = Array(#""assistant""#.utf8)
    private static let compactMark = Array("compact_boundary".utf8)

    static func contains(_ line: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = line.baseAddress, line.count >= needle.count else { return false }
        return needle.withUnsafeBytes { n in memmem(base, line.count, n.baseAddress, n.count) != nil }
    }

    /// Parses one line. Cheap byte checks first: most lines are tool results and user messages.
    static func parse(_ line: UnsafeRawBufferPointer) -> Line? {
        let assistant = contains(line, assistantMark)
        guard assistant || contains(line, compactMark), let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let type = obj["type"] as? String
        if type == "system", obj["subtype"] as? String == "compact_boundary" {
            return date(obj["timestamp"]).map { .compaction($0) }
        }
        guard type == "assistant", obj["isApiErrorMessage"] as? Bool != true,
              let msg = obj["message"] as? [String: Any], let usage = msg["usage"] as? [String: Any] else { return nil }
        let model = (msg["model"] as? String) ?? ""
        if model == "<synthetic>" { return nil }
        guard let key = (obj["requestId"] as? String) ?? (msg["id"] as? String) ?? (obj["uuid"] as? String), !key.isEmpty else { return nil }
        let written = int(usage["cache_creation_input_tokens"])
        var w5 = written, w1 = 0
        if let split = usage["cache_creation"] as? [String: Any],
           split["ephemeral_5m_input_tokens"] != nil || split["ephemeral_1h_input_tokens"] != nil {
            w5 = int(split["ephemeral_5m_input_tokens"]); w1 = int(split["ephemeral_1h_input_tokens"])
        } else if obj["promptCacheRequested"] as? String == "1h" {
            w5 = 0; w1 = written
        }
        let tokens = UsageTokens(requests: 1, input: int(usage["input_tokens"]), cacheWrite5m: w5, cacheWrite1h: w1,
                                 cacheRead: int(usage["cache_read_input_tokens"]), output: int(usage["output_tokens"]))
        return .request(UsageRequestLine(key: key, model: model, at: date(obj["timestamp"]), tokens: tokens))
    }

    struct ReadResult: Equatable {
        var lines = 0
        var requests = 0
        var skippedLongLines = 0
        /// The file was shorter than the offset or a different file: it was read from the start.
        var restarted = false
        /// Stopped early (asked to, or past `maxBytes`): the cursor is at the last complete line handled
        /// and the rest is read next time.
        var more = false
        var changed: Bool { requests > 0 || restarted || more }
    }

    /// Reads `path` from its cursor in `ledger` (made when missing) and adds what it finds.
    /// The cursor ends at the last complete line, so a line being written is read next time.
    /// Between 1 MB pieces the read ends early when `shouldStop` says so or after about `maxBytes`.
    @discardableResult
    static func read(_ path: String, session: SessionID, subagent: Bool, into ledger: inout UsageLedger,
                     now: Date = Date(), maxBytes: UInt64 = .max, shouldStop: () -> Bool = { false }) -> ReadResult {
        var result = ReadResult()
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return result }
        let size = UInt64(max(st.st_size, 0)), inode = UInt64(st.st_ino)
        var cur = ledger.cursors[path] ?? UsageFileCursor(session: session, subagent: subagent, touched: now)
        if cur.inode != 0, cur.inode != inode || size < cur.offset {
            // Replaced or truncated: start over, but don't count again what was counted before.
            cur.replayBefore = cur.newest
            cur.offset = 0
            cur.recent = []
            result.restarted = true
        }
        cur.inode = inode
        ledger.cursors[path] = cur
        guard size > cur.offset else { return result }

        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return result }
        defer { close(fd) }
        var offset = cur.offset
        /// Bytes of a line that started in an earlier piece.
        var pending = [UInt8]()
        var skipping = false
        var buffer = [UInt8](repeating: 0, count: chunk)
        var readAt = offset
        func handle(_ raw: UnsafeRawBufferPointer) {
            result.lines += 1
            switch parse(raw) {
            case .request(let r)?:
                if ledger.add(r, path: path, now: now) { result.requests += 1 }
            case .compaction(let at)?:
                ledger.addCompaction(at: at, path: path, now: now)
            case nil: break
            }
        }
        let startedAt = readAt
        while readAt < size {
            if shouldStop() || readAt - startedAt >= maxBytes { result.more = true; break }
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, chunk, off_t(readAt)) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            buffer.withUnsafeBytes { raw in
                var start = 0
                while start < n {
                    let rest = UnsafeRawBufferPointer(rebasing: raw[start..<n])
                    guard let nl = rest.firstIndex(of: 0x0A) else {
                        // No line end in this piece: keep the bytes for the next one.
                        if !skipping {
                            pending.append(contentsOf: rest)
                            if pending.count > maxLine { pending = []; skipping = true }
                        }
                        start = n
                        break
                    }
                    let end = start + nl   // `rest` counts from 0; this is the index in `raw`
                    if skipping {
                        skipping = false
                        result.skippedLongLines += 1
                    } else if pending.isEmpty {
                        handle(UnsafeRawBufferPointer(rebasing: raw[start..<end]))
                    } else {
                        pending.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[start..<end]))
                        if pending.count > maxLine { result.skippedLongLines += 1 }
                        else { pending.withUnsafeBytes { handle($0) } }
                        pending = []
                    }
                    start = end + 1
                    offset = readAt + UInt64(start)
                }
            }
            readAt += UInt64(n)
        }
        // Offset is at the end of the last complete line; a partial line at the end is read next time.
        if var c = ledger.cursors[path] {
            c.offset = offset
            if offset > cur.offset { c.touched = now }
            ledger.cursors[path] = c
        }
        return result
    }

    /// Subagent transcripts that belong to a main transcript.
    static func subagentFiles(of mainPath: String) -> [String] {
        guard mainPath.hasSuffix(".jsonl") else { return [] }
        let dir = String(mainPath.dropLast(".jsonl".count)) + "/subagents"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        return names.filter { $0.hasSuffix(".jsonl") }.sorted().map { dir + "/" + $0 }
    }
}
