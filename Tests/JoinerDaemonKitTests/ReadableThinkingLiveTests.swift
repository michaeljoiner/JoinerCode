import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

// Thinking the chat stream shows live must settle in place: same id as the transcript's turn, no
// spinner once the block ends, and nothing left behind after the answer. Made-up text.

private func j(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}

private func streamEvent(_ e: [String: Any]) -> Data {
    var d = j(["type": "stream_event", "event": e, "parent_tool_use_id": NSNull()])
    d.append(0x0A)
    return d
}

private func line(_ uuid: String, message: String, index: Int, _ content: [String: Any], thinkingMs: Double? = nil) -> Data {
    var o: [String: Any] = ["type": "assistant", "uuid": uuid, "timestamp": "2026-12-10T10:00:01.000Z",
                            "message": ["id": message, "role": "assistant", "content": [content]], "apiBlockIndex": index]
    if let thinkingMs { o["thinkingDurationMs"] = thinkingMs }
    return j(o)
}

/// One API message: a thought (block 0), then text (block 1) when `answer` is given.
private func message(_ stream: inout ChatStreamParser, id: String, thought: String, answer: String?, at: Date) {
    _ = stream.feed(streamEvent(["type": "message_start", "message": ["id": id]]), now: at)
    _ = stream.feed(streamEvent(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]]), now: at)
    if !thought.isEmpty {
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": thought]]), now: at)
    }
    if let answer {
        _ = stream.feed(streamEvent(["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]), now: at)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": answer]]), now: at)
    }
}

@Suite struct ReadableThinkingLiveTests {
    let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func streamedThoughtSettlesUnderTheTranscriptID() {
        var stream = ChatStreamParser()
        var steps = ReadableLiveSteps()
        var parser = ClaudeTurnParser()
        message(&stream, id: "msg_T", thought: "Checking the queue first.", answer: nil, at: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        let live = steps.unwritten(known: { parser.log.contains($0) }, now: t0)
        #expect(live.map(\.id) == ["msg_T#0"])
        #expect(live.first?.streaming == true)

        // The block ends: no spinner from here on, even before the transcript has it.
        _ = stream.feed(streamEvent(["type": "message_stop"]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        let ended = steps.unwritten(known: { parser.log.contains($0) }, now: t0)
        #expect(ended.map(\.id) == ["msg_T#0"])
        #expect(ended.first?.streaming == nil)

        // The transcript writes the same block under the same id: one turn, nothing appended after it.
        parser.feed(line: line("u-1", message: "msg_T", index: 0, ["type": "thinking", "thinking": "Checking the queue first.",
                                                                    "signature": "s"], thinkingMs: 3200), offset: 0)
        #expect(parser.turns.map(\.id) == ["msg_T#0"])
        #expect(parser.turns.first?.text == "Thought for 3s" || parser.turns.first?.text.hasPrefix("Thought for") == true)
        #expect(steps.unwritten(known: { parser.log.contains($0) }, now: t0).isEmpty)
        steps.prune(known: { parser.log.contains($0) }, now: t0)
        #expect(steps.isEmpty)
    }

    /// A coordinator woken nine times, each turn a thought the transcript stores as a signature only:
    /// none of them keeps spinning, and none outlives the short wait for the transcript.
    @Test func thoughtsTheTranscriptNeverWritesDoNotPileUpAfterTheAnswer() {
        var stream = ChatStreamParser()
        var steps = ReadableLiveSteps()
        for i in 0..<9 {
            message(&stream, id: "msg_W\(i)", thought: "Wakeup \(i): nothing new.", answer: nil, at: t0)
            steps.replaceStreaming(stream.turns, now: t0)
            _ = stream.feed(streamEvent(["type": "message_stop"]), now: t0)
            _ = stream.feed(j(["type": "result", "subtype": "success"]) + Data([0x0A]), now: t0)
            steps.replaceStreaming([], now: t0)
        }
        let shown = steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(1))
        #expect(shown.allSatisfy { $0.streaming != true })
        #expect(steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(ReadableLiveSteps.finishedTextAge + 1)).isEmpty)
    }

    /// Thinking with no text (only a signature) shows nothing live.
    @Test func emptyThinkingShowsNoRow() {
        var stream = ChatStreamParser()
        message(&stream, id: "msg_E", thought: "", answer: nil, at: t0)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "  \n"]]), now: t0)
        #expect(stream.turns.isEmpty)
        var parser = ClaudeTurnParser()
        parser.feed(line: line("u-e", message: "msg_E", index: 0, ["type": "thinking", "thinking": "", "signature": "s"]), offset: 0)
        #expect(parser.turns.isEmpty)
    }

    /// Text keeps its id from the first delta through the transcript's finished copy.
    @Test func textIDIsStableAcrossDeltasAndCompletion() {
        var stream = ChatStreamParser()
        var steps = ReadableLiveSteps()
        var parser = ClaudeTurnParser()
        message(&stream, id: "msg_S", thought: "Plan.", answer: "Part one", at: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        let first = steps.unwritten(known: { _ in false }, now: t0).map(\.id)
        _ = stream.feed(streamEvent(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": ", part two."]]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        let second = steps.unwritten(known: { _ in false }, now: t0)
        #expect(first == ["msg_S#0", "msg_S#1"])
        #expect(second.map(\.id) == first)
        #expect(second.last?.text == "Part one, part two.")
        _ = stream.feed(streamEvent(["type": "message_stop"]), now: t0)
        steps.replaceStreaming(stream.turns, now: t0)
        parser.feed(line: line("u-a", message: "msg_S", index: 0, ["type": "thinking", "thinking": "Plan.", "signature": "s"], thinkingMs: 900), offset: 0)
        parser.feed(line: line("u-b", message: "msg_S", index: 1, ["type": "text", "text": "Part one, part two."]), offset: 100)
        #expect(parser.turns.map(\.id) == first)
        #expect(steps.unwritten(known: { parser.log.contains($0) }, now: t0).isEmpty)
    }
}
