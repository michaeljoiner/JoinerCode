import Foundation
import JoinerProtocol

public enum OpenCodePermissionReply: String, Sendable { case once, always, reject }

/// Stateful parser for OpenCode bus events (`GET /event`, one JSON object per SSE `data:` line).
/// Event names found in the opencode 1.18 binary: session.idle, session.status, session.error,
/// permission.asked, permission.replied, question.asked, question.replied, question.rejected,
/// message.updated, message.part.updated, message.part.delta.
public struct OpenCodeEventParser: Sendable {
    public static let permissionPrefix = "opencode:permission:"
    public static let questionPrefix = "opencode:question:"

    public let sessionID: SessionID
    private var roles: [String: String] = [:]

    public init(sessionID: SessionID) { self.sessionID = sessionID }

    public mutating func parse(_ data: Data) -> HookOutcome? { parseEvent(data).outcome }

    /// The outcome for the session and, for message events, the content change for a live
    /// conversation cache (`OpenCodeConversation`). The JSON is decoded once for both.
    public mutating func parseEvent(_ data: Data) -> (outcome: HookOutcome?, message: OpenCodeMessageEvent?) {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        if let inner = obj["payload"] as? [String: Any] { obj = inner }  // /global/event wrapper
        guard let type = obj["type"] as? String else { return (nil, nil) }
        let props = obj["properties"] as? [String: Any] ?? [:]
        let message = type.hasPrefix("message.") ? OpenCodeMessageEvent.decode(type: type, properties: props) : nil
        return (parse(type, props), message)
    }

    private mutating func parse(_ type: String, _ props: [String: Any]) -> HookOutcome? {
        let info = props["info"] as? [String: Any]

        // Session records: a child (the task tool's subagent) names its parent; a new top-level
        // session (first one, or /new in the TUI) becomes the conversation to resume.
        if type == "session.created" || type == "session.updated", let info, let id = info["id"] as? String {
            if let parent = info["parentID"] as? String, !parent.isEmpty {
                guard parent == conversationID || children[parent] != nil, children[id] == nil else { return nil }
                children[id] = parent
                let created = ((info["time"] as? [String: Any])?["created"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                let title = (info["title"] as? String).flatMap { HookParser.clean($0) } ?? "Subagent"
                return HookOutcome(subagents: [.started(id: id, title: title, kind: info["agent"] as? String,
                                                        parentID: parent == conversationID ? nil : parent, at: created)])
            }
            guard type == "session.created", id != conversationID else { return nil }
            conversationID = id
            return HookOutcome(conversationID: id)
        }

        let sid = (props["sessionID"] as? String) ?? (info?["sessionID"] as? String)
            ?? ((props["part"] as? [String: Any])?["sessionID"] as? String)
        if let sid, children[sid] != nil {
            // The subagent's own events. Its permission prompts and questions still need the owner.
            if type.hasPrefix("permission.") || type.hasPrefix("question.") { return outcome(type, props) }
            return childOutcome(sid, type, props).map { HookOutcome(subagents: $0) }
        }
        if let sid, sid.hasPrefix("ses"), conversationID == nil {
            // Joined mid-session (resume): the first session we hear from is the TUI's own.
            conversationID = sid
            var out = outcome(type, props) ?? HookOutcome()
            out.conversationID = sid
            out.transcriptChanged = type.hasPrefix("message.")
            return out
        }
        // Another session's status (one we weren't told is ours) must not drive this tab.
        if let sid, let main = conversationID, sid != main, !type.hasPrefix("permission."), !type.hasPrefix("question.") { return nil }
        guard type.hasPrefix("message.") else { return outcome(type, props) }
        var out = outcome(type, props) ?? HookOutcome()
        out.transcriptChanged = true
        return out
    }

    /// After (re)connecting: what `GET /session/status` says now (session id to status type; OpenCode
    /// lists only sessions that aren't idle). Events missed while the stream was down are made up
    /// here: the main session's state, and children that finished meanwhile. Nil when nothing applies.
    public mutating func resync(statuses: [String: String]) -> HookOutcome? {
        var out = HookOutcome()
        var any = false
        if let main = conversationID {
            let type = statuses[main] ?? "idle"
            if let o = outcome("session.status", ["status": ["type": type]]) { out = o; any = true }
        }
        let finished = children.keys.sorted().filter { (statuses[$0] ?? "idle") == "idle" }
        if !finished.isEmpty {
            out.subagents = finished.map { .finished(id: $0, failed: false) }
            any = true
        }
        return any ? out : nil
    }

    /// Parses `GET /session/status`: `{"ses_…": {"type": "busy"}, …}`.
    public static func statuses(from data: Data) -> [String: String] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (id, v) in obj { if let t = (v as? [String: Any])?["type"] as? String { out[id] = t } }
        return out
    }

    /// Last conversation id reported.
    private var conversationID: String?
    /// Subagent session id to the session that spawned it.
    private var children: [String: String] = [:]

    private func childOutcome(_ id: String, _ type: String, _ props: [String: Any]) -> [SubagentSignal]? {
        switch type {
        case "session.idle":
            return [.finished(id: id, failed: false)]
        case "session.status":
            return (props["status"] as? [String: Any])?["type"] as? String == "idle" ? [.finished(id: id, failed: false)] : nil
        case "session.error":
            let name = (props["error"] as? [String: Any])?["name"] as? String
            return [.finished(id: id, failed: name != "MessageAbortedError")]
        case "message.updated":
            return [.turnsChanged(id: id)]
        case "message.part.updated":
            guard let part = props["part"] as? [String: Any] else { return nil }
            if part["type"] as? String == "tool", let line = OpenCodeTurns.toolLine(part) {
                return [.activity(id: id, line: line, callID: part["callID"] as? String), .turnsChanged(id: id)]
            }
            return part["type"] as? String == "text" ? [.turnsChanged(id: id)] : nil
        default:
            return nil
        }
    }

    private mutating func outcome(_ type: String, _ props: [String: Any]) -> HookOutcome? {
        switch type {
        case "session.idle":
            return HookOutcome(newState: .done, resolvesAttention: true)
        case "session.status":
            let status = (props["status"] as? [String: Any])?["type"] as? String
            switch status {
            case "idle": return HookOutcome(newState: .done, resolvesAttention: true)
            case "busy", "retry": return HookOutcome(newState: .working)
            default: return nil
            }
        case "session.error":
            let err = props["error"] as? [String: Any]
            let name = err?["name"] as? String ?? "Error"
            let msg = ((err?["data"] as? [String: Any])?["message"] as? String) ?? name
            let limited = (name + " " + msg).range(of: "rate.?limit|quota|usage limit|too many requests|429",
                                                   options: [.regularExpression, .caseInsensitive]) != nil
            if name == "MessageAbortedError" { return HookOutcome(newState: .done) }
            let a = Attention(sessionID: sessionID, kind: limited ? .limit : .error,
                              title: limited ? "Rate limit reached" : "OpenCode error", detail: HookParser.clean(msg))
            return HookOutcome(newState: limited ? .rateLimited : .error, attention: a, lastMessage: HookParser.clean(msg))
        case "permission.asked", "permission.updated":
            let rid = props["id"] as? String ?? UUID().uuidString
            let perm = props["permission"] as? String ?? props["type"] as? String ?? "a tool"
            let patterns = (props["patterns"] as? [String])?.joined(separator: ", ")
                ?? props["title"] as? String
            let a = Attention(id: Self.permissionPrefix + rid, sessionID: sessionID, kind: .permission,
                              title: "Allow \(perm)?", detail: patterns.flatMap { HookParser.clean($0) },
                              options: Self.permissionOptions)
            return HookOutcome(newState: .needsInput, attention: a)
        case "permission.replied", "question.replied", "question.rejected":
            return HookOutcome(newState: .working, resolvesAttention: true)
        case "question.asked":
            let rid = props["id"] as? String ?? UUID().uuidString
            let first = (props["questions"] as? [[String: Any]])?.first
            let title = (first?["question"] as? String) ?? "OpenCode has a question"
            let opts = (first?["options"] as? [[String: Any]] ?? []).enumerated().compactMap { i, o -> AttentionOption? in
                guard let label = o["label"] as? String else { return nil }
                return AttentionOption(id: "q\(i)", label: label, keystrokes: "", isPrimary: i == 0, role: .other)
            }
            let a = Attention(id: Self.questionPrefix + rid, sessionID: sessionID, kind: .question,
                              title: HookParser.clean(title) ?? title, options: opts, acceptsText: true)
            return HookOutcome(newState: .needsInput, attention: a)
        case "message.updated":
            if let info = props["info"] as? [String: Any], let id = info["id"] as? String, let role = info["role"] as? String {
                roles[id] = role
            }
            return nil
        case "message.part.updated":
            guard let part = props["part"] as? [String: Any] else { return nil }
            switch part["type"] as? String {
            case "text":
                let mid = part["messageID"] as? String ?? ""
                guard roles[mid] != "user", part["synthetic"] as? Bool != true,
                      let text = (part["text"] as? String).flatMap({ HookParser.clean($0) }) else { return nil }
                return HookOutcome(lastMessage: text)
            case "tool":
                return HookOutcome(newState: .working)
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// Option ids map to `OpenCodePermissionReply`. Keystrokes are empty: answer through the HTTP API.
    static let permissionOptions = [
        AttentionOption(id: OpenCodePermissionReply.once.rawValue, label: "Allow once", keystrokes: "", isPrimary: true, role: .allow),
        AttentionOption(id: OpenCodePermissionReply.always.rawValue, label: "Always allow", keystrokes: "", role: .allowAlways),
        AttentionOption(id: OpenCodePermissionReply.reject.rawValue, label: "Reject", keystrokes: "", role: .deny),
    ]
}

/// Subscribes to the SSE stream of an OpenCode TUI started with `--port`.
public final class OpenCodeEventClient: Sendable {
    public let port: Int
    public let sessionID: SessionID
    private let host: String
    private let urlSession: URLSession

    public init(port: Int, sessionID: SessionID, host: String = "127.0.0.1", urlSession: URLSession = .shared) {
        self.port = port; self.sessionID = sessionID; self.host = host; self.urlSession = urlSession
    }

    /// Outcomes for this session. Connects lazily, reconnects with backoff (0.5s up to 8s),
    /// and stops when the consumer stops iterating or the task is cancelled.
    ///
    /// `messages` gets every message content event (for any session; the cache filters) and
    /// `.reconnected` after the stream comes back from a drop, before any outcome is yielded.
    public func events(messages: (@Sendable (OpenCodeMessageEvent) -> Void)? = nil) -> AsyncStream<HookOutcome> {
        let (stream, continuation) = AsyncStream.makeStream(of: HookOutcome.self, bufferingPolicy: .bufferingNewest(64))
        let url = URL(string: "http://\(host):\(port)/event")
        let statusURL = URL(string: "http://\(host):\(port)/session/status")
        let sid = sessionID, session = urlSession
        let task = Task {
            guard let url else { continuation.finish(); return }
            var delay: Double = 0.5
            var connected = false
            // One parser for the whole stream: it knows the main conversation and its children, which
            // a reconnect must not forget (events from those children would be dropped).
            var parser = OpenCodeEventParser(sessionID: sid)
            while !Task.isCancelled {
                do {
                    var req = URLRequest(url: url)
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    // An idle stream is normal (no heartbeat while nothing happens); a reconnect is cheap
                    // now, but there is no reason to force one every few minutes.
                    req.timeoutInterval = 3600
                    let (bytes, response) = try await session.bytes(for: req)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                    delay = 0.5
                    if connected {
                        messages?(.reconnected)
                        // Whatever happened during the gap (a session.idle, a child finishing).
                        if let statusURL, let got = try? await session.data(from: statusURL),
                           (got.1 as? HTTPURLResponse)?.statusCode == 200,
                           let out = parser.resync(statuses: OpenCodeEventParser.statuses(from: got.0)) {
                            continuation.yield(out)
                        }
                    }
                    connected = true
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).drop(while: { $0 == " " })
                        let (out, message) = parser.parseEvent(Data(payload.utf8))
                        if let message { messages?(message) }
                        if let out { continuation.yield(out) }
                    }
                } catch is CancellationError {
                    break
                } catch {}
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 8)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Answers a permission request. `attentionID` is the id of the raised Attention.
    public static func replyToPermission(port: Int, attentionID: AttentionID, reply: OpenCodePermissionReply,
                                         host: String = "127.0.0.1", urlSession: URLSession = .shared) async throws {
        let rid = attentionID.hasPrefix(OpenCodeEventParser.permissionPrefix)
            ? String(attentionID.dropFirst(OpenCodeEventParser.permissionPrefix.count)) : attentionID
        try await post(URL(string: "http://\(host):\(port)/permission/\(rid)/reply"), ["reply": reply.rawValue], urlSession)
    }

    /// Answers a question with the chosen labels (one array per question).
    public static func replyToQuestion(port: Int, attentionID: AttentionID, answers: [[String]],
                                       host: String = "127.0.0.1", urlSession: URLSession = .shared) async throws {
        let rid = attentionID.hasPrefix(OpenCodeEventParser.questionPrefix)
            ? String(attentionID.dropFirst(OpenCodeEventParser.questionPrefix.count)) : attentionID
        try await post(URL(string: "http://\(host):\(port)/question/\(rid)/reply"), ["answers": answers], urlSession)
    }

    private static func post(_ url: URL?, _ body: [String: Any], _ session: URLSession) async throws {
        guard let url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await session.data(for: req)
        guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
            throw URLError(.badServerResponse)
        }
    }
}
