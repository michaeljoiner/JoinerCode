import AppKit
import SwiftUI
import Foundation
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

@Suite struct ReaderThinkingRowTests {
    private func thought(_ id: String, _ label: String = "Thought", output: String? = nil, streaming: Bool? = nil) -> ReadableTurn {
        ReadableTurn(id: id, kind: .tool, text: label, tool: ReadableToolName.thinking,
                     call: output.map { ReadableToolCall(output: $0) }, streaming: streaming)
    }

    @Test func consecutiveThoughtsFoldIntoOneRowUnderTheFirstID() {
        let turns = [
            ReadableTurn(id: "o", kind: .owner, text: "Go"),
            thought("t1", output: "First idea."), thought("t2", "Thought for 4s"), thought("t3", output: "Second idea."),
            ReadableTurn(id: "a", kind: .agent, text: "Done."),
        ]
        let rows = ReaderRow.build(from: turns, visibility: .showAll)
        #expect(rows.map(\.id) == ["o", "t1", "a"])
        guard case .tool(let t) = rows[1] else { Issue.record("expected one thinking row"); return }
        #expect(t.text == "Thought for 4s")
        #expect(t.call?.output == "First idea.\n\nSecond idea.")
        #expect(t.streaming == nil)
        #expect(ReaderThinking.title(t) == "Thought for 4s")
    }

    @Test func onlyTheNewestBlockDecidesWhetherItStillThinks() {
        let live = ReaderThinking.merged([thought("t1", output: "a"), thought("t2", output: "b", streaming: true)])
        #expect(live.count == 1 && live[0].id == "t1" && live[0].streaming == true)
        #expect(ReaderThinking.title(live[0]) == "Thinking")
        let done = ReaderThinking.merged([thought("t1", output: "a", streaming: true), thought("t2", output: "b")])
        #expect(done[0].streaming == nil)
        #expect(ReaderThinking.title(done[0]) == "Thought")
    }

    @Test func thoughtsSplitByAToolStaySeparate() {
        let turns = [thought("t1"), ReadableTurn(id: "r", kind: .tool, text: "a.swift", tool: "Read"), thought("t2")]
        #expect(ReaderThinking.merged(turns).map(\.id) == ["t1", "r", "t2"])
        #expect(ReaderToolSummary.line(turns) == "Thought 2 times \u{00B7} Read 1 file")
    }
}

@Suite struct ReaderStreamingTableTests {
    @MainActor private func table() -> (ReaderTableController, NSScrollView) {
        let c = ReaderTableController(scrollMode: .constant(.followEnd))
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        return (c, scroll)
    }

    /// A streaming reply grows in the cell it has: no reload, no new cell, and none when it completes.
    @Test @MainActor func streamingReplyUpdatesInPlaceThroughCompletion() {
        let (c, scroll) = table()
        let owner = ReadableTurn(id: "o", kind: .owner, text: "Explain it")
        var text = "First words"
        func rows(streaming: Bool?) -> [ReaderRow] {
            ReaderRow.build(from: [owner, ReadableTurn(id: "msg#1", kind: .agent, text: text, streaming: streaming)], visibility: .showAll)
        }
        c.apply(rows: rows(streaming: true), dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        let built = c.cellsBuilt
        #expect(built >= 2)
        for i in 0..<40 {
            text += " more \(i)" + (i % 10 == 9 ? "\n\n" : "")
            c.apply(rows: rows(streaming: true), dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
            scroll.layoutSubtreeIfNeeded()
            #expect(c.lastApplyPath == .inPlace)
        }
        c.apply(rows: rows(streaming: nil), dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        #expect(c.lastApplyPath == .inPlace)
        #expect(c.cellsBuilt == built)

        // A new row arrives: inserted, the others keep their cells.
        let next = rows(streaming: nil) + [.agent(ReadableTurn(id: "msg2#0", kind: .agent, text: "Next."))]
        c.apply(rows: next, dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        #expect(c.lastApplyPath == .insertRemove)
        #expect(c.cellsBuilt == built + 1)
    }
}

@Suite struct ReaderTextScaleTests {
    private func pointSize(_ s: NSAttributedString) -> CGFloat? {
        (s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
    }

    @Test func renderedFontSizesFollowTheScale() {
        let blocks = CommitLatticeMarkdown.parseFull("# Title\n\nSome body text.\n\n```swift\nlet x = 1\n```\n")
        #expect(blocks.count == 3)
        for scale in [CGFloat(1), 1.3] {
            let sizes = blocks.compactMap { pointSize(ReaderRenderer.buildAttributed(for: $0, dark: true, scale: scale)) }
            #expect(sizes == [20 * scale, QI.Typo.Size.readerBody * scale, QI.Typo.Size.code * scale])
        }
        let diff = ReaderRenderer.renderDiffNow("+a\n-b", dark: true, scale: 1.2).rendered.attributed
        #expect(pointSize(diff) == QI.Typo.Size.code * 1.2)
    }

    @Test func theCacheNeverServesAnotherSize() {
        let cache = ReaderRenderCache(maxBytes: 1 << 20)
        guard let b = CommitLatticeMarkdown.parseFull("Body text.").first else { Issue.record("no block"); return }
        let one = cache.render(block: b, dark: true, scale: 1).attributed
        let big = cache.render(block: b, dark: true, scale: 1.45).attributed
        #expect(pointSize(one) == QI.Typo.Size.readerBody)
        #expect(pointSize(big) == QI.Typo.Size.readerBody * 1.45)
    }

    /// A zoom re-renders the rows at once (a reload, since every height changes), streaming ones too.
    @Test @MainActor func zoomReloadsAndRendersAtTheNewSize() {
        let c = ReaderTableController(scrollMode: .constant(.followEnd))
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let turn = ReadableTurn(id: "a", kind: .agent, text: "Streaming words", streaming: true)
        c.apply(rows: [.agent(turn)], dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil, scale: 1)
        #expect(pointSize(c.agentRender(turn).tail ?? c.agentRender(turn).prefix) == QI.Typo.Size.readerBody)
        c.apply(rows: [.agent(turn)], dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil, scale: 1.2)
        #expect(c.lastApplyPath == .reload)
        let r = c.agentRender(turn)
        let shown = r.prefix.length > 0 ? r.prefix : (r.tail ?? r.prefix)
        let size = shown.length > 0 ? (shown.attribute(.font, at: shown.length - 1, effectiveRange: nil) as? NSFont)?.pointSize : nil
        #expect(size == QI.Typo.Size.readerBody * 1.2)
    }
}

/// The Reader follows the end: a long reply's newest words stay on screen, and a message you send is
/// always brought into view.
@Suite struct ReaderFollowEndTests {
    @Test func ownerMessageArrivedOnlyForANewMessageOfYours() {
        let o1 = ReaderRow.build(from: [ReadableTurn(id: "o1", kind: .owner, text: "Hi")], visibility: .showAll)
        let withReply = ReaderRow.build(from: [ReadableTurn(id: "o1", kind: .owner, text: "Hi"),
                                               ReadableTurn(id: "a1", kind: .agent, text: "Hello")], visibility: .showAll)
        let withNext = ReaderRow.build(from: [ReadableTurn(id: "o1", kind: .owner, text: "Hi"),
                                              ReadableTurn(id: "a1", kind: .agent, text: "Hello"),
                                              ReadableTurn(id: "o2", kind: .owner, text: "More")], visibility: .showAll)
        #expect(!ReaderTableController.ownerMessageArrived(old: [], new: o1))        // first load
        #expect(!ReaderTableController.ownerMessageArrived(old: o1, new: withReply)) // the agent's reply
        #expect(ReaderTableController.ownerMessageArrived(old: withReply, new: withNext))
    }

    @Test @MainActor func followingKeepsTheBottomOfALongReplyOnScreen() {
        let c = ReaderTableController(scrollMode: .constant(.followEnd))
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        let long = (1...200).map { "Line \($0) of a long reply that keeps streaming in." }.joined(separator: "\n\n")
        let rows = ReaderRow.build(from: [ReadableTurn(id: "o", kind: .owner, text: "Go"),
                                          ReadableTurn(id: "msg#1", kind: .agent, text: long, streaming: true)], visibility: .showAll)
        c.apply(rows: rows, dark: true, scrollMode: .followEnd, actions: nil, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        c.scrollToEnd()
        let doc = try! #require(scroll.documentView)
        // The end of the reply, with the bottom inset under it.
        let gap = scroll.contentView.bounds.maxY - doc.frame.height
        #expect(doc.frame.height > 400)
        #expect(abs(gap - JC.z(ReaderTableController.bottomInset)) < 1)
    }
}
