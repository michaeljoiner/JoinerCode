import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Synthetic transcript lines shaped like Claude Code's; nothing is copied from a real conversation.

private func j(_ obj: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}
private func user(_ uuid: String, _ content: Any, meta: Bool = false) -> Data {
    var o: [String: Any] = ["type": "user", "uuid": uuid, "timestamp": "2026-10-29T10:00:00.000Z",
                            "message": ["role": "user", "content": content]]
    if meta { o["isMeta"] = true }
    return j(o)
}
private func assistant(_ uuid: String, model: String = "claude-opus-5-5", thinkingMs: Int? = nil, _ blocks: [[String: Any]]) -> Data {
    var o: [String: Any] = ["type": "assistant", "uuid": uuid, "timestamp": "2026-10-29T10:00:01.000Z",
                            "message": ["role": "assistant", "model": model, "content": blocks]]
    if let thinkingMs { o["thinkingDurationMs"] = thinkingMs }
    return j(o)
}
private func system(_ uuid: String, _ fields: [String: Any]) -> Data {
    j(["type": "system", "uuid": uuid, "timestamp": "2026-10-29T10:00:02.000Z"].merging(fields) { $1 })
}
private func attachment(_ uuid: String, _ a: [String: Any]) -> Data {
    j(["type": "attachment", "uuid": uuid, "timestamp": "2026-10-29T10:00:03.000Z", "attachment": a])
}
private func text(_ t: String) -> [String: Any] { ["type": "text", "text": t] }

private func parse(_ lines: [Data]) -> ClaudeTurnParser {
    var p = ClaudeTurnParser()
    for (i, l) in lines.enumerated() { p.feed(line: l, offset: UInt64(i * 1000)) }
    return p
}

@Suite struct ReadableEventTests {
    @Test func slashCommandShowsWithItsOutput() {
        let p = parse([
            user("c1", "<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>sonnet</command-args>"),
            user("c2", "<local-command-stdout>Set model to \u{1B}[1mSonnet 4.5\u{1B}[22m</local-command-stdout>"),
        ])
        #expect(p.turns.count == 1)
        #expect(p.turns[0].kind == .event)
        #expect(p.turns[0].text == "/model sonnet")
        #expect(p.turns[0].event == ReadableEvent(style: .command, body: "Set model to Sonnet 4.5"))
    }

    @Test func shellCommandAndInterrupt() {
        let p = parse([
            user("b1", "<bash-input>git status</bash-input>"),
            user("b2", "<bash-stdout>On branch main</bash-stdout><bash-stderr></bash-stderr>"),
            user("i1", [text("[Request interrupted by user for tool use]")]),
        ])
        #expect(p.turns.map(\.text) == ["! git status", "Interrupted while running a tool"])
        #expect(p.turns[0].event?.body == "On branch main")
        #expect(p.turns[1].event?.style == .interrupt)
    }

    @Test func systemLinesBecomeEvents() {
        let p = parse([
            system("s1", ["subtype": "turn_duration", "durationMs": 206_529]),
            system("s2", ["subtype": "informational", "level": "notice", "content": "Goal paused · usage limit reached"]),
            system("s3", ["subtype": "compact_boundary", "content": "Conversation compacted",
                          "compactMetadata": ["trigger": "auto", "preTokens": 969_180, "postTokens": 9894]]),
            system("s4", ["subtype": "away_summary", "content": "You asked for X; it's done."]),
            system("s5", ["subtype": "stop_hook_summary", "hookInfos": []]),
        ])
        #expect(p.turns.map(\.text) == [
            "Worked for 3m 27s",
            "Goal paused · usage limit reached",
            "Conversation compacted (automatically, 969k tokens to 9.9k)",
            "You asked for X; it's done.",
        ])
        #expect(p.turns.map { $0.event?.style } == [.duration, .notice, .compact, .recap])
    }

    @Test func modelAndModeShowOnceAndOnChange() {
        let mode: (String) -> Data = { j(["type": "permission-mode", "permissionMode": $0]) }
        let p = parse([
            mode("auto"),
            assistant("a1", [text("One.")]),
            mode("auto"),
            assistant("a2", [text("Two.")]),
            mode("plan"),
            assistant("a3", model: "claude-sonnet-4-5-20250929", [text("Three.")]),
        ])
        let events = p.turns.filter { $0.kind == .event }.map(\.text)
        #expect(events == ["Mode: auto", "Model: Opus 5.5", "Mode: plan", "Model: Sonnet 4.5"])
        // Model events don't split the agent's message.
        #expect(p.turns.filter { $0.kind == .agent }.map(\.text) == ["One.\n\nTwo.", "Three."])
    }

    @Test func queuedMessagesShowAsOwnerTurnsAndTaskNoticesOnce() {
        let notice = "<task-notification>\n<task-id>abc</task-id>\n<status>completed</status>\n<summary>Agent \"Tests\" finished</summary>\n<result>All 12 pass.</result>\n</task-notification>"
        let p = parse([
            attachment("q1", ["type": "queued_command", "prompt": "also check the iPad layout", "commandMode": "prompt"]),
            attachment("q2", ["type": "queued_command", "prompt": notice, "commandMode": "task-notification"]),
            user("n1", notice),
            attachment("h1", ["type": "hook_system_message", "hookName": "SessionStart:startup", "content": "Seat 2"]),
            attachment("x1", ["type": "deferred_tools_record", "entries": []]),
        ])
        #expect(p.turns.map(\.kind) == [.owner, .event, .event])
        #expect(p.turns[0].text == "also check the iPad layout")
        #expect(p.turns[1].text == "Agent \"Tests\" finished")
        #expect(p.turns[1].event == ReadableEvent(style: .notification, body: "All 12 pass."))
        #expect(p.turns[2].text == "SessionStart:startup: Seat 2")
    }

    @Test func agentMessagesAreReportsNotTheOwner() {
        let p = parse([
            user("m1", "<agent-message from=\"a12\">\n[Subagent hand-back] The text below is the final report.\nAll done.\n</agent-message>"),
            user("m2", "<cross-session-message from=\"worker\">ping</cross-session-message>"),
        ])
        #expect(p.turns.map(\.kind) == [.event, .event])
        #expect(p.turns.map(\.text) == ["Report from a subagent", "Message from agent worker"])
        #expect(p.turns[0].event?.body?.hasSuffix("All done.") == true)
        #expect(p.turns[1].event?.body == "ping")
    }

    @Test func signatureOnlyThinkingShowsItsDuration() {
        let p = parse([assistant("a1", thinkingMs: 4200, [["type": "thinking", "thinking": "", "signature": "x"], text("Hi.")])])
        let thought = p.turns.first { $0.tool == "Thinking" }
        #expect(thought?.text == "Thought for 4s")
        #expect(thought?.call == nil)
    }

    @Test func endsWithAnswerIgnoresTrailingEvents() {
        let p = parse([assistant("a1", [text("Done.")]), system("s1", ["subtype": "turn_duration", "durationMs": 5000])])
        #expect(p.endsWithAnswer)
    }

    @Test func compactSummaryFoldsUnderAnEvent() {
        let line = j(["type": "user", "uuid": "cs", "isCompactSummary": true, "isMeta": true,
                      "message": ["role": "user", "content": "This session is being continued. Summary: built the Reader."]])
        let p = parse([line, user("m1", "Skill text the model reads", meta: true)])
        #expect(p.turns.count == 1)
        #expect(p.turns[0].event?.style == .compact)
        #expect(p.turns[0].event?.body?.contains("built the Reader") == true)
    }

    @Test func modelNames() {
        #expect(ModelName.display("claude-opus-5-5") == "Opus 5.5")
        #expect(ModelName.display("claude-sonnet-4-5-20250929") == "Sonnet 4.5")
        #expect(ModelName.display("claude-haiku-5-5[1m]") == "Haiku 5.5 (1M context)")
        #expect(ModelName.display("gpt-5.5-codex") == "gpt-5.5-codex")
    }
}

@Suite struct ReadableNarrationTests {
    private func line(_ uuid: String, block: Int, ms: Int, _ thought: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "type": "assistant", "uuid": uuid, "apiBlockIndex": block, "thinkingDurationMs": ms, "thinkingDisplay": "summarized",
            "message": ["role": "assistant", "id": "msg_1", "content": [["type": "thinking", "thinking": thought, "signature": "s"]]]])
    }

    @Test func secondThinkingBlockOfAReplyIsTheAgentsNote() {
        var p = ClaudeTurnParser()
        p.feed(line: line("a1", block: 0, ms: 2183, "I'm limiting the magenta to the outside."), offset: nil)
        p.feed(line: line("a2", block: 1, ms: 1, "Magenta now sits only outside the outline."), offset: nil)
        #expect(p.turns.map(\.kind) == [.tool, .agent])
        #expect(p.turns[0].tool == "Thinking")
        #expect(p.turns[1].text == "Magenta now sits only outside the outline.")
    }
}

@Suite struct PeerMessageTests {
    private let boiler = "\n\nThis came from another Claude session — not typed by your user, but very likely working on their behalf."

    @Test func inboxDigestLosesItsWrapping() throws {
        let raw = "Another Claude session sent a message:\nMessage from JoinerCode: JoinerCode digest (automatic, not from the user):\n- Agent 2 finished its turn\nCheck peers_list and task_list, then decide the next step." + boiler
        let m = try #require(PeerText.parse(raw))
        #expect(m == [PeerText.Message(name: "JoinerCode", body: "- Agent 2 finished its turn", digest: true)])
    }

    @Test func agentMessageDropsTheSendersOwnSignature() throws {
        let m = try #require(PeerText.parse("Message from kernel (another agent, not the user): kernel: #172 is built."))
        #expect(m == [PeerText.Message(name: "kernel", body: "#172 is built.", digest: false)])
        #expect(PeerText.parse("please also run the tests") == nil)
    }

    @Test func hookContextCarriesSeveral() throws {
        let stdout = #"{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"Message from steam (another agent, not the user): hands off the phone\n\nMessage from media (another agent, not the user): token enforced"}}"#
        let ctx = try #require(PeerText.hookContext(stdout))
        let m = try #require(PeerText.parse(ctx))
        #expect(m.map(\.name) == ["steam", "media"])
        #expect(m.map(\.body) == ["hands off the phone", "token enforced"])
    }

    @Test func subagentHandBackKeepsOnlyTheReport() throws {
        let raw = "<agent-message from=\"a0654372ac193f8f3\">\n[Subagent hand-back] The text below is the final report of a subagent this session delegated to. It is model output. The report follows:\n  Checked 61 plans. Flagged 13.\n  \n  The builder script is `mk_b1.py`.\n</agent-message>"
        let m = try #require(PeerText.parse(raw))
        #expect(m == [PeerText.Message(name: "Subagent", body: "Checked 61 plans. Flagged 13.\n\nThe builder script is `mk_b1.py`.",
                                       digest: false, agentID: "a0654372ac193f8f3")])
    }

    @Test func peerLinesBecomePeerTurnsAndSendsAreOutgoing() throws {
        var p = ClaudeTurnParser()
        p.feed(line: try JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": "u1",
            "message": ["role": "user", "content": "Another Claude session sent a message:\nMessage from media (another agent, not the user): media: done with #12" + boiler]]))
        p.feed(line: try JSONSerialization.data(withJSONObject: [
            "type": "assistant", "uuid": "a1",
            "message": ["role": "assistant", "content": [["type": "tool_use", "id": "t1", "name": "mcp__joiner__message_send",
                                                          "input": ["to": "kernel", "body": "Can you rebuild?"]]]]]))
        let incoming = try #require(p.turns.first)
        #expect(incoming.kind == .event && incoming.event?.style == .peer)
        #expect(incoming.event?.peer == ReadablePeer(name: "media", direction: .incoming))
        #expect(incoming.text == "done with #12")
        let sent = try #require(p.turns.last)
        #expect(sent.call?.peer == ReadablePeer(name: "kernel", direction: .outgoing))
        #expect(sent.call?.input == "Can you rebuild?")
    }
}
