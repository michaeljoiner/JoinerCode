import Foundation

/// Messages between agents as they reach a transcript: through Claude's inbox ("Another Claude session
/// sent a message: …" plus Claude's paragraph about peers), typed in, queued mid-turn, or as a hook's
/// additionalContext (several joined by blank lines). JoinerCode labels each "Message from <title>
/// (another agent, not the user): …" or, for its digests, "Message from JoinerCode: …".
public enum ReadablePeerText {
    public struct Message: Equatable, Sendable {
        public var name: String
        public var body: String
        public var digest: Bool
        /// A subagent's hand-back: the subagent's id (`Subagent.id`).
        public var agentID: String?

        public init(name: String, body: String, digest: Bool, agentID: String? = nil) {
            self.name = name; self.body = body; self.digest = digest; self.agentID = agentID
        }
    }

    static let inboxPrefix = "Another Claude session sent a message:"
    static let inboxTail = "This came from another Claude session"
    static let marker = "Message from "
    static let agentLabel = " (another agent, not the user): "
    static let systemLabel = "JoinerCode: "
    static let digestHeader = "JoinerCode digest (automatic, not from the user):"
    static let digestNudge = "Check peers_list and task_list, then decide the next step."

    /// The messages in `raw`, or nil when it isn't (only) peer messages.
    public static func parse(_ raw: String) -> [Message]? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<agent-message") { return handBack(s).map { [$0] } }
        if s.hasPrefix(inboxPrefix) {
            s = String(s.dropFirst(inboxPrefix.count))
            if let tail = s.range(of: inboxTail) { s = String(s[..<tail.lowerBound]) }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("<agent-message") { return handBack(s).map { [$0] } }
        }
        guard s.hasPrefix(marker) else { return nil }
        // Split before each "Message from …" that starts a paragraph.
        var chunks: [String] = []
        var rest = Substring(s)
        while let r = rest.range(of: "\n\n" + marker, range: rest.index(rest.startIndex, offsetBy: marker.count)..<rest.endIndex) {
            chunks.append(String(rest[..<r.lowerBound]))
            rest = rest[rest.index(r.lowerBound, offsetBy: 2)...]
        }
        chunks.append(String(rest))
        var out: [Message] = []
        for chunk in chunks {
            guard let m = message(chunk) else { return nil }
            out.append(m)
        }
        return out.isEmpty ? nil : out
    }

    private static func message(_ chunk: String) -> Message? {
        guard chunk.hasPrefix(marker) else { return nil }
        let afterMarker = chunk.dropFirst(marker.count)
        if afterMarker.hasPrefix(systemLabel) {
            var body = String(afterMarker.dropFirst(systemLabel.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let digest = body.hasPrefix(digestHeader)
            if digest {
                body = String(body.dropFirst(digestHeader.count))
                body = body.replacingOccurrences(of: digestNudge, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return Message(name: "JoinerCode", body: body, digest: digest)
        }
        guard let label = afterMarker.range(of: agentLabel) else { return nil }
        let name = String(afterMarker[..<label.lowerBound])
        var body = String(afterMarker[label.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Senders often sign the start ("kernel: …", "media lane: …"); the card already says who.
        for sig in [name + ": ", name + " lane: ", name + ", "] where body.lowercased().hasPrefix(sig.lowercased()) {
            body = String(body.dropFirst(sig.count))
            break
        }
        return Message(name: name, body: body, digest: false)
    }

    /// Claude's frame around what a background subagent hands back: `<agent-message from="id">`, a
    /// "[Subagent hand-back] …" paragraph about trust, "The report follows:", the report indented two
    /// spaces, `</agent-message>`.
    static func handBack(_ s: String) -> Message? {
        guard let open = s.range(of: ">"), let idStart = s.range(of: "from=\""),
              idStart.upperBound < open.lowerBound else { return nil }
        let id = String(s[idStart.upperBound..<open.lowerBound].prefix { $0 != "\"" })
        var body = s[open.upperBound...]
        if let close = body.range(of: "</agent-message>", options: .backwards) { body = body[..<close.lowerBound] }
        var text = String(body).trimmingCharacters(in: .newlines)
        // The preamble is one bracketed paragraph; the report starts after "follows:" (or the first blank line).
        if text.hasPrefix("[") {
            if let r = text.range(of: "follows:\n") { text = String(text[r.upperBound...]) }
            else if let r = text.range(of: "\n\n") { text = String(text[r.upperBound...]) }
            else if let r = text.range(of: "\n") { text = String(text[r.upperBound...]) }
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : String($0) }
        let report = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        return Message(name: "Subagent", body: report, digest: false, agentID: id)
    }

    /// `additionalContext` in a hook_success attachment's stdout.
    public static func hookContext(_ stdout: String) -> String? {
        guard let data = stdout.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let ctx = obj["additionalContext"] as? String { return ctx }
        return (obj["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String
    }
}
