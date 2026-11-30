import Foundation
import JoinerProtocol

/// What every transcript parser offers the Readable view, whatever harness wrote the file:
/// Claude Code's transcript JSONL, Codex's rollout JSONL. `ReadableSource` tails a file through one.
protocol ReadableTranscriptParser {
    /// The turns built so far, for paging.
    var log: ReadableTurnLog { get }
    var turns: [ReadableTurn] { get }
    /// Bumps whenever a turn is added or changed.
    var revision: Int { get }
    var toolCount: Int { get }
    var lastToolLine: String? { get }
    var firstOwnerText: String? { get }
    var endsWithAnswer: Bool { get }
    func page(after: String?, limit: Int) -> ReadableTurnsPage
    mutating func reset()
    /// `offset` is where the line starts in its file; image ids are built from it.
    mutating func feed(line: Data, offset: UInt64?)
    /// The `index`th image of a line, numbered as `feed` numbers them.
    static func image(in line: Data, index: Int) -> ReadableImageData?
}

extension ReadableTranscriptParser {
    func page(after: String?) -> ReadableTurnsPage { page(after: after, limit: 200) }
    /// A copy with nothing fed yet (same settings), for parsing an older part of the file.
    func fresh() -> Self { var p = self; p.reset(); return p }
}

/// Thinking is sent as a tool turn named "Thinking" whose output is the thought, so readers that
/// predate it show a quiet "Thought" step instead of failing on a new turn kind.
enum ReadableThinking {
    static let tool = "Thinking"
    static let maxChars = 6000

    /// Claude Code often stores only the signature; with `seconds` that still shows as "Thought for 4s".
    static func turn(id: String, text: String, at: Date, seconds: Double? = nil) -> ReadableTurn? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = seconds.map { "Thought for " + ClaudeTurnParser.duration($0) } ?? "Thought"
        if t.isEmpty {
            guard seconds != nil else { return nil }
            return ReadableTurn(id: id, kind: .tool, text: label, at: at, tool: tool)
        }
        return ReadableTurn(id: id, kind: .tool, text: label, at: at, tool: tool,
                            call: ReadableToolCall(output: ToolSummary.cut(t, maxChars), truncated: t.count > maxChars ? true : nil))
    }
}

/// The turn list a parser builds: upserts by id, tool turns waiting on their result, paging and
/// trimming. Shared so every harness pages the same way.
struct ReadableTurnLog {
    /// Oldest turns are dropped past this many (the phone only ever asks for the newest ones).
    static let maxTurns = 1000
    static let keepTurns = 800

    private(set) var turns: [ReadableTurn] = []
    private(set) var revision = 0
    private var indexByID: [String: Int] = [:]
    /// Ids of agent text that joined the turn before it (`addAgentText`), and that turn's id. The chat
    /// stream shows such a block under its own id until the log holds it, so the log must know it.
    private var aliases: [String: String] = [:]
    private(set) var pendingTools: Set<String> = []
    /// When each pending tool turn was added. Past `pendingMaxAge` it stops holding pages back.
    private var pendingSince: [String: Date] = [:]
    /// Index of the newest owner turn or "Worked for" event; a tool call before it is no longer waiting.
    private var lastBarrier = -1
    static let pendingMaxAge: TimeInterval = 600
    /// When tool calls that waited at least `changeMinWait` got their result, for `page`. Kept for
    /// `changeGrace`, at most `maxChanged`.
    private var changedAt: [String: Date] = [:]
    static let changeGrace: TimeInterval = 10
    static let changeMinWait: TimeInterval = 1
    static let maxChanged = 64
    /// Where in its file the line being fed starts; parsers set it before each line so turns
    /// remember where they came from (for paging back past the tail window).
    var lineOffset: UInt64?
    private var offsets: [String: UInt64] = [:]
    /// True once old turns were dropped to stay under `maxTurns`.
    private(set) var trimmed = false

    /// File offset of the line the oldest kept turn came from.
    var oldestOffset: UInt64? { turns.first.flatMap { offsets[$0.id] } }

    var toolCount: Int { turns.reduce(0) { $0 + ($1.kind == .tool && $1.tool != ReadableThinking.tool ? 1 : 0) } }
    var lastToolLine: String? { turns.last { $0.kind == .tool && $0.tool != ReadableThinking.tool }?.text }
    var firstOwnerText: String? { turns.first { $0.kind == .owner }?.text }
    /// Events after the answer (how long the turn took, a notice) don't count.
    var endsWithAnswer: Bool { pendingTools.isEmpty && turns.last { $0.kind != .event }?.kind == .agent }

    /// The newest turn, when it is an event of this style.
    func lastEvent(_ style: ReadableEvent.Style) -> ReadableTurn? {
        guard let t = turns.last, t.kind == .event, t.event?.style == style else { return nil }
        return t
    }

    func contains(_ id: String) -> Bool { index(id) != nil }
    func turn(_ id: String) -> ReadableTurn? { index(id).map { turns[$0] } }
    private func index(_ id: String) -> Int? { indexByID[id] ?? aliases[id].flatMap { indexByID[$0] } }

    /// The last `limit` turns when `after` is nil or unknown, otherwise from `after` itself (it may
    /// have grown) or the oldest unfinished tool turn, whichever is earlier. A tool call that never got
    /// its result (an interrupted turn) stops holding pages back once the owner spoke again or the turn
    /// ended after it, or after `pendingMaxAge`.
    ///
    /// An unknown `after` (trimmed away, or from before the file was replaced) gets a fresh window with
    /// `hasEarlier` set, like a first page. Every turn the reader holds is older than its cursor, so the
    /// window shares no id with them and readers replace their feed instead of merging over a gap. So
    /// does a known `after` with more than `limit` turns past it: a reader catching up after a long
    /// time away gets the newest `limit` turns, not everything since.
    ///
    /// A tool call before `after` that got its result in the last `changeGrace` seconds (a parallel
    /// call that finished after a later one) also pulls the start back, so the reader gets its result.
    func page(after: String?, limit: Int, now: Date = Date()) -> ReadableTurnsPage {
        guard !turns.isEmpty else { return ReadableTurnsPage(available: true, turns: [], cursor: nil) }
        var start = max(0, turns.count - limit)
        var known = false
        if let after, let i = index(after) {
            known = true
            start = i
            for id in pendingTools {
                guard let j = indexByID[id], j < start, stillWaiting(id, at: j, now: now) else { continue }
                start = j
            }
            for (id, at) in changedAt where now.timeIntervalSince(at) <= Self.changeGrace {
                if let j = indexByID[id], j < start { start = j }
            }
            if turns.count - start > limit { start = turns.count - limit; known = false }
        }
        return ReadableTurnsPage(available: true, turns: Array(turns[start...]), cursor: turns.last?.id,
                                 hasEarlier: known ? nil : start > 0)
    }

    /// A pending tool turn at index `j` that may still get its result.
    private func stillWaiting(_ id: String, at j: Int, now: Date) -> Bool {
        guard lastBarrier <= j else { return false }
        return pendingSince[id].map { now.timeIntervalSince($0) <= Self.pendingMaxAge } ?? true
    }

    /// Up to `limit` turns before `id`, oldest first. Nil when `id` isn't held.
    func turns(before id: String, limit: Int) -> ArraySlice<ReadableTurn>? {
        guard let i = index(id) else { return nil }
        return turns[max(0, i - limit)..<i]
    }

    mutating func append(_ t: ReadableTurn, pendingTool: Bool = false, now: Date = Date()) {
        guard indexByID[t.id] == nil else { return }
        indexByID[t.id] = turns.count
        turns.append(t)
        if let lineOffset { offsets[t.id] = lineOffset }
        if pendingTool { pendingTools.insert(t.id); pendingSince[t.id] = now }
        if t.kind == .owner || t.event?.style == .duration { lastBarrier = turns.count - 1 }
        revision += 1
        trimIfNeeded()
    }

    /// Changes a turn in place; a tool turn stops waiting once its result is applied.
    mutating func update(_ id: String, resolved: Bool = false, now: Date = Date(), _ change: (inout ReadableTurn) -> Void) {
        guard let i = indexByID[id] else { return }
        change(&turns[i])
        if resolved {
            // A call that waited a while (a reader may have been sent it unfinished). Not one resolved
            // while a file is first read, which would pull every page back for no reader.
            if let since = pendingSince[id], now.timeIntervalSince(since) >= Self.changeMinWait { noteChange(turns[i].id, now: now) }
            pendingTools.remove(id); pendingSince[id] = nil
        }
        revision += 1
    }

    private mutating func noteChange(_ id: String, now: Date) {
        changedAt[id] = now
        guard changedAt.count > Self.maxChanged else { return }
        changedAt = changedAt.filter { now.timeIntervalSince($0.value) <= Self.changeGrace }
        // Still too many: keep the newest half.
        if changedAt.count > Self.maxChanged {
            let keep = changedAt.sorted { $0.value > $1.value }.prefix(Self.maxChanged / 2)
            changedAt = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    /// Agent text that follows agent text joins it, as one message.
    /// A block already held (a resumed transcript repeating a line) is skipped.
    mutating func addAgentText(_ text: String, id: String, at: Date) {
        guard !contains(id) else { return }
        if let last = turns.last, last.kind == .agent {
            turns[turns.count - 1].text = last.text + "\n\n" + text
            if aliases.count > 4000 { aliases = aliases.filter { indexByID[$0.value] != nil } }
            aliases[id] = last.id
            revision += 1
            return
        }
        append(ReadableTurn(id: id, kind: .agent, text: text, at: at))
    }

    private mutating func trimIfNeeded() {
        guard turns.count > Self.maxTurns else { return }
        let removed = turns.count - Self.keepTurns
        turns.removeFirst(removed)
        trimmed = true
        lastBarrier = max(-1, lastBarrier - removed)
        indexByID = [:]
        for (i, t) in turns.enumerated() { indexByID[t.id] = i }
        pendingTools = pendingTools.filter { indexByID[$0] != nil }
        pendingSince = pendingSince.filter { indexByID[$0.key] != nil }
        offsets = offsets.filter { indexByID[$0.key] != nil }
        aliases = aliases.filter { indexByID[$0.value] != nil }
        changedAt = changedAt.filter { indexByID[$0.key] != nil }
    }
}

/// Ids seen lately. Forgets the oldest in bulk: the newest `limit` are always kept, at most twice that.
struct RecentIDs {
    let limit: Int
    private var current: Set<String> = []
    private var previous: Set<String> = []

    init(limit: Int) { self.limit = limit }

    func contains(_ id: String) -> Bool { current.contains(id) || previous.contains(id) }

    /// False when it was already there.
    mutating func insert(_ id: String) -> Bool {
        guard !contains(id) else { return false }
        current.insert(id)
        if current.count >= limit { previous = current; current = [] }
        return true
    }
}

/// Image ids: "<line offset>-<line length>-<n>", so the bytes are read back from the file on demand
/// and never kept in memory or sent with the turns.
enum ReadableImageID {
    static func make(offset: UInt64, length: Int, index: Int) -> String { "\(offset)-\(length)-\(index)" }

    static func location(_ id: String) -> (offset: UInt64, length: Int, index: Int)? {
        let parts = id.split(separator: "-")
        guard parts.count == 3, let o = UInt64(parts[0]), let l = Int(parts[1]), let n = Int(parts[2]),
              l > 0, l <= 64 << 20, n >= 0 else { return nil }
        return (o, l, n)
    }

    /// "data:image/png;base64,AAAA" as media type and base64.
    static func dataURL(_ s: String) -> (mediaType: String, base64: String)? {
        guard s.hasPrefix("data:"), let comma = s.firstIndex(of: ",") else { return nil }
        let head = s[s.index(s.startIndex, offsetBy: 5)..<comma]
        guard head.hasSuffix(";base64") else { return nil }
        let type = head.dropLast(7)
        return (type.isEmpty ? "image/png" : String(type), String(s[s.index(after: comma)...]))
    }
}
