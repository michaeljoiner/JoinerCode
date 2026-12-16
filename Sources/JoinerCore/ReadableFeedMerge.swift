import Foundation
import JoinerProtocol

/// Merge rules both Readers (Mac and iPhone) share: which page turns win, which sent messages a new
/// page shows, which request errors leave a message's fate unknown, and what find matches. Plain
/// value code, independent of how pages are fetched.
public enum ReadableFeedMerge {
    /// A message sent from this device that the conversation doesn't show yet.
    public struct Pending: Sendable, Hashable {
        public var id: UUID
        public var text: String
        public var at: Date
        public init(id: UUID, text: String, at: Date) { self.id = id; self.text = text; self.at = at }
    }

    /// One turn per id, in order, the last copy winning (the newer state of a turn listed twice).
    public static func deduplicated(_ turns: [ReadableTurn]) -> [ReadableTurn] {
        var last: [String: Int] = [:]
        last.reserveCapacity(turns.count)
        for (i, t) in turns.enumerated() { last[t.id] = i }
        guard last.count != turns.count else { return turns }
        return turns.enumerated().compactMap { last[$1.id] == $0 ? $1 : nil }
    }

    /// Which pending messages the newly arrived sent turns are. Text first: each turn takes the oldest
    /// pending message with the same text. A turn that matches none (the transcript reworded it) takes
    /// the oldest unmatched one sent before it, so a message typed in the terminal or on another device
    /// doesn't clear a bubble this one sent after it.
    public static func shownPending(_ pending: [Pending], sent: [ReadableTurn]) -> Set<UUID> {
        var taken = Set<UUID>()
        var unmatched: [ReadableTurn] = []
        let mine = pending.map { normalized($0.text) }
        for t in sent {
            let text = normalized(t.text)
            if let i = pending.indices.first(where: { i in
                !taken.contains(pending[i].id) && !mine[i].isEmpty && (text == mine[i] || text.hasPrefix(mine[i]))
            }) {
                taken.insert(pending[i].id)
            } else {
                unmatched.append(t)
            }
        }
        for t in unmatched {
            if let p = pending.first(where: { !taken.contains($0.id) && $0.at <= t.at.addingTimeInterval(5) }) { taken.insert(p.id) }
        }
        return taken
    }

    /// Text as compared for `shownPending`: no "[Image #1]" markers, runs of whitespace as one space.
    static func normalized(_ s: String) -> String {
        s.replacingOccurrences(of: #" ?\[Image #\d+\]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether a message with this text already shows among `turns` at or after `since` (with five
    /// seconds of clock slack). Checked before sending a message again, so a late arrival isn't doubled.
    public static func arrived(_ text: String, since: Date, in turns: [ReadableTurn]) -> Bool {
        let mine = normalized(text)
        guard !mine.isEmpty else { return false }
        let floor = since.addingTimeInterval(-5)
        for t in turns.reversed() {
            if t.at < floor { break }
            guard isSent(t) else { continue }
            let theirs = normalized(t.text)
            if theirs == mine || theirs.hasPrefix(mine) { return true }
        }
        return false
    }

    /// A line the owner sent: a message, or a slash or `!` command, which the transcript keeps as a
    /// command line rather than a message.
    public static func isSent(_ t: ReadableTurn) -> Bool {
        (t.kind == .owner && ReadablePeerText.parse(t.text) == nil)
            || (t.event?.style == .command && (t.text.hasPrefix("/") || t.text.hasPrefix("! ")))
    }

    /// A request error after which the message may or may not have reached the agent: no answer is
    /// not a no. The message should wait to show up rather than be offered for sending again.
    public static func deliveryUncertain(_ error: any Error) -> Bool {
        guard let e = error as? ClientStore.RequestError else { return false }
        return e.message.contains("did not answer in time") || e.message.contains("Lost the connection")
    }

    /// The gateway remembered the request ID across a restart, so it refused to forward it again
    /// because the original message may already have reached the agent.
    public static func isAmbiguousReceipt(_ message: String) -> Bool {
        message.lowercased().contains("may already have arrived")
    }

    public static func deliveryReceiptUncertain(_ error: any Error) -> Bool {
        guard let e = error as? ClientStore.RequestError else { return false }
        return isAmbiguousReceipt(e.message)
    }

    /// What the send call said about a message.
    public enum SendResult: Sendable, Equatable {
        /// Typed into the agent's terminal (or handed to its API).
        case sent
        /// Held by the daemon until the agent can take it.
        case queued
        /// No answer in time, or the connection dropped: it may have arrived.
        case uncertain
        /// The daemon said no, with its reason.
        case refused(String)
    }

    /// The send call's reply as a `SendResult`.
    public static func sendResult(reply: String?) -> SendResult {
        reply?.contains(#""delivery":"queued""#) == true ? .queued : .sent
    }

    /// The id the daemon follows this message under, when it does (`MessageDelivery.id`). With one, the
    /// message's fate arrives as `.messageDelivery` events (`ClientStore.deliveries`) and nothing here
    /// needs to match text; `follow` is for replies without one (harnesses with no hooks, older daemons).
    public static func deliveryID(reply: String?) -> String? {
        guard let reply, let obj = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any],
              let id = obj["deliveryID"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// A failed send call as a `SendResult`.
    public static func sendResult(error: any Error) -> SendResult {
        deliveryUncertain(error) ? .uncertain : .refused(error.localizedDescription)
    }

    /// Where following a sent message ended.
    public enum Arrival: Sendable, Equatable {
        /// The conversation shows it (or its bubble was cleared by a page that did).
        case arrived
        /// The daemon refused it and the conversation didn't show it within the check window.
        case refused(String)
        /// Not seen yet, though nothing said it failed: the bubble keeps checking quietly.
        case unconfirmed
    }

    /// Follows a sent message until the conversation shows it, whatever the send call said. The
    /// Reader learns of new turns from `.turnsChanged`, which the daemon only pushes while a fetch in
    /// the last ten minutes holds its transcript watch; so this fetches (`refresh`, returning the
    /// turns held after it) a few seconds after the send, which also wakes that watch, and again at
    /// the end. `stillPending` false means a page already matched the bubble. A working agent may hold
    /// a typed message until its step ends: the wait lasts until it stops (`working`), then 20 seconds.
    /// Only a refusal with no sign of the message within the first checks ends in `.refused`.
    @MainActor
    public static func follow(_ text: String, since: Date, result: SendResult,
                              stillPending: () -> Bool, working: () -> Bool,
                              refresh: () async -> [ReadableTurn],
                              sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }) async -> Arrival {
        func seen() async -> Bool {
            guard stillPending() else { return true }
            let turns = await refresh()
            return !stillPending() || arrived(text, since: since, in: turns)
        }
        for wait in [Duration.seconds(2), .seconds(5)] {
            await sleep(wait)
            if await seen() { return .arrived }
        }
        if case .refused(let why) = result { return .refused(why) }
        if result == .queued { return .unconfirmed }
        for _ in 0..<90 {
            await sleep(.seconds(20))
            guard stillPending() else { return .arrived }
            if !working() { break }
        }
        return await seen() ? .arrived : .unconfirmed
    }

    /// Turns whose text (or tool command, output or path) contains `query`, oldest first, among the
    /// turns in `shown`. Case and diacritics are ignored. Returns nothing once the task is cancelled.
    public static func matches(_ query: String, in turns: [ReadableTurn], shown: Set<String>) -> [String] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        func has(_ s: String?) -> Bool { s?.range(of: query, options: options) != nil }
        var out: [String] = []
        for t in turns where shown.contains(t.id) {
            if Task.isCancelled { return [] }
            if has(t.text) || has(t.call?.input) || has(t.call?.summary) || has(t.call?.path) || has(t.call?.output)
                || has(t.event?.body) { out.append(t.id) }
        }
        return out
    }
}

/// A reply still streaming, parsed so each chunk costs only its new tail: the blocks before the text's
/// last blank line outside a code fence are final and kept, and only what follows is parsed again.
/// Generic over the block type, so each Reader keeps its own parser. A parser used with it must close
/// every open paragraph, list and quote at a blank line outside a fence (the cut relies on that).
public struct ReadableStreamingMarkdown<Block> {
    public private(set) var text = ""
    public private(set) var blocks: [Block] = []
    private var stableLength = 0
    private var stableBlocks: [Block] = []

    public init() {}

    /// The blocks for `markdown`, reusing the stable blocks from the last call when `markdown` grew
    /// from that text. Starts over when it didn't (a rewrite) or holds a carriage return.
    public mutating func update(_ markdown: String, parse: (String) -> [Block],
                                cut: (Substring) -> Substring.Index? = ReadableMarkdownCut.stableCut) -> [Block] {
        if markdown == text { return blocks }
        let utf8 = markdown.utf8
        if markdown.contains("\r") || stableLength > utf8.count
            || !utf8.prefix(stableLength).elementsEqual(text.utf8.prefix(stableLength)) {
            stableLength = 0
            stableBlocks = []
        }
        let start = utf8.index(markdown.startIndex, offsetBy: stableLength)
        var tail = markdown[start...]
        if let c = cut(tail) {
            stableBlocks += parse(String(tail[..<c]))
            stableLength = utf8.distance(from: markdown.startIndex, to: c)
            tail = markdown[c...]
        }
        blocks = stableBlocks + (tail.isEmpty ? [] : parse(String(tail)))
        text = markdown
        return blocks
    }
}

extension ReadableStreamingMarkdown: Sendable where Block: Sendable {}

public enum ReadableMarkdownCut {
    /// Where `source` can be cut so that parsing each side alone gives the same blocks as parsing the
    /// whole: just after its last blank line outside a code fence. Nil when there is none. Fences open
    /// with three or more backticks or tildes and close with a line of the same character, at least as
    /// long, and nothing else.
    public static func stableCut(_ source: Substring) -> Substring.Index? {
        var fence: String?
        var cut: Substring.Index?
        var start = source.startIndex
        while start < source.endIndex, let nl = source[start...].firstIndex(of: "\n") {
            let trimmed = source[start..<nl].replacingOccurrences(of: "\t", with: "    ").trimmingCharacters(in: .whitespaces)
            if let f = fence {
                if closes(trimmed, fence: f) { fence = nil }
            } else if let f = opens(trimmed) {
                fence = f
            } else if trimmed.isEmpty {
                cut = source.index(after: nl)
            }
            start = source.index(after: nl)
        }
        return cut
    }

    /// The fence marker a trimmed line opens ("```", "~~~~"), or nil.
    public static func opens(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"), let c = trimmed.first else { return nil }
        return String(trimmed.prefix { $0 == c })
    }

    /// Whether a trimmed line closes a fence opened with `fence`.
    public static func closes(_ trimmed: String, fence: String) -> Bool {
        trimmed.hasPrefix(fence) && trimmed.drop(while: { $0 == fence.first }).trimmingCharacters(in: .whitespaces).isEmpty
    }
}
