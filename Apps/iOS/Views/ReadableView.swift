import SwiftUI
import JoinerRemoteKit
import UIKit
import JoinerProtocol
import JoinerCore

/// Fetches and holds the readable turns for one session. Pages are upserts keyed by turn id.
@MainActor
@Observable
final class ReadableModel {
    static let maxTurns = 500
    /// Raised by the number of older turns the owner asked to see, so a refresh never drops them.
    private var cap = ReadableModel.maxTurns

    /// Set for a subagent's conversation (read-only); nil for the session itself.
    let subagentID: String?
    init(subagentID: String? = nil) { self.subagentID = subagentID }

    private(set) var turns: [ReadableTurn] = []
    /// The turns laid out for the screen (tool runs folded, newest plan split out). Rebuilt when turns change.
    private(set) var items: [ReadableItem] = []
    /// The session this model last refreshed for; images are fetched against it.
    private(set) var sessionID: SessionID = ""
    /// Nil until the first reply arrives.
    private(set) var available: Bool?
    private(set) var reason: String?
    /// Expansion state, one observable flag per row key: a row reads only its own flag, so one toggle
    /// re-evaluates that row and not every row on screen.
    @Observable
    final class ExpansionFlag { var open = false }
    @ObservationIgnored private var flags: [String: ExpansionFlag] = [:]
    /// Older turns exist before the first one held. Nil-safe: false from daemons that can't page back.
    private(set) var hasEarlier = false
    private(set) var loadingEarlier = false
    /// The turns revision the view last fetched for (`SessionLive.turnsRevision`), so a change of mode
    /// doesn't refetch what the open fetch already got.
    @ObservationIgnored var seenRevision: Int?
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var again = false
    /// The newest turn the daemon's own log held at the last page (`ReadableTurnsPage.cursor`). The
    /// newest turn shown can be a step a hook announced or text still streaming, which the log doesn't
    /// know yet: asking for what follows one of those got the whole last 200 turns back, several
    /// times a second while an agent worked.
    @ObservationIgnored private var cursor: String?
    /// Whether the Mac answers `ReadableCursor.delta` (nil until a page says), and the revision of the
    /// last delta page. Only a session's main conversation asks for deltas.
    @ObservationIgnored private var deltas: Bool?
    @ObservationIgnored private var revision: String?
    private var asksForDeltas: Bool { subagentID == nil && deltas != false }

    /// Show all lists every step, thought and CLI note; Hide successful (the default) reads like Claude
    /// Code's clean view, with the work between messages folded to one line; Zen keeps the conversation,
    /// failed steps, questions and plans to approve.
    var visibility = ReadableVisibility.stored {
        didSet { if oldValue != visibility { rebuild() } }
    }
    var detailed: Bool { visibility == .showAll }

    /// Chat runs and time lines for `items`, worked out with them (`PeerRun.layout`) so rows only look them up.
    private(set) var runs: [String: PeerRun] = [:]
    private(set) var stamps: [String: Date] = [:]
    /// The owner's attached pictures by path, as the transcript image a step got when the agent read
    /// one. The phone can't open the Mac's files, so a picture shows once the agent has looked at it.
    private(set) var ownerPictures: [String: ReadableImage] = [:]

    private func rebuild() {
        items = ReadableItem.build(turns, isSubagent: subagentID != nil, visibility: visibility)
        (runs, stamps) = PeerRun.layout(items)
        let owned = ReadableAttachments.ownerImages(in: turns)
        let pictures = owned.isEmpty ? [:] : ReadableAttachments.readImages(turns, owned: owned)
        if pictures != ownerPictures { ownerPictures = pictures }
        gallery = Self.gallery(items, pictures: pictures, sessionID: sessionID, subagentID: subagentID)
        scheduleStreams()
    }

    /// Every picture the conversation shows, in order, for the full screen viewer to page through.
    private(set) var gallery: [ReadableImages.Source] = []

    private static func gallery(_ items: [ReadableItem], pictures: [String: ReadableImage],
                                sessionID: SessionID, subagentID: String?) -> [ReadableImages.Source] {
        var out: [ReadableImages.Source] = []
        var seen = Set<String>()
        func add(_ images: [ReadableImage]) {
            for image in images {
                let s = ReadableImages.Source(sessionID: sessionID, subagentID: subagentID, image: image)
                if seen.insert(s.key).inserted { out.append(s) }
            }
        }
        for item in items {
            switch item {
            case .owner(let t):
                add((t.images ?? []) + ReadableAttachments.split(t.text).paths.compactMap { pictures[$0] })
            case .agent(let t): add(t.images ?? [])
            case .tools(let turns): for t in turns { add(t.images ?? []) }
            default: break
            }
        }
        return out
    }

    // MARK: Messages on their way

    /// A message sent from the phone that the conversation doesn't show yet.
    struct Pending: Identifiable, Hashable {
        let id = UUID()
        var text: String
        var at: Date
        var delivery: Delivery = .sending
        /// The gateway request id for this send attempt. A same-request retry reuses it so the
        /// gateway can return the original outcome or report uncertainty without duplicating;
        /// a deliberate resend mints a new id.
        var requestID: String = UUID().uuidString.uppercased()
        /// True after a transport timeout or disconnect where retrying the same request id is safe.
        /// False once the gateway already reported an ambiguous receipt after restart.
        var canRetrySameRequest = false
        /// The id the Mac follows this message under (`MessageDelivery.id`). Nil until the send call
        /// answers, and from Macs that don't follow messages: then the conversation is watched instead.
        var deliveryID: String?
        /// Why the Mac says it didn't reach the agent (or why delivery is uncertain).
        var reason: String?
        /// Queue or steer, for a message sent through `messageWithMode`. Nil for a plain message.
        var mode: MessageMode?

        enum Delivery: Hashable {
            /// Waiting for the Mac's answer, or for the agent to take it.
            case sending
            /// In the agent's terminal; waiting to show up in the conversation (Macs that don't follow messages).
            case sent
            /// The Mac holds it until the agent can take it.
            case queued
            /// The agent took it; the conversation shows it on the next page.
            case delivered
            /// It never reached the agent.
            case missing
            /// The Mac didn't answer in time: it may have delivered it. Waiting for the conversation to
            /// show it before calling it lost, so it isn't sent twice.
            case checking
        }
    }

    private(set) var pending: [Pending] = []

    func dropPending(_ id: UUID) { pending.removeAll { $0.id == id } }

    func resetPending() { pending.removeAll() }

    private func setDelivery(_ id: UUID, _ d: Pending.Delivery) {
        guard let i = pending.firstIndex(where: { $0.id == id }), pending[i].delivery != d else { return }
        pending[i].delivery = d
    }

    /// Sends a message and follows it. A Mac that follows messages answers with a delivery id and then
    /// reports what became of it (`ClientStore.deliveries`, applied by `track`); nothing is fetched or
    /// matched for those. Older Macs and harnesses without hooks: `ReadableFeedMerge.follow` watches the
    /// conversation for the text. A refusal stays in the bubble with "Send again", so nothing throws.
    func deliver(_ text: String, store: ClientStore, sessionID: SessionID, mode: MessageMode? = nil) async {
        var p = Pending(text: text, at: .now)
        p.mode = mode
        pending.append(p)
        await send(p.id, text: text, requestID: p.requestID, store: store, sessionID: sessionID, mode: mode)
    }

    /// Retries the same logical send using the original request id. Safe after a lost reply or
    /// reconnect: the gateway deduplicates by device + request id and either returns the cached
    /// outcome, redirects an in-flight reply, or reports uncertainty if it restarted.
    func retrySameRequest(_ id: UUID, store: ClientStore) async {
        guard let i = pending.firstIndex(where: { $0.id == id }),
              pending[i].delivery == .checking, pending[i].canRetrySameRequest else { return }
        let p = pending[i]
        pending[i].delivery = .sending
        pending[i].reason = nil
        await send(id, text: p.text, requestID: p.requestID, store: store, sessionID: sessionID, mode: p.mode)
    }

    /// Deliberate resend after checking: mints a new request id so the gateway treats it as a
    /// distinct user-confirmed send. Fetches first: a message that arrived late clears its bubble.
    func resend(_ id: UUID, store: ClientStore) async {
        guard let p = pending.first(where: { $0.id == id }) else { return }
        setDelivery(id, .checking)
        await refresh(store: store, sessionID: sessionID)
        guard pending.contains(where: { $0.id == id }) else { return }
        if ReadableFeedMerge.arrived(p.text, since: p.at, in: turns) { dropPending(id); return }
        let freshRequestID = UUID().uuidString.uppercased()
        if let i = pending.firstIndex(where: { $0.id == id }) {
            pending[i].at = .now
            pending[i].requestID = freshRequestID
            pending[i].canRetrySameRequest = false
            pending[i].delivery = .sending
            pending[i].deliveryID = nil
            pending[i].reason = nil
        }
        await send(id, text: p.text, requestID: freshRequestID, store: store, sessionID: sessionID, mode: p.mode)
    }

    /// One attempt for the bubble `id`; the follow-up runs on after it returns.
    private func send(_ id: UUID, text: String, requestID: String, store: ClientStore, sessionID: SessionID, mode: MessageMode? = nil) async {
        let result: ReadableFeedMerge.SendResult
        var ambiguousReceiptReason: String?
        do {
            let command: Command = mode.map { .messageWithMode(sessionID: sessionID, text: text, mode: $0) }
                ?? .message(sessionID: sessionID, text: text)
            let reply = try await store.request(command, requestID: requestID, timeout: .seconds(15))
            // The daemon holds a queued message itself: it shows as a chip (`Session.queuedMessages`),
            // so the bubble goes away instead of waiting to show up in the conversation.
            if mode != nil, let reply,
               let held = try? JoinerWire.decoder.decode(MessageWithModeReply.self, from: Data(reply.utf8)),
               held.queuedMessageID != nil {
                dropPending(id)
                return
            }
            if let i = pending.firstIndex(where: { $0.id == id }) {
                pending[i].canRetrySameRequest = false
                pending[i].reason = nil
            }
            if let deliveryID = ReadableFeedMerge.deliveryID(reply: reply),
               let i = pending.firstIndex(where: { $0.id == id }) {
                pending[i].deliveryID = deliveryID
                // The first state may have come in before the reply.
                track(store.deliveries, store: store)
                return
            }
            result = ReadableFeedMerge.sendResult(reply: reply)
        } catch {
            if ReadableFeedMerge.deliveryReceiptUncertain(error) {
                ambiguousReceiptReason = error.localizedDescription
                result = .uncertain
            } else {
                result = ReadableFeedMerge.sendResult(error: error)
            }
        }
        if let i = pending.firstIndex(where: { $0.id == id }) {
            switch result {
            case .sent:
                pending[i].delivery = .sent
                pending[i].canRetrySameRequest = false
            case .queued:
                pending[i].delivery = .queued
                pending[i].canRetrySameRequest = false
            case .uncertain:
                pending[i].delivery = .checking
                if let why = ambiguousReceiptReason {
                    pending[i].reason = why
                    pending[i].canRetrySameRequest = false
                } else {
                    pending[i].canRetrySameRequest = true
                }
            case .refused(let why):
                pending[i].delivery = .checking
                pending[i].reason = why
                pending[i].canRetrySameRequest = false
            }
        }
        guard let since = pending.first(where: { $0.id == id })?.at else { return }
        Task { [weak self] in
            let arrival = await ReadableFeedMerge.follow(
                text, since: since, result: result,
                stillPending: { self?.pending.contains { $0.id == id } ?? false },
                working: { store.session(sessionID)?.state == .working },
                refresh: {
                    guard let self else { return [] }
                    await self.refresh(store: store, sessionID: sessionID)
                    return self.turns
                })
            guard let self, self.pending.contains(where: { $0.id == id }) else { return }
            switch arrival {
            case .arrived: self.dropPending(id)
            case .refused(let reason):
                if let i = self.pending.firstIndex(where: { $0.id == id }) { self.pending[i].reason = reason }
                self.setDelivery(id, .missing)
            case .unconfirmed: if result != .queued { self.setDelivery(id, .checking) }
            }
        }
    }

    /// Applies what the Mac reported about the messages this screen sent. A delivered one is fetched
    /// once, so the conversation takes over its bubble.
    func track(_ deliveries: [String: MessageDelivery], store: ClientStore) {
        var fetch = false
        for p in pending {
            guard let did = p.deliveryID, let d = deliveries[did],
                  let i = pending.firstIndex(where: { $0.id == p.id }) else { continue }
            let state = Self.delivery(d.state)
            guard pending[i].delivery != state || pending[i].reason != d.reason else { continue }
            pending[i].delivery = state
            pending[i].reason = d.state == .notDelivered ? d.reason : nil
            if state == .delivered { fetch = true }
            if state == .missing { Haptics.warning() }
        }
        if fetch, !sessionID.isEmpty { Task { await refresh(store: store, sessionID: sessionID) } }
    }

    static func delivery(_ state: MessageDeliveryState) -> Pending.Delivery {
        switch state {
        case .sending: .sending
        case .delivered: .delivered
        case .notDelivered: .missing
        }
    }

    /// The delivery states of this screen's followed messages, for the view to watch.
    func followedStates(in deliveries: [String: MessageDelivery]) -> [MessageDelivery] {
        pending.compactMap { $0.deliveryID.flatMap { deliveries[$0] } }
    }

    /// Why the last fetch failed, while nothing newer has arrived. Shown in place of the spinner.
    private(set) var loadError: String?
    /// Bumps for each fetch that replaces the one in flight; a reply for an older one is dropped.
    @ObservationIgnored private var generation = 0

    /// Fetches what is new since the newest turn we have. Overlapping calls collapse into one follow-up.
    /// `restart` starts over instead of queueing behind a fetch in flight: after a reconnect, that one
    /// went out on the old connection and would only end at its timeout.
    /// A failed fetch is retried twice while the Mac is connected; while it isn't, the view refetches
    /// when the connection comes back (`ClientStore.connected`).
    /// Pushed pages applied whose `.turnsChanged` hasn't come yet. The daemon sends that event after
    /// every push (for older clients), so it needs no pull from a reader the push already brought up to date.
    @ObservationIgnored private var pushCovered = 0

    /// Applies a page the daemon pushed (`ServerEvent.readerDelta`). Returns false when it doesn't fit
    /// what is held, and the caller pulls as before.
    @discardableResult
    func applyPush(_ push: SessionLive.ReaderDelta, sessionID: SessionID) -> Bool {
        guard subagentID == nil, self.sessionID == sessionID, !fetching, available == true || !turns.isEmpty,
              push.page.available, let whole = push.page.expanded(holding: turns) else { return false }
        if let r = push.page.revision { revision = r }
        apply(whole)
        pushCovered += 1
        return true
    }

    /// Whether the `.turnsChanged` events up to now (`bumps` of them) were already covered by pushes.
    /// Spends the covered count; any bump left over needs a pull.
    func spendPush(bumps: Int) -> Bool {
        guard pushCovered > 0 else { return false }
        let covered = pushCovered >= bumps
        pushCovered = covered ? pushCovered - bumps : 0
        return covered
    }

    /// The first page is taking a while: the view says so and offers to try again, instead of a bare
    /// spinner. Set by one timer per first fetch, cleared when a page or an error arrives.
    private(set) var slowFirstPage = false
    static let slowAfter: Duration = .seconds(6)

    func refresh(store: ClientStore, sessionID: SessionID, restart: Bool = false) async {
        pushCovered = 0
        if sessionID != self.sessionID { cursor = nil; revision = nil; deltas = nil }
        self.sessionID = sessionID
        if fetching, !restart { again = true; return }
        generation += 1
        let gen = generation
        fetching = true
        // The loop runs in its own task: the views call this from `.task` modifiers that SwiftUI cancels
        // (one restarts on every turns change of a busy agent), and a cancelled caller used to end the
        // loop after a failure without an error or a retry, leaving the spinner up for good.
        await Task { await self.fetchLoop(store: store, gen: gen) }.value
    }

    private func fetchLoop(store: ClientStore, gen: Int) async {
        defer { if gen == generation { fetching = false; slowFirstPage = false } }
        if turns.isEmpty, !slowFirstPage {
            Task { [weak self] in
                try? await Task.sleep(for: Self.slowAfter)
                guard let self, gen == self.generation, self.fetching, self.turns.isEmpty, self.available == nil else { return }
                self.slowFirstPage = true
            }
        }
        var failures = 0
        repeat {
            again = false
            let after = turns.isEmpty ? nil : (cursor ?? turns.last?.id)
            let delta = asksForDeltas
            // A first page asks for the newest `phoneFirstPage` turns only; Show earlier brings the rest.
            let asked = delta ? ReadableCursor.delta(since: turns.isEmpty ? nil : revision, after: after,
                                                     limit: ReadableCursor.phoneFirstPage) : after
            do {
                // A first page gets longer: it is the one that ends in an error screen when it times out.
                var page = try await Self.decode(store.request(command(after: asked), timeout: .seconds(after == nil ? 30 : 15)))
                // A first page that comes after a newer fetch started (Try again, a reconnect) is still
                // what the screen is waiting for: kept while nothing else has arrived.
                let late = gen != generation
                guard !late || (after == nil && turns.isEmpty) else { return }
                loadError = nil
                slowFirstPage = false
                if delta, page.available {
                    // An older Mac answers as for a first page, without a revision: plain cursors from now on.
                    deltas = page.revision != nil
                    revision = page.revision
                    // A delta that doesn't fit what is held: ask again for whole turns.
                    guard let whole = page.expanded(holding: turns) else { revision = nil; again = true; continue }
                    page = whole
                }
                apply(page, first: after == nil)
                if late { return }
            } catch {
                guard gen == generation else { return }
                failures += 1
                guard store.connected else { loadError = "Waiting for your computer."; slowFirstPage = false; return }
                if failures >= 3 {
                    loadError = "Couldn't load the conversation. \(error.localizedDescription)"
                    slowFirstPage = false
                    return
                }
                try? await Task.sleep(for: .seconds(failures))
                guard gen == generation else { return }
                again = true
            }
        } while again
    }

    struct EmptyReply: LocalizedError { var errorDescription: String? { "The computer sent an empty reply." } }

    /// Decodes a page off the main thread: a first page of 200 turns with tool output is often
    /// hundreds of kilobytes, and decoding it on the main actor stalled scrolling and the first frame.
    nonisolated static func decode(_ json: String?) async throws -> ReadableTurnsPage {
        guard let json else { throw EmptyReply() }
        return try await Task.detached(priority: .userInitiated) {
            try JoinerWire.decoder.decode(ReadableTurnsPage.self, from: Data(json.utf8))
        }.value
    }

    /// A step's whole output, for a step whose page cut it short (`ReadableToolCall.outputCut`). Nil
    /// when the Mac no longer has the turn.
    static func fullOutput(turnID: String, sessionID: SessionID, store: ClientStore) async -> ReadableToolCall? {
        let command = Command.readableTurns(sessionID: sessionID, after: ReadableCursor.output(turnID))
        guard let page = try? await decode(store.request(command, timeout: .seconds(20))) else { return nil }
        return page.turns.first { $0.id == turnID && $0.call?.outputCut != true }?.call
    }

    private func command(after: String?) -> Command {
        subagentID.map { .subagentTurns(sessionID: sessionID, subagentID: $0, after: after) }
            ?? .readableTurns(sessionID: sessionID, after: after)
    }

    /// Fetches up to 150 turns before the oldest one held. A daemon that can't page back answers with
    /// its newest turns and no `hasEarlier`: then the control goes away.
    func showEarlier(store: ClientStore) async {
        guard hasEarlier, !loadingEarlier, let oldest = turns.first?.id else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        // A Mac that sends deltas cuts long output short on earlier pages too (fetched on expand).
        let back = ReadableCursor.before(oldest)
        let asked = asksForDeltas && deltas == true ? ReadableCursor.delta(since: nil, after: back) : back
        guard let page = try? await Self.decode(store.request(command(after: asked), timeout: .seconds(30)))
        else { return }
        guard page.available, let more = page.hasEarlier else { hasEarlier = false; return }
        let known = Set(turns.map(\.id))
        let older = Self.deduped(page.turns).filter { !known.contains($0.id) }
        hasEarlier = more && !older.isEmpty
        guard !older.isEmpty else { return }
        turns = Self.deduped(older + turns)
        cap += older.count
        rebuild()
    }

    /// One turn per id, the last copy winning (the newer state of a turn a page lists twice).
    static func deduped(_ turns: [ReadableTurn]) -> [ReadableTurn] { ReadableFeedMerge.deduplicated(turns) }

    func apply(_ rawPage: ReadableTurnsPage, first: Bool = false) {
        var page = rawPage
        page.turns = Self.deduped(rawPage.turns)
        available = page.available
        reason = page.reason
        guard page.available else { turns = []; items = []; cursor = nil; revision = nil; return }
        if let c = page.cursor { cursor = c }
        if first || turns.isEmpty, let more = page.hasEarlier { hasEarlier = more }
        let before = turns
        let known = Dictionary(turns.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, new in new })
        // A new message in the transcript may be one we sent showing up: matched by its text, so one
        // typed on the Mac doesn't clear the phone's bubble.
        let sent = turns.isEmpty ? [] : page.turns.filter { known[$0.id] == nil && ReadableFeedMerge.isSent($0) }
        if !sent.isEmpty, !pending.isEmpty {
            let shown = ReadableFeedMerge.shownPending(pending.map { .init(id: $0.id, text: $0.text, at: $0.at) }, sent: sent)
            if !shown.isEmpty { pending.removeAll { shown.contains($0.id) } }
        }
        // A page that shares nothing with what we hold is a different conversation (resume or fork).
        if !turns.isEmpty, !page.turns.isEmpty, !page.turns.contains(where: { known[$0.id] != nil }) {
            turns = page.turns
            cap = Self.maxTurns
            hasEarlier = page.hasEarlier ?? false
        } else if !page.turns.isEmpty {
            // The page is in conversation order from its first known turn on. Taking it as is also
            // moves a step a hook showed early (a running command) to where the transcript put it.
            let pageIDs = Set(page.turns.map(\.id))
            let cut = page.turns.compactMap { known[$0.id] }.min() ?? turns.count
            // A turn the daemon was still streaming and no longer lists is gone (a chat-mode text block
            // the transcript now holds under its own id).
            var merged = turns[..<cut].filter { !pageIDs.contains($0.id) && $0.streaming != true }
            merged += page.turns
            merged += turns[cut...].filter { !pageIDs.contains($0.id) && $0.streaming != true }
            merged = Self.deduped(merged)
            if merged != turns { turns = merged }
        }
        if turns.count > cap { turns.removeFirst(turns.count - cap); hasEarlier = true }
        // A page that changed nothing (a refetch on a `.turnsChanged` for a step already shown) costs no relayout.
        if turns != before || items.isEmpty { rebuild() }
    }

    private func flag(_ key: String) -> ExpansionFlag {
        if let f = flags[key] { return f }
        let f = ExpansionFlag()
        flags[key] = f
        return f
    }

    func isExpanded(_ key: String) -> Bool { flag(key).open }

    func toggle(_ key: String) { let f = flag(key); f.open.toggle() }

    private func expand(_ key: String) { let f = flag(key); if !f.open { f.open = true } }

    // MARK: Streaming replies

    /// A reply still streaming, as last parsed. A row reads only its own entry, so a chunk redraws one row.
    @Observable
    final class StreamedReply {
        var text = ""
        var parsed = ReadableStreamParser.Result(full: [], long: false, collapsed: [])
    }
    @ObservationIgnored private var streams: [String: StreamedReply] = [:]
    @ObservationIgnored private let streamParser = ReadableStreamParser()
    /// The newest text waiting to be parsed, per turn; one parse runs per turn at a time and takes the
    /// latest text when it ends, so a burst of chunks costs one parse each time the parser frees up.
    @ObservationIgnored private var streamWanted: [String: String] = [:]
    @ObservationIgnored private var streamBusy: Set<String> = []

    /// The parsed reply for a streaming turn; empty `text` until the first parse lands.
    func streamed(_ id: String) -> StreamedReply {
        if let s = streams[id] { return s }
        let s = StreamedReply()
        streams[id] = s
        return s
    }

    /// Queues a background parse of the new tail of each streaming reply, and forgets replies that ended.
    private func scheduleStreams() {
        var live = Set<String>()
        for t in turns.suffix(12) where t.kind == .agent && t.streaming == true {
            live.insert(t.id)
            if streams[t.id]?.text == t.text, !streamBusy.contains(t.id) { continue }
            streamWanted[t.id] = t.text
            pump(t.id)
        }
        let ended = streams.keys.filter { !live.contains($0) && !streamBusy.contains($0) }
        guard !ended.isEmpty else { return }
        for id in ended { streams[id] = nil; streamWanted[id] = nil }
        let parser = streamParser
        Task { await parser.forget(ended) }
    }

    private func pump(_ id: String) {
        guard !streamBusy.contains(id), let text = streamWanted.removeValue(forKey: id) else { return }
        streamBusy.insert(id)
        let parser = streamParser
        Task { [weak self] in
            let parsed = await parser.parse(id: id, text: text, collapsedLines: ReadableModel.collapsedLines)
            guard let self else { return }
            self.streamBusy.remove(id)
            let s = self.streamed(id)
            s.parsed = parsed
            s.text = text
            self.pump(id)
        }
    }

    /// Replies longer than this many lines show folded until "Show more".
    nonisolated static let collapsedLines = 30

    // MARK: Find

    /// Turn ids that match the find query, oldest first.
    private(set) var findResults: [String] = []
    private(set) var findIndex = 0
    /// The item showing the current match; the view scrolls to it when `findJump` changes.
    private(set) var findItem: String?
    private(set) var findJump = 0
    @ObservationIgnored private var findQuery = ""

    var findCurrent: String? { findResults.indices.contains(findIndex) ? findResults[findIndex] : nil }

    /// Searches the shown turns off the main thread, with the Mac's matching (two characters or more,
    /// case and accents ignored). Stays on the same match while the conversation grows; starts from the
    /// newest for a new query.
    func find(_ query: String) async {
        let q = query.trimmingCharacters(in: .whitespaces)
        let sameQuery = q == findQuery
        findQuery = q
        guard q.count >= 2 else { endFind(); return }
        let turns = self.turns
        let shown = Set(items.flatMap(\.turnIDs))
        let found = await Task.detached(priority: .userInitiated) { ReadableFeedMerge.matches(q, in: turns, shown: shown) }.value
        guard !Task.isCancelled, q == findQuery else { return }
        let previous = sameQuery ? findCurrent : nil
        findResults = found
        findIndex = previous.flatMap { found.firstIndex(of: $0) } ?? max(0, found.count - 1)
        if previous == nil || findCurrent != previous { jumpToMatch() }
    }

    func findStep(_ by: Int) {
        guard !findResults.isEmpty else { return }
        findIndex = (findIndex + by + findResults.count) % findResults.count
        jumpToMatch()
    }

    func endFind() {
        findQuery = ""
        if !findResults.isEmpty { findResults = [] }
        findIndex = 0
        if findItem != nil { findItem = nil }
    }

    /// Opens what hides the current match (its folded steps, the step itself, a long reply) and asks
    /// the view to scroll to it.
    private func jumpToMatch() {
        guard let turnID = findCurrent,
              let item = items.last(where: { $0.turnIDs.contains(turnID) }) else { findItem = nil; return }
        switch item {
        case .tools(let ts):
            let first = ts.first?.id ?? ""
            expand("c:" + first)
            if ts.count > 1 { expand("g:" + first) }
            if let i = ts.firstIndex(where: { $0.id == turnID }),
               ts.count > ReadableToolGroup.visible + 1, i < ts.count - ReadableToolGroup.visible { expand("ga:" + first) }
            expand(turnID)
        case .agent(let t):
            if t.text.split(separator: "\n", omittingEmptySubsequences: false).count > Self.collapsedLines { expand(t.id) }
        case .brief(let t), .proposal(let t): expand(t.id)
        default: break
        }
        findItem = item.id
        findJump += 1
    }
}

/// Parses streaming replies off the main thread with `CommitLatticeMarkdown`: each chunk scans only the
/// new tail, a block is parsed once when it closes (cached by its content hash) and only the open tail
/// block is parsed again. Settled replies go through the same splitter (`ReadableMarkdown.latticeSplit`),
/// so a reply looks the same while it streams and after.
actor ReadableStreamParser {
    struct Result: Sendable {
        var full: [ReadableMarkdown.Block]
        var long: Bool
        /// The first `collapsedLines` lines, parsed; the same as `full` when the reply is short.
        var collapsed: [ReadableMarkdown.Block]
    }

    private var states: [String: CommitLatticeMarkdown] = [:]
    /// Closed blocks, parsed, by content hash. Closed blocks never change, so this is only ever added to.
    private var parsedBlocks: [UInt64: [ReadableMarkdown.Block]] = [:]
    /// A long reply's folded head stops changing once it has its lines, so it is parsed once.
    private var heads: [String: (text: String, blocks: [ReadableMarkdown.Block])] = [:]

    func parse(id: String, text: String, collapsedLines: Int) -> Result {
        if states.count > 8, states[id] == nil { states.removeAll(); heads.removeAll(); parsedBlocks.removeAll() }
        if parsedBlocks.count > 4000 { parsedBlocks.removeAll() }
        var s = states[id] ?? CommitLatticeMarkdown()
        s.update(text)
        states[id] = s
        var full: [ReadableMarkdown.Block] = []
        for b in s.committed {
            if let hit = parsedBlocks[b.contentHash] { full += hit; continue }
            let parsed = ReadableMarkdown.split(b.raw)
            parsedBlocks[b.contentHash] = parsed
            full += parsed
        }
        if let tail = s.tail { full += ReadableMarkdown.split(tail.raw) }
        var lines = 1
        var headEnd = text.utf8.endIndex
        for i in text.utf8.indices where text.utf8[i] == UInt8(ascii: "\n") {
            if lines == collapsedLines { headEnd = i }
            lines += 1
            if lines > collapsedLines { break }
        }
        guard lines > collapsedLines else { return Result(full: full, long: false, collapsed: full) }
        let head = String(text[..<headEnd])
        if let h = heads[id], h.text == head { return Result(full: full, long: true, collapsed: h.blocks) }
        let blocks = ReadableMarkdown.latticeSplit(head)
        heads[id] = (head, blocks)
        return Result(full: full, long: true, collapsed: blocks)
    }

    func forget(_ ids: [String]) {
        for id in ids { states[id] = nil; heads[id] = nil }
    }
}

/// Where the scroll view sits against the end of its content.
private struct ReadableScrollEdge: Equatable {
    var near: Bool
    var height: CGFloat
    var top: CGFloat
    var container: CGFloat

    private var maxTop: CGFloat { max(0, height - container) }
    var atEnd: Bool { top >= maxTop - 1 }
    var pastEnd: Bool { height > container && top > maxTop + 2 }
}

struct ReadableView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var readable: ReadableModel
    var attention: Attention?
    /// The session, for the working and finished lines; nil in a subagent's conversation.
    var session: Session?

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var pinned = true
    @State private var userScrolling = false
    @State private var lastTurnID: String?
    @AppStorage(ReadableVisibility.key) private var visibility = ReadableVisibility.stored

    /// The newest rows are laid out for real. A lazy row's height is a guess SwiftUI revises as rows near it
    /// are drawn, and each revision above the viewport slid the text under the reader (a jump per scroll).
    static let eagerTail = 120

    /// Links in replies that aren't the web or mail (relative files, folders, localhost) open through the computer.
    var body: some View { feed.opensLinks(sessionID: readable.sessionID) }

    @ViewBuilder private var feed: some View {
        let items = readable.items
        let cut = max(0, items.count - Self.eagerTail)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if readable.hasEarlier { earlierButton }
                    ForEach(Array(items.enumerated().prefix(cut)), id: \.element.id) { i, item in
                        feedRow(items, i)
                    }
                }
                ForEach(Array(items.enumerated().dropFirst(cut)), id: \.element.id) { i, item in
                    feedRow(items, i)
                }
                if let attention {
                    RequestCard(attention: attention, session: session, place: .conversation).padding(.top, 18)
                }
                ForEach(readable.pending) { p in
                    PendingBubble(message: p, readable: readable).padding(.top, 16)
                }
                if attention == nil, let s = session { statusLine(s, items: items) }
                Color.clear.frame(height: 12).id("end")
            }
            .textSelection(.enabled)
            .padding(.top, 6)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .scrollIndicators(.hidden)
        .onScrollPhaseChange { _, phase in
            userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        }
        // Following the end stops only when the person scrolls up, never because new output grew the
        // content past the margin; returning near the end follows again. While following, a height change
        // goes back to the end, unless the person is mid-scroll.
        .onScrollGeometryChange(for: ReadableScrollEdge.self) { g in
            ReadableScrollEdge(near: g.contentSize.height <= g.visibleRect.height || g.visibleRect.maxY >= g.contentSize.height - 80,
                               height: g.contentSize.height, top: g.visibleRect.minY, container: g.containerSize.height)
        } action: { old, new in
            let movedUp = new.top < old.top - 0.5 && !old.pastEnd && !new.atEnd
            if movedUp || (userScrolling && !new.near) {
                pinned = false
            } else if new.near, !userScrolling || new.top >= old.top {
                pinned = true
            }
            if pinned, !userScrolling, abs(new.height - old.height) > 0.5 { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: readable.turns.last) { _, _ in if pinned { position.scrollTo(edge: .bottom) } }
        .onChange(of: readable.turns.count) { _, _ in
            // Older turns added at the top must not pull the view to the bottom.
            let newest = readable.turns.last?.id
            // The owner's own message (or the daemon's stand-in for it) always goes to the end.
            let own = readable.turns.last.map { $0.kind == .owner && Date().timeIntervalSince($0.at) < 30 } ?? false
            if newest != lastTurnID, own, !(readable.turns.last.map { ReadablePeerText.parse($0.text) != nil } ?? false) {
                pinned = true
                position.scrollTo(edge: .bottom)
            } else if pinned, newest != lastTurnID { position.scrollTo(edge: .bottom) }
            lastTurnID = newest
        }
        .onChange(of: readable.pending.count) { old, new in
            if new > old { withAnimation(.snappy) { position.scrollTo(edge: .bottom) } }
        }
        .onChange(of: visibility, initial: true) { _, v in readable.visibility = v }
        .onChange(of: readable.findJump) { _, _ in
            guard let id = readable.findItem else { return }
            pinned = false
            withAnimation(.snappy) { position.scrollTo(id: id, anchor: .center) }
        }
        .overlay(alignment: .bottom) {
            if !pinned {
                Button {
                    withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
                } label: {
                    Label(attention == nil ? "Jump to latest" : "The agent is waiting for you", systemImage: "arrow.down")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .foregroundStyle(JC.text)
                .padding(.bottom, 8)
            }
        }
        .overlay {
            if readable.turns.isEmpty && readable.pending.isEmpty {
                if let why = readable.loadError {
                    VStack(spacing: 12) {
                        Text(why).font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center)
                        Button("Try again") {
                            if let store = computer?.store {
                                Task { await readable.refresh(store: store, sessionID: readable.sessionID, restart: true) }
                            }
                        }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(JC.accent)
                    }
                    .padding(.horizontal, 24)
                } else if readable.available == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        if readable.slowFirstPage {
                            Text("Still loading the conversation.").font(.subheadline).foregroundStyle(JC.text2)
                            Button("Try again") {
                                if let store = computer?.store {
                                    Task { await readable.refresh(store: store, sessionID: readable.sessionID, restart: true) }
                                }
                            }
                            .font(.subheadline.weight(.semibold)).foregroundStyle(JC.accent)
                        }
                    }
                    .padding(.horizontal, 24)
                }
                else { Text("Nothing here yet.").font(.subheadline).foregroundStyle(JC.text2) }
            }
        }
    }

    private var earlierButton: some View {
        Button {
            if let store = computer?.store { Task { await readable.showEarlier(store: store) } }
        } label: {
            HStack(spacing: 8) {
                if readable.loadingEarlier { ProgressView().controlSize(.small) }
                Text("Show earlier").font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .foregroundStyle(JC.accent)
        .disabled(readable.loadingEarlier)
        .padding(.bottom, 12)
    }

    private func feedRow(_ items: [ReadableItem], _ i: Int) -> some View {
        let id = items[i].id
        return VStack(alignment: .leading, spacing: 0) {
            // A centered time where the conversation picks up after a gap, as Messages marks one.
            if let at = readable.stamps[id] { ChatTimestamp(date: at).padding(.bottom, 12) }
            row(items[i], isLast: i == items.count - 1, run: readable.runs[id] ?? PeerRun())
        }
            .background {
                // The current find match, marked the way the Mac marks it.
                if readable.findItem == items[i].id {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(JC.accent.opacity(0.12)).padding(-6)
                }
            }
            .padding(.top, i == 0 ? 0 : gap(items[i - 1], items[i]))
    }

    /// One line under the conversation: what it's doing while it works (naming the running step in the
    /// clean view, where the steps are folded), else how it stopped.
    @ViewBuilder
    private func statusLine(_ s: Session, items: [ReadableItem]) -> some View {
        // The Mac's turn markers say when this turn started, and whether the last one ended in an error.
        let marker = computer?.store.live(s.id).turnMarkers.last
        if s.state == .working || s.state == .starting {
            let doing = workingText(s, items: items)
            // Time since the owner's last message; the turn marker or the session's update before any is held.
            let since = readable.turns.last { $0.kind == .owner }?.at
                ?? marker.flatMap { $0.kind == .start ? $0.at : nil } ?? s.updatedAt
            ReadableWorkingLine(activity: doing, since: since).padding(.top, 14)
        } else if !items.isEmpty, let text = Self.endText(s, last: marker) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusMark(state: s.state).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                Text(text).font(.footnote).foregroundStyle(JC.text2)
            }
            .padding(.top, 14)
        }
    }

    /// What the working line says: "Thinking", "Writing", "Running <tool>" from the newest turn while it streams;
    /// the clean view, which folds the steps, names the running step by its line; else the harness's word.
    private func workingText(_ s: Session, items: [ReadableItem]) -> String? {
        let reported = computer?.store.live(s.id).activity ?? s.activity
        let doing = ReadableToolInfo.workingActivity(readable.turns, session: reported)
        if doing == nil || (doing?.hasPrefix("Running ") == true && !readable.detailed),
           case .tools(let ts)? = items.last, let live = ts.last, live.streaming == true {
            return ReadableToolInfo.line(live)
        }
        return doing
    }

    /// How the agent stopped: finished, ended, failed or held. Nil while it's ready and hasn't started.
    static func endText(_ s: Session, last marker: TurnMarker?) -> String? {
        let at = s.updatedAt.formatted(date: .omitted, time: .shortened)
        switch s.state {
        case .done where marker?.kind == .end && marker?.failed == true:
            return "The last turn stopped with an error at \(marker?.at.formatted(date: .omitted, time: .shortened) ?? at)."
        case .done: return "Finished at \(at). Your turn."
        case .exited: return "Stopped at \(at). This agent has ended."
        case .error: return "Stopped with an error at \(at)" + (s.lastMessage.map { ": " + String($0.prefix(140)) } ?? ".")
        case .rateLimited: return "Paused: the account hit its rate limit."
        case .waitingForResources: return "Waiting for the computer to free up resources."
        case .parked: return "Parked."
        default: return nil
        }
    }

    private func gap(_ prev: ReadableItem, _ cur: ReadableItem) -> CGFloat {
        let clean = !readable.detailed
        switch (prev, cur) {
        case (.tools, .tools): return 6
        case (.agent, .tools), (.owner, .tools), (.brief, .tools): return clean ? 8 : 10
        case (.tools, .agent): return clean ? 6 : 12
        case (.thinking, _), (_, .thinking): return 10
        case (.tools, _), (_, .tools), (.plan, _), (_, .plan), (.question, _), (_, .question), (.proposal, _), (_, .proposal): return 12
        case (.peer(let a), .peer(let b)) where PeerKind.sender(a) != nil && PeerKind.sender(a) == PeerKind.sender(b): return 3
        case (.owner, .owner): return 3
        case (.peer, .peer): return 14
        // A bubble keeps clear of the agent's own replies around it.
        case (.peer, _), (_, .peer): return 20
        case (.agent, .owner): return 22
        default: return 18
        }
    }

    @ViewBuilder
    private func row(_ item: ReadableItem, isLast: Bool, run: PeerRun) -> some View {
        switch item {
        case .brief(let t): TaskBrief(turn: t, readable: readable)
        case .owner(let t): OwnerBubble(turn: t, readable: readable, run: run)
        case .agent(let t): AgentText(turn: t, readable: readable)
        case .tools(let ts): ReadableToolGroup(turns: ts, isLast: isLast, readable: readable, clean: !readable.detailed)
        case .thinking(let t): ReadableLiveThinkingRow(turn: t)
        case .plan(let t): ReadablePlanCard(todos: t.call?.todos ?? [])
        case .question(let t): ReadableQuestionRow(turn: t)
        case .proposal(let t): ReadableProposalRow(turn: t, readable: readable)
        case .event(let t): ReadableEventRow(turn: t)
        case .peer(let t): ReadablePeerCard(turn: t, run: run, selfName: session?.displayTitle)
        }
    }
}

/// One spinner and what it's doing: "Running Bash 0:12".
private struct ReadableWorkingLine: View {
    let activity: String?
    let since: Date

    var body: some View {
        HStack(spacing: 8) {
            SpinningRing(color: JC.accent, size: 13)
            Text(activity.flatMap { $0.isEmpty ? nil : $0 } ?? "Working").font(.footnote).foregroundStyle(JC.text2).lineLimit(1)
            RunningElapsed(since: since).font(.caption).foregroundStyle(JC.text2.opacity(0.8)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

/// A message on its way, as a blue bubble with where it stands under it: sending, sent, queued,
/// checking, or not delivered with a red mark and a way to send it again.
private struct PendingBubble: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    let message: ReadableModel.Pending
    var readable: ReadableModel

    private var missing: Bool { message.delivery == .missing }

    /// The text without the attachment paths; a message that is only attachments reads as that.
    private var shownText: String {
        let split = ReadableAttachments.split(message.text)
        let files = OwnerFiles.extract(from: split.text)
        let count = split.paths.count + files.paths.count
        if !files.text.isEmpty || count == 0 { return files.text.isEmpty ? message.text : files.text }
        return count == 1 ? "1 attachment" : "\(count) attachments"
    }

    var body: some View {
        let delivery = ChatDelivery(message.delivery)
        let mark: CGFloat = missing ? ChatStyle.failMark + ChatStyle.avatarGap : 0
        let canCheck = message.delivery == .checking && message.canRetrySameRequest && computer?.store.connected == true
        let again: (() -> Void)? = missing ? { retry() } : (canCheck ? { checkSameRequest() } : nil)
        let id = message.id
        let dismiss: (() -> Void)? = missing || message.delivery == .checking ? { readable.dropPending(id) } : nil
        VStack(alignment: .trailing, spacing: 3) {
            PeerWidth(share: ChatStyle.share, trailing: true, extra: mark) {
                HStack(alignment: .bottom, spacing: ChatStyle.avatarGap) {
                    Text(shownText).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .chatBubble(outgoing: true)
                    if missing { ChatFailMark(retry: again) }
                }
            }
            ChatDeliveryLine(delivery: delivery, reason: message.reason, retry: again, dismiss: dismiss)
                .padding(.trailing, ChatStyle.padH + ChatStyle.tail + mark).padding(.top, 1)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
    }

    /// Retries the same request id without duplicating if the gateway already saw it.
    private func checkSameRequest() {
        guard let store = computer?.store else { return }
        let id = message.id
        Task { await readable.retrySameRequest(id, store: store) }
    }

    /// Sends it again in the same bubble, unless a fresh look at the conversation shows it arrived.
    private func retry() {
        guard let store = computer?.store else { return }
        let id = message.id
        Task { await readable.resend(id, store: store) }
    }
}

// MARK: Owner

/// In a subagent's conversation the first "owner" message is the parent agent's brief, not the owner.
private struct TaskBrief: View {
    var turn: ReadableTurn
    var readable: ReadableModel
    var body: some View {
        let open = readable.isExpanded(turn.id)
        VStack(alignment: .leading, spacing: 6) {
            Text("Task").font(.caption.weight(.semibold)).foregroundStyle(JC.text2)
            Text(turn.text).font(.subheadline).foregroundStyle(JC.text).lineLimit(open ? nil : 6)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JC.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.snappy) { readable.toggle(turn.id) }
        }
        .accessibilityLabel("Task: \(turn.text)")
    }
}

private struct OwnerBubble: View {
    var turn: ReadableTurn
    var readable: ReadableModel
    var run = PeerRun()

    var body: some View {
        // Pictures sent from the Mac's composer arrive as their paths after the text: they show as pictures.
        let imageSplit = ReadableAttachments.split(turn.text)
        // Files the phone or the Mac attached that aren't pictures show as chips.
        let files = OwnerFiles.extract(from: imageSplit.text)
        let split = ReadableAttachments.Split(text: files.text, paths: imageSplit.paths)
        // Claude Code writes "[Image #1]" where a picture was pasted; the picture itself shows above the text.
        let text = (turn.images?.isEmpty ?? true) ? split.text
            : split.text.replacingOccurrences(of: #" ?\[Image #\d+\]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        let images = (turn.images ?? []) + split.paths.compactMap { readable.ownerPictures[$0] }
        // Attached pictures the agent hasn't opened yet: the phone has no copy to show.
        let unseen = split.paths.filter { readable.ownerPictures[$0] == nil }
        // "Delivered" under the newest one until the agent answers, unless a newer message is on its way.
        let delivered = run.delivered && readable.pending.isEmpty
        VStack(alignment: .trailing, spacing: 3) {
            if !images.isEmpty {
                ReadableImageStrip(sessionID: readable.sessionID, subagentID: readable.subagentID, images: images, trailing: true)
                    .padding(.bottom, 3)
            }
            if !unseen.isEmpty {
                Label(unseen.count == 1 ? "1 picture on the computer" : "\(unseen.count) pictures on the computer", systemImage: "photo")
                    .font(.footnote).foregroundStyle(JC.text2)
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(Capsule().fill(JC.surface))
                    .padding(.bottom, 3)
            }
            ForEach(files.paths, id: \.self) { OwnerFileChip(sessionID: readable.sessionID, path: $0).padding(.bottom, 3) }
            if !text.isEmpty {
                PeerWidth(share: ChatStyle.share, trailing: true) {
                    Text(text).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .chatBubble(outgoing: true, tail: run.last)
                }
            }
            if delivered {
                ChatDeliveryLine(delivery: .delivered).padding(.trailing, ChatStyle.padH + ChatStyle.tail).padding(.top, 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contextMenu { Button("Copy message", systemImage: "doc.on.doc") { UIPasteboard.general.string = text } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text.isEmpty ? "You sent an image" : "You said: \(text)" + (split.paths.isEmpty ? "" : ", with a picture"))
    }
}

// MARK: Agent

private struct AgentText: View {
    var turn: ReadableTurn
    var readable: ReadableModel
    @AppStorage(JC.readerSerifKey) private var serif = false

    var body: some View {
        // Blocks, file paths and the long/short split are computed once per turn text, not per body pass.
        // A reply still streaming is parsed off the main thread, a new tail at a time, and shows the last
        // parse until the next lands; its file chips wait until it is complete.
        let streamed = turn.streaming == true ? readable.streamed(turn.id) : nil
        let live = streamed.flatMap { $0.text.isEmpty ? nil : $0.parsed }
        let entry = live == nil ? ReadableRowCache.agent(turn) : nil
        let long = live?.long ?? entry?.long ?? false
        let open = readable.isExpanded(turn.id)
        let blocks = live.map { open || !$0.long ? $0.full : $0.collapsed } ?? entry?.blocks(open: open) ?? []
        let files = entry?.files ?? []
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                switch b {
                case .text(let a):
                    Text(a).font(JC.reading(.body, serif: serif)).foregroundStyle(JC.text).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let code):
                    CodeBlock(code: code)
                }
            }
            if let images = turn.images, !images.isEmpty {
                ReadableImageStrip(sessionID: readable.sessionID, subagentID: readable.subagentID, images: images)
            }
            // Pages, documents and pictures the reply names open on the phone.
            if !files.isEmpty, readable.subagentID == nil { FileChips(sessionID: readable.sessionID, paths: files) }
            // Copy and time on the left, as on the Mac; Show more keeps the right side.
            HStack(spacing: 14) {
                ReplyCopyButton(text: turn.text, at: turn.at)
                Spacer(minLength: 0)
                if long {
                    Button(open ? "Show less" : "Show more") { readable.toggle(turn.id) }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(JC.accent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What an agent reply needs to draw, worked out once per turn text. One entry per turn id: a streaming
/// reply replaces its entry instead of piling up a copy per delta.
@MainActor
enum ReadableRowCache {
    @MainActor
    final class AgentEntry {
        let hash: Int
        let long: Bool
        let files: [String]
        private let text: String
        private let collapsed: [ReadableMarkdown.Block]
        private var full: [ReadableMarkdown.Block]?

        init(text: String) {
            self.text = text
            hash = text.hashValue
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            long = lines.count > ReadableModel.collapsedLines
            let shown = long ? lines.prefix(ReadableModel.collapsedLines).joined(separator: "\n") : text
            collapsed = ReadableMarkdown.latticeSplit(shown)
            files = PreviewablePaths.find(in: text)
        }

        func blocks(open: Bool) -> [ReadableMarkdown.Block] {
            guard open, long else { return collapsed }
            if let full { return full }
            let b = ReadableMarkdown.latticeSplit(text)
            full = b
            return b
        }
    }

    private final class Box { let value: AgentEntry; init(_ v: AgentEntry) { value = v } }
    private final class LabelBox { let sig: Int; let label: String; init(_ s: Int, _ l: String) { sig = s; label = l } }

    private static let agents: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.totalCostLimit = 16 << 20
        return c
    }()
    private static let labels: NSCache<NSString, LabelBox> = {
        let c = NSCache<NSString, LabelBox>()
        c.countLimit = 400
        return c
    }()

    static func agent(_ turn: ReadableTurn) -> AgentEntry {
        let key = turn.id as NSString
        let h = turn.text.hashValue
        if let hit = agents.object(forKey: key), hit.value.hash == h { return hit.value }
        let entry = AgentEntry(text: turn.text)
        agents.setObject(Box(entry), forKey: key, cost: turn.text.utf8.count * 4)
        return entry
    }

    /// `ReadableToolInfo.label` for a run of steps, recomputed only when the run's steps changed.
    static func toolLabel(_ ts: [ReadableTurn]) -> String {
        guard let first = ts.first else { return "" }
        var h = Hasher()
        h.combine(ts.count)
        for t in ts {
            h.combine(t.id)
            h.combine(t.tool)
            h.combine(t.text.utf8.count)
            h.combine(t.call?.path)
            for hunk in t.call?.patch ?? [] { h.combine(hunk.lines.count) }
        }
        let sig = h.finalize()
        let key = first.id as NSString
        if let hit = labels.object(forKey: key), hit.sig == sig { return hit.label }
        let label = ReadableToolInfo.label(ts)
        labels.setObject(LabelBox(sig, label), forKey: key)
        return label
    }
}

/// Under a reply, as on the Mac: a bare copy icon and the time, faint until used. The icon draws
/// small but takes a 44 pt touch target; it turns into a check for a moment once copied.
private struct ReplyCopyButton: View {
    let text: String
    let at: Date
    @State private var copied = false

    var body: some View {
        HStack(spacing: 4) {
            Button {
                UIPasteboard.general.string = text
                copied = true
                Haptics.tap()
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(copied ? JC.green : JC.text2.opacity(0.7))
                    .frame(width: 24, height: 24)
                    // The touch target reaches past the drawn icon, so the row stays short.
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)
            // Line the glyph up with the reply's text edge.
            .padding(.leading, -4)
            .accessibilityLabel(copied ? "Copied" : "Copy reply")
            Text(at.formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(JC.text2.opacity(0.7))
                .accessibilityHidden(true)
        }
    }
}

private struct CodeBlock: View {
    var code: String
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code)
                .font(.system(.footnote, design: .monospaced)).foregroundStyle(JC.text)
                .fixedSize(horizontal: true, vertical: false)
                .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JC.codeFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

@MainActor
enum ReadableMarkdown {
    enum Block: Sendable { case text(AttributedString), code(String) }

    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.totalCostLimit = 8 << 20
        return c
    }()
    private final class Box { let blocks: [Block]; init(_ b: [Block]) { blocks = b } }

    static func blocks(_ markdown: String, cacheKey: String) -> [Block] {
        let key = "\(cacheKey)|\(markdown.hashValue)" as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let out = split(markdown)
        cache.setObject(Box(out), forKey: key, cost: markdown.utf8.count * 4)
        return out
    }

    /// The blocks of a reply as `CommitLatticeMarkdown` cuts it (the same cut a streaming reply gets),
    /// each block split by `split`.
    nonisolated static func latticeSplit(_ markdown: String) -> [Block] {
        CommitLatticeMarkdown.parseFull(markdown).flatMap { split($0.raw) }
    }

    /// Splits fenced code from prose, and prose into paragraphs at blank lines; each keeps its line
    /// breaks and gets inline Markdown. Fences follow `ReadableMarkdownCut` (``` or ~~~, closed by the
    /// same marker), so a streaming reply parsed a tail at a time gives the same blocks as the whole.
    nonisolated static func split(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var prose: [String] = []
        var code: [String] = []
        var fence: String?
        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            prose = []
            guard !joined.isEmpty else { return }
            blocks.append(.text(inline(joined)))
        }
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.replacingOccurrences(of: "\t", with: "    ").trimmingCharacters(in: .whitespaces)
            if let f = fence {
                if ReadableMarkdownCut.closes(trimmed, fence: f) {
                    blocks.append(.code(code.joined(separator: "\n"))); code = []; fence = nil
                } else {
                    code.append(line)
                }
            } else if let f = ReadableMarkdownCut.opens(trimmed) {
                flushProse()
                fence = f
            } else if trimmed.isEmpty {
                flushProse()
            } else {
                prose.append(line)
            }
        }
        if fence != nil { blocks.append(.code(code.joined(separator: "\n"))) } else { flushProse() }
        return blocks
    }

    /// Inline Markdown with headings turned into bold lines and list dashes into bullets.
    nonisolated static func inline(_ text: String) -> AttributedString {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let h = trimmed.firstIndex(where: { $0 != "#" }), trimmed.hasPrefix("#"), trimmed[h] == " " {
                return "**" + trimmed[trimmed.index(after: h)...] + "**"
            }
            let indent = line.prefix { $0 == " " }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") { return indent + "• " + trimmed.dropFirst(2) }
            return line
        }.joined(separator: "\n")
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: lines, options: opts)) ?? AttributedString(text)
    }
}

/// What the CLI shows around its prompt: where the agent works, the model and effort, how full the
/// context is and what the session has cost. Scrolls sideways when it doesn't fit.
struct ReadableStatusLine: View {
    let session: Session
    let metrics: SessionMetrics?

    var body: some View {
        let m = metrics
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                item("folder", Self.folderName(session.worktree?.path ?? session.cwd))
                if let branch = session.worktree?.branch { item("arrow.triangle.branch", branch) }
                if let id = m?.model ?? session.model { item("cpu", ModelName.display(id)) }
                if let effort = m?.effort ?? session.effort { item("gauge.with.dots.needle.50percent", effort) }
                if let p = m?.contextPercent ?? Self.contextFallback(m) {
                    item("circle.dotted", "\(Int(p.rounded()))% context").foregroundStyle(p >= 85 ? JC.amber : JC.text2)
                }
                if let h = m?.cacheHitPercent ?? session.cacheHitRate.map({ $0 * 100 }) {
                    item("memorychip", "\(Int(h.rounded()))% cached")
                }
                if let cost = m?.costUSD, cost > 0 { item("dollarsign.circle", String(format: "$%.2f", cost)) }
                if let added = m?.linesAdded, let removed = m?.linesRemoved, added + removed > 0 {
                    Text("+\(added) −\(removed)")
                }
            }
            .font(.caption).foregroundStyle(JC.text2).lineLimit(1).monospacedDigit()
            .padding(.horizontal, 22)
        }
    }

    private static func contextFallback(_ m: SessionMetrics?) -> Double? {
        guard let used = m?.contextTokens, let window = m?.contextWindow, window > 0 else { return nil }
        return Double(used) / Double(window) * 100
    }

    private func item(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 4) { Image(systemName: icon).font(.caption2); Text(text) }
    }

    /// The last two folders, which is what tells projects apart on a phone.
    static func folderName(_ path: String) -> String {
        ComputerPath.tail(path, count: 2)
    }
}

// MARK: Find

/// Find in conversation, for the navigation bar: the field, "2 of 5", previous and next. Matching is the
/// Mac's (`ReadableFeedMerge.matches`), over the turns the view shows; it runs again as turns arrive.
struct ReadableFindField: View {
    var readable: ReadableModel
    @State private var query = ""
    @FocusState private var focused: Bool

    private struct Key: Equatable { var query: String; var turns: Int }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(JC.text2)
            TextField("Find in conversation", text: $query)
                .font(.subheadline)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { readable.findStep(1) }
            Text(status).font(.caption).foregroundStyle(JC.text2).monospacedDigit().lineLimit(1).fixedSize()
            Button { readable.findStep(-1) } label: {
                Image(systemName: "chevron.up").frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .disabled(readable.findResults.isEmpty)
            .accessibilityLabel("Previous match")
            Button { readable.findStep(1) } label: {
                Image(systemName: "chevron.down").frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .disabled(readable.findResults.isEmpty)
            .accessibilityLabel("Next match")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(JC.accent)
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
        .onDisappear { readable.endFind() }
        // Waits for typing to pause; a newer key cancels the search in flight.
        .task(id: Key(query: query, turns: readable.turns.count)) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await readable.find(query)
        }
    }

    private var status: String {
        if query.trimmingCharacters(in: .whitespaces).count < 2 { return "" }
        return readable.findResults.isEmpty ? "No matches" : "\(readable.findIndex + 1) of \(readable.findResults.count)"
    }
}
