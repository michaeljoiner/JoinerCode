import Testing
import Foundation
import Darwin
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// A stand-in for `joiner hook` on a held hook: the header carries the payload's length and the write
/// half stays open, so closing the socket is the hook process going away.
final class HeldHookClient {
    private(set) var fd: Int32
    private var framer = LineFramer()

    init(path: String, event: String = "PermissionRequest", session: String, payload: String, prompts: Bool = true) throws {
        fd = try UnixSocket.connect(path: path)
        let body = Data(payload.utf8)
        var message = Data("{\"hook\":\"\(event)\",\"session\":\"\(session)\",\"ack\":1,\"bytes\":\(body.count)\(prompts ? ",\"prompts\":1" : "")}\n".utf8)
        message.append(body)
        UnixSocket.writeAll(fd, message)
    }

    deinit { close() }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    /// The daemon's next line that isn't the acknowledgement. Nil when none came in time or it closed.
    func answer(timeout: TimeInterval = 3) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            while let line = framer.nextLine() {
                let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
                if obj["ack"] == nil { return obj }
            }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32(max(0, deadline.timeIntervalSinceNow * 1000))) <= 0 { return nil }
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return nil }
            framer.append(Data(buf[0..<n]))
        }
    }
}

/// One ordinary hook as `joiner hook` sends it: everything, then the write half closed.
func sendPlainHook(_ path: String, _ event: String, _ sid: String, _ payload: String, prompts: Bool = false) throws {
    let fd = try UnixSocket.connect(path: path)
    defer { close(fd) }
    UnixSocket.writeAll(fd, Data("{\"hook\":\"\(event)\",\"session\":\"\(sid)\"\(prompts ? ",\"prompts\":1" : "")}\n\(payload)".utf8))
    shutdown(fd, SHUT_WR)
}

private func settle(_ d: Daemon, _ seconds: TimeInterval = 0.25) {
    Thread.sleep(forTimeInterval: seconds)
    d.queue.sync {}
}

private func same(_ a: [String: Any]?, _ json: String) -> Bool {
    guard let a, let b = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return false }
    return NSDictionary(dictionary: a) == NSDictionary(dictionary: b)
}

/// The daemon holding Claude's PermissionRequest hook: cards, answers, releases and what is lost.
@Suite(.serialized) struct PermissionHookTests {
    static let bash = #"{"session_id":"c1","prompt_id":"p1","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"npm test","description":"Run tests"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"localSettings"}]}"#
    static let bashDone = #"{"session_id":"c1","prompt_id":"p1","hook_event_name":"PostToolUse","tool_name":"Bash","tool_use_id":"toolu_1","tool_input":{"command":"npm test","description":"Run tests"},"tool_response":{"stdout":"ok"}}"#

    private func start(_ exe: String = "/bin/sleep", _ args: [String] = ["30"]) throws -> (Daemon, String, TestClient, Session) {
        let (d, path) = try makeDaemon { _ in (exe, args) }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        return (d, path, ctl, s)
    }

    private func card(_ ctl: TestClient, timeout: TimeInterval = 5) throws -> Attention {
        var raised: Attention?
        _ = ctl.waitEvent(timeout: timeout) { if case .attentionRaised(let a) = $0, a.request != nil { raised = a; return true }; return false }
        return try #require(raised, "no card from the held hook")
    }

    private func resolved(_ ctl: TestClient, _ id: AttentionID, timeout: TimeInterval = 5) -> ClientKind? {
        var by: ClientKind?
        _ = ctl.waitEvent(timeout: timeout) { if case .attentionResolved(let x, let who) = $0, x == id { by = who; return true }; return false }
        return by
    }

    private func reply(_ ctl: TestClient, _ id: String) -> (ok: Bool, error: String?)? {
        var out: (Bool, String?)?
        _ = ctl.waitEvent { if case .reply(let r, let ok, let e, _) = $0, r == id { out = (ok, e); return true }; return false }
        return out
    }

    // MARK: Answers from a card

    @Test func allowFromACardReachesTheHookAndNothingIsTyped() throws {
        let (d, path, ctl, s) = try start("/bin/cat", [])
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        #expect(a.title == "Allow Bash?" && a.request?.command == "npm test" && a.request?.promptID == "p1")
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
        #expect(d.queue.sync { d.status.sessions[s.id]?.promptHooks } == true)

        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "ans")
        #expect(reply(ctl, "ans")?.ok == true)
        let line = hook.answer()
        #expect(same(line, #"{"permission":{"behavior":"allow"}}"#))
        // What `joiner hook` prints for that line is Claude's allow.
        let printed = HeldHook.stdout(event: "PermissionRequest", answer: line ?? [:]).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        #expect(same(printed, #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#))
        settle(d)
        #expect(d.queue.sync { d.attention.isEmpty && d.permissions.held.isEmpty })
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)
        // The answer went through the hook: `cat` would have echoed any key typed at the menu.
        #expect(d.queue.sync { d.live[s.id]?.ring.count } == 0)
    }

    @Test func alwaysAllowEchoesClaudesSuggestionsAndDenyIsOnlyEverChosen() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let first = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "always", text: nil), id: "always")
        #expect(reply(ctl, "always")?.ok == true)
        #expect(same(first.answer(), #"{"permission":{"behavior":"allow","updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"localSettings"}]}}"#))

        let second = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let b = try card(ctl)
        #expect(b.id != a.id)
        ctl.send(.answer(attentionID: b.id, version: b.version, optionID: "deny", text: nil), id: "deny")
        #expect(reply(ctl, "deny")?.ok == true)
        #expect(same(second.answer(), #"{"permission":{"behavior":"deny","message":"The user denied this request from JoinerCode."}}"#))
    }

    @Test func theFirstAnswerWinsAndBadAnswersLeaveTheCardOpen() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "s0", text: nil), id: "bad")
        #expect(reply(ctl, "bad")?.ok == false)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: nil, text: "  "), id: "text")
        #expect(reply(ctl, "text")?.ok == false)
        #expect(d.queue.sync { d.permissions.held[a.id] != nil })

        let phone = try TestClient(path: path)
        phone.send(.hello(ClientHello(client: .ios, clientVersion: "t")))
        phone.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "phone")
        #expect(reply(phone, "phone")?.ok == true)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "deny", text: nil), id: "late")
        let late = reply(ctl, "late")
        #expect(late?.ok == false && late?.error == "already resolved")
        // Only the first answer reached the hook.
        #expect(same(hook.answer(), #"{"permission":{"behavior":"allow"}}"#))
        #expect(hook.answer(timeout: 0.5) == nil)
    }

    /// Text typed on an approval card refuses the call and carries the text to the agent as the reason.
    @Test func textOnAnApprovalCardDeniesWithTheReasonAndNothingIsTyped() throws {
        let (d, path, ctl, s) = try start("/bin/cat", [])
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        #expect(a.acceptsText)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: nil, text: "run the unit tests only"), id: "why")
        #expect(reply(ctl, "why")?.ok == true)
        #expect(same(hook.answer(), #"{"permission":{"behavior":"deny","message":"The user denied this request and said: run the unit tests only"}}"#))
        settle(d)
        #expect(d.queue.sync { d.attention.isEmpty && d.permissions.held.isEmpty })
        #expect(d.queue.sync { d.live[s.id]?.ring.count } == 0)
    }

    // MARK: The hook goes away

    /// Claude Code 2.1.337's plan approval, as the screen shows it once the hook is gone.
    static let planMenu = #"printf ' Here is the plan:\r\n\r\n Plan: Add a README\r\n\r\n Would you like to proceed?\r\n\r\n \342\235\257 1. Yes, and use auto mode\r\n   2. Yes, manually approve edits\r\n   3. Tell Claude what to change\r\n      shift+tab to approve with this feedback\r\n\r\n ctrl+g to edit in Vim\r\n'"#

    /// The hook process dies with the plan menu still up: the screen's card takes over, with the
    /// menu's real choices and a text field for "Tell Claude what to change".
    @Test func aDroppedHookLeavesTheScreensCardForAPlanApproval() throws {
        let (d, path, ctl, s) = try start("/bin/sh", ["-c", Self.planMenu + "; stty -echo; cat"])
        defer { d.stop() }
        try sendPlainHook(path, "SessionStart", s.id, "{}", prompts: true)
        let hook = try HeldHookClient(path: path, session: s.id, payload: #"{"session_id":"c1","prompt_id":"p1","hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_input":{"plan":"Plan: Add a README"}}"#)
        let a = try card(ctl)
        #expect(a.title == "Approve the plan?" && a.acceptsText)
        hook.close()
        #expect(resolved(ctl, a.id) == .hook)
        var next: Attention?
        _ = ctl.waitEvent(timeout: 5) { if case .attentionRaised(let x) = $0, x.id != a.id { next = x; return true }; return false }
        let b = try #require(next, "no card from the screen after the hook went away")
        #expect(b.kind == .permission && b.title == "Approve the plan?" && b.acceptsText)
        #expect(b.options.map(\.label) == ["Yes, and use auto mode", "Yes, manually approve edits"])
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
    }

    /// The hook process dies and nothing is on screen: the agent is not left "needs you" with no card.
    @Test func aDroppedHookWithNoMenuLeavesTheAgentWorking() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)
        hook.close()
        #expect(resolved(ctl, a.id) == .hook)
        settle(d, 2.2)
        #expect(d.queue.sync { d.attention.isEmpty })
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)
    }

    // MARK: Answered in the terminal

    @Test func aKeyboardAnswerClearsTheCardAndReleasesTheHookWithNothingToPrint() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        // Another tool finishing, or the same tool with another command, is not this call.
        try sendPlainHook(path, "PostToolUse", s.id, #"{"prompt_id":"p1","tool_name":"Read","tool_input":{"file_path":"/a"}}"#)
        settle(d)
        #expect(d.queue.sync { d.attention[a.id] != nil })
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput, "another tool finishing must not show it as working")

        try sendPlainHook(path, "PostToolUse", s.id, Self.bashDone)
        #expect(resolved(ctl, a.id) == .hook)
        let line = hook.answer()
        #expect(same(line, #"{"release":1}"#))
        #expect(HeldHook.stdout(event: "PermissionRequest", answer: line ?? [:]) == nil)
        settle(d)
        #expect(d.queue.sync { d.permissions.held.isEmpty })
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)
    }

    @Test func aDenialInAutoModeAndTheTurnEndingReleaseToo() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let denied = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        try sendPlainHook(path, "PermissionDenied", s.id, #"{"prompt_id":"p1","tool_name":"Bash","tool_use_id":"t","tool_input":{"command":"npm test","description":"Run tests"},"reason":"[x]"}"#)
        #expect(resolved(ctl, a.id) == .hook)
        #expect(same(denied.answer(), #"{"release":1}"#))

        let stopped = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let b = try card(ctl)
        try sendPlainHook(path, "Stop", s.id, #"{"prompt_id":"p1","last_assistant_message":"Done."}"#)
        #expect(resolved(ctl, b.id) == .hook)
        #expect(same(stopped.answer(), #"{"release":1}"#))
        settle(d)
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .done)
    }

    @Test func leavingBlockedOnTheStatusLineReleasesAndTheHookCardIsTheOnlyCard() throws {
        // The agent answers the status probe, shows a dialog, then works again (a key at the keyboard).
        let script = "printf '\\033]7501;?\\007'; sleep 0.8; printf '\\033]7501;state=blocked:kind=permission\\007'; sleep 1.2; printf '\\033]7501;state=working\\007'; sleep 10"
        let (d, path, ctl, s) = try start("/bin/sh", ["-c", script])
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        Thread.sleep(forTimeInterval: 1.2)   // the blocked report has come and gone unanswered
        #expect(d.queue.sync { d.attention.count } == 1, "the status report must not add a second card")
        #expect(d.queue.sync { d.status.sessions[s.id]?.oscBlocked } == true)
        #expect(resolved(ctl, a.id) == .hook)
        #expect(same(hook.answer(), #"{"release":1}"#))
        settle(d)
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .working)
    }

    @Test func withoutAHookTheStatusReportGetsItsCardAfterTheGrace() throws {
        let script = "printf '\\033]7501;?\\007'; sleep 0.8; printf '\\033]7501;state=blocked:kind=permission\\007'; sleep 10"
        let (d, path, ctl, s) = try start("/bin/sh", ["-c", script])
        defer { d.stop() }
        // The session's hooks report prompts, but for this prompt none arrives.
        try sendPlainHook(path, "SessionStart", s.id, "{}", prompts: true)
        Thread.sleep(forTimeInterval: 1.3)
        #expect(d.queue.sync { d.attention.isEmpty }, "inside the grace nothing is raised")
        var fallback: Attention?
        _ = ctl.waitEvent(timeout: 4) { if case .attentionRaised(let a) = $0 { fallback = a; return true }; return false }
        let a = try #require(fallback)
// No guessed keys: the card says to look at the terminal until the screen gives it real choices.
        #expect(a.kind == .permission && a.request == nil && a.options.isEmpty)
    }

    // MARK: Several at once

    @Test func subagentsPromptAtOnceAndEachHasItsOwnCard() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        func payload(_ agent: String) -> String {
            #"{"prompt_id":"p1","agent_id":"\#(agent)","agent_type":"Explore","tool_name":"Bash","tool_input":{"command":"npm test"}}"#
        }
        let one = try HeldHookClient(path: path, session: s.id, payload: payload("a1"))
        let first = try card(ctl)
        let two = try HeldHookClient(path: path, session: s.id, payload: payload("a2"))
        let second = try card(ctl)
        #expect(first.id != second.id)
        #expect(Set([first.request?.agentID, second.request?.agentID]) == ["a1", "a2"])
        #expect(d.queue.sync { d.attention.count } == 2, "the second request must not replace the first card")

        // The main agent stopping ends neither; one subagent's call finishing ends only its own.
        try sendPlainHook(path, "Stop", s.id, #"{"prompt_id":"p1"}"#)
        try sendPlainHook(path, "PostToolUse", s.id, #"{"prompt_id":"p1","agent_id":"a1","tool_name":"Bash","tool_input":{"command":"npm test"}}"#)
        let firstAgent = first.request?.agentID == "a1" ? first : second
        let other = first.request?.agentID == "a1" ? second : first
        #expect(resolved(ctl, firstAgent.id) == .hook)
        #expect(same(one.answer(), #"{"release":1}"#))
        settle(d)
        #expect(d.queue.sync { d.attention[other.id] != nil })
        #expect(d.queue.sync { d.sessions[s.id]?.state } == .needsInput)

        try sendPlainHook(path, "SubagentStop", s.id, #"{"agent_id":"a2"}"#)
        #expect(resolved(ctl, other.id) == .hook)
        #expect(same(two.answer(), #"{"release":1}"#))
    }

    @Test func aChangedInputStillEndsTheOnlyRequestItCanMean() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let ask = #"{"prompt_id":"p1","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Ship it?","header":"Ship","options":[{"label":"Yes"},{"label":"No"}],"multiSelect":false}]}}"#
        let hook = try HeldHookClient(path: path, session: s.id, payload: ask)
        let a = try card(ctl)
        // Answered in the terminal: the finished call reports its input with the answers added.
        try sendPlainHook(path, "PostToolUse", s.id, #"{"prompt_id":"p1","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Ship it?","header":"Ship","options":[{"label":"Yes"},{"label":"No"}],"multiSelect":false}],"answers":{"Ship it?":"No"}}}"#)
        #expect(resolved(ctl, a.id) == .hook)
        #expect(same(hook.answer(), #"{"release":1}"#))
    }

    // MARK: Questions

    @Test func askUserQuestionGoesBackAsAllowWithAnswers() throws {
        let (d, path, ctl, s) = try start("/bin/cat", [])
        defer { d.stop() }
        let payload = #"{"prompt_id":"p1","tool_name":"AskUserQuestion","tool_input":"# + ClaudeQuestionTests.twoQuestions + "}"
        let hook = try HeldHookClient(path: path, session: s.id, payload: payload)
        let a = try card(ctl)
        #expect(a.kind == .question && a.title == "Pick a color" && a.options.map(\.label) == ["Red", "Blue"])

        // Claude's late "needs your permission" notification must not add a card or replace this one.
        try sendPlainHook(path, "Notification", s.id, #"{"message":"Claude needs your permission","notification_type":"permission_prompt"}"#)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "o1", text: nil), id: "q1")
        var next: Attention?
        var sawOther = false
        _ = ctl.waitEvent { e in
            if case .attentionRaised(let x) = e {
                if x.id == a.id, x.version == 2 { next = x } else if x.id != a.id { sawOther = true }
            }
            if case .reply("q1", _, _, _) = e { return true }
            return false
        }
        #expect(!sawOther)
        let second = try #require(next)
        #expect(second.title == "Pick sizes" && second.options.last?.label == "Submit" && second.request?.multiSelect == true)

        ctl.send(.answer(attentionID: a.id, version: 2, optionID: "o0", text: nil), id: "tick")
        #expect(reply(ctl, "tick")?.ok == true)
        // An answer for the first question's version is stale now.
        ctl.send(.answer(attentionID: a.id, version: 1, optionID: "o0", text: nil), id: "stale")
        #expect(reply(ctl, "stale")?.ok == false)
        ctl.send(.answer(attentionID: a.id, version: 2, optionID: ClaudeQuestionFlow.doneID, text: nil), id: "done")
        #expect(reply(ctl, "done")?.ok == true)

        let line = try #require(hook.answer())
        let permission = try #require(line["permission"] as? [String: Any])
        #expect(permission["behavior"] as? String == "allow")
        let input = try #require(permission["updatedInput"] as? [String: Any])
        #expect(input["answers"] as? [String: String] == ["Pick a color": "Blue", "Pick sizes": "Small"])
        #expect((input["questions"] as? [[String: Any]])?.count == 2, "the questions go back as they were asked")
        settle(d)
        #expect(d.queue.sync { d.attention.isEmpty })
        #expect(d.queue.sync { d.live[s.id]?.ring.count } == 0, "no keys are typed at the menu")
    }

    // MARK: Failing open

    @Test func whatCannotBecomeACardIsReleasedAtOnce() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        _ = ctl
        for payload in ["not json", "{}", #"{"tool_name":"AskUserQuestion","tool_input":{"questions":[]}}"#] {
            let hook = try HeldHookClient(path: path, session: s.id, payload: payload)
            #expect(same(hook.answer(), #"{"release":1}"#), "\(payload)")
        }
        let stranger = try HeldHookClient(path: path, session: "no-such-session", payload: Self.bash)
        #expect(same(stranger.answer(), #"{"release":1}"#))
        settle(d)
        #expect(d.queue.sync { d.attention.isEmpty && d.permissions.held.isEmpty })
    }

    /// A sender that shuts its write half (an older `joiner`) still gets its card and its answer.
    @Test func aHalfClosedSenderIsHeldAndAnsweredToo() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let fd = try UnixSocket.connect(path: path)
        defer { close(fd) }
        UnixSocket.writeAll(fd, Data("{\"hook\":\"PermissionRequest\",\"session\":\"\(s.id)\"}\n\(Self.bash)".utf8))
        shutdown(fd, SHUT_WR)
        let a = try card(ctl)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "deny", text: nil), id: "deny")
        #expect(reply(ctl, "deny")?.ok == true)
        var buf = [UInt8](repeating: 0, count: 4096)
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        #expect(poll(&p, 1, 3000) > 0)
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        #expect(String(decoding: buf[0..<max(0, n)], as: UTF8.self).contains(#""behavior":"deny""#))
        // It never said it holds prompts, so screen reading is not put behind a grace for this session.
        #expect(d.queue.sync { d.status.sessions[s.id]?.promptHooks } != true)
    }

    @Test func theHookProcessGoingAwayClearsItsCardWithoutAnAnswer() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        hook.close()
        #expect(resolved(ctl, a.id) == .hook)
        settle(d)
        #expect(d.queue.sync { d.permissions.held.isEmpty })
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "gone")
        #expect(reply(ctl, "gone")?.ok == false)
    }

    @Test func theSessionEndingReleasesWhatItHeld() throws {
        let (d, path, ctl, s) = try start("/bin/sleep", ["1"])
        defer { d.stop() }
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        let a = try card(ctl)
        #expect(resolved(ctl, a.id) == .hook)
        #expect(same(hook.answer(), #"{"release":1}"#))
        settle(d)
        #expect(d.queue.sync { d.permissions.held.isEmpty })
    }

    // MARK: MCP forms

    @Test func anMCPFormIsAnsweredOrLeftToTheTerminal() throws {
        let (d, path, ctl, s) = try start()
        defer { d.stop() }
        let form = #"{"prompt_id":"p1","hook_event_name":"Elicitation","mcp_server_name":"deploy","message":"Which environment?","mode":"form","requested_schema":{"type":"object","properties":{"env":{"type":"string","enum":["staging","prod"]}}}}"#
        let hook = try HeldHookClient(path: path, event: "Elicitation", session: s.id, payload: form)
        let a = try card(ctl)
        #expect(a.kind == .question && a.request?.mcpServer == "deploy")
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "c0", text: nil), id: "pick")
        #expect(reply(ctl, "pick")?.ok == true)
        let line = hook.answer()
        #expect(same(line, #"{"elicitation":{"action":"accept","content":{"env":"staging"}}}"#))
        let printed = HeldHook.stdout(event: "Elicitation", answer: line ?? [:]).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        #expect(same(printed, #"{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"accept","content":{"env":"staging"}}}"#))

        // Answered in Claude's own dialog: ElicitationResult ends the card.
        let again = try HeldHookClient(path: path, event: "Elicitation", session: s.id, payload: form)
        let b = try card(ctl)
        try sendPlainHook(path, "ElicitationResult", s.id, #"{"prompt_id":"p1","mcp_server_name":"deploy","action":"accept","content":{"env":"prod"},"mode":"form"}"#)
        #expect(resolved(ctl, b.id) == .hook)
        #expect(same(again.answer(), #"{"release":1}"#))
    }

    // MARK: Restart

    @Test func aRestartedDaemonMarksWhatWasHeldAsLostAndBringsBackNoCard() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jph\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func daemon() throws -> Daemon {
            let d = Daemon(launcher: ClosureLauncher { _ in ("/bin/sleep", ["30"]) },
                           configuration: .init(socketURL: dir.appending(path: "s.sock"), stateURL: dir.appending(path: "state.json"),
                                                loginPATH: "/usr/bin:/bin", stopGrace: 1))
            try d.start()
            return d
        }
        let path = dir.appending(path: "s.sock").path
        let first = try daemon()
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        let hook = try HeldHookClient(path: path, session: s.id, payload: Self.bash)
        _ = try card(ctl)
        settle(first)
        first.stop()
        // The old daemon going away is not an answer: the hook sees its connection end and prints nothing.
        #expect(hook.answer(timeout: 1) == nil)
        let saved = try String(contentsOf: dir.appending(path: "state.json"), encoding: .utf8)
        #expect(saved.contains("heldRequests") && saved.contains("\"tool\":\"Bash\""))

        let second = try daemon()
        defer { second.stop() }
        let lost = second.queue.sync { second.permissions.lost[s.id] ?? [] }
        #expect(lost.count == 1 && lost.first?.key.tool == "Bash" && lost.first?.key.promptID == "p1" && lost.first?.event == "PermissionRequest")
        #expect(second.queue.sync { second.attention.isEmpty && second.permissions.held.isEmpty })
        #expect(second.queue.sync { second.sessions[s.id]?.state } == .exited)
        let note = try #require(Daemon.lostRequestsNote(lost))
        #expect(note == "A request for Bash was waiting on the user's answer and got none: nothing was allowed or denied. Ask again if you still need it.")
        #expect(Daemon.lostRequestsNote([]) == nil)
        // Once noted, they are not saved again.
        settle(second, 0.8)
        let after = try String(contentsOf: dir.appending(path: "state.json"), encoding: .utf8)
        #expect(!after.contains("heldRequests"))
    }
}

/// The built `joiner` binary on a held hook, against a daemon in a temp folder (never the live one).
@Suite(.serialized) struct HeldHookShimTests {
    private static let joiner = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/debug/joiner")

    /// Starts `joiner hook <event>` with the payload on stdin and a clean environment.
    private func shim(socket: String, session: String, event: String = "PermissionRequest", payload: String) throws -> (Process, Pipe) {
        try #require(FileManager.default.isExecutableFile(atPath: Self.joiner.path), "build the joiner product first")
        let p = Process()
        p.executableURL = Self.joiner
        p.arguments = ["hook", event, "--session", session]
        p.environment = ["PATH": "/usr/bin:/bin", "JOINER_SOCKET": socket]
        let input = Pipe(), output = Pipe()
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(Data(payload.utf8))
        try input.fileHandleForWriting.close()
        return (p, output)
    }

    private func finish(_ run: (Process, Pipe)) -> (code: Int32, stdout: String) {
        let out = String(decoding: run.1.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        run.0.waitUntilExit()
        return (run.0.terminationStatus, out)
    }

    @Test func anAnswerFromTheDaemonIsPrintedAsClaudesDecision() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        let run = try shim(socket: path, session: s.id, payload: PermissionHookTests.bash)
        var raised: Attention?
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.request != nil { raised = a; return true }; return false }
        let a = try #require(raised)
        ctl.send(.answer(attentionID: a.id, version: a.version, optionID: "allow", text: nil), id: "ans")
        let done = finish(run)
        #expect(done.code == 0)
        #expect(done.stdout == #"{"hookSpecificOutput":{"decision":{"behavior":"allow"},"hookEventName":"PermissionRequest"}}"#)
        // The daemon knew which process held the hook.
        #expect(d.queue.sync { d.permissions.held.isEmpty })
    }

    @Test func aPromptAnsweredInTheTerminalPrintsNothing() throws {
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        defer { d.stop() }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        let run = try shim(socket: path, session: s.id, payload: PermissionHookTests.bash)
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.request != nil { return true }; return false }
        #expect(d.queue.sync { d.permissions.held.values.first?.hookPID } == run.0.processIdentifier)
        // The real `joiner` says on every hook that it holds prompts for the daemon.
        #expect(d.queue.sync { d.status.sessions[s.id]?.promptHooks } == true)
        try sendPlainHook(path, "PostToolUse", s.id, PermissionHookTests.bashDone)
        let done = finish(run)
        #expect(done.code == 0 && done.stdout.isEmpty)
    }

    @Test func noDaemonOrADaemonThatStopsMidwayLeavesTheDialogAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jhs-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Nothing listens.
        let none = finish(try shim(socket: dir.appending(path: "none.sock").path, session: "s", payload: PermissionHookTests.bash))
        #expect(none.code == 0 && none.stdout.isEmpty)

        // The daemon goes away while the hook is held.
        let (d, path) = try makeDaemon { _ in ("/bin/sleep", ["30"]) }
        let ctl = try TestClient(path: path)
        let s = try #require(startSession(ctl, harness: "claude"))
        let run = try shim(socket: path, session: s.id, payload: PermissionHookTests.bash)
        _ = ctl.waitEvent { if case .attentionRaised(let a) = $0, a.request != nil { return true }; return false }
        d.stop()
        let dropped = finish(run)
        #expect(dropped.code == 0 && dropped.stdout.isEmpty)
    }
}
