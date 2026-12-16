import AppKit
import SwiftUI
import Foundation
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

@Suite struct ReaderV2PerfTests {
    @Test func workLogFoldingPreservesErrorsAndCutsRowCount() {
        var turns: [ReadableTurn] = [
            ReadableTurn(id: "u1", kind: .owner, text: "Build feature", at: Date()),
        ]
        for i in 0..<10 {
            turns.append(ReadableTurn(id: "t\(i)", kind: .tool, text: "Read file \(i)", at: Date(), tool: "Read"))
        }
        turns.append(ReadableTurn(id: "tErr", kind: .tool, text: "swift test", failed: true, at: Date(), tool: "Bash"))
        turns.append(ReadableTurn(id: "a1", kind: .agent, text: "Fixed it.", at: Date()))

        let showAll = ReaderRow.build(from: turns, visibility: .showAll)
        // 10 consecutive successful tools fold into 1 toolGroup -> 4 rows total (owner, group, error tool, agent).
        #expect(showAll.count == 4)
        #expect(showAll.contains { if case .tool(let t) = $0 { return t.id == "tErr" }; return false })

        let zen = ReaderRow.build(from: turns, visibility: .zen)
        // Zen hides routine tools, ALWAYS keeps owner, failing tool, and agent!
        #expect(zen.count == 3)
        #expect(zen.contains { if case .tool(let t) = $0 { return t.id == "tErr" }; return false })
    }

    @Test func benchmark1000TurnFeedAndSinglePassSyntaxHighlightAndActorCache() async {
        // 1. 1,000-turn synthetic feed folding latency.
        var turns: [ReadableTurn] = []
        turns.reserveCapacity(1000)
        for i in 0..<1000 {
            let kind: ReadableTurn.Kind = i % 10 == 0 ? .owner : (i % 10 == 9 ? .agent : .tool)
            turns.append(ReadableTurn(id: "r\(i)", kind: kind, text: "Turn \(i) sample text", failed: i == 555, at: Date(),
                                      tool: kind == .tool ? "Read" : nil))
        }
        let clock = ContinuousClock()
        let t0 = clock.now
        let folded = ReaderRow.build(from: turns, visibility: .showAll)
        let foldMs = Double((clock.now - t0).components.attoseconds) / 1e15
        print(String(format: "[PERF] ReaderRow.build (1,000 turns -> %d folded rows): %.3f ms", folded.count, foldMs))
        #expect(folded.count < 350) // Massive row count reduction for 120 Hz scrolling!
        #expect(foldMs < 50.0)

        // 2. Single-pass syntax highlighter on a realistic 30 KB Swift source block.
        let sampleCode = String(repeating: """
        public struct Engine: Sendable {
            // Fast linear tokenizer comment
            let count: Int = 42
            func run(_ name: String) -> Bool { return name == "ok" }
        }\n
        """, count: 220)
        let t1 = clock.now
        let highlighted = CodeSyntaxHighlighter.highlight(sampleCode, language: "swift", dark: true)
        let hlMs = Double((clock.now - t1).components.attoseconds) / 1e15
        print(String(format: "[PERF] CodeSyntaxHighlighter (%d KB Swift): %.2f ms", sampleCode.utf8.count / 1024, hlMs))
        #expect(highlighted.length > 0)

        // 3. Background ReaderRenderer actor LRU cache hit rate and bounded diff cap.
        let renderer = ReaderRenderer(maxCacheBytes: 256 * 1024)
        let blocks = CommitLatticeMarkdown.parseFull("# Title\n\nParagraph with **bold**.\n\n```swift\nlet x = 1\n```\n")
        for b in blocks { _ = await renderer.render(block: b, dark: true) }
        let t2 = clock.now
        for _ in 0..<50 {
            for b in blocks { _ = await renderer.render(block: b, dark: true) }
        }
        let cacheMs = Double((clock.now - t2).components.attoseconds) / 1e15
        let st = await renderer.stats()
        print(String(format: "[PERF] ReaderRenderer actor (150 cached lookups): %.2f ms (hits=%d, misses=%d, bytes=%d)",
                     cacheMs, st.hits, st.misses, st.bytes))
        #expect(st.hits == 150 && st.misses == blocks.count)

        let hugeDiff = (0..<1200).map { "+\($0): let line\($0) = true" }.joined(separator: "\n")
        let diffRes = await renderer.renderDiff(hugeDiff, dark: true, maxLines: 400)
        #expect(diffRes.omittedLines == 800)
    }

    // MARK: Lane 2 exit criteria

    @MainActor private func syntheticTurns(_ n: Int) -> [ReadableTurn] {
        (0..<n).map { i in
            let kind: ReadableTurn.Kind = i % 10 == 0 ? .owner : (i % 10 == 9 ? .agent : .tool)
            let text = kind == .agent
                ? "## Result \(i)\n\nParagraph with **bold** and `code`.\n\n```swift\nlet x = \(i)\n```\n\n- one\n- two"
                : "Turn \(i) sample text"
            return ReadableTurn(id: "r\(i)", kind: kind, text: text, at: Date(), tool: kind == .tool ? "Read" : nil)
        }
    }

    @Test @MainActor func firstPaintOf1000TurnsIsUnder150ms() {
        let controller = ReaderTableController(scrollMode: .constant(.followEnd))
        let scroll = controller.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let rows = ReaderRow.build(from: syntheticTurns(1000), visibility: .showAll)
        let clock = ContinuousClock()
        let t0 = clock.now
        controller.apply(rows: rows, dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        let ms = Double((clock.now - t0).components.attoseconds) / 1e15 + Double((clock.now - t0).components.seconds) * 1000
        print(String(format: "[PERF] Reader first paint (%d rows from 1,000 turns): %.1f ms, %d cells built", rows.count, ms, controller.cellsBuilt))
        #expect(ms < 150)
        // Only what is on screen is built, not the transcript.
        #expect(controller.cellsBuilt < 80)
    }

    @Test @MainActor func streamingFiveHundredChunksNeverReparsesCommittedBlocks() {
        let controller = ReaderTableController(scrollMode: .constant(.followEnd))
        var text = ""
        var last: (prefix: NSAttributedString, tail: NSAttributedString?)?
        let clock = ContinuousClock()
        let t0 = clock.now
        for i in 0..<500 {
            text += i % 25 == 24 ? "word \(i)\n\n" : (i % 60 == 59 ? "\n```swift\nlet a = \(i)\n```\n\n" : "word \(i) ")
            let turn = ReadableTurn(id: "s1", kind: .agent, text: text, at: Date(), streaming: true)
            last = controller.agentRender(turn)
        }
        let ms = Double((clock.now - t0).components.attoseconds) / 1e15 + Double((clock.now - t0).components.seconds) * 1000
        print(String(format: "[PERF] Reader streaming 500 chunks: %.1f ms total", ms))
        #expect(controller.streamReparses == 0)
        #expect((last?.prefix.length ?? 0) > 0)
    }

    @Test func settledBlocksAreRenderedOnceNotPerHover() {
        let cache = ReaderRenderCache(maxBytes: 4 * 1024 * 1024)
        let blocks = CommitLatticeMarkdown.parseFull("Intro\n\n```swift\nlet value = 1\nprint(value)\n```\n")
        for b in blocks { _ = cache.render(block: b, dark: true) }
        let first = cache.stats()
        // Hovering a code block, scrolling it away and back: every paint after the first is a cache hit.
        for _ in 0..<200 { for b in blocks { _ = cache.render(block: b, dark: true) } }
        let after = cache.stats()
        #expect(after.misses == first.misses)
        #expect(after.hits == first.hits + 200 * blocks.count)
    }

    @Test func renderAndImageCachesStayUnder96MB() {
        #expect(ReaderCacheBudget.total < 96 * 1024 * 1024)
        let cache = ReaderRenderCache(maxBytes: 256 * 1024)
        for i in 0..<3000 {
            let blocks = CommitLatticeMarkdown.parseFull("Paragraph number \(i) " + String(repeating: "text ", count: 40))
            for b in blocks { _ = cache.render(block: b, dark: i % 2 == 0) }
        }
        #expect(cache.stats().bytes <= 256 * 1024)
        // Decoded images cost their pixels, not their file size.
        let img = NSImage(size: NSSize(width: 100, height: 50))
        img.addRepresentation(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
                                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!)
        #expect(ReaderImageCache.cost(of: img) >= 200 * 100 * 4)
    }

    @Test @MainActor func diffRendersCappedWithShowMore() {
        let state = ReaderRowState()
        let patch = (0..<1200).map { "+line \($0)" }.joined(separator: "\n")
        #expect(state.diff(id: "t", patch: patch, dark: true).omitted == 800)
        state.diffLimit["t"] = 800
        #expect(state.diff(id: "t", patch: patch, dark: true).omitted == 400)
    }

    @Test @MainActor func pushedPagesApplyWithoutPullAndGapsAskForOne() {
        let feed = TranscriptFeed(.session("s"))
        let t0 = Date()
        feed.apply(ReadableTurnsPage(available: true, turns: [
            ReadableTurn(id: "a", kind: .owner, text: "hi", at: t0),
            ReadableTurn(id: "b", kind: .agent, text: "Hello", at: t0, streaming: true)], cursor: "b"), first: true)
        // A delta: b grew by " there".
        let page = ReadableTurnsPage(available: true, turns: [
            ReadableTurn(id: "b", kind: .agent, text: " there", at: t0, streaming: true, textFrom: 5)], cursor: "b", order: ["a", "b"])
        #expect(feed.applyPushed(seq: 1, page: page))
        #expect(feed.turns.last?.text == "Hello there")
        #expect(feed.receivesPushes)
        // A late duplicate is dropped.
        #expect(feed.applyPushed(seq: 1, page: page))
        #expect(feed.turns.last?.text == "Hello there")
        // A delta built on text this feed doesn't hold can't apply: the caller pulls.
        let bad = ReadableTurnsPage(available: true, turns: [
            ReadableTurn(id: "b", kind: .agent, text: "!", at: t0, textFrom: 99)], cursor: "b", order: ["a", "b"])
        #expect(!feed.applyPushed(seq: 2, page: bad))
        // A connection with no pushes goes back to pulling.
        feed.applyPushed(seq: nil, page: nil)
        #expect(!feed.receivesPushes)
    }
}
