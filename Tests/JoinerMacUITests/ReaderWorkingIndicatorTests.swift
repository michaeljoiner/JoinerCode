import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

/// While an agent works the Reader shows it: a turning ring on a running step or group, and a line
/// above the message box naming what it is doing. Snapshots are written only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct ReaderWorkingIndicatorTests {
    private let model = AppModel(offline: ())

    private func tool(_ id: String, _ name: String, streaming: Bool) -> ReadableTurn {
        ReadableTurn(id: id, kind: .tool, text: "batch", at: Date().addingTimeInterval(-9), tool: name,
                     call: ReadableToolCall(input: "{}"), streaming: streaming ? true : nil)
    }

    @Test func theLineNamesWhatTheNewestTurnIsDoing() {
        let owner = ReadableTurn(id: "o", kind: .owner, text: "go")
        #expect(ReaderWorkingLine.activity([owner], session: nil) == nil)
        #expect(ReaderWorkingLine.label(nil) == "Working")
        #expect(ReaderWorkingLine.activity([owner, tool("t", "mcp__claude-in-chrome__browser_batch", streaming: true)], session: nil)
                == "Running claude-in-chrome: browser_batch")
        #expect(ReaderWorkingLine.activity([owner, tool("t", "Bash", streaming: true)], session: nil) == "Running Bash")
        var text = ReadableTurn(id: "a", kind: .agent, text: "Hel")
        text.streaming = true
        #expect(ReaderWorkingLine.activity([owner, text], session: nil) == "Writing")
        // A finished step says nothing of its own: the harness's word, else "Working".
        #expect(ReaderWorkingLine.activity([owner, tool("t", "Bash", streaming: false)], session: "Reading files") == "Reading files")
    }

    /// The clock is an AppKit view: unpinned, it took half the column's spare height and pushed the
    /// chat up, leaving black space around the Working line.
    @Test func theWorkingLineAndARunningGroupStayOneLineTall() {
        let a = ReaderActions(model: model, feed: TranscriptFeed(.session("s1")), sessionID: "s1")
        let running = tool("r", "Bash", streaming: true)
        let column = VStack(spacing: 0) {
            Color.clear.frame(maxHeight: .infinity)
            ReaderWorkingLine(activity: nil, since: Date().addingTimeInterval(-90))
        }
        .environment(model).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: column)
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 800)
        host.layoutSubtreeIfNeeded()
        let line = NSHostingController(rootView: ReaderWorkingLine(activity: nil, since: Date().addingTimeInterval(-90)))
        #expect(line.sizeThatFits(in: CGSize(width: 600, height: 800)).height < 40)
        let group = NSHostingController(rootView: ReaderToolGroupCard(rowID: "g", turns: [running], actions: a)
            .environment(model))
        #expect(group.sizeThatFits(in: CGSize(width: 600, height: 800)).height < 60)
    }

    @Test func snapshot() async throws {
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] else { return }
        let a = ReaderActions(model: model, feed: TranscriptFeed(.session("s1")), sessionID: "s1")
        let done = (0..<2).map { tool("d\($0)", "mcp__claude-in-chrome__browser_batch", streaming: false) }
        let running = tool("r", "mcp__claude-in-chrome__browser_batch", streaming: true)
        let view = VStack(alignment: .leading, spacing: 10) {
            ReaderToolGroupCard(rowID: "g1", turns: done, actions: a)
            ReaderToolGroupCard(rowID: "g2", turns: done + [running], actions: a)
            ReaderToolStepCard(rowID: "r", turn: running, actions: a)
            ReaderWorkingLine(activity: "Running claude-in-chrome: browser_batch", since: Date().addingTimeInterval(-42))
        }
        .padding(20).frame(width: 640).background(Color.black)
        .environment(model).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: host.fittingSize.height)
        let window = NSWindow(contentRect: host.frame.offsetBy(dx: -9000, dy: -9000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        await UIPump.pump(0.4)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("reader-working.png"))
        window.orderOut(nil)
    }
}

/// The daemon's stand-in for a just-sent message is marked streaming: once a page lists the real
/// message instead, the stand-in goes, so the message never shows twice.
/// One live indicator at a time: the bottom line hides while the newest row shows its own spinner.
struct WorkingLineDuplicateTests {
    @Test func theLineHidesUnderALiveRow() {
        var thinking = ReadableTurn(id: "t1", kind: .tool, text: "Thinking", tool: ReadableToolName.thinking)
        thinking.streaming = true
        let owner = ReadableTurn(id: "u1", kind: .owner, text: "do you need the iPad?")
        #expect(!ReaderWorkingLine.shows(after: [owner, thinking]))
        thinking.streaming = nil
        #expect(ReaderWorkingLine.shows(after: [owner, thinking]))
        var echo = ReadableTurn(id: "owner-echo-1", kind: .owner, text: "hi")
        echo.streaming = true
        #expect(ReaderWorkingLine.shows(after: [echo]))
        #expect(ReaderWorkingLine.shows(after: []))
    }
}

struct OwnerEchoMergeTests {
    @Test func aPageWithTheWrittenMessageReplacesTheEcho() {
        let a = ReadableTurn(id: "a1", kind: .agent, text: "working on it")
        var echo = ReadableTurn(id: "owner-echo-1", kind: .owner, text: "hi")
        echo.streaming = true
        let held = [a, echo]
        let page = [a, ReadableTurn(id: "u9", kind: .owner, text: "hi")]
        let merged = TranscriptFeed.merged(held, page: page)
        #expect(merged.map(\.id) == ["a1", "u9"])
    }

    /// An echo held without its streaming mark (an older daemon sent it so) still goes once a page no
    /// longer lists it, and never piles up below the replies.
    @Test func aStaleEchoGoesWhereverItIsHeld() {
        let a = ReadableTurn(id: "a1", kind: .agent, text: "working on it")
        let echo = ReadableTurn(id: "owner-echo-1", kind: .owner, text: "update me")
        let reply = ReadableTurn(id: "a2", kind: .agent, text: "here is where things stand")
        let held = [a, echo, reply]
        let page = [reply, ReadableTurn(id: "a3", kind: .agent, text: "more")]
        #expect(TranscriptFeed.merged(held, page: page).map(\.id) == ["a1", "a2", "a3"])
    }
}
