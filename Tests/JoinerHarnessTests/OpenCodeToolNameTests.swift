import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct OpenCodeToolNameTests {
    /// OpenCode's tools come out under Claude Code's names, so readers fold and label them alike and
    /// its plan gets the plan card.
    @Test func toolsTakeTheReadersNames() {
        let json = #"[{"info":{"id":"m1","role":"assistant","time":{"created":1760000000000}},"parts":[{"id":"p1","type":"tool","tool":"bash","callID":"c1","state":{"status":"completed","input":{"command":"ls"},"output":"a"}},{"id":"p2","type":"tool","tool":"todowrite","callID":"c2","state":{"status":"completed","input":{"todos":[{"content":"Ship","status":"in_progress"}]}}},{"id":"p3","type":"tool","tool":"webfetch","callID":"c3","state":{"status":"completed","input":{"url":"https://example.com"}}}]}]"#
        let turns = OpenCodeTurns.turns(fromMessagesJSON: Data(json.utf8))
        #expect(turns.map(\.tool) == ["Bash", "TodoWrite", "WebFetch"])
        #expect(turns[1].call?.todos?.first?.text == "Ship")
        #expect(turns[0].text == "Ran ls")
    }

    @Test func kindsCoverEveryHarness() {
        #expect(ReadableToolName.kind("exec_command") == .command)
        #expect(ReadableToolName.kind("apply_patch") == .edit)
        #expect(ReadableToolName.kind("update_plan") == .plan)
        #expect(ReadableToolName.kind("AskUserQuestion") == .question)
        #expect(ReadableToolName.kind("mcp__joiner__ui_tap") == .mcp)
        #expect(ReadableToolName.mcpServer("mcp__joiner__ui_tap") == "joiner")
        #expect(ReadableToolName.kind("frobnicate") == .other)
    }
}
