import Foundation
import Darwin
import JoinerProtocol

/// Search inside one conversation, over the whole transcript (`Command.searchConversation`). Runs off
/// the daemon queue, only when asked. A transcript file is read backwards a chunk at a time and each
/// chunk is parsed the way paging back parses it (`ReadableSource.readBack`), so hit ids are the ids a
/// reader gets when it pages there. A chunk whose bytes can't contain the query is skipped unparsed.
/// Bounded by hits (newest kept), bytes read and time.
enum ConversationSearch {
    static let chunkSize: UInt64 = 8 << 20
    static let byteBudget: UInt64 = 1 << 30
    static let timeBudget: TimeInterval = 20
    static let rowBudget = 300_000
    static let snippetBefore = 50
    static let snippetLength = 160

    struct Matcher: Sendable {
        let query: String
        /// Lowercased ASCII bytes every line holding the query in its JSON must contain, when the
        /// query has such a part; nil means no line can be skipped.
        let key: [UInt8]?

        init?(_ raw: String) {
            let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard q.count >= 2, q.count <= 500 else { return nil }
            query = q
            key = Self.prefilterKey(q)
        }

        /// The longest run of plain ASCII (JSON writes it as is, no escapes) of at least two bytes.
        /// Matching is case insensitive but not diacritic insensitive, so this can't skip a line that matches.
        static func prefilterKey(_ q: String) -> [UInt8]? {
            var best: [UInt8] = [], run: [UInt8] = []
            for b in q.utf8 {
                if b >= 0x20, b < 0x7F, b != UInt8(ascii: "\""), b != UInt8(ascii: "\\") {
                    run.append(lower(b))
                } else {
                    if run.count > best.count { best = run }
                    run = []
                }
            }
            if run.count > best.count { best = run }
            return best.count >= 2 ? best : nil
        }

        static func lower(_ b: UInt8) -> UInt8 { b >= 0x41 && b <= 0x5A ? b + 0x20 : b }

        /// The bytes may hold the query (or there is no key to rule it out).
        func mayMatch<D: DataProtocol>(_ bytes: D) -> Bool {
            guard let key else { return true }
            let folded = bytes.map(Self.lower)
            guard folded.count >= key.count else { return false }
            return folded.withUnsafeBytes { hay in
                key.withUnsafeBytes { needle in
                    memmem(hay.baseAddress, hay.count, needle.baseAddress, needle.count) != nil
                }
            }
        }

        /// An excerpt around the first match in the turn, nil when it doesn't match.
        func hit(_ t: ReadableTurn) -> ConversationSearchHit? {
            let fields = [t.text, t.call?.input, t.call?.summary, t.call?.path, t.call?.output, t.event?.body, t.detail]
            for f in fields {
                guard let f, let r = f.range(of: query, options: .caseInsensitive) else { continue }
                return ConversationSearchHit(turnID: t.id, snippet: ConversationSearch.snippet(f, around: r), at: t.at, kind: t.kind)
            }
            return nil
        }
    }

    /// One line of text around `r`, about `snippetLength` characters, with ellipses where it was cut.
    static func snippet(_ s: String, around r: Range<String.Index>) -> String {
        let start = s.index(r.lowerBound, offsetBy: -snippetBefore, limitedBy: s.startIndex) ?? s.startIndex
        let end = s.index(start, offsetBy: snippetLength, limitedBy: s.endIndex) ?? s.endIndex
        var out = s[start..<max(end, r.upperBound)].split(whereSeparator: \.isNewline).joined(separator: " ")
        out = out.replacingOccurrences(of: "\t", with: " ")
        if start > s.startIndex { out = "…" + out }
        if end < s.endIndex { out += "…" }
        return out
    }

    /// Collects hits newest first; `result` puts them back in conversation order.
    struct Collector {
        let limit: Int
        var hits: [ConversationSearchHit] = []
        var seen: Set<String> = []
        var truncated = false
        var partial = false
        var full: Bool { hits.count >= limit }

        /// `chunk` is in conversation order and older than everything added so far.
        mutating func add(older chunk: [ConversationSearchHit]) {
            for h in chunk.reversed() where seen.insert(h.turnID).inserted {
                guard hits.count < limit else { truncated = true; return }
                hits.append(h)
            }
        }

        var result: ConversationSearchResult {
            ConversationSearchResult(hits: hits.reversed(), truncated: truncated ? true : nil, partial: partial ? true : nil)
        }
    }

    static func clampLimit(_ limit: Int?) -> Int {
        min(max(1, limit ?? ConversationSearchRequest.defaultLimit), ConversationSearchRequest.maxLimit)
    }

    // MARK: Transcript files

    /// Searches a transcript file (Claude, Pi, Codex rollout) from its end back to its start.
    static func file<P: ReadableTranscriptParser>(_ path: String, parser: P, matcher: Matcher, limit: Int,
                                                   chunk: UInt64 = chunkSize, bytes budget: UInt64 = byteBudget,
                                                   deadline: Date = Date().addingTimeInterval(timeBudget)) -> ConversationSearchResult {
        var out = Collector(limit: limit)
        guard let h = FileHandle(forReadingAtPath: path) else { return out.result }
        defer { try? h.close() }
        var stop = (try? h.seekToEnd()) ?? 0
        var read: UInt64 = 0
        // A tool's result can sit in the chunk after its call; a chunk that had a candidate makes the
        // one before it (read next) parse too.
        var parseNext = false
        while stop > 0, !out.full {
            if read >= budget || Date() > deadline { out.partial = true; break }
            var begin = stop > chunk ? stop - chunk : 0
            guard (try? h.seek(toOffset: begin)) != nil, let data = try? h.read(upToCount: Int(stop - begin)), !data.isEmpty else { break }
            read += UInt64(data.count)
            var body = data[...]
            if begin > 0 {
                guard let nl = body.firstIndex(of: 0x0A) else { stop = begin; continue }   // one line longer than a chunk
                begin += UInt64(body.distance(from: body.startIndex, to: nl) + 1)
                body = body[body.index(after: nl)...]
            }
            let candidate = matcher.mayMatch(body)
            guard candidate || parseNext else { stop = begin; continue }
            parseNext = candidate
            var p = parser.fresh()
            var at = begin
            var s = body.startIndex
            while s < body.endIndex {
                let nl = body[s...].firstIndex(of: 0x0A) ?? body.endIndex
                let line = Data(body[s..<nl])
                p.feed(line: line, offset: at)
                at += UInt64(line.count + 1)
                s = nl < body.endIndex ? body.index(after: nl) : body.endIndex
            }
            let turns = ReadableSource.resolvingPendingTools(&p, from: stop, in: h, limit: ReadableSource.resultLookahead)
            out.add(older: turns.compactMap(matcher.hit))
            // A chunk with more turns than a log keeps lost its oldest; start the next one there.
            stop = p.log.trimmed ? (p.log.oldestOffset ?? begin) : begin
        }
        // Full before the start: older turns weren't searched and may match too.
        if out.full, stop > 0 { out.truncated = true }
        return out.result
    }

    // MARK: Codex thread history

    /// Searches a Codex thread in its history database, newest rows first.
    static func codex(db path: String, threadID: String, matcher: Matcher, limit: Int,
                      deadline: Date = Date().addingTimeInterval(timeBudget)) -> ConversationSearchResult? {
        guard let db = CodexHistoryDB(path: path) else { return nil }
        var out = Collector(limit: limit)
        var before = Int64.max
        var scanned = 0
        while !out.full {
            if scanned >= rowBudget || Date() > deadline { out.partial = true; break }
            let rows = db.items(threadID, before: before, limit: 2000)
            guard let first = rows.first else { break }
            scanned += rows.count
            before = first.ordinal
            let hits = rows.filter { matcher.mayMatch($0.json) }.compactMap { CodexThreadItems.turn($0)?.turn }.compactMap(matcher.hit)
            out.add(older: hits)
            if out.full, rows.count == 2000 { out.truncated = true }
        }
        return out.result
    }

    // MARK: Turns in memory

    /// Searches turns already built (OpenCode's messages, agy's steps).
    static func turns(_ turns: [ReadableTurn], matcher: Matcher, limit: Int) -> ConversationSearchResult {
        var out = Collector(limit: limit)
        out.add(older: turns.compactMap(matcher.hit))
        return out.result
    }
}

extension Daemon {
    func handleSearchConversation(_ c: Connection, _ rid: String, _ req: ConversationSearchRequest) {
        guard let matcher = ConversationSearch.Matcher(req.query) else { reply(c, rid, false, "Type at least two characters."); return }
        let limit = ConversationSearch.clampLimit(req.limit)
        let work: (@Sendable () async -> ConversationSearchResult?)
        if let sid = req.sessionID {
            guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
            guard let w = sessionSearch(s, matcher: matcher, limit: limit) else {
                reply(c, rid, false, "This conversation can't be searched."); return
            }
            work = w
        } else if let pid = req.projectID, let tid = req.transcriptID {
            guard projects[pid] != nil else { reply(c, rid, false, "no such project"); return }
            guard let (harness, conv) = Self.splitTranscriptID(tid) else { reply(c, rid, false, "bad conversation id"); return }
            let loc = transcriptLocations()
            let external = launcher as? any ExternalTranscriptProvider
            let history = launcher as? any ReadableHistoryProvider
            work = { Self.searchTranscript(harness: harness, conversationID: conv, loc: loc, external: external, history: history,
                                           matcher: matcher, limit: limit) }
        } else {
            reply(c, rid, false, "Say which conversation to search."); return
        }
        Task.detached { [self] in
            let result = await work()
            let json = result.flatMap { try? JoinerWire.encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            queue.async {
                self.reply(c, rid, json != nil, json == nil ? "This conversation can't be searched. Its files may have been moved or deleted." : nil,
                           payload: json)
            }
        }
    }

    /// The search for a live session's conversation, nil when it has none to search.
    private func sessionSearch(_ s: Session, matcher: ConversationSearch.Matcher, limit: Int)
        -> (@Sendable () async -> ConversationSearchResult?)? {
        let harness = ReadableHarness(s.harnessID)
        guard harness != .unsupported, let cid = status.conversationIDs[s.id] else { return nil }
        switch harness {
        case .opencode, .agy:
            let served = launcher as? any ReadableServing
            let history = launcher as? any ReadableHistoryProvider
            return {
                if let all = history?.readableAllTurns(session: s, conversationID: cid) {
                    return ConversationSearch.turns(all, matcher: matcher, limit: limit)
                }
                guard let turns = try? await served?.readableTurns(session: s, conversationID: cid) else { return nil }
                return ConversationSearch.turns(turns.turns, matcher: matcher, limit: limit)
            }
        default:
            guard let src = readableSource(for: s, harness: harness, conversationID: cid) else { return nil }
            if let codex = src as? CodexHistorySource {
                let (db, thread) = (codex.dbPath, codex.threadID)
                return { ConversationSearch.codex(db: db, threadID: thread, matcher: matcher, limit: limit) }
            }
            guard let file = src as? ReadableSource else { return nil }
            let path = file.path
            return {
                switch harness {
                case .pi: ConversationSearch.file(path, parser: PiTurnParser(), matcher: matcher, limit: limit)
                case .codex: ConversationSearch.file(path, parser: CodexTurnParser(), matcher: matcher, limit: limit)
                default: ConversationSearch.file(path, parser: ClaudeTurnParser(), matcher: matcher, limit: limit)
                }
            }
        }
    }

    static func searchTranscript(harness: String, conversationID conv: String, loc: TranscriptLocations,
                                 external: (any ExternalTranscriptProvider)?, history: (any ReadableHistoryProvider)?,
                                 matcher: ConversationSearch.Matcher, limit: Int) -> ConversationSearchResult? {
        switch harness {
        case "claude":
            guard let f = TranscriptCatalog.claudePath(loc.claude, conversationID: conv) else { return nil }
            return ConversationSearch.file(f.path, parser: ClaudeTurnParser(), matcher: matcher, limit: limit)
        case "pi":
            guard TranscriptCatalog.piPathAllowed(conv, loc.pi) else { return nil }
            return ConversationSearch.file(conv, parser: PiTurnParser(), matcher: matcher, limit: limit)
        case "codex":
            guard let found = TranscriptCatalog.codexStore(loc.codex, threadID: conv) else { return nil }
            switch found {
            case .database(let db): return ConversationSearch.codex(db: db, threadID: conv, matcher: matcher, limit: limit)
            case .rollout(let path): return ConversationSearch.file(path, parser: CodexTurnParser(), matcher: matcher, limit: limit)
            }
        case "opencode":
            return TranscriptCatalog.opencodeTurns(loc.opencode, sessionID: conv).map { ConversationSearch.turns($0, matcher: matcher, limit: limit) }
        default:
            let all = history?.transcriptAllTurns(harnessID: harness, conversationID: conv)
                ?? external?.transcriptTurns(harnessID: harness, conversationID: conv)
            return all.map { ConversationSearch.turns($0, matcher: matcher, limit: limit) }
        }
    }
}
