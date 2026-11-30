import Foundation
import JoinerProtocol

/// What a launcher can offer beyond `ReadableServing` for conversations it reads from storage only
/// it understands (agy's step database): paging back past what `readableTurns` serves, and every
/// turn for a search. Optional: the daemon checks `launcher as? ReadableHistoryProvider`.
public protocol ReadableHistoryProvider: Sendable {
    /// Up to `limit` turns before turn `turnID` of a live session's conversation, oldest first, with
    /// `hasEarlier`. Nil when it isn't this launcher's harness.
    func readableEarlier(session: Session, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage?
    /// Every turn of a live session's conversation, for a search. Nil when it isn't this launcher's.
    func readableAllTurns(session: Session, conversationID: String) -> [ReadableTurn]?
    /// The same for a past conversation from `ExternalTranscriptProvider`.
    func transcriptEarlier(harnessID: HarnessID, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage?
    func transcriptAllTurns(harnessID: HarnessID, conversationID: String) -> [ReadableTurn]?
}

public extension ReadableHistoryProvider {
    func readableEarlier(session: Session, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage? { nil }
    func readableAllTurns(session: Session, conversationID: String) -> [ReadableTurn]? { nil }
    func transcriptEarlier(harnessID: HarnessID, conversationID: String, before turnID: String, limit: Int) -> ReadableTurnsPage? { nil }
    func transcriptAllTurns(harnessID: HarnessID, conversationID: String) -> [ReadableTurn]? { nil }
}

extension ConversationJump {
    /// Every turn from a little before `hit` up to `before`, by paging back with `earlier` (the source's
    /// own `before:` paging, so the turns and ids are the ones a reader gets). Stops at the hit, the
    /// conversation's start or `maxTurns`.
    static func fill(hit: String, before: String, limit: Int = maxTurns,
                     earlier: (_ before: String, _ limit: Int) -> ReadableTurnsPage) -> ReadableTurnsPage {
        var turns: [ReadableTurn] = []
        var cursor = before
        var last = ReadableTurnsPage(available: true, hasEarlier: false)
        while turns.count < limit {
            let page = earlier(cursor, ReadableCursor.earlierLimit)
            guard page.available else { return page }
            last = page
            // Paging that stops moving (a source that answers the same page again) ends here.
            let known = Set(turns.map(\.id))
            let older = page.turns.filter { !known.contains($0.id) }
            guard !older.isEmpty else { break }
            turns = older + turns
            if let i = older.firstIndex(where: { $0.id == hit }) {
                let from = max(0, i - context)
                turns.removeFirst(from)
                return ReadableTurnsPage(available: true, turns: turns, cursor: page.cursor,
                                         hasEarlier: from > 0 || page.hasEarlier == true)
            }
            guard page.hasEarlier == true, let first = older.first?.id else { break }
            cursor = first
        }
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
        return ReadableTurnsPage(available: true, turns: turns, cursor: last.cursor,
                                 hasEarlier: turns.isEmpty ? false : (last.hasEarlier == true || turns.count >= limit))
    }
}

extension ReadableTurnSource {
    /// A page for any `after` a reader sends: a jump to a search hit, a page back, or what is new.
    /// On the source's queue.
    func anyPage(after: String?) -> ReadableTurnsPage {
        if let jump = ConversationJump.parse(after) {
            return ConversationJump.fill(hit: jump.hit, before: jump.before) { earlier(before: $0, limit: $1) }
        }
        if let before = ReadableCursor.beforeID(after) { return earlier(before: before, limit: ReadableCursor.earlierLimit) }
        return page(after: after)
    }
}

extension ReadableServedTurns {
    /// `page(after:)`, plus jumps to a search hit; `earlier` reads past what was served (agy), and
    /// otherwise paging back stays within the served turns.
    func anyPage(after: String?, earlier: ((String, Int) -> ReadableTurnsPage?)? = nil) -> ReadableTurnsPage {
        func back(_ id: String, _ limit: Int) -> ReadableTurnsPage {
            earlier?(id, limit) ?? page(after: ReadableCursor.before(id))
        }
        if let jump = ConversationJump.parse(after) {
            return ConversationJump.fill(hit: jump.hit, before: jump.before, earlier: back)
        }
        if let before = ReadableCursor.beforeID(after) { return back(before, ReadableCursor.earlierLimit) }
        var p = page(after: after)
        // A first page that holds everything served may still have older turns in storage.
        if p.hasEarlier == false, let first = p.turns.first?.id, let earlier, earlier(first, 1)?.turns.isEmpty == false {
            p.hasEarlier = true
        }
        return p
    }
}
