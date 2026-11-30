import Foundation
import Testing
@testable import JoinerHarness

@Suite struct StatusLineSettingsTests {
    @Test func settingsUseStatuslineCommandAndSyncContextHooks() throws {
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/opt/j oiner/joiner", sessionID: "S1")
        #expect(s["showThinkingSummaries"] as? Bool == true)   // thoughts stay readable in the Reader
        let sl = try #require(s["statusLine"] as? [String: Any])
        #expect(sl["command"] as? String == "[ -x '/opt/j oiner/joiner' ] || exit 0; exec '/opt/j oiner/joiner' statusline --session 'S1'")
        let hooks = try #require(s["hooks"] as? [String: Any])
        for e in ["PostToolUse", "UserPromptSubmit"] {
            let h = try #require(((hooks[e] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first)
            #expect(h["async"] == nil, "\(e) must be synchronous to return additionalContext")
            #expect(h["timeout"] as? Int == 5)
        }
        for e in ["PreCompact", "PostCompact", "SessionStart", "Stop"] {
            let h = try #require(((hooks[e] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first)
            #expect(h["async"] as? Bool == true, "\(e)")
        }
    }

    @Test func openCodeLatestSessionPicksMostRecent() {
        let json = #"[{"id":"a","time":{"updated":10}},{"id":"b","time":{"updated":30}},{"id":"c"}]"#
        #expect(OpenCodePrompt.latestSessionID(Data(json.utf8)) == "b")
        #expect(OpenCodePrompt.latestSessionID(Data("[]".utf8)) == nil)
        #expect(OpenCodePrompt.latestSessionID(Data("oops".utf8)) == nil)
        let body = OpenCodePrompt.body(text: "hi")
        #expect(((body["parts"] as? [[String: Any]])?.first?["text"]) as? String == "hi")
    }
}
