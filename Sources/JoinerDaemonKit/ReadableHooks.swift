import Foundation
import JoinerProtocol

/// Tool steps a hook announced before the transcript has them. Claude Code writes a `tool_use` line
/// only once the model's whole message is out, and the hooks doc says the transcript can lag, while
/// `PreToolUse` fires the moment a tool starts. The step shows as running until the transcript
/// writes the same tool_use id, then the transcript's turn replaces it.
struct ReadableLiveSteps {
    struct Step {
        var turn: ReadableTurn
        var started: Date
        var finished: Date?
        /// Came from the chat stream (text or thinking being written), not from a hook. Such a step
        /// waits `finishedTextAge` for the transcript once it stops streaming, whatever its kind.
        var streamed = false
    }

    /// Steps not seen in the transcript after this long are dropped (a subagent's call, a crash).
    static let maxAge: TimeInterval = 600
    /// Finished steps wait this long for the transcript to catch up.
    static let finishedAge: TimeInterval = 120
    static let maxSteps = 20

    private(set) var steps: [Step] = []
    var isEmpty: Bool { steps.isEmpty }

    mutating func start(_ turn: ReadableTurn, now: Date = Date()) {
        guard !steps.contains(where: { $0.turn.id == turn.id }) else { return }
        steps.append(Step(turn: turn, started: now, streamed: turn.streaming == true))
        if steps.count > Self.maxSteps { steps.removeFirst(steps.count - Self.maxSteps) }
    }

    /// Finished text the transcript hasn't written waits this long, then goes (an interrupted reply
    /// the CLI never writes).
    static let finishedTextAge: TimeInterval = 15

    /// Takes the chat stream's text and thinking blocks (`ChatStreamParser`). A block that stopped
    /// streaming stays until the transcript holds its id (the same id), so it never disappears and
    /// comes back. It stops showing as streaming at once: a thinking block that has ended must not
    /// keep a spinner (and must not linger past the answer) while the transcript catches up.
    mutating func replaceStreaming(_ turns: [ReadableTurn], now: Date = Date()) {
        let current = Set(turns.map(\.id))
        steps.removeAll { $0.streamed && $0.finished.map { now.timeIntervalSince($0) > Self.finishedTextAge } == true }
        for i in steps.indices where steps[i].streamed && steps[i].finished == nil && !current.contains(steps[i].turn.id) {
            steps[i].finished = now
            steps[i].turn.streaming = nil
        }
        for t in turns {
            if let i = steps.firstIndex(where: { $0.turn.id == t.id }) {
                steps[i].turn = t; steps[i].finished = nil; steps[i].streamed = steps[i].streamed || t.streaming == true
            }
            else { start(t, now: now) }
        }
    }

    /// The tool returned: fill in what the hook says it returned, so the step doesn't look stuck
    /// while the transcript catches up.
    mutating func finish(_ id: String, output: String?, failed: Bool, now: Date = Date()) {
        guard let i = steps.firstIndex(where: { $0.turn.id == id }) else { return }
        steps[i].finished = now
        var t = steps[i].turn
        var call = t.call ?? ReadableToolCall()
        if let output, !output.isEmpty {
            ToolSummary.fill(&call, tool: t.tool ?? "", output: output, extra: nil)
            t.text = ToolSummary.amend(t.text, tool: t.tool ?? "", result: .init(isError: failed, output: output))
        }
        if failed {
            t.failed = true
            if let output { let d = ToolSummary.detail(output); t.detail = d.isEmpty ? nil : d }
        }
        t.call = call
        steps[i].turn = t
    }

    /// The owner's message as sent, shown until the transcript writes it: Claude writes a message only
    /// once it takes it in, which for one sent mid-turn can be minutes later. Marked streaming, so a
    /// client drops it as soon as a page no longer lists it.
    mutating func echo(ownerText text: String, now: Date = Date()) {
        var t = ReadableTurn(id: Self.echoPrefix + UUID().uuidString, kind: .owner, text: text, at: now)
        t.streaming = true
        // Not a stream step: `replaceStreaming` would mark it finished (and not streaming) on the next
        // push, and a client then keeps it for good as an ordinary message, below the replies.
        steps.append(Step(turn: t, started: now, streamed: false))
        if steps.count > Self.maxSteps { steps.removeFirst(steps.count - Self.maxSteps) }
    }

    static let echoPrefix = "owner-echo-"
    static func isEcho(_ t: ReadableTurn) -> Bool { t.kind == .owner && t.id.hasPrefix(echoPrefix) }

    /// Whether `written` (an owner turn the transcript has) is the message an echo stands for.
    static func sameMessage(_ echo: String, _ written: String) -> Bool {
        let e = echo.trimmingCharacters(in: .whitespacesAndNewlines), w = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty, !w.isEmpty else { return false }
        return e == w || w.contains(e.prefix(120))
    }

    /// Echoes the transcript has now written (an owner turn in `turns` with the same text) go.
    mutating func dropEchoes(writtenIn turns: [ReadableTurn]) {
        let owners = turns.filter { $0.kind == .owner && !Self.isEcho($0) }.map(\.text)
        guard !owners.isEmpty else { return }
        steps.removeAll { s in Self.isEcho(s.turn) && owners.contains { Self.sameMessage(s.turn.text, $0) } }
    }

    /// The turn ended: by now the transcript has the message, so an echo it never matched goes soon.
    mutating func finishEchoes(now: Date = Date()) {
        for i in steps.indices where Self.isEcho(steps[i].turn) && steps[i].finished == nil { steps[i].finished = now }
    }

    /// Drops steps the transcript has written and stale ones.
    mutating func prune(known: (String) -> Bool, now: Date = Date()) {
        steps.removeAll { s in known(s.turn.id) || Self.stale(s, now: now) }
    }

    func unwritten(known: (String) -> Bool, now: Date = Date()) -> [ReadableTurn] {
        steps.filter { !known($0.turn.id) && !Self.stale($0, now: now) }.map(\.turn)
    }

    private static func stale(_ s: Step, now: Date) -> Bool {
        if now.timeIntervalSince(s.started) > maxAge { return true }
        guard let f = s.finished else { return false }
        return now.timeIntervalSince(f) > (s.streamed || s.turn.kind != .tool ? finishedTextAge : finishedAge)
    }

    /// The step a Claude `PreToolUse` payload describes, built like the transcript parser builds it.
    static func turn(fromPreToolUse obj: [String: Any], now: Date = Date()) -> ReadableTurn? {
        guard let id = obj["tool_use_id"] as? String, !id.isEmpty, let name = obj["tool_name"] as? String else { return nil }
        let input = (obj["tool_input"] as? [String: Any]) ?? [:]
        return ReadableTurn(id: id, kind: .tool, text: ToolSummary.line(name: name, input: input, result: nil),
                            at: now, tool: name, call: ToolSummary.call(name: name, input: input))
    }

    /// Output text and failure from a `PostToolUse` / `PostToolUseFailure` payload.
    static func result(fromPostToolUse obj: [String: Any], event: String) -> (output: String?, failed: Bool) {
        let failed = event == "PostToolUseFailure"
        if let e = obj["error"] as? String { return (e, true) }
        let r = obj["tool_response"]
        if let s = r as? String { return (s, failed) }
        if let d = r as? [String: Any] {
            // Bash answers {stdout, stderr, interrupted}; other tools vary, so only plain text is kept.
            let parts = [d["stdout"] as? String, d["stderr"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty { return (parts.joined(separator: "\n"), failed || d["interrupted"] as? Bool == true) }
            if let c = d["content"] { let t = ClaudeTurnParser.resultText(c); return (t.isEmpty ? nil : t, failed) }
            // AskUserQuestion answers {questions, answers}: as the CLI words them, which `fill` reads.
            if let answers = d["answers"] as? [String: Any], !answers.isEmpty {
                let pairs = answers.keys.sorted().compactMap { q in (answers[q] as? String).map { "\"\(q)\"=\"\($0)\"" } }
                return ("Your questions have been answered: " + pairs.joined(separator: ", "), failed)
            }
        }
        return (nil, failed)
    }
}

extension Daemon {
    /// Hook events for the Readable view: a `PreToolUse` shows the step at once, `PostToolUse` fills
    /// it in. Only while a reader holds the session's source (no reader, nothing kept). Called for
    /// every hook, so it returns early for anything else.
    func readableHook(event: String, payload: Data, sessionID sid: SessionID) {
        guard event == "PreToolUse" || event == "PostToolUse" || event == "PostToolUseFailure",
              let src = readable.sources[sid], src.leaseActive else { return }
        // A subagent's own tool calls also fire hooks; they never reach the main transcript. The bytes
        // are checked first so a main-agent payload never needs the field looked up.
        if payload.range(of: Self.agentIDKey) != nil, let agent = HookJSON.object(payload)?["agent_id"] as? String,
           !agent.isEmpty { return }
        guard let obj = HookJSON.object(payload) else { return }
        // What the step needs, taken out here (the parsed JSON stays on this queue); the source's own
        // queue applies it and pushes a page through its usual throttle.
        if event == "PreToolUse" {
            guard let turn = ReadableLiveSteps.turn(fromPreToolUse: obj) else { return }
            src.queue.async {
                src.liveSteps.prune(known: { src.holds($0) })
                guard !src.holds(turn.id) else { return }
                src.liveSteps.start(turn)
                src.liveStepsChanged()
            }
        } else {
            guard let id = obj["tool_use_id"] as? String else { return }
            let r = ReadableLiveSteps.result(fromPostToolUse: obj, event: event)
            src.queue.async {
                src.liveSteps.prune(known: { src.holds($0) })
                guard !src.holds(id), src.liveSteps.steps.contains(where: { $0.turn.id == id }) else { return }
                src.liveSteps.finish(id, output: r.output, failed: r.failed)
                src.liveStepsChanged()
            }
        }
    }

    private static let agentIDKey = Data(#""agent_id""#.utf8)
}
