import Foundation
import JoinerProtocol

/// Builds `ReadableTurn`s from Pi's session JSONL (`--session <sessionDir>/pi-session.jsonl`), the
/// same turns the Claude parser makes.
///
/// Format (pi-mono `docs/session-format.md` and `message-types.md`, session version 3, read
/// 2026-10-29): a `session` header line, then entries `{type, id, parentId, timestamp}`. Entries of
/// type `message` carry an `AgentMessage`: `user` (string or text and image blocks), `assistant`
/// (`text`, `thinking`, `toolCall {id, name, arguments}`), `toolResult {toolCallId, toolName,
/// content, details, isError}`, `bashExecution` (a `!` command the owner ran). Images are
/// `{type: "image", data, mimeType}` with base64 data. Entries form a tree (`/tree` branches); this
/// reads them in file order, so an abandoned branch shows inline before the one that replaced it.
struct PiTurnParser: ReadableTranscriptParser {
    private(set) var log = ReadableTurnLog()
    private let dates: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private let datesPlain = ISO8601DateFormatter()

    init() {}

    var turns: [ReadableTurn] { log.turns }
    var revision: Int { log.revision }
    var toolCount: Int { log.toolCount }
    var lastToolLine: String? { log.lastToolLine }
    var firstOwnerText: String? { log.firstOwnerText }
    var endsWithAnswer: Bool { log.endsWithAnswer }

    func page(after: String?, limit: Int) -> ReadableTurnsPage { log.page(after: after, limit: limit) }
    mutating func reset() { self = PiTurnParser() }

    mutating func feed(line: Data, offset: UInt64? = nil) {
        log.lineOffset = offset
        guard !line.isEmpty, let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "message", let message = obj["message"] as? [String: Any],
              let role = message["role"] as? String else { return }
        let entryID = (obj["id"] as? String) ?? offset.map { "p\($0)" } ?? "pi-\(log.turns.count)"
        let at = Self.date(message["timestamp"]) ?? (obj["timestamp"] as? String).flatMap { dates.date(from: $0) ?? datesPlain.date(from: $0) } ?? Date()
        var images = Images(prefix: offset.map { "\($0)-\(line.count)-" })
        switch role {
        case "user":
            let content = message["content"]
            let text = (content as? String) ?? Self.texts(content)
            let pics = Self.blocks(content).compactMap { images.take($0) }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty || !pics.isEmpty else { return }
            log.append(ReadableTurn(id: entryID, kind: .owner, text: clean, at: at, images: pics.isEmpty ? nil : pics))
        case "assistant":
            for (i, b) in Self.blocks(message["content"]).enumerated() {
                switch b["type"] as? String {
                case "text":
                    let t = ((b["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { log.addAgentText(t, id: "\(entryID)#\(i)", at: at) }
                case "thinking":
                    guard b["redacted"] as? Bool != true else { continue }
                    if let t = ReadableThinking.turn(id: "\(entryID)#\(i)", text: (b["thinking"] as? String) ?? "", at: at) { log.append(t) }
                case "toolCall":
                    guard let id = b["id"] as? String, !log.contains(id) else { continue }
                    let name = (b["name"] as? String) ?? "tool"
                    let args = (b["arguments"] as? [String: Any]) ?? [:]
                    let (tool, input) = Self.claudeShape(name, args)
                    log.append(ReadableTurn(id: id, kind: .tool, text: ToolSummary.line(name: tool, input: input, result: nil),
                                            at: at, tool: tool, call: ToolSummary.call(name: tool, input: input)), pendingTool: true)
                default:
                    continue
                }
            }
            if message["stopReason"] as? String == "error", let err = message["errorMessage"] as? String, !err.isEmpty {
                log.append(ReadableTurn(id: entryID + "#error", kind: .tool, text: "The model returned an error", detail: ToolSummary.cut(err, 400),
                                        failed: true, at: at, tool: "Error"))
            }
        case "toolResult":
            guard let id = message["toolCallId"] as? String, log.contains(id) else { return }
            let content = message["content"]
            let output = Self.texts(content)
            let shots = Self.blocks(content).compactMap { images.take($0) }
            let isError = message["isError"] as? Bool == true
            let details = message["details"] as? [String: Any]
            log.update(id, resolved: true) { turn in
                let tool = turn.tool ?? ""
                let result = ToolSummary.Result(isError: isError, output: output)
                turn.text = ToolSummary.amend(turn.text, tool: tool, result: result)
                if result.failed {
                    turn.failed = true
                    let d = ToolSummary.detail(output)
                    turn.detail = d.isEmpty ? nil : d
                }
                var call = turn.call ?? ReadableToolCall()
                // An edit's result is only "Successfully replaced ..."; its unified patch says more.
                if !(tool == "Edit" || tool == "MultiEdit") || isError { ToolSummary.fill(&call, tool: tool, output: output, extra: nil) }
                if let patch = details?["patch"] as? String {
                    let hunks = CodexThreadItems.fileHunks(kind: "update", diff: patch)
                    if !hunks.isEmpty { call.patch = ToolSummary.capped(hunks) }
                }
                turn.call = call
                if !shots.isEmpty { turn.images = shots }
            }
        case "bashExecution":
            // A command the owner ran with `!`, not the model.
            let command = (message["command"] as? String) ?? ""
            let output = (message["output"] as? String) ?? ""
            let code = message["exitCode"] as? Int
            let failed = (code.map { $0 != 0 } ?? false) || message["cancelled"] as? Bool == true
            var call = ToolSummary.call(name: "Bash", input: ["command": command])
            ToolSummary.fill(&call, tool: "Bash", output: output, extra: nil)
            if message["truncated"] as? Bool == true { call.truncated = true }
            let line = ToolSummary.line(name: "Bash", input: ["command": command], result: .init(isError: failed, output: output))
            log.append(ReadableTurn(id: entryID, kind: .tool, text: line, detail: failed ? ToolSummary.detail(output) : nil,
                                    failed: failed, at: at, tool: "Bash", call: call))
        default:
            return   // system, custom, branch and compaction summaries
        }
    }

    // MARK: Tools

    /// Pi's built-in tools under Claude Code's names and argument keys, so summaries, icons and
    /// diffs work unchanged: bash, read, edit, write, grep, find, ls.
    static func claudeShape(_ name: String, _ args: [String: Any]) -> (String, [String: Any]) {
        let path = args["path"] as? String
        switch name {
        case "bash": return ("Bash", ["command": args["command"] ?? ""])
        case "read": return ("Read", ["file_path": path ?? ""])
        case "write": return ("Write", ["file_path": path ?? "", "content": args["content"] ?? ""])
        case "edit":
            var edits = (args["edits"] as? [[String: Any]]) ?? []
            if edits.isEmpty, args["oldText"] != nil { edits = [args] }
            let mapped = edits.map { ["old_string": $0["oldText"] ?? "", "new_string": $0["newText"] ?? ""] }
            if mapped.count == 1 { return ("Edit", ["file_path": path ?? "", "old_string": mapped[0]["old_string"] ?? "", "new_string": mapped[0]["new_string"] ?? ""]) }
            return ("MultiEdit", ["file_path": path ?? "", "edits": mapped])
        case "grep":
            var input: [String: Any] = ["pattern": args["pattern"] ?? ""]
            if let path { input["path"] = path }
            return ("Grep", input)
        case "find":
            var input: [String: Any] = ["pattern": args["pattern"] ?? ""]
            if let path { input["path"] = path }
            return ("Glob", input)
        default:
            return (name, args)
        }
    }

    // MARK: Helpers

    static func date(_ raw: Any?) -> Date? {
        guard let ms = (raw as? NSNumber)?.doubleValue, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func blocks(_ content: Any?) -> [[String: Any]] { (content as? [[String: Any]]) ?? [] }

    static func texts(_ content: Any?) -> String {
        if let s = content as? String { return s }
        return blocks(content).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
    }

    /// Numbers a line's images in the order `image(in:index:)` walks them.
    struct Images {
        let prefix: String?
        var next = 0
        mutating func take(_ block: [String: Any]) -> ReadableImage? {
            guard block["type"] as? String == "image" else { return nil }
            defer { next += 1 }
            guard let prefix, let data = block["data"] as? String else { return nil }
            let size = ClaudeTurnParser.imageSize(base64: data)
            return ReadableImage(id: prefix + String(next), mediaType: (block["mimeType"] as? String) ?? "image/png",
                                 width: size?.0, height: size?.1)
        }
    }

    static func image(in line: Data, index: Int) -> ReadableImageData? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let message = obj["message"] as? [String: Any] else { return nil }
        let images = blocks(message["content"]).filter { $0["type"] as? String == "image" }
        guard images.indices.contains(index), let data = images[index]["data"] as? String else { return nil }
        return ReadableImageData(mediaType: (images[index]["mimeType"] as? String) ?? "image/png", data: data)
    }
}
