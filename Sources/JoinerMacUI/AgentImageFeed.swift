import Foundation
import Observation
import JoinerProtocol
import JoinerCore

/// One agent's pictures, kept current from its readable transcript: the first page when it is made,
/// then what is new each time the daemon says the transcript changed (`SessionLive.turnsRevision`)
/// or a turn starts or ends (which re-arms the daemon's change events after a quiet spell). Nothing
/// runs while the agent is idle. Only the turns that carry a picture are held, without their output.
@MainActor
@Observable
final class AgentImageFeed {
    let sessionID: SessionID
    /// Newest first.
    private(set) var images: [AgentImage] = []
    /// Pictures that arrived since the panel was last open. The first load counts as seen.
    private(set) var unseen = 0
    /// Older turns exist before the oldest one read.
    private(set) var hasEarlier = false
    /// Nil until the first reply; false when the agent's transcript can't be read.
    private(set) var available: Bool?

    @ObservationIgnored private var held: [String: ReadableTurn] = [:]
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var newestID: String?
    @ObservationIgnored private var oldestID: String?
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private weak var store: ClientStore?

    init(sessionID: SessionID) { self.sessionID = sessionID }

    /// Starts following the session's transcript. Called once, by `AgentImageCenter`.
    func start(store: ClientStore) {
        self.store = store
        follow()
        Task { await refresh() }
    }

    /// Re-registers for the next change each time one fires: event driven, no timer.
    private func follow() {
        guard let store else { return }
        let live = store.live(sessionID)
        withObservationTracking {
            _ = live.turnsRevision
            _ = live.turnMarkers.count
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.follow()
                await self.refresh()
            }
        }
    }

    /// Fetches what is new since the newest turn read. Overlapping calls collapse into one follow-up.
    func refresh() async {
        guard let store else { return }
        if fetching { again = true; return }
        fetching = true
        defer { fetching = false }
        repeat {
            again = false
            let after = newestID == nil ? nil : (cursor ?? newestID)
            guard let page = try? await store.request(.readableTurns(sessionID: sessionID, after: after),
                                                      as: ReadableTurnsPage.self, timeout: .seconds(20)) else { return }
            apply(page, first: after == nil)
        } while again
    }

    /// Reads the page before the oldest turn read.
    func loadEarlier() async {
        guard let store, hasEarlier, let oldest = oldestID else { return }
        hasEarlier = false
        guard let page = try? await store.request(.readableTurns(sessionID: sessionID, after: ReadableCursor.before(oldest)),
                                                  as: ReadableTurnsPage.self, timeout: .seconds(30)),
              page.available else { return }
        if let first = page.turns.first?.id { oldestID = first }
        hasEarlier = (page.hasEarlier ?? false) && !page.turns.isEmpty
        hold(page.turns)
        rebuild(markSeen: false)
    }

    func apply(_ page: ReadableTurnsPage, first: Bool) {
        available = page.available
        guard page.available else { return }
        if let c = page.cursor { cursor = c }
        if let last = page.turns.last?.id { newestID = last }
        if first {
            oldestID = page.turns.first?.id
            hasEarlier = page.hasEarlier ?? false
        }
        hold(page.turns)
        // The first load is what was already there, not news.
        rebuild(markSeen: !loaded)
        loaded = true
    }

    /// Keeps the turns that carry a picture (or an owner path that marks one as theirs), lightened.
    private func hold(_ turns: [ReadableTurn]) {
        for t in turns {
            if let kept = Self.lightened(t) { held[t.id] = kept } else { held[t.id] = nil }
        }
    }

    private func rebuild(markSeen: Bool) {
        let list = AgentImageList.build(held.values.sorted { $0.at < $1.at })
        if list != images { images = list }
        if markSeen { seen.formUnion(list.map(\.id)) }
        let count = AgentImageList.unseen(list, seen: seen)
        if count != unseen { unseen = count }
    }

    /// The panel is showing them.
    func markSeen() {
        seen.formUnion(images.map(\.id))
        if unseen != 0 { unseen = 0 }
    }

    /// Puts pictures in without a daemon (demo screens and snapshots).
    func seed(_ list: [AgentImage], unseen count: Int = 0) {
        images = AgentImageList.newestFirst(list)
        seen = Set(images.dropFirst(count).map(\.id))
        unseen = count
        available = true
        loaded = true
    }

    /// The turn as far as the image list needs it, or nil when it has nothing for it.
    nonisolated static func lightened(_ t: ReadableTurn) -> ReadableTurn? {
        switch t.kind {
        case .owner, .event:
            guard t.images?.isEmpty == false || t.text.contains("/") else { return nil }
            var out = ReadableTurn(id: t.id, kind: t.kind, text: t.text, at: t.at, images: t.images)
            out.event = t.event.map { ReadableEvent(style: $0.style, body: nil) }
            return out
        case .tool:
            let path = t.call?.path
            let reads = path.map(ReadableAttachments.isImage) ?? false
            guard t.images?.isEmpty == false || reads else { return nil }
            var call = ReadableToolCall(input: t.call?.input, path: path)
            call.subagentID = t.call?.subagentID
            return ReadableTurn(id: t.id, kind: .tool, text: t.text, failed: t.failed, at: t.at, tool: t.tool,
                                images: t.images, call: call, streaming: t.streaming)
        default:
            return nil
        }
    }
}

/// Every agent's image feed, made on first use and kept for the run (a few small values each), plus
/// pictures handed to an agent's message box ("Send to agent") and the picture open in the viewer.
@MainActor
@Observable
final class AgentImageCenter {
    static let shared = AgentImageCenter()

    @ObservationIgnored private var feeds: [SessionID: AgentImageFeed] = [:]
    /// The pictures open in the window's viewer, nil when it is closed.
    var viewer: ImageViewerState?

    /// The feed for a session, following its transcript from the first call on.
    func feed(for id: SessionID, store: ClientStore) -> AgentImageFeed {
        if let f = feeds[id] { return f }
        let f = AgentImageFeed(sessionID: id)
        feeds[id] = f
        f.start(store: store)
        return f
    }

    /// A feed without a daemon (demo screens and snapshots).
    func seeded(_ id: SessionID, _ list: [AgentImage], unseen: Int = 0) {
        let f = feeds[id] ?? AgentImageFeed(sessionID: id)
        f.seed(list, unseen: unseen)
        feeds[id] = f
    }

}
