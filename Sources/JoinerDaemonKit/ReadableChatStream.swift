import Foundation
import Synchronization
import JoinerProtocol

// Chat mode (Claude only): `claude -p --input-format stream-json --output-format stream-json
// --include-partial-messages` runs under the daemon's PTY and the Reader is its only UI. The transcript
// file still holds the finished turns; this reads the PTY's stream-json lines for the text arriving now.

/// A permission request emitted by Claude's `--permission-prompt-tool stdio` control protocol.
public struct ChatControlRequest: Equatable, Sendable {
    public var requestID: String
    public var subtype: String
    public var toolName: String?
    public var inputJSON: String?
    public var decisionReason: String?
    /// Claude's `permission_suggestions` as JSON (what "always allow" would add), when it sent any.
    public var suggestionsJSON: String?

    public init(requestID: String, subtype: String, toolName: String? = nil,
                inputJSON: String? = nil, decisionReason: String? = nil, suggestionsJSON: String? = nil) {
        self.requestID = requestID; self.subtype = subtype; self.toolName = toolName
        self.inputJSON = inputJSON; self.decisionReason = decisionReason; self.suggestionsJSON = suggestionsJSON
    }
}

/// Token and prompt-cache usage reported on stream-json `message_start` and `message_delta` events.
public struct ChatStreamUsage: Equatable, Sendable {
    public var inputTokens: Int = 0
    public var outputTokens: Int = 0
    public var cacheReadTokens: Int = 0
    public var cacheCreationTokens: Int = 0
    /// Tokens in the context window now (the last request's prompt), when the agent reports it.
    public var contextTokens: Int?
    /// The size of the model's context window, when the agent reports it.
    public var contextWindow: Int?
    /// What the process has cost so far, in US dollars, when the agent reports it.
    public var costUSD: Double?
    /// The model the agent says it runs (Claude's `system` init line), when it says.
    public var model: String?
    /// Every token the turn used, over all of its API calls (Claude's `result` line `usage`), when the
    /// agent reports it. The fields above are the last API call's only. A coordinator's budget counts this.
    public var turnTokens: Int?
    /// What this report adds to the usage ledger, from drivers of non-Claude harnesses that report
    /// countable usage (`UsageLedger.addReported`). Each report's own: never merged.
    var ledger: DriverLedgerUsage?

    /// True when the token counts say something (a request's usage, not only a context or cost report).
    public var hasTokens: Bool { inputTokens + outputTokens + cacheReadTokens + cacheCreationTokens > 0 }

    /// `next` over this one. Token counts come as a set: a report with tokens replaces them, one without
    /// (an ACP `usage_update`, a `result` line) keeps them. Every other field keeps its value when the
    /// new report leaves it out.
    public func merged(with next: ChatStreamUsage) -> ChatStreamUsage {
        var u = self
        if next.hasTokens {
            u.inputTokens = next.inputTokens; u.outputTokens = next.outputTokens
            u.cacheReadTokens = next.cacheReadTokens; u.cacheCreationTokens = next.cacheCreationTokens
        }
        if let v = next.contextTokens { u.contextTokens = v }
        if let v = next.contextWindow { u.contextWindow = v }
        if let v = next.costUSD { u.costUSD = v }
        if let v = next.model { u.model = v }
        if let v = next.turnTokens { u.turnTokens = v }
        u.ledger = nil
        return u
    }

    /// Fraction of prompt tokens served from provider KV prefix cache (0...1), nil when no input yet.
    public var cacheHitRate: Double? {
        let total = inputTokens + cacheReadTokens + cacheCreationTokens
        guard total > 0 else { return nil }
        return Double(cacheReadTokens) / Double(total)
    }
}

/// Reads Claude's stream-json output lines and keeps the text and thinking blocks being written,
/// permission control requests, and KV-cache token usage.
public struct ChatStreamParser {
    private enum BlockKind { case text, thinking }
    private var partial = Data()
    private var partialHead = 0
    private var messageID = ""
    private var blocks: [Int: String] = [:]
    private var kinds: [Int: BlockKind] = [:]
    private var order: [Int] = []
    private var started: [Int: Date] = [:]
    private var pendingControlRequests: [ChatControlRequest] = []
    /// Blocks that finished (`message_stop`) since the last `takeFinished`, as settled turns.
    private var finishedTurns: [ReadableTurn] = []
    private var pendingConversationID: String?
    private var turnEnds = 0
    private var resultErrors: [String] = []
    private var rateLimits: [UsageSnapshot] = []
    public private(set) var lastUsage = ChatStreamUsage()
    /// Background shells and subagents the agent started (`takeBackgroundTasks`).
    private var backgroundTasks = BackgroundTaskTracker()
    /// How many API messages have started: a new one is new usage even when its numbers repeat the last.
    public private(set) var messageStarts = 0
    /// Lines past this are not stream events worth holding on to (a huge init line).
    static let maxLine = 1 << 20

    /// Ids of live text before it shared the transcript's ids; older readers may still ask after one.
    static let idPrefix = "live-"

    /// The id of block `block` of API message `message`. The transcript parser gives the finished
    /// block the same id (`ClaudeTurnParser`), so the row a reader shows while the text streams is
    /// the row it keeps: nothing is listed twice and nothing is rebuilt when the transcript catches up.
    static func turnID(message: String, block: Int) -> String { "\(message)#\(block)" }

    /// Pending control requests (permission prompts) parsed since the last drain.
    public mutating func takeControlRequests() -> [ChatControlRequest] {
        defer { pendingControlRequests = [] }
        return pendingControlRequests
    }

    /// Blocks that finished since the last call, with `streaming` cleared, in order.
    public mutating func takeFinished() -> [ReadableTurn] {
        defer { finishedTurns = [] }
        return finishedTurns
    }

    /// The conversation id from the `system` init line, once, when it arrives.
    public mutating func takeConversationID() -> String? {
        defer { pendingConversationID = nil }
        return pendingConversationID
    }

    /// How many `result` lines (a whole user turn ended, after all its tool rounds) arrived since the last call.
    public mutating func takeTurnEnds() -> Int {
        defer { turnEnds = 0 }
        return turnEnds
    }

    /// Why turns ended in an error since the last call: the text of each `result` line with `is_error`
    /// that carries one (not logged in, a refused model, an API error). An interrupted turn carries none.
    public mutating func takeResultErrors() -> [String] {
        defer { resultErrors = [] }
        return resultErrors
    }

    /// The agent's background tasks, when they changed since the last call.
    public mutating func takeBackgroundTasks() -> [TrackedBackgroundTask]? { backgroundTasks.take() }

    /// Usage windows from `rate_limit_event` lines since the last call.
    public mutating func takeRateLimits() -> [UsageSnapshot] {
        defer { rateLimits = [] }
        return rateLimits
    }

    /// The text and thinking blocks being written, as streaming turns.
    var turns: [ReadableTurn] {
        order.compactMap { i in
            guard let t = blocks[i], let kind = kinds[i] else { return nil }
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let id = Self.turnID(message: messageID, block: i)
            let at = started[i] ?? Date()
            switch kind {
            case .text:
                return ReadableTurn(id: id, kind: .agent, text: trimmed, at: at, streaming: true)
            case .thinking:
                guard var turn = ReadableThinking.turn(id: id, text: trimmed, at: at) else { return nil }
                turn.streaming = true
                return turn
            }
        }
    }

    /// True when `turns` changed. Uses an advancing head offset so streaming bursts stay O(n).
    mutating func feed(_ data: Data, now: Date = Date()) -> Bool {
        if partialHead == partial.count {
            partial.removeAll(keepingCapacity: partial.count <= 262_144)
            partialHead = 0
        }
        partial.append(data)
        var changed = false
        let base = partial.startIndex
        var start = base + partialHead
        let end = partial.endIndex
        while start < end, let nl = partial[start..<end].firstIndex(of: 0x0A) {
            let line = partial[start..<nl]
            start = partial.index(after: nl)
            if line.count <= Self.maxLine, apply(line: line, now: now) { changed = true }
        }
        partialHead = start - base
        let remaining = end - start
        if remaining == 0 {
            partial.removeAll(keepingCapacity: partial.count <= 262_144)
            partialHead = 0
        } else if remaining > Self.maxLine {
            partial.removeAll(keepingCapacity: false)
            partialHead = 0
        } else if partialHead >= partial.count / 2 && partialHead >= 4096 {
            partial = Data(partial[start..<end])
            partialHead = 0
        }
        return changed
    }

    mutating func apply(line: Data.SubSequence, now: Date) -> Bool {
        // Terminal output adds \r and sometimes escape sequences before the JSON.
        guard let brace = line.firstIndex(of: UInt8(ascii: "{")), line.count > 2,
              let obj = (try? JSONSerialization.jsonObject(with: Data(line[brace...]))) as? [String: Any],
              let type = obj["type"] as? String else { return false }
        if type == "assistant" || type == "user" || type == "system" { backgroundTasks.apply(obj, now: now) }
        if type == "system", obj["subtype"] as? String == "init" {
            if let m = obj["model"] as? String, !m.isEmpty { lastUsage.model = m }
            if let sid = obj["session_id"] as? String, !sid.isEmpty { pendingConversationID = sid }
            return false
        }
        if type == "result" {
            turnEnds += 1
            readResult(obj)
            return reset()
        }
        if type == "rate_limit_event" {
            if let w = Self.rateLimitWindow(obj["rate_limit_info"] as? [String: Any] ?? obj, now: now) { rateLimits.append(w) }
            return false
        }
        if type == "control_request" {
            if let reqID = obj["request_id"] as? String,
               let req = obj["request"] as? [String: Any],
               let subtype = req["subtype"] as? String {
                let inputJSON: String? = (req["input"]).flatMap { input in
                    guard JSONSerialization.isValidJSONObject(input),
                          let d = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) else { return nil }
                    return String(decoding: d, as: UTF8.self)
                }
                let suggestions: String? = (req["permission_suggestions"]).flatMap { v in
                    guard JSONSerialization.isValidJSONObject(v),
                          let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) else { return nil }
                    return String(decoding: d, as: UTF8.self)
                }
                pendingControlRequests.append(ChatControlRequest(
                    requestID: reqID, subtype: subtype,
                    toolName: req["tool_name"] as? String,
                    inputJSON: inputJSON,
                    decisionReason: req["decision_reason"] as? String,
                    suggestionsJSON: suggestions
                ))
            }
            return false
        }
        guard type == "stream_event", obj["parent_tool_use_id"] is NSNull || obj["parent_tool_use_id"] == nil,
              let ev = obj["event"] as? [String: Any], let evType = ev["type"] as? String else { return false }
        switch evType {
        case "message_start":
            let changed = reset()
            messageStarts += 1
            // A new turn's first message: the last turn's total is not this one's.
            lastUsage.turnTokens = nil
            let msg = ev["message"] as? [String: Any]
            messageID = (msg?["id"] as? String) ?? UUID().uuidString
            if let u = msg?["usage"] as? [String: Any] { updateUsage(u) }
            return changed
        case "message_delta":
            if let u = ev["usage"] as? [String: Any] { updateUsage(u) }
            return false
        case "content_block_start":
            guard let i = ev["index"] as? Int,
                  let blockType = (ev["content_block"] as? [String: Any])?["type"] as? String else { return false }
            let kind: BlockKind
            switch blockType {
            case "text": kind = .text
            case "thinking": kind = .thinking
            default: return false
            }
            blocks[i] = ""; kinds[i] = kind; order.append(i); started[i] = now
            return false
        case "content_block_delta":
            guard let i = ev["index"] as? Int, let d = ev["delta"] as? [String: Any],
                  let deltaType = d["type"] as? String, blocks[i] != nil else { return false }
            switch (kinds[i], deltaType) {
            case (.text?, "text_delta"):
                guard let t = d["text"] as? String else { return false }
                blocks[i, default: ""] += t
                return true
            case (.thinking?, "thinking_delta"):
                guard let t = d["thinking"] as? String else { return false }
                blocks[i, default: ""] += t
                return true
            default:
                return false
            }
        case "message_stop":
            // The transcript has (or is about to have) the finished blocks under the same ids;
            // `ReadableLiveSteps.replaceStreaming` keeps them shown until it does.
            finishedTurns += turns.map { var t = $0; t.streaming = nil; return t }
            if finishedTurns.count > 64 { finishedTurns.removeFirst(finishedTurns.count - 64) }
            return reset()
        default:
            return false
        }
    }

    /// The `result` line: the process's running cost, the model's context window, and the error a
    /// failed turn ended with. Field names as captured from Claude Code 2.1.341 (`total_cost_usd`,
    /// `modelUsage.<model>.contextWindow`, `is_error`, `api_error`, `result`).
    private mutating func readResult(_ obj: [String: Any]) {
        if let cost = Self.number(obj["total_cost_usd"]), cost > 0 || lastUsage.costUSD != nil { lastUsage.costUSD = cost }
        if let u = obj["usage"] as? [String: Any] {
            let keys = ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
            let total = keys.compactMap { Self.number(u[$0]) }.reduce(0, +)
            if total > 0 { lastUsage.turnTokens = Int(total) }
        }
        if let models = obj["modelUsage"] as? [String: Any], !models.isEmpty {
            func window(_ v: Any?) -> Int? { Self.number((v as? [String: Any])?["contextWindow"]).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil } }
            // The main model's entry (a session also bills a small model for titles); else the largest window.
            let main = lastUsage.model.flatMap { m in models.first { $0.key == m || $0.key.hasPrefix(m) || m.hasPrefix($0.key) } }
            if let w = window(main?.value) ?? models.values.compactMap({ window($0) }).max() { lastUsage.contextWindow = w }
        }
        guard (obj["is_error"] as? Bool) == true, obj["subtype"] as? String != "error_during_execution" else { return }
        let text = (obj["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let apiError = obj["api_error"] as? String
        if !text.isEmpty { resultErrors.append(text) }
        else if let apiError, !apiError.isEmpty { resultErrors.append(apiError) }
    }

    /// One `rate_limit_event`: `rateLimitType` (`five_hour`, `seven_day`), a used share (`utilization`
    /// 0...1, or a percentage) and `resetsAt` in unix seconds. Not seen in a capture yet, so read loosely:
    /// without a used share nothing is reported and the account keeps its last value.
    static func rateLimitWindow(_ info: [String: Any], now: Date) -> UsageSnapshot? {
        let label: String
        switch (info["rateLimitType"] ?? info["rate_limit_type"]) as? String {
        case "five_hour": label = "5h"
        case "seven_day": label = "weekly"
        default: return nil
        }
        let fraction: Double
        if let u = number(info["utilization"]) { fraction = u > 1 ? u / 100 : u }
        else if let p = number(info["used_percentage"] ?? info["usedPercent"]) { fraction = p / 100 }
        else { return nil }
        let reset = number(info["resetsAt"] ?? info["resets_at"]).map { Date(timeIntervalSince1970: $0 > 1e12 ? $0 / 1000 : $0) }
        return UsageSnapshot(windowLabel: label, fraction: min(max(fraction, 0), 1), resetsAt: reset, updatedAt: now)
    }

    private static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    private mutating func updateUsage(_ u: [String: Any]) {
        if let n = u["input_tokens"] as? Int { lastUsage.inputTokens = n }
        if let n = u["output_tokens"] as? Int { lastUsage.outputTokens = n }
        if let n = u["cache_read_input_tokens"] as? Int { lastUsage.cacheReadTokens = n }
        if let n = u["cache_creation_input_tokens"] as? Int { lastUsage.cacheCreationTokens = n }
    }

    private mutating func reset() -> Bool {
        let had = !blocks.isEmpty
        blocks = [:]; kinds = [:]; order = []; started = [:]
        return had
    }

    /// One user message as Claude's stream-json input expects it.
    public static func userMessage(_ text: String) -> Data {
        line(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]])
    }

    public static func interrupt() -> Data {
        line(["type": "control_request", "request_id": "joiner-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
    }

    public static func setPermissionMode(_ mode: String) -> Data {
        line(["type": "control_request", "request_id": "joiner-\(UUID().uuidString.prefix(8))",
              "request": ["subtype": "set_permission_mode", "mode": mode]])
    }

    /// Reply to a `control_request` (`can_use_tool`) over Claude's stdio control channel.
    public static func permissionResponse(requestID: String, allow: Bool, updatedInput: [String: Any]? = nil,
                                          message: String? = nil, updatedPermissions: [Any]? = nil) -> Data {
        var response: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if let updatedInput { response["updatedInput"] = updatedInput }
        if allow, let updatedPermissions, !updatedPermissions.isEmpty { response["updatedPermissions"] = updatedPermissions }
        if let message, !allow { response["message"] = message }
        return line([
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestID,
                "response": response,
            ],
        ])
    }

    private static func line(_ obj: [String: Any]) -> Data {
        var d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        d.append(0x0A)
        return d
    }
}

/// Parser state per chat session, and the time of the last push, so tokens coalesce.
final class ChatStreamState: @unchecked Sendable {
    var parser = ChatStreamParser()
    var lastPush = Date.distantPast
    var pushPending = false
}

enum ChatStreams {
    static let states = Mutex<[SessionID: ChatStreamState]>([:])
    /// How often a page is pushed while text streams in (50 ms = 20 Hz coalescing).
    static let pushInterval: TimeInterval = 0.05

    static func state(_ id: SessionID) -> ChatStreamState {
        states.withLock { s in
            if let x = s[id] { return x }
            let x = ChatStreamState(); s[id] = x; return x
        }
    }
}

extension Daemon {
    /// Called with every chunk of a session's PTY output. Only chat-mode sessions with a reader looking
    /// do any work. Daemon queue.
    func readableChatOutput(_ l: LiveSession, _ chunk: Data) {
        guard sessions[l.id]?.chatMode == true else { return }
        let sid = l.id
        guard let src = readable.sources[sid], src.leaseActive else {
            ChatStreams.states.withLock { $0[sid] = nil }
            return
        }
        let st = ChatStreams.state(sid)
        guard st.parser.feed(chunk) else { return }
        let turns = st.parser.turns
        // The source's state lives on its queue; a refetch after the push below queues behind this.
        src.queue.async { src.liveSteps.replaceStreaming(turns) }
        let wait = max(0, st.lastPush.addingTimeInterval(ChatStreams.pushInterval).timeIntervalSinceNow)
        if wait == 0 {
            st.lastPush = Date()
            broadcast(.turnsChanged(sessionID: sid))
        } else if !st.pushPending {
            st.pushPending = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                st.pushPending = false
                st.lastPush = Date()
                self?.broadcast(.turnsChanged(sessionID: sid))
            }
        }
    }
}
