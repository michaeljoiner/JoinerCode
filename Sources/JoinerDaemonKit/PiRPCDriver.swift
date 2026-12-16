import Foundation
import JoinerProtocol

/// Chat driver for Pi over `pi --mode rpc` (JSONL on stdin and stdout, docs/rpc.md in the pi package).
/// Pi has no permission prompts, so there are no approval cards; extension dialogs are answered as cancelled.
/// The session lives in the file the launch arguments name (`--session <file>`), which is also what a
/// terminal Pi opens, so a handoff in either direction reads the same conversation.
public final class PiRPCDriver: ChatDriver, @unchecked Sendable {
    public let capabilities = DriverCapabilities(
        streaming: true, thinking: true, approvals: false, questions: false, planning: false,
        subagents: false, checkpoints: true, interrupt: true, resume: true, steer: true,
        compact: true)
    public let events: AsyncStream<DriverEvent>

    private let continuation: AsyncStream<DriverEvent>.Continuation
    private let queue = DispatchQueue(label: "joiner.driver.pi")
    private let pipe: PipeProcess
    private var framer = Data()
    private var messageIndex = 0
    private var running = false
    private var usage = ChatStreamUsage()
    /// Each assistant message's latest usage this turn, by message index, summed for the usage ledger.
    private var turnUsage: [Int: UsageTokens] = [:]
    /// The model the last message named, for the usage ledger.
    private var model: String?
    private var toolNames: [String: String] = [:]
    private let stderr = StderrTail()

    public init(executable: String, arguments: [String], environment: [String: String], currentDirectory: String? = nil) {
        var cont: AsyncStream<DriverEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
        self.pipe = PipeProcess(executable: executable, arguments: arguments, environment: environment,
                                currentDirectory: currentDirectory, queue: queue)
    }

    public var stderrTail: String { stderr.text }

    public func start() throws {
        let tail = stderr
        try pipe.launch(
            onStdout: { [weak self] chunk in self?.handleStdout(chunk) },
            onStderr: { chunk in tail.append(chunk) },
            onExit: { [weak self] code in
                self?.continuation.yield(.exited(exitCode: code))
                self?.continuation.finish()
            })
        continuation.yield(.started(threadID: nil))
    }

    public func sendUserMessage(_ text: String) throws { try send(["type": "prompt", "message": text]) }

    public func steer(_ text: String) throws { try send(["type": "steer", "message": text]) }

    public func replyPermission(requestID: String, allow: Bool, updatedInputJSON: String?, message: String?) throws {}

    public func interrupt() throws { try send(["type": "abort"]) }

    public func compact() throws { try send(["type": "compact"]) }

    public func stop() {
        pipe.stop()
        continuation.finish()
    }

    public func stopAndWait(grace: TimeInterval) async {
        continuation.finish()
        await pipe.terminateAndWait(grace: grace)
    }

    private func send(_ obj: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        try pipe.write(data)
    }

    private func handleStdout(_ chunk: Data) {
        framer.append(chunk)
        while let nl = framer.firstIndex(of: 0x0A) {
            let line = Data(framer[framer.startIndex..<nl])
            framer.removeSubrange(framer.startIndex...nl)
            handleLine(line)
        }
    }

    /// One record from Pi. Exposed to tests.
    func handleLine(_ line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "agent_start":
            running = true
        case "message_start":
            if (obj["message"] as? [String: Any])?["role"] as? String == "assistant" { messageIndex += 1 }
        case "message_update":
            messageUpdate(obj)
        case "message_end":
            // The authoritative final message: its usage (some providers report none while streaming) and model.
            guard let m = obj["message"] as? [String: Any], m["role"] as? String == "assistant" else { return }
            if let name = (m["responseModel"] as? String) ?? (m["model"] as? String), !name.isEmpty { model = name }
            if let u = m["usage"] as? [String: Any] { noteUsage(u) }
        case "tool_execution_start":
            guard let id = obj["toolCallId"] as? String else { return }
            let name = (obj["toolName"] as? String) ?? "tool"
            toolNames[id] = name
            let args = obj["args"] as? [String: Any]
            let detail = (args?["command"] as? String) ?? (args?["path"] as? String) ?? (args?["file_path"] as? String) ?? name
            continuation.yield(.turn(ReadableTurn(id: id, kind: .tool, text: detail, at: Date(), tool: name, streaming: true)))
        case "tool_execution_end":
            guard let id = obj["toolCallId"] as? String else { return }
            let name = toolNames.removeValue(forKey: id) ?? (obj["toolName"] as? String) ?? "tool"
            let failed = (obj["isError"] as? Bool) == true
            continuation.yield(.turn(ReadableTurn(id: id, kind: .tool, text: name, failed: failed, at: Date(), tool: name)))
        case "agent_settled":
            running = false
            if usage.inputTokens + usage.outputTokens + usage.cacheReadTokens > 0 {
                // The meter gets the last message; the ledger every message of the turn.
                var sum = turnUsage.values.reduce(UsageTokens(), +)
                sum.requests = turnUsage.count
                if sum.total > 0 {
                    usage.ledger = DriverLedgerUsage(amount: .delta(sum), model: model,
                                                     context: usage.inputTokens + usage.cacheReadTokens + usage.cacheCreationTokens)
                }
                continuation.yield(.usage(usage))
                usage = ChatStreamUsage()
            }
            turnUsage = [:]
            continuation.yield(.turnCompleted)
        case "response":
            if (obj["success"] as? Bool) == false {
                let msg = (obj["error"] as? String) ?? "Pi refused the command."
                continuation.yield(.error(message: msg, retryAfter: nil))
                // A refused prompt starts no run, so nothing else will end the turn.
                if (obj["command"] as? String) == "prompt", !running { continuation.yield(.turnCompleted) }
            }
        case "auto_retry_end":
            if (obj["success"] as? Bool) == false {
                continuation.yield(.error(message: (obj["finalError"] as? String) ?? "Pi gave up retrying.", retryAfter: nil))
            }
        case "extension_ui_request":
            // Nobody is there to answer a dialog; cancel so the extension does not wait forever.
            if let id = obj["id"] as? String, ["select", "confirm", "input", "editor"].contains(obj["method"] as? String ?? "") {
                try? send(["type": "extension_ui_response", "id": id, "cancelled": true])
            }
        default:
            break
        }
    }

    /// A message's usage, cumulative for the response: the last one of each message is kept for the meter,
    /// and every message's last one is summed at the turn's end for the usage ledger.
    private func noteUsage(_ u: [String: Any]) {
        func n(_ k: String) -> Int { max((u[k] as? NSNumber)?.intValue ?? 0, 0) }
        guard n("input") + n("output") + n("cacheRead") + n("cacheWrite") > 0 else { return }
        usage = ChatStreamUsage(inputTokens: n("input"), outputTokens: n("output"),
                                cacheReadTokens: n("cacheRead"), cacheCreationTokens: n("cacheWrite"))
        // `cacheWrite1h`, when sent, is the part of `cacheWrite` written for an hour.
        let w1 = min(n("cacheWrite1h"), n("cacheWrite"))
        turnUsage[messageIndex] = UsageTokens(input: n("input"), cacheWrite5m: n("cacheWrite") - w1, cacheWrite1h: w1,
                                              cacheRead: n("cacheRead"), output: n("output"))
    }

    private func messageUpdate(_ obj: [String: Any]) {
        if let u = obj["usage"] as? [String: Any] { noteUsage(u) }
        guard let e = obj["assistantMessageEvent"] as? [String: Any], let kind = e["type"] as? String else { return }
        let index = (e["contentIndex"] as? Int) ?? 0
        let id = "pi-\(messageIndex)-\(index)"
        switch kind {
        case "text_delta":
            if let d = e["delta"] as? String { continuation.yield(.textDelta(itemID: id, offset: 0, delta: d)) }
        case "thinking_delta":
            if let d = e["delta"] as? String { continuation.yield(.thinkingDelta(itemID: id, offset: 0, delta: d)) }
        case "text_end":
            if let c = e["content"] as? String {
                continuation.yield(.turn(ReadableTurn(id: id, kind: .agent, text: c, at: Date())))
            }
        case "thinking_end":
            if let c = e["content"] as? String, let t = ReadableThinking.turn(id: id, text: c, at: Date()) {
                continuation.yield(.turn(t))
            }
        default:
            break
        }
    }
}
