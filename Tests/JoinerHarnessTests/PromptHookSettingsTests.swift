import Testing
import Foundation
@testable import JoinerHarness

/// The Claude settings JoinerCode injects for approvals, questions and the terminal it runs in.
@Suite struct PromptHookSettingsTests {
    let settings = HarnessRegistry.claudeSettings(joinerCLIPath: "/opt/j/joiner", sessionID: "s1", sessionDir: "/tmp/sessions/s1")

    func hooks(_ event: String) throws -> [[String: Any]] {
        let all = try #require(settings["hooks"] as? [String: Any])
        return try #require(all[event] as? [[String: Any]], "no \(event) hook")
    }

    func handler(_ event: String) throws -> [String: Any] {
        try #require((try hooks(event).first?["hooks"] as? [[String: Any]])?.first)
    }

    @Test func permissionRequestsAndFormsAreHeldForEveryToolAndFailOpen() throws {
        for event in ["PermissionRequest", "Elicitation"] {
            let entries = try hooks(event)
            #expect(entries.count == 1 && entries[0]["matcher"] as? String == "*", "\(event)")
            let h = try handler(event)
            #expect(h["type"] as? String == "command")
            // Blocking, with a day to wait for a person (HeldHook.hookTimeout): at 600 s a prompt left
            // for ten minutes lost its card.
            #expect(h["async"] == nil && h["timeout"] as? Int == 86_400, "\(event)")
            let command = try #require(h["command"] as? String)
            #expect(command == "[ -x '/opt/j/joiner' ] || exit 0; exec '/opt/j/joiner' hook \(event) --session 's1'", "\(command)")
            // A missing binary must leave the dialog alone: never the blocking exit code.
            #expect(!command.contains("exit 2"))
        }
    }

    @Test func aTerminalAnswerIsReportedByQuickHooks() throws {
        for event in ["PermissionDenied", "ElicitationResult", "PostToolUseFailure"] {
            let h = try handler(event)
            #expect(h["async"] as? Bool == true && h["timeout"] as? Int == 5, "\(event)")
        }
        // PostToolUse is the quick round trip with the fast path (no daemon wait while nothing is queued).
        let post = try handler("PostToolUse")
        #expect(post["async"] == nil && post["timeout"] as? Int == 5)
        #expect((post["command"] as? String)?.contains("--dir '/tmp/sessions/s1'") == true)
        #expect(try hooks("PostToolUse").first?["matcher"] as? String == "*")
    }

    @Test func onlyTheGatedToolHookCanBlockWhenTheBinaryIsMissing() throws {
        let all = try #require(settings["hooks"] as? [String: Any])
        #expect(all.count >= 17)
        var failClosed: [String] = []
        for (event, value) in all {
            for entry in try #require(value as? [[String: Any]]) {
                for h in try #require(entry["hooks"] as? [[String: Any]]) where (h["command"] as? String)?.contains("exit 2") == true {
                    failClosed.append(event + (h["async"] as? Bool == true ? " async" : ""))
                }
            }
        }
        #expect(failClosed == ["PreToolUse"])
    }

    @Test func claudeIsToldItRunsInGhostty() {
        #expect(settings["preferredNotifChannel"] as? String == "ghostty")
        #expect(settings["env"] as? [String: String] == ["CLAUDE_CODE_FORCE_TERMINAL_IMAGES": "1"])
    }
}
