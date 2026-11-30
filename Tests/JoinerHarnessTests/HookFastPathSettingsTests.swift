import Foundation
import Testing
@testable import JoinerHarness

/// The session folder goes to the hooks that can skip the daemon round trip and to the status line,
/// never to PreToolUse (its answer is the gate) or the report-only hooks.
@Suite struct HookFastPathSettingsTests {
    private func command(_ hooks: [String: Any], _ event: String, async: Bool? = nil) throws -> String {
        let groups = try #require(hooks[event] as? [[String: Any]])
        for g in groups {
            guard let h = (g["hooks"] as? [[String: Any]])?.first else { continue }
            if let async, ((h["async"] as? Bool) ?? false) != async { continue }
            return try #require(h["command"] as? String)
        }
        Issue.record("no \(event) hook")
        return ""
    }

    @Test func contextHooksAndStatusLineGetTheSessionFolder() throws {
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S1", sessionDir: "/sup port/sessions/S1")
        let hooks = try #require(s["hooks"] as? [String: Any])
        for e in ["PostToolUse", "UserPromptSubmit"] {
            #expect(try command(hooks, e) == "[ -x '/j' ] || exit 0; exec '/j' hook \(e) --session 'S1' --dir '/sup port/sessions/S1'")
        }
        for e in ["Stop", "SessionStart", "SessionEnd", "Notification"] {
            #expect(try !command(hooks, e).contains("--dir"), "\(e)")
        }
        #expect(try !command(hooks, "PreToolUse", async: false).contains("--dir"))
        #expect(try !command(hooks, "PreToolUse", async: true).contains("--dir"))
        let sl = try #require(s["statusLine"] as? [String: Any])
        #expect(sl["command"] as? String == "[ -x '/j' ] || exit 0; exec '/j' statusline --session 'S1' --dir '/sup port/sessions/S1'")
    }

    @Test func noFolderKeepsTheOldCommands() throws {
        let s = HarnessRegistry.claudeSettings(joinerCLIPath: "/j", sessionID: "S1")
        let hooks = try #require(s["hooks"] as? [String: Any])
        #expect(try command(hooks, "PostToolUse") == "[ -x '/j' ] || exit 0; exec '/j' hook PostToolUse --session 'S1'")
    }
}
