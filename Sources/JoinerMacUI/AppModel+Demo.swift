import Foundation
import JoinerProtocol

// Demo mode (`--demo`) on top of the preview daemon's data: most agents run in chat, as new agents do
// now, and one ended chat agent carries a failure card. The agents the older demo screens show in a
// terminal (devices, browser, split, the coordinator) stay terminal agents.
//
// Demo screens added for the chat-first pass (`--demo-screen=<name>`, see `applyDemoScreen`):
// `chat` (a working chat agent), `chat-question` (a chat agent with a question card),
// `chat-failure` (an ended chat agent with a failure card) and `overview`.

extension AppModel {
    /// Demo agents shown in chat.
    static let demoChatSessions: Set<SessionID> = ["sync-fix", "ios-widget", "mcp-docs", "paywall-copy", "plan",
                                                   "pricing-page", "lint-pass", "spike-old"]
    /// The ended demo agent whose chat failed.
    static let demoFailedSession: SessionID = "spike-old"

    /// The demo screen for a `--demo-screen` name this file adds, or false when it isn't one of them.
    func applyChatDemoScreen(_ name: String) -> Bool {
        switch name {
        case "chat": selection = .project("ledger"); selectedSession["ledger"] = "ios-widget"
        case "chat-question": selection = .project("joinercode"); selectedSession["joinercode"] = "plan"
        case "chat-failure": selection = .project("studio"); selectedSession["studio"] = Self.demoFailedSession
        case "overview": selection = .overview
        default: return false
        }
        return true
    }

    /// Once the preview daemon's snapshot is in: marks the demo's chat agents and raises the failure
    /// card. Each event goes through the store as a live daemon's would.
    func patchDemoForChatIfNeeded() {
        guard isDemo, !demoChatPatched, !store.sessions.isEmpty else { return }
        demoChatPatched = true
        let caps = SessionDriverCapabilities(streaming: true, thinking: true, approvals: true, questions: true, planning: true,
                                             subagents: true, checkpoints: true, interrupt: true, resume: true, steer: true,
                                             canHandoffToTerminal: true, permissionModes: ["default", "acceptEdits", "plan"],
                                             compact: true, liveModel: true, images: true)
        for var s in store.sessions where Self.demoChatSessions.contains(s.id) {
            s.chatMode = true
            s.driverCapabilities = caps
            if s.id == Self.demoFailedSession { s.canResumeConversation = true }
            store.apply(.sessionUpserted(s))
        }
        var card = Attention(id: "att-failed", sessionID: Self.demoFailedSession, kind: .error,
                             title: "Claude isn't logged in on this account",
                             detail: "Log in once in a terminal, then retry.",
                             options: [AttentionOption(id: ChatFailure.retryOption, label: "Retry", keystrokes: "", role: .other),
                                       AttentionOption(id: ChatFailure.terminalOption, label: "Open in Terminal", keystrokes: "", role: .other),
                                       AttentionOption(id: ChatFailure.dismissOption, label: "Dismiss", keystrokes: "", role: .other)])
        card.failure = ChatFailure(kind: ChatFailure.auth, accountID: "teams-a")
        store.apply(.attentionRaised(card))
    }
}
