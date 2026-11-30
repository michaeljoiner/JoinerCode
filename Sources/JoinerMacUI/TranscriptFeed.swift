import Foundation
import Observation
import JoinerProtocol
import JoinerCore

/// A conversation's turns for `TranscriptView`, read only: a past conversation (Past Conversations),
/// a subagent's conversation, or a chat mode session that has no terminal. Pages are upserts keyed by
/// turn id (`ReadableTurnsPage`); "Show earlier" pages back with `ReadableCursor.before`.
@MainActor
@Observable
final class TranscriptFeed {
    enum Source: Equatable {
        case session(SessionID)
        case subagent(SessionID, String)
        case transcript(ProjectID, String)
    }

    /// Turns held at most. Paging back past it keeps the older ones; new turns then trim the oldest.
    static let maxTurns = 2000

    let source: Source
    private(set) var turns: [ReadableTurn] = []
    /// Nil until the first reply.
    private(set) var available: Bool?
    private(set) var reason: String?
    private(set) var loadError: String?
    private(set) var hasEarlier = false
    private(set) var loadingEarlier = false
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var again = false

    init(_ source: Source) { self.source = source }

    /// Fetches what is new since the newest turn held. Overlapping calls collapse into one follow-up.
    func refresh(store: ClientStore) async {
        if fetching { again = true; return }
        fetching = true
        defer { fetching = false }
        repeat {
            again = false
            let after = turns.isEmpty ? nil : (cursor ?? turns.last?.id)
            do {
                let page = try await store.request(command(after: after), as: ReadableTurnsPage.self, timeout: .seconds(20))
                loadError = nil
                apply(page, first: after == nil)
            } catch {
                loadError = error.localizedDescription
                return
            }
        } while again
    }

    /// Loads the turns before the oldest one held.
    func showEarlier(store: ClientStore) async {
        guard hasEarlier, !loadingEarlier, let oldest = turns.first?.id else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let page = try? await store.request(command(after: ReadableCursor.before(oldest)), as: ReadableTurnsPage.self,
                                                  timeout: .seconds(30)),
              page.available, let more = page.hasEarlier else { hasEarlier = false; return }
        let known = Set(turns.map(\.id))
        let older = ReadableFeedMerge.deduplicated(page.turns).filter { !known.contains($0.id) }
        hasEarlier = more && !older.isEmpty
        if !older.isEmpty { turns = older + turns }
    }

    func apply(_ page: ReadableTurnsPage, first: Bool = false) {
        available = page.available
        reason = page.reason
        guard page.available else { turns = []; cursor = nil; return }
        if let c = page.cursor { cursor = c }
        if first || turns.isEmpty, let more = page.hasEarlier { hasEarlier = more }
        turns = Self.merged(turns, page: ReadableFeedMerge.deduplicated(page.turns))
        if turns.count > Self.maxTurns { turns.removeFirst(turns.count - Self.maxTurns); hasEarlier = true }
    }

    /// `incoming` laid over `held`: a page starts at a turn already held (or the oldest unfinished
    /// one), so held turns before it stay, the page replaces the rest, and held turns it no longer
    /// lists after it stay too. A page sharing nothing with what is held is a new conversation.
    nonisolated static func merged(_ held: [ReadableTurn], page incoming: [ReadableTurn]) -> [ReadableTurn] {
        guard !incoming.isEmpty else { return held }
        let known = Dictionary(held.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, new in new })
        guard held.isEmpty || incoming.contains(where: { known[$0.id] != nil }) else { return incoming }
        let ids = Set(incoming.map(\.id))
        let cut = incoming.compactMap { known[$0.id] }.min() ?? held.count
        return held[..<cut].filter { !ids.contains($0.id) } + incoming + held[cut...].filter { !ids.contains($0.id) && $0.streaming != true }
    }

    private func command(after: String?) -> Command {
        switch source {
        case .session(let id): .readableTurns(sessionID: id, after: after)
        case .subagent(let id, let agent): .subagentTurns(sessionID: id, subagentID: agent, after: after)
        case .transcript(let project, let id): .transcriptTurns(projectID: project, transcriptID: id, after: after)
        }
    }
}
