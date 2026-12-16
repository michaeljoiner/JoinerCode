import Foundation
import Synchronization
import JoinerProtocol

// Pages for readers that ask with `ReadableCursor.delta`: tool output cut short (the rest on request)
// and, on a forward page, only the turns that changed since the reader's revision, with just the
// added text of a reply still being written. Readers that ask with a plain cursor get whole pages as
// before.

/// Tool output on the wire for delta readers.
enum ReadableWire {
    /// About fifteen lines: what a collapsed step and the first look at an expanded one need.
    static let previewChars = 1500

    /// The turn with its output cut to `previewChars` (`outputCut`). Thoughts stay whole: their
    /// rows show them without a fetch.
    static func brief(_ t: ReadableTurn) -> ReadableTurn {
        guard t.tool != ReadableThinking.tool, let out = t.call?.output, out.utf8.count > previewChars else { return t }
        let head = out.prefix(previewChars)
        guard head.endIndex < out.endIndex else { return t }
        var x = t
        x.call?.output = String(head)
        x.call?.outputCut = true
        return x
    }
}

/// What one conversation's delta readers have been sent: the last state of each turn served and the
/// revision it changed at. Revisions come from comparing what is served, so every source (a tailed
/// file, Codex's database, a harness's server, hook steps, chat-mode streaming) gets deltas the same
/// way, and Mac and phone readers share one count. Thread-safe.
final class ReadableDeltaTracker: Sendable {
    let conversationID: String
    /// Changes when the tracker is made again (a daemon restart, a new conversation), so a revision
    /// from an older one is never trusted.
    let epoch: String

    /// Turns remembered, at most. The oldest go first; a reader holding one gets it whole again.
    static let maxEntries = 2000
    /// Text lengths remembered per turn while it only grows.
    static let maxLengths = 64

    private struct Entry: Sendable {
        var last: ReadableTurn
        var rev: Int
        var lastUTF8Count: Int
        /// (revision, UTF-8 length of the text then) since the text last changed other than by growing.
        var lengths: [Mark]
    }
    private struct Mark: Sendable { var rev: Int; var length: Int }
    private struct State: Sendable {
        var rev = 0
        var entries: [String: Entry] = [:]
    }
    private let state = Mutex(State())

    init(conversationID: String) {
        self.conversationID = conversationID
        epoch = String(UInt32.random(in: .min ... .max), radix: 36)
    }

    /// The revision a token names, nil when it is from another tracker.
    private func revision(_ token: String?) -> Int? {
        guard let token, let dot = token.lastIndex(of: "."), token[..<dot] == epoch else { return nil }
        return Int(token[token.index(after: dot)...])
    }

    /// A forward page for a reader that holds revision `since`: changed turns only, listed in
    /// `order`, with added text alone where the text only grew. Without a usable `since`, the whole
    /// page. Output is cut short either way, and the page carries the new `revision`.
    func serve(_ page: ReadableTurnsPage, since: String?) -> ReadableTurnsPage {
        guard page.available else { return page }
        let held = revision(since)
        return state.withLock { st in
            Self.observe(page.turns, &st)
            var p = page
            p.revision = epoch + "." + String(st.rev)
            // A first page or a fresh window replaces what the reader holds: it goes whole.
            guard let s = held, s <= st.rev, page.hasEarlier == nil else {
                p.turns = page.turns.map(ReadableWire.brief)
                return p
            }
            var out: [ReadableTurn] = []
            for t in page.turns {
                guard let e = st.entries[t.id] else { out.append(ReadableWire.brief(t)); continue }
                guard e.rev > s else { continue }
                var x = ReadableWire.brief(t)
                let utf8 = t.text.utf8
                if let have = e.lengths.last(where: { $0.rev <= s }), have.length > 0, have.length <= utf8.count {
                    x.text = String(decoding: utf8[utf8.index(utf8.startIndex, offsetBy: have.length)...], as: UTF8.self)
                    x.textFrom = have.length
                }
                out.append(x)
            }
            p.turns = out
            p.order = page.turns.map(\.id)
            return p
        }
    }

    /// Any other page (earlier turns): remembered, so their whole output can be fetched, and cut short.
    func brief(_ page: ReadableTurnsPage) -> ReadableTurnsPage {
        guard page.available else { return page }
        return state.withLock { st in
            Self.observe(page.turns, &st)
            var p = page
            p.turns = page.turns.map(ReadableWire.brief)
            p.revision = epoch + "." + String(st.rev)
            return p
        }
    }

    /// The turn as last served, output whole.
    func turn(_ id: String) -> ReadableTurn? { state.withLock { $0.entries[id]?.last } }

    /// Fast prefix check using contiguous `memcmp` when available (SIMD-accelerated on Apple Silicon,
    /// with O(1) boundary byte rejection before scanning).
    @inline(__always)
    private static func hasUTF8Prefix(_ haystack: String, prefix: String) -> Bool {
        let pCount = prefix.utf8.count
        guard haystack.utf8.count >= pCount else { return false }
        if pCount == 0 { return true }
        let fast: Bool?? = haystack.utf8.withContiguousStorageIfAvailable { hBuf in
            prefix.utf8.withContiguousStorageIfAvailable { pBuf in
                guard hBuf[pCount - 1] == pBuf[pCount - 1], hBuf[0] == pBuf[0] else { return false }
                return memcmp(hBuf.baseAddress!, pBuf.baseAddress!, pCount) == 0
            }
        }
        return fast.flatMap({ $0 }) ?? haystack.utf8.starts(with: prefix.utf8)
    }

    private static func observe(_ turns: [ReadableTurn], _ st: inout State) {
        for t in turns {
            let length = t.text.utf8.count
            if var e = st.entries[t.id] {
                guard e.last != t else { continue }
                st.rev += 1
                if length >= e.lastUTF8Count, hasUTF8Prefix(t.text, prefix: e.last.text) {
                    e.lastUTF8Count = length
                    e.lengths.append(Mark(rev: st.rev, length: length))
                    if e.lengths.count > maxLengths { e.lengths.removeFirst(e.lengths.count - maxLengths) }
                } else {
                    e.lastUTF8Count = length
                    e.lengths = [Mark(rev: st.rev, length: length)]
                }
                e.last = t
                e.rev = st.rev
                st.entries[t.id] = e
            } else {
                st.rev += 1
                st.entries[t.id] = Entry(last: t, rev: st.rev, lastUTF8Count: length,
                                         lengths: [Mark(rev: st.rev, length: length)])
            }
        }
        if st.entries.count > maxEntries {
            // Keep the most recently changed three quarters.
            let revs = st.entries.values.map(\.rev).sorted()
            let floor = revs[revs.count - maxEntries * 3 / 4]
            st.entries = st.entries.filter { $0.value.rev >= floor }
        }
    }
}

/// One tracker per session, for its current conversation.
enum ReadableDeltas {
    private static let trackers = Mutex<[SessionID: ReadableDeltaTracker]>([:])

    static func tracker(_ sid: SessionID, conversationID: String) -> ReadableDeltaTracker {
        trackers.withLock { all in
            if let t = all[sid], t.conversationID == conversationID { return t }
            let t = ReadableDeltaTracker(conversationID: conversationID)
            all[sid] = t
            return t
        }
    }

    /// The reader went away (the source's lease ran out, the session ended): forget what was sent.
    static func drop(_ sid: SessionID) { trackers.withLock { $0[sid] = nil } }

    /// `page` shaped for `request`: as it is for a plain cursor; for a delta reader, a forward page
    /// as a delta (`forward`) or any other page with output cut short.
    static func shape(_ page: ReadableTurnsPage, _ request: ReadableRequest, sid: SessionID, conversationID: String,
                      forward: Bool) -> ReadableTurnsPage {
        guard request.delta else { return page }
        let t = tracker(sid, conversationID: conversationID)
        return forward ? t.serve(firstPage(page, request), since: request.since) : t.brief(page)
    }

    /// A first page cut to the newest `request.limit` turns (phones ask for fewer than the usual 200);
    /// the older ones come with `ReadableCursor.before`, so `hasEarlier` is set when any were left out.
    /// Any other page is returned as it is.
    static func firstPage(_ page: ReadableTurnsPage, _ request: ReadableRequest) -> ReadableTurnsPage {
        guard let limit = request.limit, request.after == nil, request.since == nil, page.available,
              page.turns.count > limit else { return page }
        var p = page
        p.turns = Array(page.turns.suffix(limit))
        p.hasEarlier = true
        return p
    }

    /// The reply to `ReadableCursor.output`: the turn as last served (output whole), else as the
    /// source still has it. An empty page when neither does.
    static func output(_ id: String, sid: SessionID, conversationID: String,
                       fallback: () -> ReadableTurn?) -> ReadableTurnsPage {
        let served = trackers.withLock { all in all[sid].flatMap { $0.conversationID == conversationID ? $0 : nil } }?.turn(id)
        let t = served ?? fallback()
        return ReadableTurnsPage(available: true, turns: t.map { [$0] } ?? [])
    }
}
