import Foundation
import Testing
@testable import JoinerDaemonKit

/// Records where each escape sequence starts and ends.
private struct RangeSink: EscapeSink {
    var ranges: [Range<Int64>] = []
    var wantsText: Bool { false }
    mutating func text(_ bytes: UnsafeBufferPointer<UInt8>) {}
    mutating func sequence(_ kind: EscapeKind, start: Int64, end: Int64, final: UInt8,
                           head: UnsafeBufferPointer<UInt8>, last: UInt8) { ranges.append(start..<end) }
}

@Suite struct AuditAttachReplayTests {
    /// CSI, OSC (BEL and ST ended), a charset escape, keypad mode, and 2, 3 and 4 byte UTF-8.
    static let stream: Data = {
        let parts = [
            "\u{1b}[?2004h", "hello ", "\u{1b}[38;2;10;200;30m", "héllo wörld 日本語 🎉",
            "\u{1b}]0;title ✓\u{07}", "\u{1b}[0m", "\r\n", "\u{1b}(B",
            "\u{1b}]8;;https://x.y/é\u{1b}\\link\u{1b}]8;;\u{1b}\\", "\u{1b}[?1h", "\u{1b}=", "end 🙂ü",
        ]
        return Data(parts.joined().utf8)
    }()

    /// Offsets where a cut splits nothing: outside every sequence and not before a UTF-8 continuation byte.
    static func safeOffsets(_ data: Data) -> Set<Int> {
        var scanner = EscapeScanner()
        var sink = RangeSink()
        scanner.feed(data, into: &sink)
        let bytes = [UInt8](data)
        var safe = Set<Int>()
        for k in 0...bytes.count {
            if sink.ranges.contains(where: { $0.lowerBound < Int64(k) && Int64(k) < $0.upperBound }) { continue }
            if k < bytes.count, (0x80...0xBF).contains(bytes[k]) { continue }
            safe.insert(k)
        }
        return safe
    }

    @Test func replayNeverSplitsASequenceOrACharacterAtAnyCut() throws {
        let stream = Self.stream
        let safe = Self.safeOffsets(stream)
        let reset = Data("\u{1b}[0m".utf8)
        for k in 0...stream.count {
            let window = Data(stream.prefix(k))
            var t = ScreenTracker(capacity: 0)
            t.feed(window)
            let plan = ReplayPlanner.plan(window: window, tracker: t, streamStart: true, cap: ReplayPlanner.liveCap,
                                          cleanSearch: ReplayPlanner.liveCap, ended: false)
            let cut = try #require(safe.filter { $0 <= k }.max())
            var expected = reset
            expected.append(stream.prefix(cut))
            expected.append(t.state.modes.restoreSequence)
            expected.append(stream[cut..<k])
            #expect(plan.data == expected, "cut at \(k): body should end at \(cut)")
            #expect(!plan.needsRedraw)
        }
    }

    @Test func endedReplayDropsTheUnfinishedTail() {
        let stream = Data("ok \u{1b}[38;2;1".utf8)
        var t = ScreenTracker(capacity: 0)
        t.feed(stream)
        let plan = ReplayPlanner.plan(window: stream, tracker: t, streamStart: true, cap: ReplayPlanner.liveCap,
                                      cleanSearch: ReplayPlanner.liveCap, ended: true)
        var expected = Data("\u{1b}[0mok ".utf8)
        expected.append(TerminalModes.endedReset)
        #expect(plan.data == expected)
    }

    @Test func aSequenceThatStartedBeforeTheWindowIsLeftOut() {
        var stream = Data("abc\u{1b}]0;".utf8)
        stream.append(Data(repeating: 0x78, count: 100))   // an OSC payload with no end yet
        var t = ScreenTracker(capacity: 0)
        t.feed(stream)
        let window = Data(stream.suffix(50))
        let plan = ReplayPlanner.plan(window: window, tracker: t, streamStart: false, cap: ReplayPlanner.liveCap,
                                      cleanSearch: ReplayPlanner.liveCap, ended: false)
        var expected = Data("\u{1b}[0m".utf8)
        expected.append(t.state.modes.restoreSequence)
        #expect(plan.data == expected)
    }
}
