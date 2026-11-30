import Foundation
import Synchronization
import JoinerProtocol

/// OpenCode sessions as readable turns, from its HTTP API (`GET /session/{id}/message`: an array of
/// `{info: {id, role, time}, parts: [...]}`). Used for subagent (child session) transcripts.
public enum OpenCodeTurns {
    /// Fetches a session's messages from the TUI's server and converts them. At most the last 200 turns.
    public static func fetch(port: Int, sessionID: String, host: String = "127.0.0.1",
                             urlSession: URLSession = .shared) async throws -> [ReadableTurn] {
        let data = try await messagesJSON(port: port, sessionID: sessionID, host: host, urlSession: urlSession)
        return Array(turns(fromMessagesJSON: data).suffix(200))
    }

    /// `GET /session/{id}/message` as returned.
    static func messagesJSON(port: Int, sessionID: String, host: String = "127.0.0.1",
                             urlSession: URLSession = .shared) async throws -> Data {
        let safe = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        guard safe == sessionID, let url = URL(string: "http://\(host):\(port)/session/\(safe)/message") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let (data, resp) = try await urlSession.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    public static func turns(fromMessagesJSON data: Data) -> [ReadableTurn] {
        OpenCodeConversation(sessionID: "", messagesJSON: data).turns
    }

    /// Input, output, file, diff and plan of a tool part, like the Claude reader's expanded steps.
    public static func toolCall(_ part: [String: Any]) -> ReadableToolCall {
        let state = part["state"] as? [String: Any]
        let input = state?["input"] as? [String: Any] ?? [:]
        let tool = part["tool"] as? String
        var c = ReadableToolCall()
        c.input = (input["command"] as? String) ?? (input["pattern"] as? String)
            ?? (input["url"] as? String) ?? (input["query"] as? String) ?? (input["prompt"] as? String)
        c.input = c.input.map { $0.count > 2000 ? String($0.prefix(2000)) + "…" : $0 }
        c.summary = input["description"] as? String
        c.path = (input["filePath"] as? String) ?? (input["path"] as? String)
        if tool != "read", let out = state?["output"] as? String, !out.isEmpty {
            c.output = String(out.prefix(3000)); c.truncated = out.count > 3000 ? true : nil
        }
        if let diff = (state?["metadata"] as? [String: Any])?["diff"] as? String { c.patch = unifiedHunks(diff) }
        if tool == "todowrite" {
            c.todos = ((input["todos"] as? [[String: Any]]) ?? []).compactMap { t in
                guard let text = t["content"] as? String else { return nil }
                return ReadableTodo(text: text, status: ReadableTodo.Status(rawValue: (t["status"] as? String) ?? "") ?? .pending)
            }
        }
        return c
    }

    /// Hunks of a unified diff ("@@ -12,3 +12,4 @@"), at most 200 lines.
    static func unifiedHunks(_ diff: String) -> [ReadablePatchHunk] {
        var hunks: [ReadablePatchHunk] = []
        var left = 200
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) where left > 0 {
            let l = String(raw)
            if l.hasPrefix("@@") {
                let nums = l.split(separator: " ").dropFirst().prefix(2).map {
                    Int($0.dropFirst().split(separator: ",").first ?? "") ?? 0
                }
                hunks.append(ReadablePatchHunk(oldStart: nums.first ?? 0, newStart: nums.last ?? 0, lines: []))
            } else if !hunks.isEmpty, let f = l.first, "+- ".contains(f), !l.hasPrefix("+++"), !l.hasPrefix("---") {
                hunks[hunks.count - 1].lines.append(l); left -= 1
            }
        }
        return hunks.filter { !$0.lines.isEmpty }
    }

    /// One-line summary of a tool part, like the Claude lines ("Ran swift build", "Edited Foo.swift").
    public static func toolLine(_ part: [String: Any]) -> String? {
        guard let tool = part["tool"] as? String else { return nil }
        let state = part["state"] as? [String: Any]
        let input = state?["input"] as? [String: Any] ?? [:]
        func path(_ key: String) -> String {
            let p = (input[key] as? String) ?? (input["path"] as? String) ?? ""
            let parts = p.split(separator: "/")
            return parts.isEmpty ? "file" : parts.suffix(2).joined(separator: "/")
        }
        func short(_ s: String) -> String {
            let first = s.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            return first.count > 60 ? String(first.prefix(60)) + "…" : first
        }
        var line: String
        switch tool {
        case "bash": line = "Ran " + short((input["command"] as? String) ?? "")
        case "read": line = "Read " + path("filePath")
        case "edit", "write", "patch", "multiedit": line = "Edited " + path("filePath")
        case "glob", "grep", "list", "codesearch": line = "Searched " + short((input["pattern"] as? String) ?? (input["path"] as? String) ?? "")
        case "webfetch", "websearch": line = "Searched the web"
        case "task":
            let d = (input["description"] as? String) ?? ""
            line = d.isEmpty ? "Ran a subagent" : "Ran a subagent: \(short(d))"
        case "todowrite", "todoread": line = "Updated the plan"
        default: line = "Used \(tool)"
        }
        if state?["status"] as? String == "error" { line += ", failed" }
        return line
    }
}

/// A message event from OpenCode's bus that changes a conversation's content
/// (`message.updated`, `message.part.updated`, `message.part.delta`, `message.part.removed`,
/// `message.removed`), decoded once by `OpenCodeEventClient`.
public enum OpenCodeMessageEvent: Sendable {
    case message(sessionID: String, id: String, role: String?, created: Date?)
    case part(sessionID: String, messageID: String, part: OpenCodeConversation.Part)
    /// `field` of a part grows by `delta` (opencode 1.19: "text" of text and reasoning parts).
    case delta(sessionID: String, messageID: String, partID: String, field: String, delta: String)
    case partRemoved(sessionID: String, messageID: String, partID: String)
    case messageRemoved(sessionID: String, messageID: String)
    /// The event stream reconnected; whatever happened in between is unknown.
    case reconnected

    /// Nil for anything that isn't a message content event.
    public static func decode(type: String, properties props: [String: Any]) -> OpenCodeMessageEvent? {
        switch type {
        case "message.updated":
            guard let info = props["info"] as? [String: Any], let id = info["id"] as? String,
                  let sid = (info["sessionID"] as? String) ?? (props["sessionID"] as? String) else { return nil }
            let created = ((info["time"] as? [String: Any])?["created"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            return .message(sessionID: sid, id: id, role: info["role"] as? String, created: created)
        case "message.part.updated":
            guard let part = props["part"] as? [String: Any], let mid = part["messageID"] as? String,
                  let sid = (part["sessionID"] as? String) ?? (props["sessionID"] as? String),
                  let p = OpenCodeConversation.Part(part, fallbackID: nil) else { return nil }
            return .part(sessionID: sid, messageID: mid, part: p)
        case "message.part.delta":
            guard let sid = props["sessionID"] as? String, let mid = props["messageID"] as? String,
                  let pid = props["partID"] as? String, let field = props["field"] as? String,
                  let delta = props["delta"] as? String else { return nil }
            return .delta(sessionID: sid, messageID: mid, partID: pid, field: field, delta: delta)
        case "message.part.removed":
            guard let sid = props["sessionID"] as? String, let mid = props["messageID"] as? String,
                  let pid = props["partID"] as? String else { return nil }
            return .partRemoved(sessionID: sid, messageID: mid, partID: pid)
        case "message.removed":
            guard let sid = props["sessionID"] as? String, let mid = props["messageID"] as? String else { return nil }
            return .messageRemoved(sessionID: sid, messageID: mid)
        default:
            return nil
        }
    }
}

/// One OpenCode conversation, seeded from `GET /session/{id}/message` and then kept current from the
/// event stream, so the Reader shows text as it is written without refetching the conversation.
/// Parts keep only what the turns need: raw text for text and reasoning, a finished turn for tools.
public struct OpenCodeConversation: Sendable {
    public struct Part: Sendable {
        public var id: String
        public var type: String
        /// Text and reasoning parts, untrimmed so deltas append exactly.
        public var text: String
        public var synthetic: Bool
        /// Text has no end time yet, or a tool hasn't completed.
        public var open: Bool
        /// Tool parts, built when the part arrives.
        public var tool: ReadableTurn?

        init?(_ part: [String: Any], fallbackID: String?) {
            guard let id = (part["id"] as? String) ?? fallbackID, let type = part["type"] as? String else { return nil }
            self.id = id; self.type = type
            text = (part["text"] as? String) ?? ""
            synthetic = part["synthetic"] as? Bool == true
            switch type {
            case "text", "reasoning":
                let time = part["time"] as? [String: Any]
                open = time != nil && time?["end"] == nil
                tool = nil
            case "tool":
                let state = part["state"] as? [String: Any]
                let status = state?["status"] as? String
                open = status == "pending" || status == "running"
                if let line = OpenCodeTurns.toolLine(part) {
                    let failed = status == "error"
                    let detail = failed ? (state?["error"] as? String).map { String($0.prefix(400)) } : nil
                    tool = ReadableTurn(id: (part["callID"] as? String) ?? id, kind: .tool, text: line, detail: detail,
                                        failed: failed, tool: (part["tool"] as? String).map(ReadableToolName.canonical),
                                        call: OpenCodeTurns.toolCall(part),
                                        streaming: open ? true : nil)
                } else {
                    tool = nil
                }
            default:
                open = false
                tool = nil
            }
        }
    }

    struct Message: Sendable {
        var id: String
        var role: String?
        var at: Date
        var parts: [Part]
    }

    /// OpenCode's session id ("ses_..."); events for other sessions (subagents) are ignored.
    public let sessionID: String
    private var messages: [Message] = []
    private var index: [String: Int] = [:]
    /// Bumps on every change.
    public private(set) var revision = 0

    public init(sessionID: String, messagesJSON data: Data) {
        self.sessionID = sessionID
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        for m in list {
            guard let info = m["info"] as? [String: Any], let mid = info["id"] as? String, index[mid] == nil else { continue }
            let at = ((info["time"] as? [String: Any])?["created"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            let parts = ((m["parts"] as? [[String: Any]]) ?? []).enumerated().compactMap { i, p in Part(p, fallbackID: "\(mid)#\(i)") }
            index[mid] = messages.count
            messages.append(Message(id: mid, role: info["role"] as? String, at: at, parts: parts))
        }
    }

    /// Applies one event. False when it changed nothing here (another session, an unknown part).
    @discardableResult
    public mutating func apply(_ event: OpenCodeMessageEvent) -> Bool {
        switch event {
        case .message(let sid, let id, let role, let created):
            guard sid == sessionID else { return false }
            if let i = index[id] {
                guard messages[i].role != role, role != nil else { return false }
                messages[i].role = role
            } else {
                index[id] = messages.count
                messages.append(Message(id: id, role: role, at: created ?? Date(), parts: []))
            }
        case .part(let sid, let mid, let part):
            guard sid == sessionID else { return false }
            if index[mid] == nil {
                // The part came before its message record; the role arrives with it.
                index[mid] = messages.count
                messages.append(Message(id: mid, role: nil, at: Date(), parts: []))
            }
            guard let i = index[mid] else { return false }
            if let j = messages[i].parts.firstIndex(where: { $0.id == part.id }) {
                messages[i].parts[j] = part
            } else {
                messages[i].parts.append(part)
            }
        case .delta(let sid, let mid, let pid, let field, let delta):
            guard sid == sessionID, field == "text", let i = index[mid],
                  let j = messages[i].parts.firstIndex(where: { $0.id == pid }) else { return false }
            messages[i].parts[j].text += delta
            messages[i].parts[j].open = true
        case .partRemoved(let sid, let mid, let pid):
            guard sid == sessionID, let i = index[mid], let j = messages[i].parts.firstIndex(where: { $0.id == pid }) else { return false }
            messages[i].parts.remove(at: j)
        case .messageRemoved(let sid, let mid):
            guard sid == sessionID, let i = index[mid] else { return false }
            messages.remove(at: i)
            index = [:]
            for (k, m) in messages.enumerated() { index[m.id] = k }
        case .reconnected:
            return false
        }
        revision += 1
        return true
    }

    public var turns: [ReadableTurn] { served.turns }

    /// The conversation as turns, and the ids of turns still being written. Consecutive agent text
    /// joins into one message, like the transcript readers.
    public var served: (turns: [ReadableTurn], open: Set<String>) {
        var out: [ReadableTurn] = []
        var open: Set<String> = []
        for m in messages {
            for part in m.parts {
                switch part.type {
                case "text":
                    guard let role = m.role, !part.synthetic else { continue }
                    let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    if role == "user" {
                        out.append(ReadableTurn(id: part.id, kind: .owner, text: text, at: m.at))
                        continue
                    }
                    if let last = out.last, last.kind == .agent {
                        out[out.count - 1].text += "\n\n" + text
                    } else {
                        out.append(ReadableTurn(id: part.id, kind: .agent, text: text, at: m.at))
                    }
                    if part.open {
                        out[out.count - 1].streaming = true
                        open.insert(out[out.count - 1].id)
                    }
                case "tool":
                    guard var t = part.tool else { continue }
                    t.at = m.at
                    if part.open { open.insert(t.id) }
                    out.append(t)
                case "reasoning":
                    let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    out.append(ReadableTurn(id: part.id, kind: .tool, text: "Thought", at: m.at, tool: "Thinking",
                                            call: ReadableToolCall(output: String(text.prefix(6000))),
                                            streaming: part.open ? true : nil))
                    if part.open { open.insert(part.id) }
                default:
                    continue   // steps, files and anything new stay hidden
                }
            }
        }
        return (out, open)
    }
}

/// The main conversation of one OpenCode TUI, cached for the Reader: seeded over HTTP the first time
/// a reader asks, then updated from the event stream. Thread-safe.
public final class OpenCodeLiveConversation: Sendable {
    private struct State {
        var conversation: OpenCodeConversation?
        /// Events that arrived while a seed fetch was in flight, applied once it lands.
        var buffered: [OpenCodeMessageEvent] = []
        var seeding: String?
    }
    private let state = Mutex(State())

    public init() {}

    /// Feeds one event from the stream. Cheap when no reader has asked yet (nothing is cached).
    public func apply(_ event: OpenCodeMessageEvent) {
        state.withLock { s in
            if case .reconnected = event { s.conversation = nil; s.buffered = []; return }
            if s.seeding != nil {
                // A delta may already be in the fetched text; the part's next update corrects a dropped one.
                if case .delta = event { return }
                if s.buffered.count < 2000 { s.buffered.append(event) }
                return
            }
            s.conversation?.apply(event)
        }
    }

    /// The conversation's turns, fetched once per conversation and served from memory after that.
    public func served(port: Int, conversationID: String, host: String = "127.0.0.1",
                       urlSession: URLSession = .shared) async throws -> (turns: [ReadableTurn], open: Set<String>) {
        if let hit = state.withLock({ s -> (turns: [ReadableTurn], open: Set<String>)? in
            guard let c = s.conversation, c.sessionID == conversationID else { return nil }
            return c.served
        }) { return hit }
        state.withLock { $0.seeding = conversationID; $0.buffered = [] }
        let data: Data
        do {
            data = try await OpenCodeTurns.messagesJSON(port: port, sessionID: conversationID, host: host, urlSession: urlSession)
        } catch {
            state.withLock { if $0.seeding == conversationID { $0.seeding = nil; $0.buffered = [] } }
            throw error
        }
        return state.withLock { s in
            var c = OpenCodeConversation(sessionID: conversationID, messagesJSON: data)
            if s.seeding == conversationID {
                for e in s.buffered { c.apply(e) }
                s.seeding = nil; s.buffered = []
            }
            s.conversation = c
            return c.served
        }
    }
}
