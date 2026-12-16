import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Slash commands typed into a chat session: print mode has none of Claude's terminal-screen commands,
/// so those open a terminal beside the chat instead of doing nothing.
struct ReaderChatRouteTests {
    @Test func accountCommandsOpenATerminalOnTheAccount() {
        #expect(ReaderChatRoute.route("usage", harnessID: "claude") == .panel(arguments: ["/usage"]))
        #expect(ReaderChatRoute.route("login", harnessID: "claude") == .panel(arguments: ["auth", "login"]))
        #expect(ReaderChatRoute.route("logout", harnessID: "claude") == .panel(arguments: ["auth", "logout"]))
        #expect(ReaderChatRoute.route("mcp", arguments: " list ", harnessID: "claude") == .panel(arguments: ["/mcp list"]))
    }

    @Test func conversationCommandsAndPickersSayWhereToGo() {
        #expect(ReaderChatRoute.route("rewind", harnessID: "claude") == .agentTerminal)
        #expect(ReaderChatRoute.route("model", harnessID: "claude") == .pickers)
    }

    @Test func whatPrintModeRunsStillGoesToTheAgent() {
        for name in ["compact", "init", "code-review", "my-custom-command", "frontend:review"] {
            #expect(ReaderChatRoute.route(name, harnessID: "claude") == .agent)
        }
        // Other harnesses take everything as before.
        #expect(ReaderChatRoute.route("status", harnessID: "codex") == .agent)
    }

    @Test func thePanelRunsClaudeOnTheAgentsAccount() {
        let run = ReaderCommandRun(title: "/usage", arguments: ["/usage"], configDir: "/Users/x/.claude-3",
                                   accountLabel: "Seat 3", cwd: "/tmp")
        #expect(run.environment["CLAUDE_CONFIG_DIR"] == "/Users/x/.claude-3")
        #expect(run.argv.suffix(2) == ["claude", "/usage"])
        #expect(ReaderCommandRun(title: "/usage", arguments: ["/usage"], configDir: nil, accountLabel: nil, cwd: "/tmp")
            .environment.isEmpty)
    }

    @Test func loginAndLogoutAreOffered() {
        let names = Set(ReaderCommandCatalog.claudeBuiltIns.map(\.name))
        #expect(names.contains("login") && names.contains("logout"))
    }
}
