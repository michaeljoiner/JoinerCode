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
    /// Newest pushed page applied (`SessionLive.readerDelta`), -1 before any.
    @ObservationIgnored private var lastDeltaSeq = -1
    /// A pushed page has been applied on this connection: the daemon pushes, so `.turnsChanged` needs no pull.
    @ObservationIgnored private(set) var receivesPushes = false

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

    /// Applies a page the daemon pushed (`DaemonFeature.readerDeltaPush`): no request, no round trip.
    /// Returns false when the page can't be applied to what is held (a turn it builds on is missing,
    /// or it doesn't connect to the held turns); the caller then pulls once, which resynchronises.
    /// `nil` means the connection has no pushes (older daemon, or just reconnected): back to pulling.
    @discardableResult
    func applyPushed(seq: Int?, page: ReadableTurnsPage?) -> Bool {
        guard let seq, let page else { lastDeltaSeq = -1; receivesPushes = false; return true }
        guard case .session = source, available == true else { return false }
        guard seq > lastDeltaSeq else { return true }
        guard let full = page.expanded(holding: turns) else { return false }
        if full.available, !turns.isEmpty, !full.turns.isEmpty {
            let known = Set(turns.map(\.id))
            guard full.turns.contains(where: { known.contains($0.id) }) else { return false }
        }
        lastDeltaSeq = seq
        receivesPushes = true
        apply(full)
        return true
    }

    /// One tool turn's whole output (`ReadableToolCall.outputCut`), nil when the daemon no longer has it.
    func fullOutput(turnID: String, store: ClientStore) async -> String? {
        guard let page = try? await store.request(command(after: ReadableCursor.output(turnID)), as: ReadableTurnsPage.self,
                                                  timeout: .seconds(20)) else { return nil }
        return page.turns.first { $0.id == turnID }?.call?.output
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
        // A sent message's stand-in (the daemon's `ReadableLiveSteps.echoPrefix`) goes once a page no
        // longer lists it, wherever it is held, even one a daemon sent without the streaming mark.
        func stays(_ t: ReadableTurn) -> Bool { !ids.contains(t.id) && !t.id.hasPrefix(Self.echoPrefix) }
        return held[..<cut].filter(stays) + incoming + held[cut...].filter { stays($0) && $0.streaming != true }
    }

    nonisolated static let echoPrefix = "owner-echo-"


    private func command(after: String?) -> Command {
        switch source {
        case .session(let id): .readableTurns(sessionID: id, after: after)
        case .subagent(let id, let agent): .subagentTurns(sessionID: id, subagentID: agent, after: after)
        case .transcript(let project, let id): .transcriptTurns(projectID: project, transcriptID: id, after: after)
        }
    }
}
