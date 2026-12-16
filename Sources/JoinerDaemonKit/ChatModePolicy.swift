import Foundation
import JoinerProtocol

/// Decides whether a session runs as a chat or in a terminal. The one place that knows the defaults.
///
/// Every function is pure: the two environment switches
/// are read once into `coordinatorChat` and `adoptOnResume`, and tests pass their own values.
///
/// What a session stores in `chatMode`: `true` runs as a chat; `false` was put in a terminal on purpose
/// (an explicit request or a handoff) and stays there; nil is any other terminal session, which may come
/// back in chat on resume (`modeOnResume`).
enum ChatModePolicy {
    /// Harnesses that start in chat when no setting says otherwise.
    static let builtinChat: Set<HarnessID> = ["claude", "codex", "agy", "opencode2", "opencode"]
    /// Harnesses whose terminal conversations a chat driver can pick up by id. Antigravity is in: check 1
    /// of section 2.3.5 showed its ACP session ids are the ids `agy conversations list` gives.
    static let adoptsTerminalConversations: Set<HarnessID> = ["claude", "codex", "agy", "opencode2", "opencode"]
    /// Model used for Codex on a subscription login when no model is set anywhere.
    static let codexChatGPTModel = "gpt-6-luna"
    /// Coordinators in chat. On unless the daemon was started with JOINER_COORDINATOR_CHAT=0.
    static let coordinatorChat: Bool = ProcessInfo.processInfo.environment["JOINER_COORDINATOR_CHAT"] != "0"
    /// Old terminal sessions come back in chat on resume (section 3.3). JOINER_CHAT_ADOPT=0 turns it off.
    static let adoptOnResume: Bool = ProcessInfo.processInfo.environment["JOINER_CHAT_ADOPT"] != "0"

    /// Rules 1 and 2 of section 3.1: the harness has a chat driver, and the session is not a coordinator
    /// while coordinator chat is off.
    static func allowsChat(harness: HarnessID, role: SessionRole?, coordinatorChat: Bool = coordinatorChat) -> Bool {
        guard ChatDriverKind.forHarness(harness) != nil else { return false }
        return role != .coordinator || coordinatorChat
    }

    /// "chat" or "terminal" from settings (the project's, then the global one), else the built-in default.
    /// Says nothing about whether the harness has a driver; `allowsChat` does.
    static func startsInChat(harness: HarnessID, project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?) -> Bool {
        switch LaunchDefaultsResolver.startIn(project: project, global: global) {
        case HarnessLaunchDefaults.startInChat: return true
        case HarnessLaunchDefaults.startInTerminal: return false
        default: return builtinChat.contains(harness)
        }
    }

    /// Section 3.1. Returns the value to store in `Session.chatMode`: true for chat, false only when the
    /// request asked for the terminal, nil for every other terminal session.
    static func modeForNewSession(harness: HarnessID, role: SessionRole?, explicit: Bool?,
                                  project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?,
                                  coordinatorChat: Bool = coordinatorChat) -> Bool? {
        if explicit == false { return false }
        guard allowsChat(harness: harness, role: role, coordinatorChat: coordinatorChat) else { return nil }
        if explicit == true { return true }
        return startsInChat(harness: harness, project: project, global: global) ? true : nil
    }

    /// Section 3.3. Returns the value to store before a resume. A chat session stays in chat and a terminal
    /// session put there on purpose stays in the terminal. A legacy or policy terminal session (nil) comes
    /// back in chat only when the policy says chat for it, its conversation can be picked up by id, and its
    /// harness can adopt a conversation that was started in a terminal.
    static func modeOnResume(_ s: Session, canResumeByID: Bool,
                             project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?,
                             adopt: Bool = adoptOnResume, coordinatorChat: Bool = coordinatorChat) -> Bool? {
        guard s.chatMode == nil else { return s.chatMode }
        guard adopt, canResumeByID, adoptsTerminalConversations.contains(s.harnessID),
              allowsChat(harness: s.harnessID, role: s.role, coordinatorChat: coordinatorChat),
              startsInChat(harness: s.harnessID, project: project, global: global) else { return nil }
        return true
    }

    /// The `chatMode` to send for a session started from a past conversation on disk: nil (the policy)
    /// when the harness's chat driver can pick that conversation up, else the terminal.
    static func modeForTranscript(harness: HarnessID) -> Bool? {
        adoptsTerminalConversations.contains(harness) ? nil : false
    }

    /// The `chatMode` to send for a fork or hand-off of `parent` from the menu: the terminal when the parent
    /// was put there on purpose, else the policy.
    static func modeForCopy(of parentChatMode: Bool?) -> Bool? {
        parentChatMode == false ? false : nil
    }
}
