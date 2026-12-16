import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

/// Your messages as blue bubbles, hover that never moves a row, running steps on one line, and the
/// Reader following all the way to the end of a card that settles taller after it is shown.
/// Snapshots are written only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct ReaderBubbleAndFollowTests {
    private static let width: CGFloat = 780
    private let model = AppModel(offline: ())

    private func actions() -> ReaderActions {
        ReaderActions(model: model, feed: TranscriptFeed(.session("s1")), sessionID: "s1")
    }

    private func height(_ view: some View, width: CGFloat = Self.width) -> CGFloat {
        let host = NSHostingController(rootView: AnyView(view.environment(model).environment(\.colorScheme, .dark)))
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    private func snapshot(_ name: String, _ view: some View, width: CGFloat = Self.width) throws {
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] else { return }
        let r = ImageRenderer(content: view.frame(width: width).padding(.vertical, 12).background(Color.black)
            .environment(model).environment(\.colorScheme, .dark))
        r.scale = 2
        let image = try #require(r.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    static let longOwner = "Can you look at why the build keeps failing on the release branch? It started after the "
        + "dependency bump yesterday, and the error mentions a missing module map. Check the Package.resolved diff too, "
        + "and tell me what you'd change before touching anything."

    private func runningTool(_ id: String = "run1") -> ReadableTurn {
        ReadableTurn(id: id, kind: .tool, text: "Ran scripts/heavy.sh --target JoinerMacUI --verbose",
                     at: Date().addingTimeInterval(-12), tool: "Bash",
                     call: ReadableToolCall(input: "scripts/heavy.sh --target JoinerMacUI --verbose"), streaming: true)
    }

    // MARK: Hover never changes a row's size

    @Test func ownerBubbleHeightIsTheSameWithAndWithoutHover() {
        let a = actions()
        for text in ["Ship it", Self.longOwner] {
            let turn = ReadableTurn(id: "o", kind: .owner, text: text)
            let rest = height(ReaderOwnerTurnView(turn: turn, actions: a))
            let hover = height(ReaderOwnerTurnView(turn: turn, actions: a, hovering: true))
            #expect(rest == hover)
        }
    }

    @Test func agentReplyHeightIsTheSameWithAndWithoutHover() {
        let a = actions()
        let turn = ReadableTurn(id: "a", kind: .agent, text: "The module map moved.\n\nI'd pin the package back one version.")
        let blocks = CommitLatticeMarkdown.parseFull(turn.text)
        let rest = height(ReaderAgentTurnView(turn: turn, blocks: blocks, dark: true, scale: 1, actions: a))
        let hover = height(ReaderAgentTurnView(turn: turn, blocks: blocks, dark: true, scale: 1, actions: a, hovering: true))
        #expect(rest == hover)
    }

    // MARK: Owner bubble

    /// The measured row is at least as tall as the message wrapped at the bubble's widest, plus the
    /// bubble's padding and the row's margins: nothing is clipped.
    @Test func ownerBubbleMeasuredHeightCoversItsText() {
        let a = actions()
        let turn = ReadableTurn(id: "o", kind: .owner, text: Self.longOwner)
        let measured = height(ReaderOwnerTurnView(turn: turn, actions: a))
        let textWidth = Self.width * ReaderOwnerTurnView.maxBubbleFraction - 2 * JC.z(ReaderOwnerTurnView.bubblePaddingX)
        let font = NSFont.systemFont(ofSize: QI.Typo.Size.readerBody)
        let text = NSAttributedString(string: Self.longOwner, attributes: [.font: font])
        let textHeight = ceil(text.boundingRect(with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        let lines = (textHeight / ceil(font.ascender - font.descender + font.leading)).rounded()
        #expect(lines >= 3)
        let chrome = 2 * JC.z(ReaderOwnerTurnView.bubblePaddingY) + JC.z(ReaderOwnerTurnView.topPadding)
            + JC.z(ReaderOwnerTurnView.bottomPadding)
        #expect(measured >= textHeight + chrome - 1)
        // A short message is one line in a short bubble.
        let short = height(ReaderOwnerTurnView(turn: ReadableTurn(id: "s", kind: .owner, text: "Ship it"), actions: a))
        #expect(short < 60)
    }

    // MARK: Running tool

    @Test func runningToolIsOneLineAndNotOpen() {
        let a = actions()
        let turn = runningTool()
        #expect(!a.state.isOpen(turn.id))
        let h = height(ReaderToolStepCard(rowID: turn.id, turn: turn, actions: a))
        #expect(h < 40)
        // Opened by a click, it shows its input.
        a.state.toggle(turn.id)
        let open = height(ReaderToolStepCard(rowID: turn.id, turn: turn, actions: a))
        #expect(open > h + 30)
    }

    // MARK: Follow end

    /// The newest row is a tool card that is opened (tall) and was never on screen before the scroll:
    /// following the end shows all of it with the bottom inset under it.
    @Test func followEndShowsTheWholeNewestCardWithRoomUnderIt() async {
        let a = actions()
        var turns: [ReadableTurn] = [ReadableTurn(id: "o1", kind: .owner, text: Self.longOwner)]
        for i in 0..<12 {
            turns.append(ReadableTurn(id: "a\(i)", kind: .agent, text: "Reply \(i). " + String(repeating: "Some words here. ", count: 12)))
        }
        let c = ReaderTableController(scrollMode: .constant(.followEnd))
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: Self.width, height: 420)
        let rows0 = ReaderRow.build(from: turns, visibility: .showAll)
        c.apply(rows: rows0, dark: true, scrollMode: .followEnd, actions: a, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()

        let tool = runningTool("run2")
        a.state.toggle(tool.id)   // opened: input well under the line, much taller than the one-line guess
        let rows1 = ReaderRow.build(from: turns + [tool], visibility: .showAll)
        c.apply(rows: rows1, dark: true, scrollMode: .followEnd, actions: a, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()
        await UIPump.pump(0.3)
        scroll.layoutSubtreeIfNeeded()

        let table = try! #require(c.tableView)
        let last = table.rect(ofRow: rows1.count - 1)
        let clip = scroll.contentView.bounds
        #expect(last.height > 60)
        #expect(last.minY >= clip.minY - 0.5)
        #expect(last.maxY <= clip.maxY + 0.5)
        let gap = clip.maxY - last.maxY
        #expect(abs(gap - JC.z(ReaderTableController.bottomInset)) < 2)
    }

    // MARK: Snapshots

    @Test func snapshots() async throws {
        let a = actions()
        let owner = ReadableTurn(id: "o", kind: .owner, text: Self.longOwner)
        let shortOwner = ReadableTurn(id: "o2", kind: .owner, text: "Ship it")
        let reply = ReadableTurn(id: "a", kind: .agent, text: "The module map moved in the new version.\n\nI'd pin it back one version and open an issue.",
                                 at: Date(timeIntervalSince1970: 1_796_000_000))
        let blocks = CommitLatticeMarkdown.parseFull(reply.text)
        let pad = JC.z(ReaderTableController.columnPaddingX + ReaderTableController.contentInsetX)
        try snapshot("reader-owner-bubble", VStack(spacing: 0) {
            ReaderOwnerTurnView(turn: owner, actions: a)
            ReaderOwnerTurnView(turn: shortOwner, actions: a, hovering: true)
        }.padding(.horizontal, pad))
        try snapshot("reader-agent-hover", ReaderAgentTurnView(turn: reply, blocks: blocks, dark: true, scale: 1, actions: a, hovering: true)
            .padding(.horizontal, pad))
        let tool = runningTool()
        try snapshot("reader-running-tool", ReaderToolStepCard(rowID: tool.id, turn: tool, actions: a).padding(.horizontal, pad))

        // The whole feed, following the end, with the newest row a running step: closed, then opened.
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"] else { return }
        let filler = (0..<4).map { ReadableTurn(id: "f\($0)", kind: .agent, text: "Earlier reply \($0). " + String(repeating: "Checked the logs and the config. ", count: 6)) }
        let turns = filler + [owner, reply, ReadableTurn(id: "o3", kind: .owner, text: "Run the heavy script"), tool]
        for opened in [false, true] {
            if opened { a.state.toggle(tool.id) }
            let c = ReaderTableController(scrollMode: .constant(.followEnd))
            let scroll = c.makeScrollView()
            let backdrop = BlackView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 520))
            scroll.frame = backdrop.bounds
            backdrop.addSubview(scroll)
            let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: Self.width, height: 520), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = backdrop
            window.orderFrontRegardless()
            c.apply(rows: ReaderRow.build(from: turns, visibility: .showAll), dark: true, scrollMode: .followEnd, actions: a, resetsAt: nil)
            await UIPump.pump(0.6)
            let rep = try #require(backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds))
            backdrop.cacheDisplay(in: backdrop.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("reader-feed-running-tool\(opened ? "-open" : "").png"))
            window.orderOut(nil)
        }
    }
}

private final class BlackView: NSView {
    override func draw(_ dirtyRect: NSRect) { NSColor.black.setFill(); dirtyRect.fill() }
}
