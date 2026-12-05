import Foundation

/// The `joiner hook` side of a hook the daemon holds open until someone answers: Claude Code's
/// `PermissionRequest` (tool approvals and AskUserQuestion) and `Elicitation` (an MCP server's form).
///
/// The shim sends the hook, hears `{"ack":1}`, then waits for one answer line:
///
///     {"permission":{"behavior":"allow","updatedInput":{…},"updatedPermissions":[…]}}
///     {"permission":{"behavior":"deny","message":"…","interrupt":true}}
///     {"elicitation":{"action":"accept","content":{…}}}      (or "decline", "cancel")
///     {"release":1}                                          the prompt was answered elsewhere
///
/// Only the first three print anything. Everything else, including no daemon, no acknowledgement, a
/// dropped connection, the wait running out or a line this code doesn't know, prints nothing and exits 0,
/// which leaves Claude's own dialog in place. Nothing here can deny by accident.
public enum HeldHook {
    /// The hook events the daemon holds open.
    public static let events: Set<String> = ["PermissionRequest", "Elicitation"]

    /// How long the shim waits to hear that the daemon is listening.
    public static let ackTimeout: TimeInterval = 1.5
    /// The timeout the injected settings give a held hook, in seconds: a day. The card stays
    /// answerable that long. It was 600, and a prompt left for ten minutes lost its card and fell back
    /// to keys typed at the menu. Checked on Claude Code 2.1.337 (2026-12-05): a hook that answered
    /// after 680 s under a 1200 s timeout was honored, and settings with 86400 load and answer.
    public static let hookTimeout = 86_400
    /// How long it waits for the answer: just short of the timeout, so the exit is always a clean
    /// "no decision". A session started before the timeout was raised still has 600 s in its settings;
    /// there Claude Code ends the hook itself, which the daemon sees as the hook going away.
    public static let answerTimeout: TimeInterval = TimeInterval(hookTimeout - 5)

    /// Runs the conversation once the hook has been sent. `next` returns the daemon's next line within
    /// the given seconds, or nil when none came or the connection ended. Returns what to print on
    /// stdout, or nil to print nothing.
    public static func output(event: String, ackTimeout: TimeInterval = HeldHook.ackTimeout,
                              answerTimeout: TimeInterval = HeldHook.answerTimeout,
                              now: () -> Date = Date.init, next: (TimeInterval) -> [String: Any]?) -> Data? {
        guard var line = next(ackTimeout) else { return nil }
        let deadline = now().addingTimeInterval(answerTimeout)
        while isAck(line) {
            let remaining = deadline.timeIntervalSince(now())
            guard remaining > 0, let following = next(remaining) else { return nil }
            line = following
        }
        return stdout(event: event, answer: line)
    }

    /// `{"ack":1}`: the daemon read the hook and holds it. A line that also carries an answer is the answer.
    static func isAck(_ line: [String: Any]) -> Bool {
        line["ack"] != nil && line["permission"] == nil && line["elicitation"] == nil && line["release"] == nil
    }

    /// Claude Code's hook output for one answer line, or nil when the line decides nothing.
    public static func stdout(event: String, answer: [String: Any]) -> Data? {
        let specific: [String: Any]
        switch event {
        case "PermissionRequest":
            guard let decision = permissionDecision(answer["permission"] as? [String: Any]) else { return nil }
            specific = ["hookEventName": event, "decision": decision]
        case "Elicitation":
            guard let reply = elicitationReply(answer["elicitation"] as? [String: Any]) else { return nil }
            specific = reply.merging(["hookEventName": event]) { _, name in name }
        default:
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": specific], options: [.sortedKeys])
    }

    /// `decision` for a PermissionRequest: allow (with the input and permission updates it carries) or
    /// deny (with its message). Any other behavior is no decision.
    static func permissionDecision(_ p: [String: Any]?) -> [String: Any]? {
        guard let p, let behavior = p["behavior"] as? String else { return nil }
        switch behavior {
        case "allow":
            var d: [String: Any] = ["behavior": "allow"]
            if let input = p["updatedInput"] as? [String: Any] { d["updatedInput"] = input }
            if let updates = p["updatedPermissions"] as? [Any], !updates.isEmpty { d["updatedPermissions"] = updates }
            return d
        case "deny":
            var d: [String: Any] = ["behavior": "deny"]
            if let message = p["message"] as? String, !message.isEmpty { d["message"] = message }
            if p["interrupt"] as? Bool == true { d["interrupt"] = true }
            return d
        default:
            return nil
        }
    }

    /// The fields of an Elicitation answer: accept with its content, decline or cancel.
    static func elicitationReply(_ e: [String: Any]?) -> [String: Any]? {
        guard let e, let action = e["action"] as? String else { return nil }
        switch action {
        case "accept":
            guard let content = e["content"] as? [String: Any] else { return nil }
            return ["action": "accept", "content": content]
        case "decline", "cancel":
            return ["action": action]
        default:
            return nil
        }
    }
}
