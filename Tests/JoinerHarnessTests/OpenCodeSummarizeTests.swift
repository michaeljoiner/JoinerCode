import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct OpenCodeSummarizeTests {
    @Test func newestMessageNamesTheModel() {
        let json = #"""
        [{"info":{"id":"msg_1","role":"user","time":{"created":100},"model":{"providerID":"anthropic","modelID":"old"}},"parts":[]},
         {"info":{"id":"msg_2","role":"assistant","time":{"created":300},"providerID":"opencode-go","modelID":"kimi-k3"},"parts":[]},
         {"info":{"id":"msg_3","role":"user","time":{"created":200},"model":{"providerID":"x","modelID":"y"}},"parts":[]}]
        """#
        #expect(OpenCodeSummarize.latestModel(Data(json.utf8)) == .init(providerID: "opencode-go", modelID: "kimi-k3"))
        #expect(OpenCodeSummarize.latestModel(Data("[]".utf8)) == nil)
    }

    @Test func configModelAndIDs() {
        #expect(OpenCodeSummarize.parse("anthropic/claude-sonnet-5") == .init(providerID: "anthropic", modelID: "claude-sonnet-5"))
        #expect(OpenCodeSummarize.parse("openrouter/a/b")?.modelID == "a/b")
        #expect(OpenCodeSummarize.parse("noslash") == nil)
        #expect(OpenCodeSummarize.body(.init(providerID: "p", modelID: "m")) as NSDictionary == ["providerID": "p", "modelID": "m"])
        #expect(OpenCodeSummarize.isSafeID("ses_3fA9x"))
        #expect(!OpenCodeSummarize.isSafeID("ses_1/../x"))
    }

    @Test func interruptedToolIsNotWork() {
        let s = makeSession()
        let failed = HookParser.parse(harnessID: "claude", event: "PostToolUseFailure",
                                      payload: #"{"tool_name":"Bash","tool_use_id":"t","error":"x"}"#, session: s)
        #expect(failed.newState == .working)
        let interrupted = HookParser.parse(harnessID: "claude", event: "PostToolUseFailure",
                                           payload: #"{"tool_name":"Bash","tool_use_id":"t","error":"x","is_interrupt":true}"#, session: s)
        #expect(interrupted.newState == nil)
        #expect(interrupted.resolvesAttention)
    }
}
