import Testing
@testable import JoinerHarness

@Suite struct CrossSessionSettingsTests {
    /// JoinerCode delivers peer messages and digests through Claude's inbox socket; a session that
    /// bypasses permission prompts would hold them for approval unless its own settings accept them.
    @Test func perSessionSettingsAcceptInboundMessages() {
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S")
        #expect(s["crossSessionInbound"] as? String == "accept")
    }
}
