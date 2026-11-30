import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Lines shaped like Claude Code 2.x transcripts (one content block per line, `message.id` shared,
// `apiBlockIndex` counting the blocks), with made-up text.

private func j(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}

private func block(_ uuid: String, message: String, index: Int?, _ content: [String: Any]) -> Data {
    var o: [String: Any] = ["type": "assistant", "uuid": uuid, "timestamp": "2026-11-13T10:00:01.000Z",
                            "message": ["id": message, "role": "assistant", "content": [content]]]
    if let index { o["apiBlockIndex"] = index }
    return j(o)
}

private func streamEvent(_ e: [String: Any]) -> Data {
    var d = j(["type": "stream_event", "event": e, "parent_tool_use_id": NSNull()])
    d.append(contentsOf: Array("\r\n".utf8))
    return d
}

@Suite struct ChatLiveIDTests {
    /// The stream shows text under the id the transcript later gives it: one row, never two.
    @Test func streamThenTranscriptShareOneTurn() {
        var stream = ChatStreamParser()
        var steps = ReadableLiveSteps()
        var parser = ClaudeTurnParser()
        let t0 = Date(timeIntervalSince1970: 1_794_000_000)

        _ = stream.feed(streamEvent(["type": "message_start", "message": ["id": "msg_01A"]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "The sweep "]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "is fixed."]]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        let live = steps.unwritten(known: { parser.log.contains($0) }, now: t0)
        #expect(live.map(\.id) == ["msg_01A#1"])
        #expect(live.first?.streaming == true)

        // Claude Code writes each finished block as it ends, before message_stop.
        parser.feed(line: block("u-think", message: "msg_01A", index: 0, ["type": "thinking", "thinking": "", "signature": "x"]), offset: 0)
        parser.feed(line: block("u-text", message: "msg_01A", index: 1, ["type": "text", "text": "The sweep is fixed."]), offset: 100)
        let agent = parser.turns.filter { $0.kind == .agent }
        #expect(agent.map(\.id) == ["msg_01A#1"])
        #expect(agent.first?.text == "The sweep is fixed.")
        // While the stream still has it, the page lists it once: the transcript's copy.
        #expect(steps.unwritten(known: { parser.log.contains($0) }, now: t0).isEmpty)

        // message_stop: nothing streams. The block stays known by the same id, so nothing flickers.
        _ = stream.feed(streamEvent(["type": "message_stop"]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        #expect(steps.unwritten(known: { parser.log.contains($0) }, now: t0).isEmpty)
        steps.prune(known: { parser.log.contains($0) }, now: t0)
        #expect(steps.isEmpty)
    }

    /// The stream finished before the transcript caught up: the text stays shown until it does.
    @Test func finishedTextWaitsForTheTranscriptThenExpires() {
        var stream = ChatStreamParser()
        var steps = ReadableLiveSteps()
        let t0 = Date(timeIntervalSince1970: 1_794_000_000)
        _ = stream.feed(streamEvent(["type": "message_start", "message": ["id": "msg_B"]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]), now: t0)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Hi"]]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        _ = stream.feed(streamEvent(["type": "message_stop"]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        #expect(steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(2)).map(\.id) == ["msg_B#0"])
        // An interrupted reply the CLI never writes goes away on its own.
        #expect(steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(ReadableLiveSteps.finishedTextAge + 1)).isEmpty)
    }

    /// Text that joins the reply before it is still known under its own id.
    @Test func mergedTextKeepsItsIDAndRepeatsAreSkipped() {
        var p = ClaudeTurnParser()
        p.feed(line: block("u1", message: "msg_1", index: 0, ["type": "text", "text": "First."]), offset: 0)
        p.feed(line: block("u2", message: "msg_2", index: 0, ["type": "text", "text": "Second."]), offset: 50)
        #expect(p.turns.count == 1 && p.turns[0].text == "First.\n\nSecond.")
        #expect(p.log.contains("msg_2#0"))
        #expect(p.page(after: "msg_2#0", limit: 10).turns.map(\.id) == ["msg_1#0"])
        // A resumed transcript repeats a line under a new uuid: not added twice.
        p.feed(line: block("u3", message: "msg_2", index: 0, ["type": "text", "text": "Second."]), offset: 90)
        #expect(p.turns[0].text == "First.\n\nSecond.")
    }

    /// Without `apiBlockIndex`, lines of one message are counted in order.
    @Test func blocksAreCountedWhenTheIndexIsMissing() {
        var p = ClaudeTurnParser()
        p.feed(line: block("u1", message: "msg_C", index: nil, ["type": "tool_use", "id": "toolu_1", "name": "Read", "input": [:]]), offset: 0)
        p.feed(line: block("u2", message: "msg_C", index: nil, ["type": "text", "text": "Read it."]), offset: 50)
        #expect(p.turns.last?.id == "msg_C#1")
    }
}

@Suite struct ReadableAskTests {
    private func toolUse(_ id: String, _ name: String, _ input: [String: Any]) -> Data {
        block("a-\(id)", message: "msg_\(id)", index: 0, ["type": "tool_use", "id": id, "name": name, "input": input])
    }
    private func result(_ id: String, _ text: String, error: Bool = false, extra: [String: Any]? = nil) -> Data {
        var o: [String: Any] = ["type": "user", "uuid": "r-\(id)", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": id, "content": text, "is_error": error]]]]
        if let extra { o["toolUseResult"] = extra }
        return j(o)
    }
    private let questions: [[String: Any]] = [[
        "question": "Which cache should I clear?", "header": "Free disk", "multiSelect": false,
        "options": [["label": "Simulators", "description": "About 20 GB."], ["label": "Nothing yet", "description": ""]],
    ]]

    @Test func questionKeepsItsOptionsAndTheAnswer() throws {
        var p = ClaudeTurnParser()
        p.feed(line: toolUse("toolu_q", "AskUserQuestion", ["questions": questions]), offset: 0)
        var t = try #require(p.turns.last)
        #expect(t.text == "Asked: Which cache should I clear?")
        let q = try #require(t.call?.questions?.first)
        #expect(q.header == "Free disk" && q.options.map(\.label) == ["Simulators", "Nothing yet"])
        #expect(q.options[1].description == nil && q.answer == nil)
        #expect(t.call?.input == "Which cache should I clear?\n- Simulators\n- Nothing yet")

        p.feed(line: result("toolu_q", #"Your questions have been answered: "Which cache should I clear?"="Simulators". You can now continue with these answers in mind."#,
                            extra: ["questions": questions, "answers": ["Which cache should I clear?": "Simulators"]]), offset: 200)
        t = try #require(p.turns.last)
        let answered = try #require(t.call?.questions?.first)
        #expect(answered.answer == "Simulators" && answered.picked(answered.options[0]) && !answered.picked(answered.options[1]))
        #expect(!t.failed && t.text == "Asked: Which cache should I clear?")
    }

    @Test func answerComesFromTheTextWithoutTheStructuredResult() throws {
        var c = ToolSummary.call(name: "AskUserQuestion", input: ["questions": questions])
        ToolSummary.fill(&c, tool: "AskUserQuestion",
                         output: #"Your questions have been answered: "Which cache should I clear?"="My own words". You can now continue."#, extra: nil)
        let q = try #require(c.questions?.first)
        #expect(q.answer == "My own words" && !q.options.contains { q.picked($0) })
        // The hook's PostToolUse payload carries {questions, answers}; it reads the same way.
        let r = ReadableLiveSteps.result(fromPostToolUse: ["tool_response": ["answers": ["Which cache should I clear?": "Nothing yet"]]],
                                         event: "PostToolUse")
        var h = ToolSummary.call(name: "AskUserQuestion", input: ["questions": questions])
        ToolSummary.fill(&h, tool: "AskUserQuestion", output: r.output ?? "", extra: nil)
        #expect(h.questions?.first?.answer == "Nothing yet")
    }

    @Test func planProposalIsMarkdownAndSaysIfItWasApproved() throws {
        var p = ClaudeTurnParser()
        p.feed(line: toolUse("toolu_p1", "ExitPlanMode", ["plan": "## Plan\n\n1. Record the hold\n2. Charge"]), offset: 0)
        p.feed(line: result("toolu_p1", "User has approved your plan. You can now start coding."), offset: 100)
        p.feed(line: toolUse("toolu_p2", "ExitPlanMode", ["plan": "Skip the tests"]), offset: 200)
        p.feed(line: result("toolu_p2", "The user doesn't want to proceed with this tool use. the user said:\nKeep the tests", error: true), offset: 300)
        let plans = p.turns.filter { $0.tool == "ExitPlanMode" }
        #expect(plans.map(\.text) == ["Proposed a plan", "Proposed a plan, not approved"])
        #expect(plans[0].call?.input == "## Plan\n\n1. Record the hold\n2. Charge" && !plans[0].failed)
        #expect(plans[1].failed)
    }
}
