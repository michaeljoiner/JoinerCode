import Testing
import Foundation
@testable import JoinerDaemonKit

/// A tiny VT model: enough of ECMA-48 to compare what a terminal shows after a full replay with
/// what it shows after a capped one (cursor moves, erases, line feeds, alternate screen).
struct MiniScreen {
    let rows: Int, cols: Int
    var main: [[Character]]
    var alt: [[Character]]
    var onAlt = false
    var row = 0, col = 0
    var saved = (0, 0)
    var queries = 0

    init(rows: Int = 24, cols: Int = 80) {
        self.rows = rows; self.cols = cols
        main = Array(repeating: Array(repeating: " ", count: cols), count: rows)
        alt = main
    }

    var lines: [String] {
        (onAlt ? alt : main).map { String($0).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
    }
    var text: String { lines.joined(separator: "\n").trimmingCharacters(in: .newlines) }

    private mutating func put(_ c: Character) {
        if col >= cols { col = 0; lineFeed() }
        if onAlt { alt[row][col] = c } else { main[row][col] = c }
        col += 1
    }

    private mutating func lineFeed() {
        if row < rows - 1 { row += 1; return }
        if onAlt { alt.removeFirst(); alt.append(Array(repeating: " ", count: cols)) }
        else { main.removeFirst(); main.append(Array(repeating: " ", count: cols)) }
    }

    private mutating func erase(row r: Int, from: Int, to: Int) {
        guard r >= 0, r < rows else { return }
        for c in max(0, from)..<min(cols, max(0, to)) { if onAlt { alt[r][c] = " " } else { main[r][c] = " " } }
    }

    mutating func feed(_ data: Data) {
        let s = Array(String(decoding: data, as: UTF8.self).unicodeScalars)
        var i = 0
        while i < s.count {
            let u = s[i]
            switch u.value {
            case 0x1B:
                i += 1
                guard i < s.count else { return }
                let n = s[i]
                if n == "[" {
                    var params = ""
                    i += 1
                    while i < s.count, !(0x40...0x7E).contains(s[i].value) { params.unicodeScalars.append(s[i]); i += 1 }
                    guard i < s.count else { return }
                    csi(params, s[i])
                } else if n == "]" || n == "P" || n == "_" || n == "^" || n == "X" {
                    i += 1
                    while i < s.count {
                        if s[i].value == 0x07 { break }
                        if s[i].value == 0x1B, i + 1 < s.count, s[i + 1] == "\\" { i += 1; break }
                        i += 1
                    }
                } else if n == "(" || n == ")" {
                    i += 1
                } else if n == "7" {
                    saved = (row, col)
                } else if n == "8" {
                    (row, col) = saved
                } else if n == "c" {
                    self = MiniScreen(rows: rows, cols: cols)
                }
            case 0x0D: col = 0
            case 0x0A: lineFeed()
            case 0x08: col = max(0, col - 1)
            case 0x09: col = min(cols - 1, (col / 8 + 1) * 8)
            case 0..<0x20, 0x7F: break
            default: put(Character(u))
            }
            i += 1
        }
    }

    private mutating func csi(_ p: String, _ f: Unicode.Scalar) {
        let priv = p.hasPrefix("?")
        let nums = p.trimmingCharacters(in: CharacterSet(charactersIn: "?>=<$! ")).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        func n(_ i: Int, _ d: Int) -> Int { (i < nums.count ? nums[i] : nil).flatMap { $0 == 0 ? nil : $0 } ?? d }
        switch f {
        case "A": row = max(0, row - n(0, 1))
        case "B": row = min(rows - 1, row + n(0, 1))
        case "C": col = min(cols - 1, col + n(0, 1))
        case "D": col = max(0, col - n(0, 1))
        case "G": col = min(cols - 1, n(0, 1) - 1)
        case "d": row = min(rows - 1, n(0, 1) - 1)
        case "H", "f": row = min(rows - 1, n(0, 1) - 1); col = min(cols - 1, n(1, 1) - 1)
        case "K":
            switch nums.first ?? 0 {
            case 1: erase(row: row, from: 0, to: col + 1)
            case 2: erase(row: row, from: 0, to: cols)
            default: erase(row: row, from: col, to: cols)
            }
        case "J":
            guard !priv else { return }
            switch nums.first ?? 0 {
            case 1: for r in 0..<row { erase(row: r, from: 0, to: cols) }; erase(row: row, from: 0, to: col + 1)
            case 2, 3: for r in 0..<rows { erase(row: r, from: 0, to: cols) }
            default: erase(row: row, from: col, to: cols); for r in (row + 1)..<rows { erase(row: r, from: 0, to: cols) }
            }
        case "X": erase(row: row, from: col, to: col + n(0, 1))
        case "c", "n": queries += 1
        case "h", "l":
            guard priv else { return }
            for case let m? in nums where m == 1049 || m == 1047 || m == 47 {
                if f == "h", !onAlt {
                    if m == 1049 { saved = (row, col) }
                    onAlt = true
                    alt = Array(repeating: Array(repeating: " ", count: cols), count: rows)
                } else if f == "l", onAlt {
                    onAlt = false
                    if m == 1049 { (row, col) = saved }
                }
            }
        default: break
        }
    }
}

// MARK: Recorded-style streams

enum Streams {
    static let startup = "\u{1b}[?2004h\u{1b}[?1004h\u{1b}[c\u{1b}]7501;?\u{07}\u{1b}[?1049h\u{1b}[2J\u{1b}[H"
        + "\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1006h\u{1b}[>1u"

    /// A full-screen TUI the way Claude Code 2.1.3xx draws: alternate screen, absolute moves, a full
    /// repaint (ED 2) every `repaintEvery` frames and row diffs in between.
    static func fullscreen(frames: Int, repaintEvery: Int, rows: Int = 24) -> Data {
        var out = startup
        for k in 0..<frames {
            if k % repaintEvery == 0 {
                // Claude re-asserts mouse tracking before each full repaint.
                out += "\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?25l\u{1b}[2J\u{1b}[H"
                for r in 1...rows { out += "\u{1b}[\(r);1H\u{1b}[38;2;153;153;153mrow \(r) painted at \(k)\u{1b}[39m" }
            } else {
                let r = 2 + k % (rows - 3)
                out += "\u{1b}[?25l\u{1b}[\(r);3H\u{1b}[Krow \(r) updated at frame \(k) " + String(repeating: "\u{2500}", count: 40)
                out += "\u{1b}[\(rows);1H\u{1b}[K\u{276F} prompt \(k)\u{1b}[?25h"
            }
            if k % 50 == 0 { out += "\u{1b}]7501;state=working:app=claude-code\u{07}" }
            if k % 97 == 0 { out += "\u{1b}[6n" }
        }
        return Data(out.utf8)
    }

    static let exit = "\u{1b}[?1006l\u{1b}[?1003l\u{1b}[?1002l\u{1b}[?1000l\u{1b}[?25h\u{1b}[?1004l\u{1b}[?1049l\u{1b}[?2004l\u{1b}(B\u{0f}"
        + "\u{1b}]7501;state=clear\u{07}\u{1b}]0;\u{07}\u{1b}[?25h"

    static func shell(lines: Int) -> Data {
        var out = "\u{1b}[?2004h"
        for i in 0..<lines { out += "\u{1b}[32m$\u{1b}[0m echo line \(i) " + String(repeating: "x", count: 60) + "\r\n" }
        return Data(out.utf8)
    }
}

func track(_ data: Data, chunk: Int = 4096) -> ScreenTracker {
    var t = ScreenTracker(capacity: RingBuffer.defaultCapacity)
    var i = 0
    while i < data.count { t.feed(data.subdata(in: i..<min(data.count, i + chunk))); i += chunk }
    return t
}

func screen(_ data: Data) -> MiniScreen { var s = MiniScreen(); s.feed(data); return s }

func livePlan(_ data: Data) -> ReplayPlan {
    var ring = RingBuffer()
    ring.append(data)
    let t = track(data)
    let window = ring.suffix(ReplayPlanner.liveCap)
    return ReplayPlanner.plan(window: window, tracker: t, streamStart: t.offset == Int64(window.count),
                              cap: ReplayPlanner.liveCap, cleanSearch: ReplayPlanner.liveCap, ended: false)
}

@Suite struct ReplayTests {
    @Test func ringSuffixMatchesContents() {
        var r = RingBuffer(capacity: 10)
        r.append(Data("abcdef".utf8))
        #expect(String(decoding: r.suffix(3), as: UTF8.self) == "def")
        #expect(String(decoding: r.suffix(99), as: UTF8.self) == "abcdef")
        r.append(Data("ghijklm".utf8))   // wraps: holds defghijklm
        for n in 0...12 { #expect(r.suffix(n) == r.contents().suffix(n)) }
    }

    @Test func scannerStateDoesNotDependOnChunking() {
        let data = Streams.fullscreen(frames: 300, repaintEvery: 40)
        let whole = track(data, chunk: data.count)
        let bytes = track(data, chunk: 1)
        let odd = track(data, chunk: 333)
        #expect(whole.state.modes == bytes.state.modes)
        #expect(whole.state.altClean == bytes.state.altClean)
        #expect(odd.state.altClean == whole.state.altClean)
        #expect(whole.offset == Int64(data.count))
    }

    @Test func trackerFollowsModesAndScreens() {
        let t = track(Streams.fullscreen(frames: 10, repaintEvery: 5))
        #expect(t.state.modes.alt)
        #expect(t.state.modes.privateModes == [2004, 1004, 1000, 1002, 1003, 1006])
        #expect(t.state.modes.kitty == [1])
        #expect(t.state.altClean != nil)

        var data = Streams.fullscreen(frames: 10, repaintEvery: 5)
        data.append(Data(Streams.exit.utf8))
        let ended = track(data)
        #expect(!ended.state.modes.alt)
        #expect(ended.state.modes.privateModes.isEmpty)
        #expect(ended.state.lastAltExit != nil)
        #expect(!ended.state.printedSinceExit)
        #expect(ended.state.altAt(ended.offset - 1) == false)
        #expect(ended.state.altAt(ended.state.lastAltExit! - 1) == true)

        var more = data
        more.append(Data("$ ls\r\n".utf8))
        #expect(track(more).state.printedSinceExit)
    }

    @Test func kittyAndModifyOtherKeys() {
        let t = track(Data("\u{1b}[>1u\u{1b}[>3u\u{1b}[<u\u{1b}[=5;1u\u{1b}[>4;2m".utf8))
        #expect(t.state.modes.kitty == [5])
        #expect(t.state.modes.modifyOtherKeys == 2)
        let restore = String(decoding: t.state.modes.restoreSequence, as: UTF8.self)
        #expect(restore.contains("\u{1b}[>5u"))
        #expect(restore.contains("\u{1b}[>4;2m"))
        #expect(track(Data("\u{1b}[>4;2m\u{1b}[>4m".utf8)).state.modes.modifyOtherKeys == nil)
    }

    @Test func queriesAreStrippedAndEverythingElseKept() {
        let queries = ["\u{1b}[c", "\u{1b}[0c", "\u{1b}[>c", "\u{1b}[6n", "\u{1b}[?996n", "\u{1b}[>0q", "\u{1b}[?u",
                       "\u{1b}[?2026$p", "\u{1b}[14t", "\u{1b}]7501;?\u{07}", "\u{1b}]11;?\u{1b}\\", "\u{1b}]4;1;?\u{07}",
                       "\u{1b}]52;c;?\u{07}", "\u{1b}P+q544e\u{1b}\\"]
        let kept = ["\u{1b}[31m", "\u{1b}[2;5H", "\u{1b}]0;\u{2733} Claude Code\u{07}", "\u{1b}]7501;state=idle\u{07}",
                    "\u{1b}[22;0t", "\u{1b}[?2004h", "\u{1b}[>1u", "\u{1b}]8;;https://x.y/?a\u{07}", "hello \u{2500}"]
        var input = ""
        for (i, q) in queries.enumerated() { input += kept[i % kept.count] + q }
        let out = String(decoding: QueryStripper.strip(Data(input.utf8)), as: UTF8.self)
        for q in queries { #expect(!out.contains(q), "kept \(q.debugDescription)") }
        var expected = ""
        for i in queries.indices { expected += kept[i % kept.count] }
        #expect(out == expected)
    }

    @Test func liveReplayStartsAtTheLastCleanFrame() {
        let data = Streams.fullscreen(frames: 24_000, repaintEvery: 150)
        #expect(data.count > RingBuffer.defaultCapacity)   // the ring has wrapped past startup
        let plan = livePlan(data)
        #expect(!plan.needsRedraw)
        #expect(plan.data.count < 200 << 10)
        let full = screen(data), replay = screen(plan.data)
        #expect(replay.onAlt)
        #expect(replay.text == full.text)
        #expect(replay.queries == 0)
        let tail = String(decoding: plan.data.suffix(200), as: UTF8.self)
        #expect(tail.contains("\u{1b}[?2004h") && tail.contains("\u{1b}[?1006h") && tail.contains("\u{1b}[>1u"))
    }

    @Test func liveReplayWithoutACleanFrameIsCappedAndAsksForARepaint() {
        let data = Streams.fullscreen(frames: 9000, repaintEvery: .max)
        #expect(data.count > 1 << 20)
        let plan = livePlan(data)
        #expect(plan.needsRedraw)
        #expect(plan.data.count <= ReplayPlanner.liveCap + 1024)
        let replay = screen(plan.data)
        #expect(replay.onAlt)
        #expect(replay.queries == 0)
        // Starts on a sequence boundary, so the last frame's rows are intact.
        #expect(replay.lines.last == screen(data).lines.last)
    }

    @Test func endedReplayKeepsTheLastFullScreenFrame() {
        var data = Streams.fullscreen(frames: 3000, repaintEvery: 150)
        let lastFrame = screen(data).text
        data.append(Data(Streams.exit.utf8))
        #expect(screen(data).text.isEmpty)   // a plain replay ends on the empty main screen

        let t = track(data)
        var ring = RingBuffer(); ring.append(data)
        let window = ring.suffix(ReplayPlanner.endedSearch)
        let plan = ReplayPlanner.plan(window: window, tracker: t, streamStart: true, cap: ReplayPlanner.liveCap,
                                      cleanSearch: ReplayPlanner.endedSearch, ended: true)
        #expect(screen(plan.data).text == lastFrame)
        #expect(String(decoding: plan.data.suffix(80), as: UTF8.self).contains("\u{1b}[?1000l"))

        // Same from the saved transcript, read back without a live tracker.
        let saved = ReplayPlanner.planSaved(data.suffix(1 << 20), isWholeStream: false)
        #expect(screen(saved.data).text == lastFrame)
        #expect(ReplayPlanner.planSaved(data, isWholeStream: true).data == plan.data)

        // Claude prints a resume hint after leaving full screen. A shell's prompt there is real
        // content; an agent's goodbye is not, so its tab still shows the last frame.
        var goodbye = data
        goodbye.append(Data("\u{1b}[2mResume this session with:\u{1b}[22m\r\nclaude --resume abc\r\n".utf8))
        #expect(screen(ReplayPlanner.planSaved(goodbye, isWholeStream: true).data).text.hasPrefix("Resume this session"))
        #expect(screen(ReplayPlanner.planSaved(goodbye, isWholeStream: true, agentOwnsTerminal: true).data).text == lastFrame)
    }

    @Test func savedReplayOfAKilledFullScreenAppShowsItsScreen() {
        // The daemon restarted under it: no exit sequence, and the switch to the alternate screen
        // is far behind the part of the file that is read back.
        let data = Streams.fullscreen(frames: 12_000, repaintEvery: 150)
        let window = data.suffix(ReplayPlanner.endedSearch)
        #expect(window.count < data.count)
        #expect(ReplayPlanner.guessInitialAlt(Data(window)))
        let plan = ReplayPlanner.planSaved(Data(window), isWholeStream: false)
        #expect(screen(plan.data).text == screen(data).text)
        #expect(plan.data.count < 200 << 10)
    }

    @Test func mainScreenReplayStartsOnALine() {
        let data = Streams.shell(lines: 20_000)
        let plan = livePlan(data)
        #expect(!plan.needsRedraw)
        #expect(plan.data.count <= ReplayPlanner.liveCap + 64)
        let body = String(decoding: plan.data, as: UTF8.self)
        #expect(body.hasPrefix("\u{1b}[0m\u{1b}[32m$"))
        #expect(screen(plan.data).text == screen(data).text)
    }

    @Test func smallStreamsReplayWhole() {
        let data = Data("\u{1b}[?2004hhello\r\nworld\u{1b}[c".utf8)
        let plan = livePlan(data)
        #expect(String(decoding: plan.data, as: UTF8.self) == "\u{1b}[0m\u{1b}[?2004hhello\r\nworld\u{1b}[?2004h\u{1b}[?25h")
    }

    @Test func clearedShellStartsAfterTheClear() {
        var data = Streams.shell(lines: 200)
        data.append(Data("\u{1b}[H\u{1b}[2J\u{1b}[3J$ after clear\r\n".utf8))
        let plan = livePlan(data)
        #expect(screen(plan.data).text == "$ after clear")
        #expect(plan.data.count < 100)
    }

    /// Replays a real saved transcript when one is named (never committed: it is someone's terminal).
    /// JOINER_REPLAY_FIXTURE=/path/to/session.log swift test --filter ReplayTests
    @Test func recordedTranscriptReplaysTheSameScreen() throws {
        guard let path = ProcessInfo.processInfo.environment["JOINER_REPLAY_FIXTURE"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let full = screen(data)
        let ended = ReplayPlanner.planSaved(data.suffix(ReplayPlanner.endedSearch), isWholeStream: data.count <= ReplayPlanner.endedSearch)
        let live = livePlan(data)
        print("fixture \(data.count) bytes: ended replay \(ended.data.count) bytes, live replay \(live.data.count) bytes, repaint \(live.needsRedraw)")
        if full.onAlt {
            #expect(screen(ended.data).text == full.text)
            if !live.needsRedraw { #expect(screen(live.data).text == full.text) }
        }
        #expect(live.data.count <= ReplayPlanner.liveCap + 1024)
    }
}
