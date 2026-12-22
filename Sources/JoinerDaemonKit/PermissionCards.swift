import Foundation
import CryptoKit
import JoinerProtocol

// Cards for the hooks the daemon holds open (PermissionHooks.swift): what identifies a request, what
// its card says, and the answer that goes back to the hook. Pure values, no daemon state.
//
// Claude Code's shapes, checked against 2.1.326 and the hooks reference:
//   PermissionRequest in:  prompt_id, tool_name, tool_input, permission_suggestions?, agent_id?, agent_type?
//   answer line out:       {"permission":{"behavior":"allow","updatedInput"?,"updatedPermissions"?}}
//                          {"permission":{"behavior":"deny","message"}}
//   Elicitation in:        mcp_server_name, message, mode?, url?, elicitation_id?, requested_schema?
//   answer line out:       {"elicitation":{"action":"accept","content":{…}}} or "decline"
// `joiner hook` turns the answer line into Claude's `hookSpecificOutput` (HeldHook in JoinerCore).

/// What identifies one request a hook is held for. Several can be open in one session at once:
/// subagents prompt in parallel, and one turn can ask for several tools.
struct HeldRequestKey: Hashable, Codable, Sendable {
    var sessionID: SessionID
    /// Claude's `agent_id`; empty for the main agent.
    var agentID: String
    /// Claude's `prompt_id`; empty before the first prompt.
    var promptID: String
    /// The tool's name, or "mcp:<server>" for an MCP form.
    var tool: String
    /// A hash of the tool's input (or of the form), so two calls of one tool in a turn stay apart.
    var inputHash: String

    /// The key a hook payload carries, or nil when it names no tool or server. The same fields come
    /// with the hooks that end a request (PostToolUse, PermissionDenied, ElicitationResult).
    init?(event: String, payload: [String: Any], sessionID: SessionID) {
        self.sessionID = sessionID
        agentID = payload["agent_id"] as? String ?? ""
        promptID = payload["prompt_id"] as? String ?? ""
        switch event {
        case "Elicitation", "ElicitationResult":
            guard let server = payload["mcp_server_name"] as? String, !server.isEmpty else { return nil }
            tool = "mcp:" + server
            if let id = payload["elicitation_id"] as? String, !id.isEmpty {
                inputHash = Self.hash(["id": id])
            } else {
                inputHash = Self.hash(["message": payload["message"] ?? "", "schema": payload["requested_schema"] ?? [:] as [String: Any]])
            }
        default:
            guard let name = payload["tool_name"] as? String, !name.isEmpty else { return nil }
            tool = name
            inputHash = Self.hash(payload["tool_input"] as? [String: Any] ?? [:])
        }
    }

    /// The same call of the same tool, whatever its input: a finished call reports the input it ran
    /// with, which an answer in the terminal may have changed (AskUserQuestion gains its answers).
    func sameCall(as other: HeldRequestKey) -> Bool {
        sessionID == other.sessionID && agentID == other.agentID && promptID == other.promptID && tool == other.tool
    }

    /// The first 16 hex digits of the SHA-256 of the object as JSON with sorted keys.
    static func hash(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// A held request as it is saved, so a restarted daemon knows what the last one left unanswered.
struct HeldRequestRecord: Codable, Sendable, Equatable {
    var key: HeldRequestKey
    var event: String
    var createdAt: Date
    /// The `joiner hook` process holding the request open.
    var hookPID: Int32?
}

/// A preview of an edit for a card: removed lines with "-", added lines with "+".
enum DiffPreview {
    /// One replacement. Lines the old and new text share at their start and end are left out.
    static func edit(old: String, new: String) -> [String] {
        var a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        while let x = a.first, let y = b.first, x == y, a.count > 1 || b.count > 1 { a.removeFirst(); b.removeFirst() }
        while let x = a.last, let y = b.last, x == y, a.count > 1 || b.count > 1 { a.removeLast(); b.removeLast() }
        let removed = old.isEmpty ? [] : a.map { "-" + $0 }
        let added = new.isEmpty ? [] : b.map { "+" + $0 }
        return removed + added
    }

    /// A whole new file.
    static func write(content: String) -> [String] {
        content.isEmpty ? [] : content.components(separatedBy: "\n").map { "+" + $0 }
    }

    /// The lines as one text within the card's caps, saying how many were left out.
    static func text(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        var kept: [String] = []
        var used = 0
        for line in lines.prefix(AttentionRequest.diffLineCap) {
            let cut = line.count > 300 ? String(line.prefix(299)) + "…" : line
            if used + cut.count + 1 > AttentionRequest.diffCharacterCap { break }
            kept.append(cut)
            used += cut.count + 1
        }
        let left = lines.count - kept.count
        if left > 0 { kept.append("… \(left) more line\(left == 1 ? "" : "s")") }
        return kept.joined(separator: "\n")
    }
}

/// What Claude's `permission_suggestions` would do, in words, for the "Always allow" option.
enum PermissionSuggestions {
    static func summary(_ suggestions: [Any]) -> String? {
        let parts = suggestions.compactMap { ($0 as? [String: Any]).flatMap(describe) }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    static func describe(_ entry: [String: Any]) -> String? {
        let place = destination(entry["destination"] as? String)
        switch entry["type"] as? String {
        case "addRules", "replaceRules":
            let rules = (entry["rules"] as? [[String: Any]] ?? []).compactMap { r -> String? in
                guard let tool = r["toolName"] as? String else { return nil }
                return (r["ruleContent"] as? String).map { "\(tool)(\($0))" } ?? tool
            }
            guard !rules.isEmpty else { return nil }
            return "\(entry["behavior"] as? String ?? "allow") \(rules.joined(separator: ", "))\(place)"
        case "setMode":
            return (entry["mode"] as? String).map { "switch to \($0) mode\(place)" }
        case "addDirectories":
            let dirs = entry["directories"] as? [String] ?? []
            return dirs.isEmpty ? nil : "add \(dirs.joined(separator: ", ")) as working folders\(place)"
        case let other?:
            return other + place
        case nil:
            return nil
        }
    }

    /// The rule for a button: "Bash(npm test:*) in this project". Nil when it can't be said exactly.
    static func describeShort(_ entry: [String: Any]) -> String? {
        guard entry["behavior"] as? String ?? "allow" == "allow" else { return nil }
        let place = switch entry["destination"] as? String {
        case "session": "for this session"
        case "localSettings", "projectSettings": "in this project"
        case "userSettings": "in every project"
        default: ""
        }
        let what: String
        switch entry["type"] as? String {
        case "addRules":
            let raw = entry["rules"] as? [[String: Any]] ?? []
            let rules = raw.compactMap { r in (r["toolName"] as? String).map { t in (r["ruleContent"] as? String).map { "\(t)(\($0))" } ?? t } }
            guard !rules.isEmpty, rules.count == raw.count else { return nil }
            what = rules.joined(separator: ", ")
        case "setMode":
            guard let mode = entry["mode"] as? String else { return nil }
            what = mode == "acceptEdits" ? "all file edits" : "\(mode) mode"
        case "addDirectories":
            let dirs = entry["directories"] as? [String] ?? []
            guard !dirs.isEmpty else { return nil }
            what = "files in " + dirs.joined(separator: ", ")
        default: return nil
        }
        return place.isEmpty ? what : what + " " + place
    }

    private static func destination(_ d: String?) -> String {
        switch d {
        case "session": " for this session"
        case "localSettings": " in this project (your local settings)"
        case "projectSettings": " in this project's settings"
        case "userSettings": " in your user settings"
        default: ""
        }
    }
}

/// The card for a tool approval, and the answers its options give.
enum PermissionCard {
    static let allowID = "allow", alwaysID = "always", denyID = "deny"
    /// What Claude tells the model when the owner refuses from JoinerCode.
    static let denyMessage = "The user denied this request from JoinerCode."
    static let detailCap = 1500

    /// The card for a PermissionRequest payload, or nil when it names no tool.
    static func attention(payload: [String: Any], sessionID: SessionID, id: AttentionID, now: Date = Date()) -> Attention? {
        guard let tool = payload["tool_name"] as? String, !tool.isEmpty else { return nil }
        let input = payload["tool_input"] as? [String: Any] ?? [:]
        var request = AttentionRequest(tool: tool)
        Self.fill(&request, from: payload)
        var lines: [String] = []
        func text(_ key: String) -> String? { (input[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }

        switch ReadableToolName.kind(tool) {
        case .command:
            request.command = text("command")
            if let c = request.command { lines.append(c) }
        case .edit:
            request.path = text("file_path") ?? text("notebook_path")
            request.diff = DiffPreview.text(diffLines(tool: tool, input: input))
            lines += [request.path, request.diff].compactMap { $0 }
        case .read:
            request.path = text("file_path")
            if let p = request.path { lines.append(p) }
        case .web:
            request.url = text("url")
            request.domain = request.url.flatMap { URLComponents(string: $0)?.host }
            lines += [request.domain, request.url ?? text("query")].compactMap { $0 }
        case .planProposal:
            if let plan = text("plan") { lines.append(plan) }
        default:
            if let d = describe(input) { lines.append(d) }
        }
        request.summary = text("description").map(oneLine).flatMap { $0.isEmpty ? nil : $0 }
        request.reason = (payload["transcript_path"] as? String).flatMap(PermissionReason.read(transcript:))
        let destroys = request.command.map(RiskClassifier.destroys) ?? false
        if destroys { request.destructive = true }
        let suggestions = payload["permission_suggestions"] as? [Any] ?? []
        // Only when every part of it can be named: a rule in words must not say less than it grants.
        let named = suggestions.compactMap { ($0 as? [String: Any]).flatMap(PermissionSuggestions.describeShort) }
        if !suggestions.isEmpty, named.count == suggestions.count { request.alwaysRule = named.joined(separator: "; ") }
        var options = [AttentionOption(id: allowID, label: "Allow", keystrokes: "", isPrimary: !destroys, role: .allow)]
        if !suggestions.isEmpty {
            options.append(AttentionOption(id: alwaysID, label: "Always allow", keystrokes: "", role: .allowAlways))
            if let what = PermissionSuggestions.summary(suggestions) { lines.append("Always allow: \(what)") }
        }
        options.append(AttentionOption(id: denyID, label: "Deny", keystrokes: "", isPrimary: destroys, role: .deny))
        if let who = asker(request) { lines.append(who) }

        let title = ReadableToolName.kind(tool) == .planProposal ? "Approve the plan?" : "Allow \(tool)?"
        // Typed text refuses and tells the agent why (`answer(text:payload:)`).
        var a = Attention(id: id, sessionID: sessionID, kind: .permission, title: title,
                          detail: capped(lines.joined(separator: "\n")), options: options, acceptsText: true, createdAt: now)
        a.request = request
        a.risk = risk(tool: tool, command: request.command)
        return a
    }

    /// Whether Allow on this card is safe from a phone's lock screen. Low: the tools that only read
    /// (files, searches, a fetch or a web search, whose card shows the exact address) and shell commands
    /// that provably only read. High: edits, other shell commands, MCP tools, plans and anything unknown.
    static func risk(tool: String, command: String?) -> AttentionRisk {
        ReadableToolName.kind(tool) == .web ? .low : RiskClassifier.classify(tool: tool, detail: command)
    }

    /// The answer line for an option of a permission card, or nil for an option it doesn't have.
    static func answer(optionID: String, payload: [String: Any]) -> [String: Any]? {
        let tool = payload["tool_name"] as? String ?? ""
        // ExitPlanMode only goes ahead when the allow carries its input back.
        let echo: [String: Any]? = ReadableToolName.kind(tool) == .planProposal ? payload["tool_input"] as? [String: Any] : nil
        switch optionID {
        case allowID:
            return HeldAnswer.allow(updatedInput: echo)
        case alwaysID:
            guard let suggestions = payload["permission_suggestions"] as? [Any], !suggestions.isEmpty else { return nil }
            return HeldAnswer.allow(updatedInput: echo, updatedPermissions: suggestions)
        case denyID:
            return HeldAnswer.deny(message: denyMessage)
        default:
            return nil
        }
    }

    /// The answer line for text typed on a permission card: a deny that carries the text to the agent
    /// as the reason. On a plan it is what to change, which is what the terminal's third row sends.
    /// Checked on Claude Code 2.1.337: the model gets the message and revises.
    static func answer(text: String, payload: [String: Any]) -> [String: Any]? {
        let line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        let plan = ReadableToolName.kind(payload["tool_name"] as? String ?? "") == .planProposal
        return HeldAnswer.deny(message: (plan ? "The user wants the plan changed: " : "The user denied this request and said: ") + line)
    }

    /// Who asked and in which turn, from the fields every hook payload carries.
    static func fill(_ request: inout AttentionRequest, from payload: [String: Any]) {
        func text(_ key: String) -> String? { (payload[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        request.agentID = text("agent_id")
        request.agentType = text("agent_type")
        request.promptID = text("prompt_id")
    }

    /// "Asked by the Explore subagent." for a subagent's request, nil for the main agent's.
    static func asker(_ request: AttentionRequest) -> String? {
        guard request.agentID != nil else { return nil }
        return "Asked by \(request.agentType.map { "the \($0) subagent" } ?? "a subagent")."
    }

    /// Running text of at most 160 characters.
    static func oneLine(_ s: String) -> String {
        let t = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return t.count > 160 ? String(t.prefix(159)) + "…" : t
    }

    static func capped(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.count > detailCap ? String(t.prefix(detailCap - 1)) + "…" : t
    }

    private static func diffLines(tool: String, input: [String: Any]) -> [String] {
        switch tool {
        case "Write":
            return DiffPreview.write(content: input["content"] as? String ?? "")
        case "MultiEdit":
            return (input["edits"] as? [[String: Any]] ?? []).flatMap {
                DiffPreview.edit(old: $0["old_string"] as? String ?? "", new: $0["new_string"] as? String ?? "")
            }
        case "NotebookEdit":
            return DiffPreview.write(content: input["new_source"] as? String ?? "")
        default:
            return DiffPreview.edit(old: input["old_string"] as? String ?? "", new: input["new_string"] as? String ?? "")
        }
    }

    /// One line for a tool with no special card: the field that says most, else the input as JSON.
    private static func describe(_ input: [String: Any]) -> String? {
        for key in ["command", "file_path", "path", "url", "pattern", "query", "description", "prompt"] {
            if let s = input[key] as? String, !s.isEmpty { return s }
        }
        guard !input.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The lines the daemon writes to a held hook.
enum HeldAnswer {
    static func allow(updatedInput: [String: Any]? = nil, updatedPermissions: [Any]? = nil) -> [String: Any] {
        var p: [String: Any] = ["behavior": "allow"]
        if let updatedInput { p["updatedInput"] = updatedInput }
        if let updatedPermissions { p["updatedPermissions"] = updatedPermissions }
        return ["permission": p]
    }

    static func deny(message: String) -> [String: Any] {
        ["permission": ["behavior": "deny", "message": message]]
    }

    static func elicitation(accept content: [String: Any]) -> [String: Any] {
        ["elicitation": ["action": "accept", "content": content]]
    }

    static var elicitationDecline: [String: Any] { ["elicitation": ["action": "decline"]] }

    /// The prompt was answered somewhere else: the hook prints nothing and leaves.
    static var release: [String: Any] { ["release": 1] }

    /// One answer as a line for the hook connection.
    static func line(_ answer: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)
        return data
    }
}

/// An MCP server's form (Claude's `Elicitation` hook) as a card. A form with one simple field can be
/// answered from the card; anything else can only be declined there and is answered in the terminal.
struct ElicitationCard: Equatable, Sendable {
    enum Field: Equatable, Sendable {
        /// Options for an enum; the answer is the option's value.
        case choice([String])
        case boolean
        case text
        case number
    }

    /// A form's property and how it is filled in.
    struct FormField: Equatable, Sendable {
        var name: String
        var kind: Field
    }

    static let declineID = "decline"
    static let yesID = "yes", noID = "no"
    static func choiceID(_ i: Int) -> String { "c\(i)" }

    /// The form's only property. Nil: the card can only decline.
    var field: FormField?
    var server: String
    var message: String
    var url: String?

    init?(payload: [String: Any]) {
        guard let server = payload["mcp_server_name"] as? String, !server.isEmpty else { return nil }
        self.server = server
        message = (payload["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(server) asks for input"
        url = payload["mode"] as? String == "url" ? payload["url"] as? String : nil
        let properties = (payload["requested_schema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        if url == nil, properties.count == 1, let (name, raw) = properties.first, let schema = raw as? [String: Any] {
            if let values = schema["enum"] as? [String], !values.isEmpty, values.count <= 8 {
                field = FormField(name: name, kind: .choice(values))
            } else {
                switch schema["type"] as? String {
                case "boolean": field = FormField(name: name, kind: .boolean)
                case "string": field = FormField(name: name, kind: .text)
                case "number", "integer": field = FormField(name: name, kind: .number)
                default: field = nil
                }
            }
        }
    }

    func attention(payload: [String: Any], sessionID: SessionID, id: AttentionID, now: Date = Date()) -> Attention {
        var options: [AttentionOption] = []
        var lines = ["Asked by the MCP server \(server)."]
        var acceptsText = false
        switch field?.kind {
        case .choice(let values):
            options = values.enumerated().map { AttentionOption(id: Self.choiceID($0.offset), label: $0.element, keystrokes: "", role: .other) }
        case .boolean:
            options = [AttentionOption(id: Self.yesID, label: "Yes", keystrokes: "", role: .other),
                       AttentionOption(id: Self.noID, label: "No", keystrokes: "", role: .other)]
        case .text, .number:
            acceptsText = true
        case nil:
            if let url { lines.append(url) }
            lines.append("Answer this one in the agent's terminal, or decline it here.")
        }
        options.append(AttentionOption(id: Self.declineID, label: "Decline", keystrokes: "", role: .other))
        var a = Attention(id: id, sessionID: sessionID, kind: .question, title: message,
                          detail: lines.joined(separator: "\n"), options: options, acceptsText: acceptsText, createdAt: now)
        var request = AttentionRequest(mcpServer: server)
        PermissionCard.fill(&request, from: payload)
        request.url = url
        a.request = request
        return a
    }

    /// The answer line for an option or typed text, or nil when the card can't take that answer.
    func answer(optionID: String?, text: String?) -> [String: Any]? {
        if optionID == Self.declineID { return HeldAnswer.elicitationDecline }
        guard let field else { return nil }
        switch (field.kind, optionID, text) {
        case (.choice(let values), let id?, _):
            guard let i = values.indices.first(where: { Self.choiceID($0) == id }) else { return nil }
            return HeldAnswer.elicitation(accept: [field.name: values[i]])
        case (.boolean, Self.yesID?, _): return HeldAnswer.elicitation(accept: [field.name: true])
        case (.boolean, Self.noID?, _): return HeldAnswer.elicitation(accept: [field.name: false])
        case (.text, nil, let t?):
            return HeldAnswer.elicitation(accept: [field.name: t])
        case (.number, nil, let t?):
            guard let n = Double(t.trimmingCharacters(in: .whitespaces)) else { return nil }
            return HeldAnswer.elicitation(accept: [field.name: n.rounded() == n ? Int(n) as Any : n as Any])
        default:
            return nil
        }
    }
}
