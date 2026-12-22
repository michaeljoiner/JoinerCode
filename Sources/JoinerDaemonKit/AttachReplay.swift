import Foundation
import Darwin
import JoinerProtocol

// Attach replay. A new terminal used to get the whole 4 MB output ring, which Ghostty re-parsed on
// every tab reopen, and which still came out wrong once the ring had wrapped past the modes the app
// set at startup (alternate screen, mouse, bracketed paste, kitty keys).
//
// Now the daemon tracks a little terminal state as output streams by (`ScreenTracker`): which
// screen is active, the input modes, and the last point where the screen was wiped clean. Attach
// replays at most 512 KB, starting at that clean point when it is close enough, and otherwise at a
// sequence boundary followed by a forced repaint (a one-row resize, which every full-screen TUI
// answers with a full redraw). Replies to terminal queries are not replayed (the new terminal would
// answer `ESC [ c` again and the answer would land in the agent's input). An ended session keeps
// its last full-screen frame instead of the empty main screen the app left behind on exit.

// MARK: Escape sequence scanner

enum EscapeKind: Sendable, Equatable { case csi, osc, dcs, string, esc }

/// Receives the sequences an `EscapeScanner` finds.
protocol EscapeSink {
    /// When true, the scanner also hands over the plain bytes between sequences.
    var wantsText: Bool { get }
    mutating func text(_ bytes: UnsafeBufferPointer<UInt8>)
    /// `head`: CSI parameter and intermediate bytes, or the first bytes of a string payload (capped).
    /// `last`: the last payload byte of a string. Offsets are absolute stream offsets.
    mutating func sequence(_ kind: EscapeKind, start: Int64, end: Int64, final: UInt8,
                           head: UnsafeBufferPointer<UInt8>, last: UInt8)
}

/// Incremental ECMA-48 tokenizer: sequences may span chunks. Ground text is skipped with memchr,
/// so the cost per chunk is proportional to the number of escape sequences in it.
struct EscapeScanner: Sendable {
    static let headCap = 32
    private enum State: Sendable { case ground, esc, escInter, csi, str, strEsc }
    private var state = State.ground
    private var kind = EscapeKind.esc
    private var start: Int64 = 0
    private var head: [UInt8] = []
    private var last: UInt8 = 0
    private(set) var offset: Int64 = 0

    init() { head.reserveCapacity(Self.headCap) }

    /// True when the scanner is between sequences.
    var isGround: Bool { state == .ground }

    /// Where the sequence the stream currently ends inside began, or nil between sequences.
    var pendingStart: Int64? { state == .ground ? nil : start }

    mutating func feed<S: EscapeSink>(_ data: Data, into sink: inout S) {
        data.withUnsafeBytes { raw in feed(raw.bindMemory(to: UInt8.self), into: &sink) }
    }

    mutating func feed<S: EscapeSink>(_ p: UnsafeBufferPointer<UInt8>, into sink: inout S) {
        guard let base = p.baseAddress, !p.isEmpty else { return }
        let n = p.count
        let origin = offset
        var i = 0
        while i < n {
            switch state {
            case .ground:
                let found = memchr(base + i, 0x1B, n - i)
                let j = found.map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? n
                if j > i, sink.wantsText { sink.text(UnsafeBufferPointer(start: base + i, count: j - i)) }
                if j >= n { i = n; break }
                start = origin + Int64(j); state = .esc; i = j + 1
            case .esc:
                let b = p[i]; i += 1
                switch b {
                case 0x5B: state = .csi; head.removeAll(keepingCapacity: true)            // [
                case 0x5D: beginString(.osc)                                               // ]
                case 0x50: beginString(.dcs)                                               // P
                case 0x58, 0x5E, 0x5F: beginString(.string)                                // X ^ _
                case 0x1B: start = origin + Int64(i - 1)
                case 0x18, 0x1A: state = .ground
                case 0x20...0x2F: state = .escInter; head.removeAll(keepingCapacity: true); head.append(b)
                case 0x30...0x7E:
                    state = .ground
                    emitEmptyHead(.esc, end: origin + Int64(i), final: b, into: &sink)
                default: break   // C0 controls run inside an escape and the escape continues
                }
            case .escInter:
                let b = p[i]; i += 1
                switch b {
                case 0x20...0x2F: if head.count < Self.headCap { head.append(b) }
                case 0x30...0x7E: state = .ground; emit(.esc, end: origin + Int64(i), final: b, into: &sink)
                case 0x1B: start = origin + Int64(i - 1); state = .esc
                case 0x18, 0x1A: state = .ground
                default: break
                }
            case .csi:
                let b = p[i]; i += 1
                switch b {
                case 0x20...0x3F: if head.count < Self.headCap { head.append(b) }
                case 0x40...0x7E: state = .ground; emit(.csi, end: origin + Int64(i), final: b, into: &sink)
                case 0x1B: start = origin + Int64(i - 1); state = .esc
                case 0x18, 0x1A: state = .ground
                default: break
                }
            case .str:
                // Strings end at BEL or ESC \ ; skip their payload quickly.
                while i < n {
                    let b = p[i]
                    if b == 0x07 { i += 1; state = .ground; emit(kind, end: origin + Int64(i), final: 0, into: &sink); break }
                    if b == 0x1B { i += 1; state = .strEsc; break }
                    if b == 0x18 || b == 0x1A { i += 1; state = .ground; break }
                    if head.count < Self.headCap { head.append(b) }
                    last = b
                    i += 1
                }
            case .strEsc:
                let b = p[i]
                if b == 0x5C {
                    i += 1; state = .ground
                    emit(kind, end: origin + Int64(i), final: 0, into: &sink)
                } else {
                    // ESC without `\` ends the string and starts a new sequence.
                    emit(kind, end: origin + Int64(i - 1), final: 0, into: &sink)
                    start = origin + Int64(i - 1); state = .esc
                }
            }
        }
        offset = origin + Int64(n)
    }

    private mutating func beginString(_ k: EscapeKind) {
        state = .str; kind = k; last = 0
        head.removeAll(keepingCapacity: true)
    }

    private func emit<S: EscapeSink>(_ k: EscapeKind, end: Int64, final: UInt8, into sink: inout S) {
        head.withUnsafeBufferPointer { sink.sequence(k, start: start, end: end, final: final, head: $0, last: last) }
    }

    private func emitEmptyHead<S: EscapeSink>(_ k: EscapeKind, end: Int64, final: UInt8, into sink: inout S) {
        sink.sequence(k, start: start, end: end, final: final, head: UnsafeBufferPointer(start: nil, count: 0), last: 0)
    }
}

/// Decimal parameters of a CSI head, skipping a leading private marker (`?`, `>`, `<`, `=`).
func csiParams(_ head: UnsafeBufferPointer<UInt8>) -> [Int?] {
    var out: [Int?] = []
    var cur: Int?
    var any = false
    for b in head {
        switch b {
        case 0x30...0x39: cur = (cur ?? 0) &* 10 &+ Int(b - 0x30); any = true
        case 0x3B, 0x3A: out.append(cur); cur = nil; any = true
        case 0x3C...0x3F: continue
        default: continue
        }
    }
    if any { out.append(cur) }
    return out
}

// MARK: Screen tracking

/// Input modes and the active screen, as far as a replay needs them.
struct TerminalModes: Codable, Sendable, Equatable {
    /// Alternate screen (1049, 1047 or 47).
    var alt = false
    /// DEC private modes that change what the terminal sends: cursor keys, mouse, focus, paste.
    var privateModes: Set<Int> = []
    var cursorHidden = false
    /// Kitty keyboard protocol flags stack (`CSI > flags u` pushes).
    var kitty: [Int] = []
    /// xterm modifyOtherKeys level (`CSI > 4 ; n m`).
    var modifyOtherKeys: Int?

    static let tracked: Set<Int> = [1, 66, 1000, 1002, 1003, 1004, 1005, 1006, 1007, 1015, 1016, 2004, 2031]

    /// Re-applies the current input modes on a fresh terminal after a partial replay.
    var restoreSequence: Data {
        var s = ""
        for m in privateModes.sorted() { s += "\u{1b}[?\(m)h" }
        if let k = kitty.last, k != 0 { s += "\u{1b}[>\(k)u" }
        if let m = modifyOtherKeys, m > 0 { s += "\u{1b}[>4;\(m)m" }
        s += cursorHidden ? "\u{1b}[?25l" : "\u{1b}[?25h"
        return Data(s.utf8)
    }

    /// Turns input reporting off in a terminal whose process is gone, so text selection works.
    static let endedReset = Data(
        "\u{1b}[0m\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1005l\u{1b}[?1006l\u{1b}[?1015l\u{1b}[?1016l\u{1b}[?1004l\u{1b}[?2004l".utf8)
}

/// What the tracker learned from the stream. Offsets are absolute stream offsets.
struct ScreenState: EscapeSink, Sendable {
    var modes = TerminalModes()
    /// Where the alternate screen was last wiped (entered, or cleared with ED 2) while it is active.
    var altClean: Int64?
    /// Where the main screen and its scrollback were last wiped (ED 2 with ED 3, or RIS).
    var mainClean: Int64?
    /// The last alternate screen exit, the clean point it had, and whether anything printed since.
    var lastAltExit: Int64?
    var cleanBeforeExit: Int64?
    var printedSinceExit = true
    /// Alternate screen switches, oldest first, and the state before the first one.
    private(set) var altLog: [(offset: Int64, alt: Bool)] = []
    private(set) var altBase = false
    private var lastED2: Int64 = -100

    init(initialAlt: Bool = false) { modes.alt = initialAlt; altBase = initialAlt }

    var wantsText: Bool { lastAltExit != nil && !printedSinceExit && !modes.alt }

    mutating func text(_ bytes: UnsafeBufferPointer<UInt8>) {
        for b in bytes where b > 0x20 && b != 0x7F { printedSinceExit = true; return }
    }

    mutating func sequence(_ kind: EscapeKind, start: Int64, end: Int64, final: UInt8,
                           head: UnsafeBufferPointer<UInt8>, last: UInt8) {
        switch kind {
        case .csi: csi(start: start, final: final, head: head)
        case .esc:
            if final == 0x63, head.isEmpty { reset(at: start) }   // ESC c (RIS)
        default: break
        }
    }

    /// Whether the alternate screen was active for the byte at `offset`.
    func altAt(_ offset: Int64) -> Bool {
        var alt = altBase
        for e in altLog { if e.offset <= offset { alt = e.alt } else { break } }
        return alt
    }

    /// Forgets switches older than `floor` (the oldest byte still buffered).
    mutating func prune(before floor: Int64) {
        var drop = 0
        while drop < altLog.count, altLog[drop].offset < floor { altBase = altLog[drop].alt; drop += 1 }
        if altLog.count - drop > 256 { altBase = altLog[altLog.count - 257].alt; drop = altLog.count - 256 }
        if drop > 0 { altLog.removeFirst(drop) }
    }

    private mutating func csi(start: Int64, final: UInt8, head: UnsafeBufferPointer<UInt8>) {
        let marker = head.first ?? 0
        switch final {
        case 0x68, 0x6C:   // h l
            guard marker == 0x3F else { return }
            let on = final == 0x68
            for case let m? in csiParams(head) { setPrivate(m, on, at: start) }
        case 0x4A:         // J
            guard marker != 0x3F else { return }
            let p = csiParams(head).first ?? nil
            if p == 2 {
                lastED2 = start
                if modes.alt { altClean = start }
            } else if p == 3, !modes.alt, start - lastED2 <= 32 {
                mainClean = lastED2
            }
        case 0x75:         // u: kitty keyboard
            let params = csiParams(head)
            switch marker {
            case 0x3E: modes.kitty.append((params.first ?? nil) ?? 0); if modes.kitty.count > 16 { modes.kitty.removeFirst() }
            case 0x3C: modes.kitty.removeLast(min(modes.kitty.count, max(1, (params.first ?? nil) ?? 1)))
            case 0x3D:
                let flags = (params.first ?? nil) ?? 0
                let how = (params.count > 1 ? params[1] : nil) ?? 1
                let cur = modes.kitty.last ?? 0
                let new = how == 2 ? cur | flags : how == 3 ? cur & ~flags : flags
                if modes.kitty.isEmpty { modes.kitty.append(new) } else { modes.kitty[modes.kitty.count - 1] = new }
            default: break
            }
        case 0x6D:         // m: only `CSI > 4 ; n m` matters here
            guard marker == 0x3E else { return }
            let params = csiParams(head)
            if (params.first ?? nil) == 4 {
                let level = (params.count > 1 ? params[1] : nil) ?? 0
                modes.modifyOtherKeys = level > 0 ? level : nil
            }
        case 0x70:         // p: `CSI ! p` soft reset
            if head.count == 1, marker == 0x21 {
                modes.cursorHidden = false
                modes.privateModes.remove(1); modes.privateModes.remove(66)
            }
        default: break
        }
    }

    private mutating func setPrivate(_ m: Int, _ on: Bool, at start: Int64) {
        switch m {
        case 1049, 1047, 47:
            if on {
                if !modes.alt { logAlt(true, at: start) }
                altClean = start
            } else if modes.alt {
                logAlt(false, at: start)
                lastAltExit = start; cleanBeforeExit = altClean
                altClean = nil; printedSinceExit = false
            }
        case 25: modes.cursorHidden = !on
        default:
            guard TerminalModes.tracked.contains(m) else { return }
            if on { modes.privateModes.insert(m) } else { modes.privateModes.remove(m) }
        }
    }

    private mutating func logAlt(_ alt: Bool, at offset: Int64) {
        modes.alt = alt
        altLog.append((offset, alt))
    }

    private mutating func reset(at start: Int64) {
        if modes.alt { logAlt(false, at: start) }
        modes = TerminalModes()
        altClean = nil; mainClean = start
    }
}

/// Live terminal state for one session's output, fed every PTY chunk.
struct ScreenTracker: Sendable {
    private var scanner = EscapeScanner()
    private(set) var state: ScreenState
    /// How many bytes the output ring keeps; older alternate screen switches are dropped. 0 keeps all.
    let capacity: Int
    /// Throttles forced repaints.
    var lastRedrawRequest: Date?

    init(capacity: Int, initialAlt: Bool = false) {
        self.capacity = capacity
        state = ScreenState(initialAlt: initialAlt)
    }

    /// For an agent taken back after a daemon restart: `saved` is the end of its output, `modes` what the last
    /// daemon knew. The modes win, since the output that set them is usually long gone.
    init(capacity: Int, saved: Data, modes: TerminalModes?) {
        self.init(capacity: capacity)
        feed(saved)
        guard let modes else { return }
        if state.modes.alt != modes.alt {
            self.init(capacity: capacity, initialAlt: modes.alt)
            feed(saved)
        }
        // Output that switches screens after the note was made is newer than the note.
        guard state.modes.alt == modes.alt else { return }
        state.modes = modes
    }

    /// Total bytes seen.
    var offset: Int64 { scanner.offset }

    /// Start of an escape sequence the stream ends inside of (its end has not arrived yet).
    var pendingSequenceStart: Int64? { scanner.pendingStart }

    mutating func feed(_ data: Data) {
        scanner.feed(data, into: &state)
        if capacity > 0, scanner.offset > Int64(capacity) { state.prune(before: scanner.offset - Int64(capacity)) }
    }
}

// MARK: Queries

/// Drops terminal queries from replayed output. The live stream keeps them: there the attached
/// terminal is the one being asked.
struct QueryStripper: EscapeSink {
    var skips: [Range<Int64>] = []
    var wantsText: Bool { false }
    mutating func text(_ bytes: UnsafeBufferPointer<UInt8>) {}

    mutating func sequence(_ kind: EscapeKind, start: Int64, end: Int64, final: UInt8,
                           head: UnsafeBufferPointer<UInt8>, last: UInt8) {
        if Self.isQuery(kind, final: final, head: head, last: last) { skips.append(start..<end) }
    }

    static func isQuery(_ kind: EscapeKind, final: UInt8, head: UnsafeBufferPointer<UInt8>, last: UInt8) -> Bool {
        switch kind {
        case .csi:
            switch final {
            case 0x63: return true                                   // c: device attributes
            case 0x6E: return true                                   // n: status and cursor reports
            case 0x71: return head.first == 0x3E                     // > q: XTVERSION
            case 0x75: return head.first == 0x3F                     // ? u: kitty flags
            case 0x70: return head.last == 0x24                      // $ p: DECRQM
            case 0x78: return head.count <= 1                        // x: DECREQTPARM
            case 0x74:                                               // t: window reports (not title push/pop)
                guard head.first.map({ (0x30...0x39).contains($0) }) ?? false,
                      let p = csiParams(head).first ?? nil else { return false }
                return [11, 13, 14, 15, 16, 18, 19, 20, 21].contains(p)
            default: return false
            }
        case .osc:
            guard last == 0x3F else { return false }                 // payload ends with `?`
            var n = 0, digits = 0
            for b in head { guard (0x30...0x39).contains(b) else { break }; n = n * 10 + Int(b - 0x30); digits += 1 }
            guard digits > 0 else { return false }
            return n == 4 || n == 5 || (10...19).contains(n) || n == 52 || n == 7501
        case .dcs:
            guard head.count >= 2 else { return false }
            return (head[0] == 0x2B || head[0] == 0x24) && head[1] == 0x71   // +q XTGETTCAP, $q DECRQSS
        default:
            return false
        }
    }

    /// `data` without the queries in it.
    static func strip(_ data: Data) -> Data {
        var scanner = EscapeScanner()
        var sink = QueryStripper()
        scanner.feed(data, into: &sink)
        guard !sink.skips.isEmpty else { return data }
        var out = Data(capacity: data.count)
        var at = 0
        for r in sink.skips {
            let lo = Int(r.lowerBound), hi = Int(r.upperBound)
            if lo > at { out.append(data[data.startIndex + at ..< data.startIndex + lo]) }
            at = max(at, hi)
        }
        if at < data.count { out.append(data[(data.startIndex + at)...]) }
        return out
    }
}

// MARK: Planning

struct ReplayPlan: Sendable, Equatable {
    var data: Data
    /// The replay may not reproduce the screen exactly; ask the app to repaint.
    var needsRedraw: Bool
    /// Stream offset the replayed bytes start at.
    var start: Int64
}

enum ReplayPlanner {
    /// Most bytes a live attach replays.
    static let liveCap = 512 << 10
    /// How far back an ended session's replay looks for a clean full-screen frame.
    static let endedSearch = 2 << 20

    /// Builds the replay for `window`, the newest bytes of a stream that `tracker` has seen in full
    /// (the window ends at `tracker.offset`).
    /// - Parameters:
    ///   - streamStart: the window starts at the first byte the program wrote.
    ///   - ended: the program is gone; keep its last full-screen frame and leave input reporting off.
    ///   - agentOwnsTerminal: the program was the agent itself, not a shell, so what it printed on the
    ///     main screen after leaving full screen is only a goodbye ("Resume this session with...").
    static func plan(window: Data, tracker: ScreenTracker, streamStart: Bool, cap: Int,
                     cleanSearch: Int, ended: Bool, agentOwnsTerminal: Bool = false) -> ReplayPlan {
        let st = tracker.state
        let windowStart = tracker.offset - Int64(window.count)
        var bodyEnd = tracker.offset
        var alt = st.modes.alt
        var clean = alt ? st.altClean : st.mainClean
        if ended, !alt, let x = st.lastAltExit, !st.printedSinceExit || agentOwnsTerminal, x > windowStart {
            // It left the alternate screen on exit and printed nothing that matters: show the last frame.
            bodyEnd = x; alt = true; clean = st.cleanBeforeExit
        }
        // The last read can end inside an escape sequence or a UTF-8 character. The restore sequence
        // goes before that unfinished piece, which is sent after it so the live stream completes it.
        var tailFrom = tracker.offset
        if bodyEnd == tracker.offset {
            (bodyEnd, tailFrom) = completeEnd(window, windowStart: windowStart, tracker: tracker)
        }
        let floor = max(windowStart, bodyEnd - Int64(cleanSearch))
        var start: Int64
        var exact: Bool
        if let c = clean, c >= floor {
            start = c; exact = true
        } else if streamStart, bodyEnd - windowStart <= Int64(cap) {
            start = windowStart; exact = true
        } else {
            let from = max(windowStart, bodyEnd - Int64(cap))
            start = safeStart(window, windowStart: windowStart, from: from, preferLine: !st.altAt(from))
            exact = false
        }
        start = min(start, bodyEnd)
        var out = Data("\u{1b}[0m".utf8)
        if st.altAt(start) || (alt && start == bodyEnd) { out.append(Data("\u{1b}[?1049h\u{1b}[H\u{1b}[2J".utf8)) }
        let lo = window.startIndex + Int(start - windowStart), hi = window.startIndex + Int(bodyEnd - windowStart)
        out.append(QueryStripper.strip(Data(window[lo..<hi])))
        out.append(ended ? TerminalModes.endedReset : st.modes.restoreSequence)
        // An ended stream never completes its unfinished piece, so it is dropped there.
        if !ended, tailFrom < tracker.offset { out.append(window[(window.startIndex + Int(tailFrom - windowStart))...]) }
        return ReplayPlan(data: out, needsRedraw: !exact && !ended && st.modes.alt, start: start)
    }

    /// Where the replay body may end: before an escape sequence or UTF-8 character that the window
    /// ends inside of. `tailFrom` is where the unfinished bytes to send after the restore begin; a
    /// sequence that started before the window can't be resent, so its bytes are left out.
    static func completeEnd(_ window: Data, windowStart: Int64, tracker: ScreenTracker) -> (end: Int64, tailFrom: Int64) {
        let end = tracker.offset
        if let p = tracker.pendingSequenceStart {
            return p >= windowStart ? (p, p) : (windowStart, end)
        }
        let cut = window.withUnsafeBytes { raw -> Int64 in
            let p = raw.bindMemory(to: UInt8.self)
            var i = p.count, cont = 0
            while i > 0, cont < 3, (0x80...0xBF).contains(p[i - 1]) { i -= 1; cont += 1 }
            guard i > 0 else { return end }
            let need: Int
            switch p[i - 1] {
            case 0xC2...0xDF: need = 1
            case 0xE0...0xEF: need = 2
            case 0xF0...0xF4: need = 3
            default: return end
            }
            return cont < need ? end - Int64(cont + 1) : end
        }
        return (cut, cut)
    }

    /// Replay for saved output (a transcript file tail), with no live tracker behind it.
    static func planSaved(_ window: Data, isWholeStream: Bool, agentOwnsTerminal: Bool = false) -> ReplayPlan {
        var t = ScreenTracker(capacity: 0, initialAlt: isWholeStream ? false : guessInitialAlt(window))
        t.feed(window)
        return plan(window: window, tracker: t, streamStart: isWholeStream, cap: liveCap,
                    cleanSearch: endedSearch, ended: true, agentOwnsTerminal: agentOwnsTerminal)
    }

    /// Whether a stream cut at an arbitrary point was on the alternate screen at its first byte.
    static func guessInitialAlt(_ window: Data) -> Bool {
        let enter = window.range(of: Data("\u{1b}[?1049h".utf8))?.lowerBound
        let exit = window.range(of: Data("\u{1b}[?1049l".utf8))?.lowerBound
        switch (enter, exit) {
        case let (e?, x?): return x < e
        case (nil, _?): return true
        case (_?, nil): return false
        default:
            // No switch in sight: full-screen TUIs track the mouse, line-mode programs don't.
            return ["\u{1b}[?1000h", "\u{1b}[?1002h", "\u{1b}[?1003h"].contains { window.range(of: Data($0.utf8)) != nil }
        }
    }

    /// A position at or after `from` that is not inside an escape sequence or a UTF-8 character:
    /// the next line start (main screen) or the next CSI or OSC introducer.
    static func safeStart(_ window: Data, windowStart: Int64, from: Int64, preferLine: Bool) -> Int64 {
        let begin = Int(from - windowStart)
        let limit = min(window.count, begin + (64 << 10))
        return window.withUnsafeBytes { raw -> Int64 in
            let p = raw.bindMemory(to: UInt8.self)
            if preferLine {
                var i = begin
                while i < limit { if p[i] == 0x0A { return windowStart + Int64(i + 1) }; i += 1 }
            }
            var i = begin
            while i + 1 < limit {
                if p[i] == 0x1B, p[i + 1] == 0x5B || p[i + 1] == 0x5D { return windowStart + Int64(i) }
                i += 1
            }
            i = begin
            while i < window.count, (0x80...0xBF).contains(p[i]) { i += 1 }
            return windowStart + Int64(i)
        }
    }
}

// MARK: Daemon

extension Daemon {
    /// Sends a new terminal what it needs to show `l`'s screen, then (while it runs) the live stream.
    func attachReplay(_ c: Connection, _ l: LiveSession, cols: Int, rows: Int) {
        // Already attached: this is an overflow resync into a terminal that shows part of the stream and
        // has whatever modes the dropped backlog left on. The replay is built for a fresh terminal, so
        // make it one (ESC c, a full reset); otherwise a main-screen replay lands on top of the old
        // text and a mode the lost bytes turned off (mouse, kitty keys, paste) stays on.
        if l.attachers[c.id] != nil { c.writer.write(Self.resyncReset) }
        var resized = false
        if cols > 0, rows > 0, !l.exited {
            let cur = PTY.windowSize(l.master)
            if cur?.cols != cols || cur?.rows != rows {
                PTY.setWindowSize(l.master, cols: cols, rows: rows)
                resized = true   // the app repaints on its own
                reportWindowSize(l)
            }
        }
        // Forget the last size sent: on a resync it may have been in the backlog that was dropped.
        if !l.exited, c.reportsSize { c.reportedSize = nil; reportWindowSize(c, l) }
        // A screen model (flag) replaces the replay with a snapshot of the visible screen and modes.
        if !l.exited, ScreenModelConfig.snapshots, let m = l.model {
            if let size = PTY.windowSize(l.master) { m.resize(cols: size.cols, rows: size.rows) }
            if let snapshot = m.attachSnapshot() {
                c.writer.write(snapshot)
                l.attachers[c.id] = c
                if !resized { requestRepaint(l) }
                return
            }
        }
        let windowSize = l.exited ? ReplayPlanner.endedSearch : ReplayPlanner.liveCap
        let window = l.ring.suffix(windowSize)
        let plan = ReplayPlanner.plan(window: window, tracker: l.screen,
                                      streamStart: l.screen.offset == Int64(window.count),
                                      cap: ReplayPlanner.liveCap,
                                      cleanSearch: windowSize, ended: l.exited,
                                      agentOwnsTerminal: sessions[l.id].map(Self.agentOwnsTerminal) ?? false)
        c.writer.write(plan.data)
        if l.exited { closeAfterFlush(c); return }
        l.attachers[c.id] = c
        if plan.needsRedraw, !resized { requestRepaint(l) }
    }

    /// RIS: leaves the attached terminal as a fresh one before a resync replay.
    static let resyncReset = Data("\u{1b}c".utf8)

    /// Every harness except a plain terminal tile runs the agent as the session's only program.
    static func agentOwnsTerminal(_ s: Session) -> Bool { s.harnessID != "generic" }

    /// Makes a full-screen app redraw by shrinking the terminal one row and putting it back. A
    /// resize to the same size sends no SIGWINCH, and Node based TUIs ignore a SIGWINCH without a
    /// size change, so the size has to move. At most once a second.
    func requestRepaint(_ l: LiveSession) {
        guard !l.exited, let size = PTY.windowSize(l.master), size.rows > 2, size.cols > 0 else { return }
        let now = Date()
        if let last = l.screen.lastRedrawRequest, now.timeIntervalSince(last) < 1 { return }
        l.screen.lastRedrawRequest = now
        PTY.setWindowSize(l.master, cols: size.cols, rows: size.rows - 1)
        reportWindowSize(l)
        queue.asyncAfter(deadline: .now() + 0.12) { [weak self, weak l] in
            guard let l, !l.exited, let cur = PTY.windowSize(l.master),
                  cur.cols == size.cols, cur.rows == size.rows - 1 else { return }   // resized meanwhile
            PTY.setWindowSize(l.master, cols: size.cols, rows: size.rows)
            self?.reportWindowSize(l)
        }
    }

    /// Tells the session's mirrors (attachers with `reportsSize`) the PTY's size when it changed, as
    /// xterm's `CSI 8 ; rows ; cols t` in the byte stream, so it lands before whatever the agent
    /// draws at the new size. Ghostty attachers size the PTY themselves and are never sent it.
    func reportWindowSize(_ l: LiveSession) {
        guard !l.exited else { return }
        for c in l.attachers.values where c.reportsSize { reportWindowSize(c, l) }
    }

    func reportWindowSize(_ c: Connection, _ l: LiveSession) {
        guard let size = PTY.windowSize(l.master), size.cols > 0, size.rows > 0,
              c.reportedSize?.cols != size.cols || c.reportedSize?.rows != size.rows else { return }
        c.reportedSize = size
        c.writer.write(Data("\u{1B}[8;\(size.rows);\(size.cols)t".utf8))
    }
}
