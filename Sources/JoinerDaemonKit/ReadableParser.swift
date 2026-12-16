import Foundation
import JoinerProtocol

/// Builds `ReadableTurn`s from Claude Code's transcript JSONL, one line at a time. Pure and
/// incremental: feed lines as they appear. Tool turns are created from `tool_use` and filled in when
/// the matching `tool_result` arrives; consecutive assistant text merges into one turn; thinking
/// with text becomes a "Thinking" step (see `ReadableThinking`).
struct ClaudeTurnParser: ReadableTranscriptParser {
    private(set) var log = ReadableTurnLog()
    private var seenLines = RecentIDs(limit: 5000)
    private let dates = ISO8601DateFormatter()
    private let datesFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    /// Subagent transcripts mark every line as a sidechain; the main transcript's sidechain lines are skipped.
    private var sidechain = false
    /// What the CLI last reported, so a change shows as an event once instead of on every line.
    private var lastModel: String?
    private var lastPermissionMode: String?
    /// Background task notices arrive both queued and as a user line; each shows once.
    private var seenTaskNotices: Set<String> = []
    /// The API message the last assistant line belonged to and how many of its blocks came so far.
    private var lastMessageID: String?
    private var blocksInMessage = 0

    init(sidechain: Bool = false) { self.sidechain = sidechain }

    var turns: [ReadableTurn] { log.turns }
    var revision: Int { log.revision }
    /// Tool calls so far and the latest one's line, for a subagent's summary.
    var toolCount: Int { log.toolCount }
    var lastToolLine: String? { log.lastToolLine }
    /// The first owner message: what the subagent was asked to do.
    var firstOwnerText: String? { log.firstOwnerText }
    /// The last turn is agent text and no tool is waiting on a result.
    var endsWithAnswer: Bool { log.endsWithAnswer }

    // MARK: Queries

    func page(after: String?, limit: Int) -> ReadableTurnsPage { log.page(after: after, limit: limit) }

    // MARK: Feeding

    mutating func reset() { self = ClaudeTurnParser(sidechain: sidechain) }

    /// `offset` is where the line starts in its file; with it, images in the line get ids that
    /// `image(in:index:)` can find again later without keeping the bytes in memory.
    mutating func feed(line: Data, offset: UInt64? = nil) {
        log.lineOffset = offset
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if !sidechain && obj["isSidechain"] as? Bool == true { return }
        let uuid = (obj["uuid"] as? String) ?? ""
        let at = (obj["timestamp"] as? String).flatMap { datesFractional.date(from: $0) ?? dates.date(from: $0) } ?? Date()
        if !uuid.isEmpty {
            // A resumed transcript can repeat earlier lines.
            guard seenLines.insert(uuid) else { return }
        }
        // Lines without a uuid (mode changes) are keyed by where they sit in the file.
        let eventID = !uuid.isEmpty ? uuid : offset.map { "ev-\($0)" } ?? "ev-\(log.turns.count)"
        switch type {
        case "system": feedSystem(obj, id: eventID, at: at); return
        case "attachment": feedAttachment(obj["attachment"] as? [String: Any] ?? [:], id: eventID, at: at); return
        case "permission-mode": feedPermissionMode(obj["permissionMode"] as? String, id: eventID, at: at); return
        case "user", "assistant": break
        default: return
        }
        guard let message = obj["message"] as? [String: Any] else { return }
        if obj["isCompactSummary"] as? Bool == true {
            let summary = Self.resultText(message["content"])
            addEvent(.compact, "Summary of the conversation so far", body: ToolSummary.cut(summary, ToolSummary.maxOutputChars),
                     id: eventID, at: at)
            return
        }
        // Meta lines are what the CLI feeds the model on its own (skill text, reminders).
        if obj["isMeta"] as? Bool == true { return }
        let content = message["content"]
        var images = ImageNumbering(prefix: offset.map { "\($0)-\(line.count)-" })
        if type == "user" {
            feedUser(content, extra: obj["toolUseResult"] as? [String: Any], uuid: uuid, at: at, images: &images)
        } else {
            noteModel(message["model"] as? String, id: eventID + "#model", at: at)
            let apiBlock = (obj["apiBlockIndex"] as? NSNumber)?.intValue
            let firstBlock = blockIndex(message: message["id"] as? String, apiBlock: apiBlock,
                                        count: (content as? [Any])?.count ?? 1)
            feedAssistant(content, uuid: uuid, at: at, thinkingMs: (obj["thinkingDurationMs"] as? NSNumber)?.doubleValue,
                          apiBlock: apiBlock, messageID: message["id"] as? String, firstBlock: firstBlock)
        }
    }

    // MARK: CLI events

    /// Messages from other agents (or JoinerCode's digest) as their own turns. False when `raw` isn't one.
    private mutating func addPeers(_ raw: String, id: String, at: Date) -> Bool {
        guard let messages = PeerText.parse(raw) else { return false }
        for (i, m) in messages.enumerated() where !m.body.isEmpty {
            let turnID = messages.count == 1 ? id : id + "#peer\(i)"
            guard !log.contains(turnID) else { continue }
            log.append(ReadableTurn(id: turnID, kind: .event, text: m.body, at: at,
                                    event: ReadableEvent(style: .peer, peer: ReadablePeer(name: m.name, direction: .incoming,
                                                                                          digest: m.digest ? true : nil,
                                                                                          agentID: m.agentID))))
        }
        return true
    }

    private mutating func addEvent(_ style: ReadableEvent.Style, _ text: String, body: String? = nil, failed: Bool = false,
                                   id: String, at: Date) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !log.contains(id) else { return }
        let b = body?.trimmingCharacters(in: .whitespacesAndNewlines)
        log.append(ReadableTurn(id: id, kind: .event, text: line, failed: failed, at: at,
                                event: ReadableEvent(style: style, body: b?.isEmpty == false ? b : nil)))
    }

    /// Output that follows a command joins it, as the CLI prints it under the command.
    private mutating func addCommandOutput(_ output: String, id: String, at: Date) {
        let out = ToolSummary.stripANSI(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return }
        if let last = log.lastEvent(.command) {
            log.update(last.id) { t in
                let joined = [t.event?.body, out].compactMap { $0 }.joined(separator: "\n")
                t.event?.body = ToolSummary.cut(joined, ToolSummary.maxOutputChars)
            }
        } else {
            addEvent(.command, "Command output", body: ToolSummary.cut(out, ToolSummary.maxOutputChars), id: id, at: at)
        }
    }

    private mutating func feedSystem(_ obj: [String: Any], id: String, at: Date) {
        let content = (obj["content"] as? String) ?? ""
        let level = obj["level"] as? String
        switch obj["subtype"] as? String {
        case "turn_duration":
            guard let ms = (obj["durationMs"] as? NSNumber)?.doubleValue, ms >= 1000 else { return }
            addEvent(.duration, "Worked for " + Self.duration(ms / 1000), id: id, at: at)
        case "away_summary":
            addEvent(.recap, content, id: id, at: at)
        case "compact_boundary":
            var text = "Conversation compacted"
            if let m = obj["compactMetadata"] as? [String: Any] {
                var parts: [String] = []
                if let trigger = m["trigger"] as? String { parts.append(trigger == "auto" ? "automatically" : "by you") }
                if let pre = (m["preTokens"] as? NSNumber)?.intValue {
                    let post = (m["postTokens"] as? NSNumber)?.intValue
                    parts.append(Self.tokens(pre) + " tokens" + (post.map { " to " + Self.tokens($0) } ?? ""))
                }
                if !parts.isEmpty { text += " (" + parts.joined(separator: ", ") + ")" }
            }
            addEvent(.compact, text, id: id, at: at)
        case "local_command":
            _ = feedCLIText(content, id: id, at: at)
        case "api_error":
            var text = content.isEmpty ? "API error" : content
            if content.isEmpty, let ms = (obj["retryInMs"] as? NSNumber)?.doubleValue {
                text += ", retrying in " + Self.duration(ms / 1000)
                if let n = (obj["retryAttempt"] as? NSNumber)?.intValue, let max = (obj["maxRetries"] as? NSNumber)?.intValue {
                    text += " (attempt \(n) of \(max))"
                }
            }
            addEvent(.error, text, failed: true, id: id, at: at)
        case "agents_killed":
            addEvent(.notice, content.isEmpty ? "Background agents stopped" : content, id: id, at: at)
        case "stop_hook_summary":
            return
        default:
            guard !content.isEmpty, obj["isMeta"] as? Bool != true else { return }
            let style: ReadableEvent.Style = switch level {
            case "warning": .warning
            case "error": .error
            case "notice", "suggestion": .notice
            default: .info
            }
            addEvent(style, content, failed: style == .error, id: id, at: at)
        }
    }

    private mutating func feedAttachment(_ a: [String: Any], id: String, at: Date) {
        let kind = (a["type"] as? String) ?? ""
        switch kind {
        case "queued_command":
            // A message sent while the agent was working; it reaches the model this way, not as a user line.
            let prompt = (a["prompt"] as? String) ?? Self.resultText(a["prompt"])
            if prompt.contains("<task-notification>") { feedTaskNotice(prompt, id: id, at: at); return }
            if addPeers(prompt, id: id, at: at) { return }
            let text = Self.cleanOwnerText(prompt)
            guard !text.isEmpty, log.turns.last(where: { $0.kind == .owner })?.text != text else { return }
            log.append(ReadableTurn(id: id, kind: .owner, text: text, at: at))
        case "hook_system_message":
            let name = (a["hookName"] as? String).map { $0 + ": " } ?? ""
            addEvent(.hook, name + ((a["content"] as? String) ?? ""), id: id, at: at)
        case "hook_success":
            // Messages from other agents ride along on a tool call as the hook's additionalContext.
            if let out = a["stdout"] as? String, let ctx = PeerText.hookContext(out) { _ = addPeers(ctx, id: id, at: at) }
        case "task_status":
            guard let status = a["status"] as? String, status != "running" else { return }
            let what = (a["description"] as? String) ?? "Background task"
            addEvent(.notification, "\(what): \(status)", failed: status == "failed", id: id, at: at)
        case "file":
            if let path = (a["displayPath"] as? String) ?? (a["filename"] as? String) { addEvent(.info, "Attached " + path, id: id, at: at) }
        case "nested_memory":
            if let path = (a["displayPath"] as? String) ?? (a["path"] as? String) { addEvent(.info, "Loaded " + path, id: id, at: at) }
        default:
            // Hook failures; the rest of the attachments are what the CLI tells the model, not the owner.
            guard kind.hasPrefix("hook_"), kind.contains("error") else { return }
            let name = (a["hookName"] as? String) ?? "A hook"
            let detail = [a["stderr"] as? String, a["content"] as? String].compactMap { $0 }.joined(separator: "\n")
            addEvent(.warning, "\(name) failed", body: ToolSummary.cut(ToolSummary.stripANSI(detail), ToolSummary.maxOutputChars),
                     failed: true, id: id, at: at)
        }
    }

    private mutating func feedPermissionMode(_ mode: String?, id: String, at: Date) {
        guard let mode, mode != lastPermissionMode else { return }
        lastPermissionMode = mode
        addEvent(.mode, "Mode: " + Self.permissionModeName(mode), id: id, at: at)
    }

    private mutating func noteModel(_ model: String?, id: String, at: Date) {
        guard let model, !model.isEmpty, !model.hasPrefix("<"), model != lastModel else { return }
        lastModel = model
        addEvent(.model, "Model: " + ModelName.display(model), id: id, at: at)
    }

    private mutating func feedTaskNotice(_ text: String, id: String, at: Date) {
        let taskID = Self.tag("task-id", in: text) ?? text
        let status = Self.tag("status", in: text) ?? ""
        guard seenTaskNotices.insert(taskID + "|" + status).inserted else { return }
        let summary = Self.tag("summary", in: text) ?? "Background task \(status.isEmpty ? "reported" : status)"
        let result = Self.tag("result", in: text).map { ToolSummary.cut($0, ToolSummary.maxOutputChars) }
        addEvent(.notification, summary, body: result, failed: status == "failed", id: id, at: at)
    }

    private static let outputTags = ["local-command-stdout", "local-command-stderr", "bash-stdout", "bash-stderr"]

    /// A user line the CLI wrote rather than the owner: a slash command, its output, a `!` command,
    /// an interrupt or a task notice. Returns false for an ordinary message.
    private mutating func feedCLIText(_ raw: String, id: String, at: Date) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<task-notification>") { feedTaskNotice(s, id: id, at: at); return true }
        // Another agent's message delivered into the conversation (a subagent's report, a peer session).
        for tag in ["agent-message", "cross-session-message"] where s.hasPrefix("<\(tag)") {
            let inner = s.firstIndex(of: ">").map { String(s[s.index(after: $0)...]) }?
                .replacingOccurrences(of: "</\(tag)>", with: "") ?? s
            let from = Self.attribute("from", in: s)
            let title = inner.contains("[Subagent hand-back]") ? "Report from a subagent"
                : "Message from " + (from.map { "agent \($0)" } ?? "another agent")
            addEvent(.notification, title, body: ToolSummary.cut(inner.trimmingCharacters(in: .whitespacesAndNewlines), ToolSummary.maxOutputChars),
                     id: id, at: at)
            return true
        }
        if let name = Self.tag("command-name", in: s) {
            let args = Self.tag("command-args", in: s) ?? ""
            let command = (name.hasPrefix("/") ? name : "/" + name) + (args.isEmpty ? "" : " " + args)
            addEvent(.command, command, id: id, at: at)
            if let out = Self.tag("local-command-stdout", in: s) ?? Self.tag("local-command-stderr", in: s) {
                addCommandOutput(out, id: id + "#out", at: at)
            }
            return true
        }
        if let cmd = Self.tag("bash-input", in: s) {
            addEvent(.command, "! " + cmd, id: id, at: at)
            return true
        }
        if Self.outputTags.contains(where: { s.hasPrefix("<\($0)>") }) {
            addCommandOutput(Self.outputTags.compactMap { Self.tag($0, in: s) }.joined(separator: "\n"), id: id, at: at)
            return true
        }
        if s.hasPrefix("[Request interrupted") {
            addEvent(.interrupt, s.contains("tool use") ? "Interrupted while running a tool" : "Interrupted", id: id, at: at)
            return true
        }
        return s.hasPrefix("<local-command-caveat>") || s.hasPrefix("Caveat: The messages below")
    }

    /// `name="value"` in the first tag of `s`.
    static func attribute(_ name: String, in s: String) -> String? {
        guard let end = s.firstIndex(of: ">"), let r = s[..<end].range(of: "\(name)=\"") else { return nil }
        let rest = s[r.upperBound..<end]
        return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
    }

    /// The text between `<name>` and `</name>`.
    static func tag(_ name: String, in s: String) -> String? {
        guard let open = s.range(of: "<\(name)>"),
              let close = s.range(of: "</\(name)>", range: open.upperBound..<s.endIndex) else { return nil }
        return String(s[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "2m 4s", "45s", "1h 3m", like the CLI's turn timer.
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(max(s, 1))s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000)
            : n >= 1000 ? String(format: n >= 100_000 ? "%.0fk" : "%.1fk", Double(n) / 1000) : "\(n)"
    }

    static func permissionModeName(_ mode: String) -> String {
        switch mode {
        case "default": "ask before acting"
        case "acceptEdits": "accept edits"
        case "plan": "plan"
        case "bypassPermissions": "bypass permissions"
        case "dontAsk": "don't ask"
        default: mode
        }
    }

    /// Numbers a line's images in the order `Self.imageBlocks` walks them.
    struct ImageNumbering {
        let prefix: String?
        var next = 0
        mutating func take(_ block: [String: Any]) -> ReadableImage? {
            defer { next += 1 }
            guard let prefix, let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
                  let data = source["data"] as? String else { return nil }
            let type = (source["media_type"] as? String) ?? "image/png"
            let size = ClaudeTurnParser.imageSize(base64: data)
            return ReadableImage(id: prefix + String(next), mediaType: type, width: size?.0, height: size?.1)
        }
    }

    private mutating func feedUser(_ content: Any?, extra: [String: Any]?, uuid: String, at: Date, images: inout ImageNumbering) {
        let lineID = uuid.isEmpty ? "owner-\(log.turns.count)" : uuid
        if let s = content as? String {
            if !feedCLIText(s, id: lineID, at: at), !addPeers(s, id: lineID, at: at) { addOwner(s, images: [], uuid: uuid, at: at) }
            return
        }
        guard let blocks = content as? [[String: Any]] else { return }
        let results = blocks.filter { $0["type"] as? String == "tool_result" }.count
        var texts: [String] = []
        var pasted: [ReadableImage] = []
        for (i, b) in blocks.enumerated() {
            switch b["type"] as? String {
            case "tool_result":
                var shots: [ReadableImage] = []
                for inner in (b["content"] as? [[String: Any]]) ?? [] where inner["type"] as? String == "image" {
                    if let img = images.take(inner) { shots.append(img) }
                }
                // The structured result describes the line's only tool call.
                applyResult(b, extra: results == 1 ? extra : nil, images: shots)
            case "text":
                if let t = b["text"] as? String, !feedCLIText(t, id: lineID + "#\(i)", at: at),
                   !addPeers(t, id: lineID + "#\(i)", at: at) { texts.append(t) }
            case "image": if let img = images.take(b) { pasted.append(img) }
            default: break
            }
        }
        if !texts.isEmpty || !pasted.isEmpty { addOwner(texts.joined(separator: "\n"), images: pasted, uuid: uuid, at: at) }
    }

    /// A summarized-thinking block that comes after another block of the same reply and took no time is
    /// the model's note to the person ("Magenta now sits only outside the outline. Next I'm checking...");
    /// Claude Code prints it as a message, not as "Thought for Ns", so it shows as the agent's text here.
    static func isNarration(text: String, thinkingMs: Double?, apiBlock: Int?) -> Bool {
        guard let apiBlock, apiBlock >= 1, let ms = thinkingMs, ms < 100 else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Where a line's blocks sit in their API message. Claude Code writes each block of a reply as its
    /// own line (same `message.id`, `apiBlockIndex` 0, 1, 2...); lines from CLIs without the field are
    /// counted. The chat stream numbers blocks the same way, so text it shows live and the line written
    /// later get one id (`ChatStreamParser.turnID`) and the row is never rebuilt.
    private mutating func blockIndex(message id: String?, apiBlock: Int?, count: Int) -> Int {
        guard let id else { return 0 }
        let first = apiBlock ?? (id == lastMessageID ? blocksInMessage : 0)
        lastMessageID = id
        blocksInMessage = first + count
        return first
    }

    private mutating func feedAssistant(_ content: Any?, uuid: String, at: Date, thinkingMs: Double? = nil, apiBlock: Int? = nil,
                                        messageID: String? = nil, firstBlock: Int = 0) {
        // Agent text is keyed by message and block, like the chat stream's live text; else by line.
        func textID(_ i: Int) -> String {
            messageID.map { ChatStreamParser.turnID(message: $0, block: firstBlock + i) }
                ?? (uuid.isEmpty ? "agent-\(log.turns.count)" : uuid) + "#\(i)"
        }
        if let s = content as? String { addAgentText(s, id: textID(0), at: at); return }
        guard let blocks = content as? [[String: Any]] else { return }
        for (i, b) in blocks.enumerated() {
            switch b["type"] as? String {
            case "text":
                if let t = b["text"] as? String { addAgentText(t, id: textID(i), at: at) }
            case "thinking", "redacted_thinking":
                // Most thinking is stored as a signature only; the CLI still shows how long it took.
                let thought = (b["thinking"] as? String) ?? ""
                if Self.isNarration(text: thought, thinkingMs: thinkingMs, apiBlock: apiBlock) {
                    addAgentText(thought, id: textID(i), at: at)
                    continue
                }
                // Keyed by message and block like text, so the thought the chat stream showed live
                // is the same turn here: it settles in place instead of staying as a second row.
                let id = messageID != nil ? textID(i) : (uuid.isEmpty ? "thinking-\(log.turns.count)" : uuid) + "#\(i)"
                if let t = ReadableThinking.turn(id: id, text: (b["thinking"] as? String) ?? "", at: at,
                                                 seconds: thinkingMs.map { $0 / 1000 }) { log.append(t) }
            case "tool_use":
                guard let id = b["id"] as? String, !log.contains(id) else { continue }
                let name = (b["name"] as? String) ?? "tool"
                let input = (b["input"] as? [String: Any]) ?? [:]
                var call = ToolSummary.call(name: name, input: input)
                // A message to another agent: who it's for, and the message itself as the input.
                if name.hasSuffix("message_send"), let to = (input["to"] ?? input["peer"]) as? String {
                    call.peer = ReadablePeer(name: to, direction: .outgoing)
                    call.input = (input["body"] ?? input["message"] ?? input["text"]) as? String ?? call.input
                }
                log.append(ReadableTurn(id: id, kind: .tool, text: ToolSummary.line(name: name, input: input, result: nil),
                                        at: at, tool: name, call: call), pendingTool: true)
            default: break   // redacted thinking and anything unknown stay hidden
            }
        }
    }

    // MARK: Turn building

    private mutating func addOwner(_ raw: String, images: [ReadableImage], uuid: String, at: Date) {
        let text = Self.cleanOwnerText(raw)
        // A noise line (a slash command's output and the like) is dropped even with images.
        guard !text.isEmpty || (!images.isEmpty && raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else { return }
        log.append(ReadableTurn(id: uuid.isEmpty ? "owner-\(log.turns.count)" : uuid, kind: .owner, text: text, at: at,
                                images: images.isEmpty ? nil : images))
    }

    private mutating func addAgentText(_ raw: String, id: String, at: Date) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "(no content)" else { return }
        log.addAgentText(text, id: id, at: at)
    }

    private mutating func applyResult(_ block: [String: Any], extra: [String: Any]?, images: [ReadableImage]) {
        guard let id = block["tool_use_id"] as? String, log.contains(id) else { return }
        let isError = block["is_error"] as? Bool == true
        let output = Self.resultText(block["content"])
        let result = ToolSummary.Result(isError: isError, output: output)
        log.update(id, resolved: true) { turn in
            // Rebuild the line from the stored name; the input is gone, so only amend the suffix.
            turn.text = ToolSummary.amend(turn.text, tool: turn.tool ?? "", result: result)
            if result.failed {
                turn.failed = true
                let d = ToolSummary.detail(output)
                turn.detail = d.isEmpty ? nil : d
            }
            var call = turn.call ?? ReadableToolCall()
            ToolSummary.fill(&call, tool: turn.tool ?? "", output: output, extra: extra)
            turn.call = call
            if !images.isEmpty { turn.images = images }
        }
    }

    // MARK: Images

    /// The `index`th image of a transcript line, numbered as `feed` numbers them.
    static func image(in line: Data, index: Int) -> ReadableImageData? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let message = obj["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { return nil }
        var all: [[String: Any]] = []
        for b in blocks {
            switch b["type"] as? String {
            case "tool_result":
                all += ((b["content"] as? [[String: Any]]) ?? []).filter { $0["type"] as? String == "image" }
            case "image": all.append(b)
            default: break
            }
        }
        guard all.indices.contains(index), let source = all[index]["source"] as? [String: Any],
              let data = source["data"] as? String else { return nil }
        return ReadableImageData(mediaType: (source["media_type"] as? String) ?? "image/png", data: data)
    }

    /// Splits an image id into the line's offset and length and the image's number in it.
    static func imageLocation(_ id: String) -> (offset: UInt64, length: Int, index: Int)? { ReadableImageID.location(id) }

    /// Width and height from a PNG's or JPEG's header, read off the start of its base64.
    static func imageSize(base64: String) -> (Int, Int)? {
        if base64.hasPrefix("iVBORw0KGgo") {
            guard let head = Data(base64Encoded: String(base64.prefix(32))), head.count >= 24 else { return nil }
            let b = [UInt8](head)
            let w = b[16...19].reduce(0) { $0 << 8 | Int($1) }, h = b[20...23].reduce(0) { $0 << 8 | Int($1) }
            return w > 0 && h > 0 ? (w, h) : nil
        }
        guard base64.hasPrefix("/9j/"), let head = Data(base64Encoded: String(base64.prefix(87_380))) else { return nil }
        return jpegSize([UInt8](head))
    }

    /// Walks JPEG segments to the first start-of-frame marker.
    static func jpegSize(_ b: [UInt8]) -> (Int, Int)? {
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { return nil }
            let marker = b[i + 1]
            if marker == 0xFF { i += 1; continue }
            let len = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                let h = Int(b[i + 5]) << 8 | Int(b[i + 6]), w = Int(b[i + 7]) << 8 | Int(b[i + 8])
                return w > 0 && h > 0 ? (w, h) : nil
            }
            guard len >= 2 else { return nil }
            i += 2 + len
        }
        return nil
    }

    // MARK: Text helpers

    static func resultText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        }
        return ""
    }

    private static let noisePrefixes = ["<command-name>", "<command-message>", "<local-command-stdout>",
                                        "<local-command-stderr>", "<local-command-caveat>", "<system-reminder>",
                                        "Caveat: The messages below", "[Request interrupted"]

    static func cleanOwnerText(_ raw: String) -> String {
        var s = raw
        // Drop embedded system-reminder blocks.
        while let open = s.range(of: "<system-reminder>"), let close = s.range(of: "</system-reminder>", range: open.upperBound..<s.endIndex) {
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in noisePrefixes where s.hasPrefix(p) { return "" }
        return s
    }
}

/// One-line descriptions of tool calls.
enum ToolSummary {
    struct Result {
        var isError: Bool
        var output: String
        /// A Bash result can fail without `is_error`; the CLI prefixes "Exit code N".
        var failed: Bool { isError || output.hasPrefix("Exit code ") && !output.hasPrefix("Exit code 0") }
    }

    static func line(name: String, input: [String: Any], result: Result?) -> String {
        var s: String
        switch name {
        case "Edit":
            let path = shortPath(input["file_path"] as? String)
            let add = lineCount(input["new_string"] as? String), del = lineCount(input["old_string"] as? String)
            s = "Edited \(path) +\(add) -\(del)"
        case "MultiEdit":
            let edits = (input["edits"] as? [[String: Any]]) ?? []
            let add = edits.reduce(0) { $0 + lineCount($1["new_string"] as? String) }
            let del = edits.reduce(0) { $0 + lineCount($1["old_string"] as? String) }
            s = "Edited \(shortPath(input["file_path"] as? String)) +\(add) -\(del)"
        case "Write":
            s = "Edited \(shortPath(input["file_path"] as? String)) +\(lineCount(input["content"] as? String)) -0"
        case "NotebookEdit":
            s = "Edited \(shortPath(input["notebook_path"] as? String))"
        case "Read":
            s = "Read \(shortPath(input["file_path"] as? String))"
        case "Bash":
            let cmd = ((input["command"] as? String) ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let trimmed = cmd.trimmingCharacters(in: .whitespaces)
            s = "Ran " + (trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed)
        case "Grep", "Glob":
            let p = (input["pattern"] as? String) ?? (input["path"] as? String) ?? ""
            s = "Searched \(p.count > 60 ? String(p.prefix(60)) + "…" : p)"
        case "WebFetch", "WebSearch":
            s = "Searched the web"
        case "Task", "Agent":
            let d = (input["description"] as? String) ?? ""
            s = d.isEmpty ? "Ran a subagent" : "Ran a subagent: \(d)"
        case "TodoWrite":
            s = "Updated the plan"
        case "AskUserQuestion":
            let first = ((input["questions"] as? [[String: Any]]) ?? []).first
            let q = ((first?["question"] as? String) ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            s = q.isEmpty ? "Asked you a question" : "Asked: " + (q.count > 80 ? String(q.prefix(80)) + "…" : q)
        case "ExitPlanMode":
            s = "Proposed a plan"
        default:
            if name.hasPrefix("mcp__") {
                let parts = name.dropFirst(5).components(separatedBy: "__")
                s = parts.count >= 2 ? "Used \(parts[0]) \(parts[1...].joined(separator: " "))" : "Used \(name)"
            } else {
                s = "Used \(name)"
            }
        }
        if let result { s = amend(s, tool: name, result: result) }
        return s
    }

    /// Adds the outcome to a Bash line ("Ran swift build, failed"). Other tools only change on failure.
    static func amend(_ text: String, tool: String, result: Result) -> String {
        // Turning down a question or a plan is the owner's answer, not the tool failing.
        if tool == "AskUserQuestion" || tool == "ExitPlanMode" {
            guard result.failed else { return text }
            return text + (tool == "ExitPlanMode" ? ", not approved" : ", not answered")
        }
        guard tool == "Bash" else { return result.failed ? text + ", failed" : text }
        if result.failed { return text + ", failed" }
        let lower = text.lowercased()
        let verbs = ["build", "test", "lint", "check", "tsc", "make", "xcodebuild", "cargo", "compile"]
        return verbs.contains(where: { lower.contains($0) }) ? text + ", passed" : text
    }

    // MARK: Full calls

    // Generous enough that the Reader shows what the CLI shows when a step is expanded; the box
    // scrolls. The caps keep one huge log from bloating every page sent to the phone.
    static let maxInput = 8000
    static let maxOutputChars = 20_000
    static let maxOutputLines = 400
    static let maxPatchLines = 600
    static let maxPlan = 30_000

    /// What the call asked, before its result arrives.
    static func call(name: String, input: [String: Any]) -> ReadableToolCall {
        var c = ReadableToolCall()
        func str(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch name {
        case "Bash":
            c.input = str("command").map { cut($0, maxInput) }
            c.summary = str("description").map { cut($0, 200) }
        case "Read":
            c.path = str("file_path")
        case "Edit":
            c.path = str("file_path")
            c.patch = patch(old: str("old_string") ?? "", new: str("new_string") ?? "")
        case "MultiEdit":
            c.path = str("file_path")
            let edits = (input["edits"] as? [[String: Any]]) ?? []
            c.patch = capped(edits.flatMap { patch(old: ($0["old_string"] as? String) ?? "", new: ($0["new_string"] as? String) ?? "") })
        case "Write":
            c.path = str("file_path")
            c.patch = patch(old: "", new: str("content") ?? "")
        case "NotebookEdit":
            c.path = str("notebook_path")
        case "Grep", "Glob":
            let pattern = str("pattern") ?? ""
            c.input = str("path").map { "\(pattern)  in \($0)" } ?? pattern
        case "WebFetch":
            c.input = str("url")
        case "WebSearch":
            c.input = str("query")
        case "Task", "Agent":
            c.input = str("prompt").map { cut($0, maxInput) }
        case "TodoWrite":
            c.todos = ((input["todos"] as? [[String: Any]]) ?? []).compactMap { t in
                guard let text = (t["content"] as? String) ?? (t["subject"] as? String) else { return nil }
                return ReadableTodo(text: text, status: ReadableTodo.Status(rawValue: (t["status"] as? String) ?? "") ?? .pending)
            }
        case "AskUserQuestion":
            let qs = questions(input["questions"])
            if !qs.isEmpty {
                c.questions = qs
                // Plain text for readers that don't know `questions`.
                c.input = cut(qs.map { q in ([q.question] + q.options.map { "- " + $0.label }).joined(separator: "\n") }
                    .joined(separator: "\n\n"), maxInput)
            }
        case "ExitPlanMode":
            c.input = str("plan").map { cut($0, maxPlan) }
        default:
            // One "key: value" line per argument; nested values as compact JSON.
            let lines = input.keys.sorted().map { k -> String in
                let v = input[k]
                let text: String
                if let s = v as? String { text = s }
                else if let n = v as? NSNumber { text = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue }
                else if let v, JSONSerialization.isValidJSONObject(v),
                        let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) {
                    text = String(decoding: d, as: UTF8.self)
                } else { text = "null" }
                return "\(k): \(text)"
            }
            if !lines.isEmpty { c.input = cut(lines.joined(separator: "\n"), maxInput) }
        }
        return c
    }

    /// Adds the result: its text (a Read's file contents are left out, the file is there to open),
    /// Claude Code's own patch for edits, and the subagent a Task call started.
    static func fill(_ c: inout ReadableToolCall, tool: String, output: String, extra: [String: Any]?) {
        if tool != "Read" || output.hasPrefix("<tool_use_error>") {
            let plain = stripANSI(output).trimmingCharacters(in: .newlines)
            var lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
            var truncated = false
            if lines.count > maxOutputLines { lines = Array(lines.prefix(maxOutputLines)); truncated = true }
            var text = lines.joined(separator: "\n")
            if text.count > maxOutputChars { text = String(text.prefix(maxOutputChars)); truncated = true }
            c.output = text.isEmpty ? nil : text
            c.truncated = truncated ? true : nil
        }
        if tool == "AskUserQuestion", var qs = c.questions {
            let answers = (extra?["answers"] as? [String: Any]) ?? [:]
            let parsed = answerPairs(output)
            for i in qs.indices {
                let a = (answers[qs[i].question] as? String) ?? (answers[qs[i].question] as? [String]).map { $0.joined(separator: ", ") }
                    ?? parsed[qs[i].question]
                if let a, !a.isEmpty { qs[i].answer = a }
            }
            c.questions = qs
        }
        guard let extra else { return }
        if let hunks = extra["structuredPatch"] as? [[String: Any]], !hunks.isEmpty {
            let parsed = hunks.compactMap { h -> ReadablePatchHunk? in
                guard let lines = h["lines"] as? [String] else { return nil }
                return ReadablePatchHunk(oldStart: (h["oldStart"] as? Int) ?? 0, newStart: (h["newStart"] as? Int) ?? 0, lines: lines)
            }
            if !parsed.isEmpty { c.patch = capped(parsed) }
        }
        if (tool == "Task" || tool == "Agent"), let id = extra["agentId"] as? String, !id.isEmpty { c.subagentID = id }
    }

    /// AskUserQuestion's `questions` input.
    static func questions(_ raw: Any?) -> [ReadableQuestion] {
        ((raw as? [[String: Any]]) ?? []).compactMap { q in
            guard let text = q["question"] as? String, !text.isEmpty else { return nil }
            let options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> ReadableQuestion.Option? in
                guard let label = o["label"] as? String else { return nil }
                return ReadableQuestion.Option(label: label, description: (o["description"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
            return ReadableQuestion(question: text, header: (q["header"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                    options: options, multiSelect: q["multiSelect"] as? Bool)
        }
    }

    /// `"question"="answer"` pairs from AskUserQuestion's result text, for when the structured result
    /// is missing (a hook's payload, an older CLI).
    static func answerPairs(_ output: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let re = try? NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)"="((?:[^"\\]|\\.)*)""#, options: [.dotMatchesLineSeparators]) else { return out }
        let ns = output as NSString
        for m in re.matches(in: output, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges == 3 {
            out[ns.substring(with: m.range(at: 1))] = ns.substring(with: m.range(at: 2))
        }
        return out
    }

    /// A line diff of `old` against `new` in hunks with three lines of context. Line numbers are
    /// relative to the snippet (1-based) until Claude Code's own patch replaces them.
    static func patch(old: String, new: String) -> [ReadablePatchHunk] {
        func split(_ s: String) -> [Substring] {
            guard !s.isEmpty else { return [] }
            var l = s.split(separator: "\n", omittingEmptySubsequences: false)
            if s.hasSuffix("\n") { l.removeLast() }
            return l
        }
        let a = split(old), b = split(new)
        // Huge inputs: skip the diff and show everything as changed.
        let diff = a.count * b.count > 4_000_000 ? nil : b.difference(from: a)
        var removed = Set<Int>(), inserted = Set<Int>()
        if let diff {
            for change in diff {
                switch change {
                case .remove(let o, _, _): removed.insert(o)
                case .insert(let o, _, _): inserted.insert(o)
                }
            }
        } else { removed = Set(a.indices); inserted = Set(b.indices) }
        var ops: [(String, Int, Int)] = []   // line, old line number, new line number
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) { ops.append(("-" + a[i], i + 1, j + 1)); i += 1 }
            else if j < b.count, inserted.contains(j) { ops.append(("+" + b[j], i + 1, j + 1)); j += 1 }
            else if i < a.count, j < b.count { ops.append((" " + a[i], i + 1, j + 1)); i += 1; j += 1 }
            else { break }
        }
        let changed = ops.indices.filter { !ops[$0].0.hasPrefix(" ") }
        guard !changed.isEmpty else { return [] }
        var hunks: [ReadablePatchHunk] = []
        var start = max(0, changed[0] - 3), end = min(ops.count - 1, changed[0] + 3)
        func close() {
            hunks.append(ReadablePatchHunk(oldStart: ops[start].1, newStart: ops[start].2, lines: ops[start...end].map(\.0)))
        }
        for k in changed.dropFirst() {
            if k - 3 <= end + 1 { end = min(ops.count - 1, k + 3) }
            else { close(); start = max(0, k - 3); end = min(ops.count - 1, k + 3) }
        }
        close()
        return capped(hunks)
    }

    /// At most `maxPatchLines` lines in all; the last hunk kept is cut short.
    static func capped(_ hunks: [ReadablePatchHunk]) -> [ReadablePatchHunk] {
        var left = maxPatchLines
        var out: [ReadablePatchHunk] = []
        for var h in hunks {
            guard left > 0 else { break }
            if h.lines.count > left { h.lines = Array(h.lines.prefix(left)) }
            left -= h.lines.count
            out.append(h)
        }
        return out
    }

    static func cut(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

    static func detail(_ output: String) -> String {
        let plain = stripANSI(output).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false).prefix(6).joined(separator: "\n")
        return lines.count > 400 ? String(lines.prefix(400)) + "…" : lines
    }

    static func stripANSI(_ s: String) -> String {
        guard s.contains("\u{1B}") else { return s }
        return s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }

    /// Last two path components.
    static func shortPath(_ p: String?) -> String {
        guard let p, !p.isEmpty else { return "file" }
        let parts = p.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }

    static func lineCount(_ s: String?) -> Int {
        guard let s, !s.isEmpty else { return 0 }
        var n = s.split(separator: "\n", omittingEmptySubsequences: false).count
        if s.hasSuffix("\n") { n -= 1 }
        return n
    }
}

/// The shared reader of agent-to-agent text (JoinerProtocol).
typealias PeerText = ReadablePeerText
