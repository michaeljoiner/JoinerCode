import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// Which sessions run as a chat, decided by the daemon.
@Suite struct ChatModePolicyTests {
    @Test func migrationRefusesMissingConversationAndPendingInput() async throws {
        let rig = try FakeClaudeRig(terminalFirst: true)
        defer { rig.stop() }
        let client = try rig.client()
        for queued in [false, true] {
            var session = Session(projectID: rig.project.id, harnessID: "claude", accountID: rig.account.id,
                                  title: "legacy", cwd: rig.project.rootPath, state: .exited)
            session.chatMode = true
            if queued { session.queuedMessages = [QueuedUserMessage(text: "keep me")] }
            let id = session.id
            rig.d.queue.sync {
                rig.d.sessions[id] = session
                rig.d.status.conversationIDs[id] = queued ? "cid-1" : "missing"
            }
            let problem: String? = await withCheckedContinuation { continuation in
                rig.d.queue.async { rig.d.resume(id) { continuation.resume(returning: $0) } }
            }
            #expect(problem?.contains(queued ? "unsent" : "conversation") == true)
            #expect(rig.session(id)?.chatMode == true)
            #expect(rig.session(id)?.queuedMessages == session.queuedMessages)
            #expect(rig.session(id)?.state == .exited)
            // Explicit Open in Terminal must not bypass preflight by setting
            // chatMode to false before attempting to launch the replacement.
            client.send(.handoffSession(id: id, toChatMode: false), id: id)
            let reply = client.waitEvent {
                if case .reply(let rid, _, _, _) = $0 { return rid == id }
                return false
            }
            guard case .reply(_, false, _, _)? = reply else {
                Issue.record("Expected the handoff to be rejected")
                continue
            }
            #expect(rig.session(id)?.chatMode == true)
            #expect(rig.session(id)?.queuedMessages == session.queuedMessages)
        }
    }

    private let mainFour: [HarnessID] = ["claude", "codex", "opencode2", "opencode"]
    private let terminalFirst: [HarnessID] = ["pi", "gemini"]
    private let chatDefaults = HarnessLaunchDefaults(startIn: HarnessLaunchDefaults.startInChat)
    private let terminalDefaults = HarnessLaunchDefaults(startIn: HarnessLaunchDefaults.startInTerminal)

    private func new(_ h: HarnessID, role: SessionRole? = nil, explicit: Bool? = nil,
                     project: HarnessLaunchDefaults? = nil, global: HarnessLaunchDefaults? = nil,
                     coordinatorChat: Bool = false) -> Bool? {
        ChatModePolicy.modeForNewSession(harness: h, role: role, explicit: explicit, project: project, global: global,
                                         coordinatorChat: coordinatorChat)
    }

    private func session(_ h: HarnessID, chatMode: Bool?, role: SessionRole? = nil) -> Session {
        var s = Session(projectID: "p", harnessID: h, title: "t", cwd: "/tmp", state: .exited, role: role)
        s.chatMode = chatMode
        return s
    }

    // MARK: 3.1, new sessions

    @Test func theMainHarnessesStartInChatWithNoSetting() {
        for h in mainFour { #expect(new(h) == true, "\(h)") }
        // agy follows once lane D2 gives it a driver; until then it has none and stays in the terminal.
        #expect(new("agy") == (ChatDriverKind.forHarness("agy") != nil ? true : nil))
    }

    @Test func piAndGeminiStartInTheTerminalUnlessAsked() {
        for h in terminalFirst {
            #expect(new(h) == nil, "\(h)")
            #expect(new(h, explicit: true) == true, "\(h)")
        }
    }

    @Test func aHarnessWithoutADriverIsAlwaysTerminal() {
        #expect(new("generic") == nil)
        #expect(new("generic", explicit: true) == nil)
        #expect(new("generic", global: chatDefaults) == nil)
        #expect(!ChatModePolicy.allowsChat(harness: "generic", role: nil))
    }

    @Test func theStoredValueIsTrueFalseOrNil() {
        #expect(new("claude", explicit: true) == true)
        // False only for an explicit terminal request; a terminal session by policy stores nil.
        #expect(new("claude", explicit: false) == false)
        #expect(new("claude", global: terminalDefaults) == nil)
        #expect(new("pi") == nil)
    }

    @Test func startInSettingsOverrideTheBuiltInDefaultProjectFirst() {
        #expect(new("claude", global: terminalDefaults) == nil)
        #expect(new("claude", project: terminalDefaults) == nil)
        #expect(new("claude", project: chatDefaults, global: terminalDefaults) == true)
        #expect(new("claude", project: terminalDefaults, global: chatDefaults) == nil)
        #expect(new("pi", global: chatDefaults) == true)
        #expect(new("gemini", project: chatDefaults) == true)
        // A project with defaults but no startIn falls through to the global one.
        #expect(new("codex", project: HarnessLaunchDefaults(scoutModel: "x"), global: terminalDefaults) == nil)
        // An explicit request beats both.
        #expect(new("claude", explicit: true, global: terminalDefaults) == true)
        #expect(new("pi", explicit: false, global: chatDefaults) == false)
        #expect(ChatModePolicy.startsInChat(harness: "claude", project: nil, global: nil))
        #expect(!ChatModePolicy.startsInChat(harness: "pi", project: nil, global: nil))
    }

    @Test func coordinatorsStayInTheTerminalWhileTheFlagIsOff() {
        #expect(new("claude", role: .coordinator) == nil)
        #expect(new("claude", role: .coordinator, explicit: true) == nil)
        #expect(new("claude", role: .coordinator, coordinatorChat: true) == true)
        #expect(!ChatModePolicy.allowsChat(harness: "claude", role: .coordinator, coordinatorChat: false))
        #expect(ChatModePolicy.allowsChat(harness: "claude", role: .worker, coordinatorChat: false))
        // The daemon reads the flag once; tests run without it.
        #expect(ChatModePolicy.coordinatorChat == (ProcessInfo.processInfo.environment["JOINER_COORDINATOR_CHAT"] != "0"))
    }

    // MARK: 3.2, launch paths that send a hint

    @Test func launchPathsSendTheRightHint() {
        // Fork from a checkpoint passes the parent's value through; fork and hand-off from the menu keep only false.
        #expect(ChatModePolicy.modeForCopy(of: false) == false)
        #expect(ChatModePolicy.modeForCopy(of: true) == nil)
        #expect(ChatModePolicy.modeForCopy(of: nil) == nil)
        // A past conversation opens in chat only where the driver can pick it up.
        for h in mainFour + ["agy"] { #expect(ChatModePolicy.modeForTranscript(harness: h) == nil, "\(h)") }
        for h: HarnessID in ["pi", "gemini", "generic"] { #expect(ChatModePolicy.modeForTranscript(harness: h) == false, "\(h)") }
        // A spawned worker sends nil and gets the policy.
        #expect(new("claude", role: .worker, explicit: nil) == true)
        #expect(new("generic", role: .worker, explicit: nil) == nil)
    }

    // MARK: 3.3, resume

    @Test func chatAndChosenTerminalSessionsKeepTheirMode() {
        for h in mainFour + terminalFirst + ["generic"] {
            #expect(ChatModePolicy.modeOnResume(session(h, chatMode: true), canResumeByID: true, project: nil, global: nil) == true)
            #expect(ChatModePolicy.modeOnResume(session(h, chatMode: false), canResumeByID: true, project: nil, global: nil) == false)
        }
    }

    @Test func aLegacyTerminalSessionMovesToChatOnlyWhenItsConversationCanBePickedUp() {
        for h in mainFour {
            #expect(ChatModePolicy.modeOnResume(session(h, chatMode: nil), canResumeByID: true, project: nil, global: nil,
                                                adopt: true) == true, "\(h)")
            // A legacy Claude tab whose transcript is missing has nothing to resume: it stays in the terminal.
            #expect(ChatModePolicy.modeOnResume(session(h, chatMode: nil), canResumeByID: false, project: nil, global: nil,
                                                adopt: true) == nil, "\(h)")
        }
        // agy moves once it has a driver (lane D2).
        #expect(ChatModePolicy.modeOnResume(session("agy", chatMode: nil), canResumeByID: true, project: nil, global: nil,
                                            adopt: true) == (ChatDriverKind.forHarness("agy") != nil ? true : nil))
        // Harnesses that can't adopt a terminal conversation, or default to the terminal, stay.
        for h: HarnessID in ["pi", "gemini", "generic"] {
            #expect(ChatModePolicy.modeOnResume(session(h, chatMode: nil), canResumeByID: true, project: nil, global: nil,
                                                adopt: true) == nil, "\(h)")
        }
    }

    @Test func legacyAdoptionFollowsSettingsTheCoordinatorRuleAndTheKillSwitch() {
        let s = session("claude", chatMode: nil)
        #expect(ChatModePolicy.modeOnResume(s, canResumeByID: true, project: nil, global: terminalDefaults, adopt: true) == nil)
        #expect(ChatModePolicy.modeOnResume(s, canResumeByID: true, project: terminalDefaults, global: nil, adopt: true) == nil)
        // JOINER_CHAT_ADOPT=0
        #expect(ChatModePolicy.modeOnResume(s, canResumeByID: true, project: nil, global: nil, adopt: false) == nil)
        let boss = session("claude", chatMode: nil, role: .coordinator)
        #expect(ChatModePolicy.modeOnResume(boss, canResumeByID: true, project: nil, global: nil, adopt: true,
                                            coordinatorChat: false) == nil)
        #expect(ChatModePolicy.adoptOnResume == (ProcessInfo.processInfo.environment["JOINER_CHAT_ADOPT"] != "0"))
    }
}
