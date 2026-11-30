import Foundation
import JoinerProtocol

/// Turns a harness hook payload into a `HookOutcome`.
public enum HookParser {
    public static func parse(harnessID: HarnessID, event: String, payload: Data, session: Session) -> HookOutcome {
        let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
        switch harnessID {
        case "claude": return parseClaude(event: event, json: json, session: session)
        default: return .none
        }
    }

    public static func parse(harnessID: HarnessID, event: String, payload: String, session: Session) -> HookOutcome {
        parse(harnessID: harnessID, event: event, payload: Data(payload.utf8), session: session)
    }

    // MARK: Claude Code

    /// Permission menu keys in the Claude Code TUI: 1 = Yes, 2 = Yes and don't ask again, Esc = No.
    /// Only for the late `permission_prompt` notification: the fallback card when no PermissionRequest
    /// hook is holding the prompt.
    static let permissionMenuOptions = [
        AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true, role: .allow),
        AttentionOption(id: "always", label: "Yes, don't ask again", keystrokes: "2", role: .allowAlways),
        AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}", role: .deny),
    ]

    static func parseClaude(event: String, json: [String: Any], session: Session) -> HookOutcome {
        switch event {
        case "SessionStart":
            return HookOutcome()
        case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure":
            // An interrupted tool (Esc) ends the turn; the agent is back at its prompt, not working.
            if event == "PostToolUseFailure", json["is_interrupt"] as? Bool == true {
                return HookOutcome(resolvesAttention: true)
            }
            return HookOutcome(newState: .working, resolvesAttention: true)
        case "PreToolUse":
            var out = HookOutcome(newState: .working, resolvesAttention: true)
            if json["tool_name"] as? String == "Bash",
               let input = json["tool_input"] as? [String: Any], let cmd = input["command"] as? String {
                out.heavyCommand = cmd
            } else if let tool = json["tool_name"] as? String,
                      let cmd = XcodeMCP.heavyCommand(forTool: tool, input: json["tool_input"] as? [String: Any]) {
                out.heavyCommand = cmd
            }
            return out
        case "PermissionRequest", "Elicitation":
            // The daemon holds these hooks open and builds their cards and state itself (the answer
            // goes back through the hook, not as keys), so nothing is derived from them here.
            return HookOutcome()
        case "Notification":
            return parseNotification(json, session: session)
        case "Stop", "SubagentStop":
            // A finished subagent does not mean the main agent is done.
            if event == "SubagentStop" { return HookOutcome() }
            let msg = (json["last_assistant_message"] as? String).flatMap(clean)
                ?? (json["transcript_path"] as? String).flatMap { lastAssistantText(transcriptPath: $0) }
            return HookOutcome(newState: .done, resolvesAttention: true, lastMessage: msg)
        case "StopFailure":
            let text = [json["error"], json["error_type"], json["message"], json["error_message"]]
                .compactMap { $0 as? String }.joined(separator: " ")
            let limited = text.range(of: "rate_limit|rate limit|usage limit|hit your (\\w+ )?limit|limit reached|quota|429|overloaded", options: [.regularExpression, .caseInsensitive]) != nil
            let a = Attention(sessionID: session.id, kind: limited ? .limit : .error,
                              title: limited ? "Rate limit reached" : "Agent stopped on an error",
                              detail: clean(text))
            return HookOutcome(newState: limited ? .rateLimited : .error, attention: a, lastMessage: clean(text))
        case "SessionEnd":
            return HookOutcome(newState: .exited, resolvesAttention: true)
        case "StatusLine":
            return HookOutcome(usage: parseClaudeUsage(json))
        default:
            return HookOutcome()
        }
    }

    static func parseNotification(_ json: [String: Any], session: Session) -> HookOutcome {
        let type = json["notification_type"] as? String ?? ""
        let message = (json["message"] as? String).flatMap(clean) ?? ""
        let kind: String
        if !type.isEmpty { kind = type }
        else if message.localizedCaseInsensitiveContains("permission") { kind = "permission_prompt" }
        else if message.localizedCaseInsensitiveContains("waiting for your input") { kind = "idle_prompt" }
        else { kind = "" }
        switch kind {
        case "permission_prompt":
            let a = Attention(sessionID: session.id, kind: .permission,
                              title: message.isEmpty ? "Claude needs your permission" : message,
                              options: permissionMenuOptions)
            return HookOutcome(newState: .needsInput, attention: a)
        case "idle_prompt":
            // Claude's reminder after a minute at the prompt. The turn already ended (Stop marked it
            // done), so there is nothing to answer; showing it as "needs you" was a false alarm.
            return HookOutcome()
        case "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
            let a = Attention(sessionID: session.id, kind: .question,
                              title: message.isEmpty ? "Claude has a question" : message, acceptsText: true)
            return HookOutcome(newState: .needsInput, attention: a)
        default:
            return HookOutcome()
        }
    }

    static func clean(_ s: String) -> String? { clean(s, limit: 280) }

    static func clean(_ s: String, limit: Int) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    /// Reads only the tail of the transcript JSONL and returns the last assistant text block.
    public static func lastAssistantText(transcriptPath: String, tailBytes: Int = 128 * 1024) -> String? {
        guard let fh = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else { return nil }
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? fh.seek(toOffset: start)
        guard let data = try? fh.readToEnd() else { return nil }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // first line is likely cut mid-record
        for line in lines.reversed() {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let msg = obj["message"] as? [String: Any] else { continue }
            if let s = msg["content"] as? String, let c = clean(s) { return c }
            if let blocks = msg["content"] as? [[String: Any]] {
                let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if let c = clean(text) { return c }
            }
        }
        return nil
    }

    // MARK: Usage

    /// Claude Code's status line payload carries `rate_limits.five_hour` and `.seven_day`
    /// with `used_percentage` (0 to 100) and `resets_at` (unix seconds). Present for Pro/Max/Teams
    /// subscribers after the first API response of a session.
    public static func parseClaudeUsage(_ json: [String: Any], now: Date = .now) -> [UsageSnapshot] {
        guard let limits = json["rate_limits"] as? [String: Any] else { return [] }
        var out: [UsageSnapshot] = []
        for (key, label) in [("five_hour", "5h"), ("seven_day", "weekly")] {
            guard let w = limits[key] as? [String: Any] else { continue }
            let pct = (w["used_percentage"] as? NSNumber)?.doubleValue
            let reset = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            out.append(UsageSnapshot(windowLabel: label, fraction: pct.map { min(max($0 / 100, 0), 1) },
                                     resetsAt: reset, updatedAt: now))
        }
        return out
    }
}
