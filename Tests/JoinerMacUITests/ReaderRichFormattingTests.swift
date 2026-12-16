import AppKit
import Foundation
import Testing
import JoinerProtocol
import JoinerCore
@testable import JoinerMacUI

@Suite struct ReaderRichFormattingTests {
    @Test func inlineMarkdownAppliesBoldItalicStrikethroughCodeAndLinks() {
        let text = "Normal **bold** *italic* ~~gone~~ `code()` [docs](https://example.com)"
        let blocks = CommitLatticeMarkdown.parseFull(text)
        #expect(blocks.count == 1)
        let attr = ReaderRenderer.buildAttributed(for: blocks[0], dark: true, scale: 1)
        let str = attr.string as NSString

        let boldRange = str.range(of: "bold")
        let boldFont = attr.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont
        #expect(boldFont != nil && boldFont!.fontDescriptor.symbolicTraits.contains(.bold))

        let italicRange = str.range(of: "italic")
        let italicFont = attr.attribute(.font, at: italicRange.location, effectiveRange: nil) as? NSFont
        #expect(italicFont != nil && italicFont!.fontDescriptor.symbolicTraits.contains(.italic))

        let strikeRange = str.range(of: "gone")
        let strike = attr.attribute(.strikethroughStyle, at: strikeRange.location, effectiveRange: nil) as? Int
        #expect(strike == NSUnderlineStyle.single.rawValue)

        let codeRange = str.range(of: "code()")
        let codeFont = attr.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont
        let codeBg = attr.attribute(.backgroundColor, at: codeRange.location, effectiveRange: nil)
        #expect(codeFont?.isFixedPitch == true)
        #expect(codeBg != nil)

        let linkRange = str.range(of: "docs")
        let link = attr.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL
        #expect(link?.absoluteString == "https://example.com")
    }

    @Test func taskListAndNestedBulletsFormatCleanly() {
        let md = """
        - [x] Ship tables
        - [ ] Polish images
          - Nested bullet
        """
        let blocks = CommitLatticeMarkdown.parseFull(md)
        #expect(blocks.count == 1 && blocks[0].kind == .list)
        let attr = ReaderRenderer.buildAttributed(for: blocks[0], dark: true, scale: 1)
        #expect(attr.string.contains("\u{2713}\tShip tables"))
        #expect(attr.string.contains("\u{25CB}\tPolish images"))
        #expect(attr.string.contains("\u{25E6}\tNested bullet"))
    }

    @Test func diffAndJSONCodeHighlightingApplyDistinctColors() {
        let diff = CodeSyntaxHighlighter.highlight("+added\n-removed\n@@ -1 +1 @@", language: "diff", dark: true)
        #expect(diff.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        let delIdx = (diff.string as NSString).range(of: "-removed").location
        #expect(diff.attribute(.backgroundColor, at: delIdx, effectiveRange: nil) != nil)

        let json = CodeSyntaxHighlighter.highlight(#"{"key": "value"}"#, language: "json", dark: true)
        let keyLoc = (json.string as NSString).range(of: #""key""#).location
        let valLoc = (json.string as NSString).range(of: #""value""#).location
        let keyColor = json.attribute(.foregroundColor, at: keyLoc, effectiveRange: nil) as? NSColor
        let valColor = json.attribute(.foregroundColor, at: valLoc, effectiveRange: nil) as? NSColor
        #expect(keyColor != nil && valColor != nil && keyColor != valColor)
    }

    @Test func separateModelAndEffortPickerLabels() {
        let choices = [ModelChoice(id: "opus", label: "Opus 5.5"), ModelChoice(id: "sonnet", label: "Sonnet 4.6")]
        #expect(ReaderComposer.modelLabel(model: nil, models: choices) == "Model")
        #expect(ReaderComposer.modelLabel(model: "opus", models: choices) == "Opus 5.5")
        #expect(ReaderComposer.modelLabel(model: "claude-sonnet-4-5-20250929", models: choices) == "Sonnet 4.5")
        #expect(ReaderComposer.effortLabel(effort: nil) == "Effort")
        #expect(ReaderComposer.effortLabel(effort: "high") == "High")
    }

    @Test func toolIconsAndDiffStatsWorkAcrossHarnesses() {
        #expect(ReaderToolStyle.symbol(for: "Read") == "doc.text")
        #expect(ReaderToolStyle.symbol(for: "read_file") == "doc.text")
        #expect(ReaderToolStyle.symbol(for: "apply_patch") == "pencil.line")
        #expect(ReaderToolStyle.symbol(for: "exec_command") == "terminal")
        #expect(ReaderToolStyle.symbol(for: "mcp__joinercode__sim_screenshot") == "iphone")
        #expect(ReaderToolStyle.symbol(for: "update_plan") == "checklist")

        let stats = ReaderToolStyle.diffStats(for: [
            ReadablePatchHunk(oldStart: 1, newStart: 1, lines: [" context", "-old", "+new1", "+new2"]),
        ])
        #expect(stats?.added == 2 && stats?.removed == 1)
    }

    @Test func acpPlanEventParsesIntoChecklist() {
        let turn = ReadableTurn(id: "acp-plan-0", kind: .event,
                                text: "[completed] Read code\n[in_progress] Render tables\n[pending] Run tests")
        let parsed = ReaderEventRowView.parseACPPlan(turn)
        #expect(parsed?.count == 3)
        #expect(parsed?[0] == ReadableTodo(text: "Read code", status: .completed))
        #expect(parsed?[1] == ReadableTodo(text: "Render tables", status: .inProgress))
        #expect(parsed?[2] == ReadableTodo(text: "Run tests", status: .pending))
    }

    @Test func localImageResolutionRejectsRemoteAndMissingFiles() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "reader-img-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(ReaderImageCache.resolveLocalPath(tmp.path, baseDirectory: nil) == tmp.path)
        #expect(ReaderImageCache.resolveLocalPath(tmp.absoluteString, baseDirectory: nil) == tmp.path)
        #expect(ReaderImageCache.resolveLocalPath(tmp.lastPathComponent, baseDirectory: tmp.deletingLastPathComponent().path) == tmp.path)
        #expect(ReaderImageCache.resolveLocalPath("https://example.com/a.png", baseDirectory: nil) == nil)
        #expect(ReaderImageCache.resolveLocalPath("/nonexistent/shot.png", baseDirectory: nil) == nil)
    }

    @Test func collapsedModeFoldsThinkingToolsAndRecoveredFailuresIntoOneGroup() {
        let turns: [ReadableTurn] = [
            ReadableTurn(id: "o1", kind: .owner, text: "Check analytics"),
            ReadableTurn(id: "th1", kind: .tool, text: "Thought for 2s", tool: ReadableToolName.thinking),
            ReadableTurn(id: "g1", kind: .tool, text: "ios|apple", tool: "Grep"),
            ReadableTurn(id: "b1", kind: .tool, text: "grep -rn", failed: true, tool: "Bash"),
            ReadableTurn(id: "g2", kind: .tool, text: "GoogleService", tool: "Grep"),
            ReadableTurn(id: "th2", kind: .tool, text: "Thought for 6s", tool: ReadableToolName.thinking),
            ReadableTurn(id: "a1", kind: .agent, text: "It is Android only."),
        ]
        let rows = ReaderRow.build(from: turns, visibility: .collapsed)
        #expect(rows.count == 3)
        guard case .toolGroup(_, let grouped) = rows[1] else { Issue.record("expected single toolGroup"); return }
        #expect(grouped.count == 5)
    }

    @Test func nativeListParserHandlesNestedBulletsTasksAndContinuations() {
        let md = """
        - First bullet
          continuation line
          - Nested item
        1. Step one
        - [x] Done task
        - [ ] Open task
        """
        let items = ReaderListBlockView.parse(md)
        #expect(items.count == 5)
        #expect(items[0].depth == 0 && items[0].kind == .bullet && items[0].text == "First bullet continuation line")
        #expect(items[1].depth == 1 && items[1].kind == .bullet && items[1].text == "Nested item")
        #expect(items[2].kind == .ordered("1.") && items[2].text == "Step one")
        #expect(items[3].kind == .task(checked: true) && items[3].text == "Done task")
        #expect(items[4].kind == .task(checked: false) && items[4].text == "Open task")
    }

    @Test func toolSummaryDoesNotDuplicateRanAndCleansDescriptions() {
        let bash = ReadableTurn(id: "b1", kind: .tool, text: "Ran grep -rn foo", tool: "Bash")
        #expect(ReaderToolSummary.line([bash]) == "Ran grep -rn foo")
        #expect(ReaderToolStyle.cleanDescription(tool: "Bash", text: "Ran grep -rn foo") == "grep -rn foo")
        #expect(ReaderToolStyle.cleanDescription(tool: "Grep", text: "Searched ios|apple") == "ios|apple")
    }

    @Test @MainActor func expandingToolGroupMeasuresFullHeightWithoutClipping() async {
        let model = AppModel(offline: ())
        let feed = TranscriptFeed(.session("s1"))
        let actions = ReaderActions(model: model, feed: feed, sessionID: "s1")
        let turns: [ReadableTurn] = [
            ReadableTurn(id: "o1", kind: .owner, text: "Check analytics"),
            ReadableTurn(id: "th1", kind: .tool, text: "Thought for 2s", tool: ReadableToolName.thinking),
            ReadableTurn(id: "g1", kind: .tool, text: "Searched ios|apple", tool: "Grep"),
            ReadableTurn(id: "b1", kind: .tool, text: "Ran grep -rn foo", failed: true, tool: "Bash"),
            ReadableTurn(id: "g2", kind: .tool, text: "Searched GoogleService", tool: "Grep"),
            ReadableTurn(id: "th2", kind: .tool, text: "Thought for 6s", tool: ReadableToolName.thinking),
            ReadableTurn(id: "a1", kind: .agent, text: "It is Android only."),
        ]
        let rows = ReaderRow.build(from: turns, visibility: .collapsed)
        var mode: ReaderScrollMode = .followEnd
        let controller = ReaderTableController(scrollMode: .init(get: { mode }, set: { mode = $0 }))
        let scroll = controller.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 780, height: 600)
        controller.apply(rows: rows, dark: true, scrollMode: mode, actions: actions, resetsAt: nil)
        scroll.layoutSubtreeIfNeeded()

        let table = controller.tableView!
        let collapsedHeight = controller.tableView(table, heightOfRow: 1)
        let groupID = rows[1].id
        actions.toggle(groupID, row: groupID)
        try? await Task.sleep(for: .milliseconds(50))
        scroll.layoutSubtreeIfNeeded()
        let expandedHeight = controller.tableView(table, heightOfRow: 1)

        #expect(expandedHeight > collapsedHeight + 120)
        #expect(expandedHeight > 160)
    }
}
