import Foundation

// Readable view: an agent session as chat turns (owner message, agent text, one-line tool calls)
// instead of a terminal. Built by the daemon from the harness's own transcript; portable so the
// phone and watch can decode it.

public struct ReadableTurn: Codable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case owner, agent, tool
        /// Something the CLI prints between messages: a slash command and its output, a notice, a
        /// compaction, a model or mode change, how long a turn took. See `event`.
        case event
        /// A kind this build doesn't know decodes as a tool step, so newer daemons don't break it.
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .tool
        }
    }

    /// Stable across refetches: derived from the transcript line uuid or the tool_use id.
    public var id: String
    public var kind: Kind
    /// Markdown for agent text, plain text for owner messages and tool summaries.
    public var text: String
    /// First lines of a failed tool's output (max ~400 characters).
    public var detail: String?
    public var failed: Bool
    public var at: Date
    /// Tool name for `.tool` turns ("Edit", "Bash", ...), so the phone can pick an icon.
    public var tool: String?
    /// Images in the turn: pasted by the owner, or returned by a tool (a screenshot, an image file it
    /// read). Only references; fetch the bytes with `Command.readableImage`.
    public var images: [ReadableImage]?
    /// A tool turn in full (command, output, diff, plan), for a reader that expands tool lines.
    public var call: ReadableToolCall?
    /// The harness is still writing this turn (agent text arriving token by token, a command's
    /// output). Nil once it is complete, and from daemons that don't stream.
    public var streaming: Bool?
    /// For `.event` turns: what kind of line it is and any text that goes with it.
    public var event: ReadableEvent?
    /// Only on a delta page (`ReadableTurnsPage.order`): `text` is what was added after the first
    /// `textFrom` UTF-8 bytes of the text the reader already holds for this turn.
    public var textFrom: Int?

    public init(id: String, kind: Kind, text: String, detail: String? = nil, failed: Bool = false,
                at: Date = .now, tool: String? = nil, images: [ReadableImage]? = nil, call: ReadableToolCall? = nil,
                streaming: Bool? = nil, event: ReadableEvent? = nil, textFrom: Int? = nil) {
        self.id = id; self.kind = kind; self.text = text; self.detail = detail; self.failed = failed
        self.at = at; self.tool = tool; self.images = images; self.call = call; self.streaming = streaming
        self.event = event; self.textFrom = textFrom
    }
}

/// A line the CLI shows that isn't a message or a tool call. The turn's `text` is the one-line
/// summary ("/model opus", "Worked for 2m 4s"); `body` is what goes under it when expanded.
public struct ReadableEvent: Codable, Sendable, Hashable {
    public enum Style: String, Codable, Sendable {
        /// A slash command or a `!` shell command the owner ran, with its output in `body`.
        case command
        /// How long a turn took.
        case duration
        /// The model the agent answers with, on the first reply and whenever it changes.
        case model
        /// Permission or input mode changed.
        case mode
        /// The conversation was compacted; `body` holds the summary when there is one.
        case compact
        /// A message a hook printed.
        case hook
        /// The CLI's recap after time away.
        case recap
        /// A background task or agent reported in.
        case notification
        /// The owner interrupted the agent.
        case interrupt
        case info, notice, warning, error
        /// A message from another agent, or JoinerCode's digest for a coordinator. See `peer`; the
        /// turn's `text` is the message itself.
        case peer

        /// A style this build doesn't know shows as plain info.
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Style(rawValue: raw) ?? .info
        }
    }

    public var style: Style
    public var body: String?
    /// For `.peer`: who sent it.
    public var peer: ReadablePeer?

    public init(style: Style, body: String? = nil, peer: ReadablePeer? = nil) {
        self.style = style; self.body = body; self.peer = peer
    }
}

/// The other side of an agent-to-agent message: who sent it (incoming, an `.event` turn) or who it
/// went to (outgoing, the `message_send` tool turn's `call.peer`).
public struct ReadablePeer: Codable, Sendable, Hashable {
    public enum Direction: String, Codable, Sendable { case incoming, outgoing }
    /// The other agent's title ("kernel", "Coordinator"); "JoinerCode" for a digest.
    public var name: String
    public var direction: Direction
    /// JoinerCode's automatic summary of what the agents did, not a message someone wrote.
    public var digest: Bool?
    /// A subagent's report to this agent: the subagent's id (`Subagent.id`); `name` is "Subagent".
    public var agentID: String?

    public init(name: String, direction: Direction, digest: Bool? = nil, agentID: String? = nil) {
        self.name = name; self.direction = direction; self.digest = digest; self.agentID = agentID
    }
}

/// An image in a transcript, fetched on demand. Width and height are known for PNGs, so a reader can
/// reserve the space before the bytes arrive.
public struct ReadableImage: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var mediaType: String
    public var width: Int?
    public var height: Int?

    public init(id: String, mediaType: String, width: Int? = nil, height: Int? = nil) {
        self.id = id; self.mediaType = mediaType; self.width = width; self.height = height
    }
}

/// Reply payload of `Command.readableImage`: base64 image bytes.
public struct ReadableImageData: Codable, Sendable, Hashable {
    public var mediaType: String
    public var data: String
    public init(mediaType: String, data: String) { self.mediaType = mediaType; self.data = data }
}

/// What a tool was asked and what it returned. Long text is cut (`truncated` says so). Pages asked for
/// with `ReadableCursor.delta` cut long output shorter still (`outputCut`); the rest comes with
/// `ReadableCursor.output`.
public struct ReadableToolCall: Codable, Sendable, Hashable {
    /// The command, search pattern, URL or brief, as the agent wrote it.
    public var input: String?
    /// The agent's own plain description of a command ("Run the timer tests"), when it gave one.
    public var summary: String?
    /// The file read or changed, absolute.
    public var path: String?
    /// Line changes for edits and writes.
    public var patch: [ReadablePatchHunk]?
    /// Result text without terminal escapes.
    public var output: String?
    public var truncated: Bool?
    /// The plan, for TodoWrite.
    public var todos: [ReadableTodo]?
    /// The subagent a Task or Agent call started (`Subagent.id`), once its result names it.
    public var subagentID: String?
    /// For a message to another agent (`message_send`): who it went to. `input` is the message.
    public var peer: ReadablePeer?
    /// `output` is only its first part, cut for the wire. Fetch the turn with
    /// `ReadableCursor.output(turnID)` for the whole of it. Never set for readers that don't ask with
    /// `ReadableCursor.delta`.
    public var outputCut: Bool?
    /// AskUserQuestion: the questions with their options and, once answered, the answers. `input`
    /// holds the same as plain text for readers that predate it. (ExitPlanMode's plan is `input`.)
    public var questions: [ReadableQuestion]?

    public init(input: String? = nil, summary: String? = nil, path: String? = nil, patch: [ReadablePatchHunk]? = nil, output: String? = nil,
                truncated: Bool? = nil, todos: [ReadableTodo]? = nil, subagentID: String? = nil) {
        self.input = input; self.summary = summary; self.path = path; self.patch = patch; self.output = output
        self.truncated = truncated; self.todos = todos; self.subagentID = subagentID
    }
}

/// One hunk of an edit: `lines` start with "+", "-" or " " like a unified diff.
public struct ReadablePatchHunk: Codable, Sendable, Hashable {
    public var oldStart: Int
    public var newStart: Int
    public var lines: [String]
    public init(oldStart: Int, newStart: Int, lines: [String]) {
        self.oldStart = oldStart; self.newStart = newStart; self.lines = lines
    }
}

public struct ReadableTodo: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable { case pending, inProgress = "in_progress", completed }
    public var text: String
    public var status: Status
    public init(text: String, status: Status) { self.text = text; self.status = status }
}

/// Reply payload of `Command.readableTurns`.
///
/// Turns are upserts keyed by `id`: a tool turn is filled in when its result arrives and an agent turn
/// can grow, so a page asked "after X" starts at X itself (or at the oldest unfinished tool turn when
/// that is earlier). `cursor` is the id of the newest turn; pass it as `after` next time.
public struct ReadableTurnsPage: Codable, Sendable, Hashable {
    public var available: Bool
    public var turns: [ReadableTurn]
    public var cursor: String?
    /// Why the view is unavailable (shown as a short note above the Terminal view).
    public var reason: String?
    /// On the first page (`after` nil) and on earlier pages (`ReadableCursor.before`): whether older
    /// turns exist before this page's first turn. Nil from daemons that can't page backwards, and on
    /// pages that only bring what is new.
    public var hasEarlier: Bool?
    /// Answers to `ReadableCursor.delta` only: pass it back as `since` next time. Nil from daemons that
    /// don't send deltas; a reader then goes back to plain cursors.
    public var revision: String?
    /// A delta page: the ids of the whole page, in order. `turns` holds only the turns that changed
    /// since the reader's `since`, some with just their added text (`ReadableTurn.textFrom`); the rest
    /// are turns the reader holds. `expanded(holding:)` makes it a whole page again.
    public var order: [String]?

    public init(available: Bool, turns: [ReadableTurn] = [], cursor: String? = nil, reason: String? = nil,
                hasEarlier: Bool? = nil, revision: String? = nil, order: [String]? = nil) {
        self.available = available; self.turns = turns; self.cursor = cursor; self.reason = reason
        self.hasEarlier = hasEarlier; self.revision = revision; self.order = order
    }

    /// The whole page a delta page stands for, from the turns the reader holds. Nil when a turn it
    /// needs isn't held, or added text doesn't fit the held text: the reader then asks again without
    /// `since`. A page that isn't a delta comes back as it is.
    public func expanded(holding held: [ReadableTurn]) -> ReadableTurnsPage? {
        guard let order else { return self }
        var mine: [String: ReadableTurn] = [:]
        mine.reserveCapacity(held.count)
        for t in held { mine[t.id] = t }   // the later copy wins, as in a merge
        var changed: [String: ReadableTurn] = [:]
        for t in turns { changed[t.id] = t }
        var out: [ReadableTurn] = []
        out.reserveCapacity(order.count)
        for id in order {
            if var t = changed[id] {
                if let from = t.textFrom {
                    guard let old = mine[id], old.text.utf8.count == from else { return nil }
                    t.text = old.text + t.text
                    t.textFrom = nil
                }
                out.append(t)
            } else if let t = mine[id] {
                out.append(t)
            } else {
                return nil
            }
        }
        var p = self
        p.turns = out
        p.order = nil
        return p
    }

    public static func unavailable(_ reason: String) -> ReadableTurnsPage {
        ReadableTurnsPage(available: false, reason: reason)
    }
}

/// Paging backwards through a conversation with the existing `Command.readableTurns` and
/// `Command.subagentTurns`: pass `ReadableCursor.before(id)` as `after` to get up to 150 turns that
/// come before turn `id`, oldest first, with `hasEarlier` saying whether there are more. A daemon
/// that predates this treats it as an unknown id and answers with its newest page and no
/// `hasEarlier`, which a client merges harmlessly.
public enum ReadableCursor {
    static let prefix = "before:"
    public static let earlierLimit = 150

    public static func before(_ id: String) -> String { prefix + id }

    /// The turn id an `after` value asks to page back from, nil for a normal forward page.
    public static func beforeID(_ after: String?) -> String? {
        guard let after, after.hasPrefix(prefix) else { return nil }
        let id = String(after.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    static let deltaPrefix = "delta:"
    static let outputPrefix = "output:"

    /// `after` (a cursor, `before(id)` or nil) asked by a reader that takes delta pages and short tool
    /// output, for `Command.readableTurns` only. `since` is the last page's `revision`, nil for whole
    /// turns. A daemon that predates this takes it for an unknown id and answers with its newest page
    /// as for a first page, without `revision`: the reader then goes back to plain cursors.
    public static func delta(since: String?, after: String?) -> String {
        deltaPrefix + (since ?? "") + ":" + (after ?? "")
    }

    static let limitMark = "~"

    /// How many turns a phone asks for on a first page (`delta(since:after:limit:)`). The last 50 turns
    /// are tens of kilobytes; the daemon's usual 200 were 80 to 230 KB for long Claude transcripts.
    public static let phoneFirstPage = 50

    /// `delta(since:after:)` that also caps a first page (no `since`, no `after`) at `limit` turns; the
    /// rest come with `before(id)` as usual (`hasEarlier`). The cap rides where `since` goes, as `~50`:
    /// a daemon that predates it reads that as a revision it doesn't know and sends its whole first
    /// page, as before. With a `since` or an `after` the cap is left out (it only shapes a first page).
    public static func delta(since: String?, after: String?, limit: Int?) -> String {
        guard since == nil, after == nil, let limit, limit > 0 else { return delta(since: since, after: after) }
        return delta(since: limitMark + String(limit), after: nil)
    }

    /// Asks `Command.readableTurns` for one turn with its whole output (`ReadableToolCall.outputCut`).
    /// The page holds just that turn, or none when the daemon no longer has it.
    public static func output(_ turnID: String) -> String { outputPrefix + turnID }
}

/// An `after` value taken apart (see `ReadableCursor.delta` and `ReadableCursor.output`).
public struct ReadableRequest: Sendable, Hashable {
    /// The plain cursor: a turn id, `ReadableCursor.before(id)`, or nil for a first page.
    public var after: String?
    /// The reader takes delta pages and output cut short.
    public var delta = false
    /// The revision the reader holds, for a delta page.
    public var since: String?
    /// A request for one turn's whole output.
    public var outputOf: String?
    /// The most turns a first page should hold (`ReadableCursor.delta(since:after:limit:)`); nil for the
    /// daemon's own size.
    public var limit: Int?

    public init(_ raw: String?) {
        guard let raw else { return }
        if raw.hasPrefix(ReadableCursor.outputPrefix) {
            let id = String(raw.dropFirst(ReadableCursor.outputPrefix.count))
            outputOf = id.isEmpty ? nil : id
            return
        }
        guard raw.hasPrefix(ReadableCursor.deltaPrefix) else { after = raw; return }
        let rest = raw.dropFirst(ReadableCursor.deltaPrefix.count)
        delta = true
        guard let colon = rest.firstIndex(of: ":") else { after = rest.isEmpty ? nil : String(rest); return }
        let s = rest[..<colon], a = rest[rest.index(after: colon)...]
        since = s.isEmpty ? nil : String(s)
        after = a.isEmpty ? nil : String(a)
        if let mark = since, mark.hasPrefix(ReadableCursor.limitMark) {
            since = nil
            limit = Int(mark.dropFirst(ReadableCursor.limitMark.count)).flatMap { $0 > 0 ? $0 : nil }
        }
    }
}

/// Model ids as people say them, for the Reader and status lines.
public enum ModelName {
    /// "claude-opus-5-5" as "Opus 5.5", "claude-sonnet-4-5-20250929" as "Sonnet 4.5"; ids that aren't
    /// Claude's come back unchanged.
    public static func display(_ id: String) -> String {
        let wide = id.hasSuffix("[1m]")
        var parts = id.replacingOccurrences(of: "[1m]", with: "").split(separator: "-").map(String.init)
        guard parts.first == "claude", parts.count >= 3 else { return id }
        parts.removeFirst()
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        let name = parts.prefix { Int($0) == nil }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let version = parts.drop { Int($0) == nil }.joined(separator: ".")
        return name.joined(separator: " ") + (version.isEmpty ? "" : " " + version) + (wide ? " (1M context)" : "")
    }
}
