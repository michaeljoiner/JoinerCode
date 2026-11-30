import Foundation
import Testing
import JoinerProtocol
@testable import JoinerCore

/// The Reader merge rules both apps share (lives in JoinerCore; this target is the one that links it).
@Suite struct ReadableFeedMergeTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func owner(_ id: String, _ text: String, at: TimeInterval = 0) -> ReadableTurn {
        ReadableTurn(id: id, kind: .owner, text: text, at: t0.addingTimeInterval(at))
    }

    func pending(_ text: String, at: TimeInterval = 0) -> ReadableFeedMerge.Pending {
        ReadableFeedMerge.Pending(id: UUID(), text: text, at: t0.addingTimeInterval(at))
    }

    @Test func deduplicatedKeepsTheLastCopyInPlace() {
        let a1 = ReadableTurn(id: "a", kind: .agent, text: "old")
        let b = ReadableTurn(id: "b", kind: .agent, text: "b")
        let a2 = ReadableTurn(id: "a", kind: .agent, text: "new")
        let out = ReadableFeedMerge.deduplicated([a1, b, a2])
        #expect(out.map(\.id) == ["b", "a"])
        #expect(out.last?.text == "new")
        #expect(ReadableFeedMerge.deduplicated([a1, b]) == [a1, b])
    }

    @Test func pendingMatchesByTextNotCount() {
        let first = pending("first", at: 0), second = pending("second", at: 1)
        // Only the second message has shown up: the first bubble stays.
        let shown = ReadableFeedMerge.shownPending([first, second], sent: [owner("x", "second", at: 2)])
        #expect(shown == [second.id])
    }

    @Test func pendingIgnoresImageMarkersAndSpacing() {
        let p = pending("look at  this")
        let shown = ReadableFeedMerge.shownPending([p], sent: [owner("x", "[Image #1] look at this", at: 1)])
        #expect(shown == [p.id])
    }

    @Test func rewordedTurnTakesOnlyAnOlderBubble() {
        let p = pending("hello", at: 100)
        // A message typed elsewhere before this bubble was sent must not clear it.
        #expect(ReadableFeedMerge.shownPending([p], sent: [owner("x", "something else", at: 10)]).isEmpty)
        #expect(ReadableFeedMerge.shownPending([p], sent: [owner("x", "something else", at: 101)]) == [p.id])
    }

    @Test func peerTextIsNotSent() {
        let cmd = ReadableTurn(id: "c", kind: .event, text: "/model opus", event: ReadableEvent(style: .command))
        #expect(ReadableFeedMerge.isSent(cmd))
        #expect(ReadableFeedMerge.isSent(owner("o", "hi")))
        #expect(!ReadableFeedMerge.isSent(ReadableTurn(id: "a", kind: .agent, text: "hi")))
    }

    @Test func arrivedLooksOnlyAfterTheSend() {
        let turns = [owner("a", "again", at: 0), owner("b", "other", at: 50)]
        #expect(!ReadableFeedMerge.arrived("again", since: t0.addingTimeInterval(40), in: turns))
        #expect(ReadableFeedMerge.arrived("other", since: t0.addingTimeInterval(40), in: turns))
    }

    @Test func uncertainErrors() {
        #expect(ReadableFeedMerge.deliveryUncertain(ClientStore.RequestError(message: "The daemon did not answer in time.")))
        #expect(!ReadableFeedMerge.deliveryUncertain(ClientStore.RequestError(message: "No such session.")))
    }

    @Test func findMatchesShownTurnsOnly() {
        var tool = ReadableTurn(id: "t", kind: .tool, text: "Bash", tool: "Bash")
        tool.call = ReadableToolCall(input: "ls", output: "Résumé.txt")
        let turns = [owner("a", "nothing"), tool, owner("b", "resume later")]
        #expect(ReadableFeedMerge.matches("resume", in: turns, shown: ["a", "t", "b"]) == ["t", "b"])
        #expect(ReadableFeedMerge.matches("resume", in: turns, shown: ["a", "b"]) == ["b"])
    }

    // MARK: Streaming

    /// Paragraph blocks split at blank lines, fences kept whole: enough to check the cut.
    static func parse(_ s: String) -> [String] {
        var out: [String] = [], cur: [String] = []
        var fence: String?
        func flush() { if !cur.isEmpty { out.append(cur.joined(separator: "\n")); cur = [] } }
        for line in s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let f = fence {
                cur.append(line)
                if ReadableMarkdownCut.closes(trimmed, fence: f) { fence = nil; flush() }
            } else if let f = ReadableMarkdownCut.opens(trimmed) {
                flush(); fence = f; cur.append(line)
            } else if trimmed.isEmpty { flush() } else { cur.append(line) }
        }
        flush()
        return out
    }

    @Test func streamingMatchesAWholeParseAtEveryStep() {
        let full = "One\ntwo\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nThree\n\n~~~~\nx\n\n~~~~\nFour"
        var s = ReadableStreamingMarkdown<String>()
        var end = full.startIndex
        while end < full.endIndex {
            end = full.index(after: end)
            let text = String(full[..<end])
            #expect(s.update(text, parse: Self.parse) == Self.parse(text), "at \(text.count)")
        }
    }

    @Test func streamingStartsOverOnARewrite() {
        var s = ReadableStreamingMarkdown<String>()
        _ = s.update("Alpha\n\nBeta", parse: Self.parse)
        #expect(s.update("Gamma\n\nBeta", parse: Self.parse) == ["Gamma", "Beta"])
    }

    @Test func cutSkipsBlankLinesInsideFences() {
        let src = "a\n\n```\nb\n\nc"[...]
        let cut = ReadableMarkdownCut.stableCut(src)
        #expect(cut.map { String(src[$0...]) } == "```\nb\n\nc")
    }
}
