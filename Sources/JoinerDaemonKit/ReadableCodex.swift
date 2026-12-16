import Foundation
import JoinerProtocol

/// Builds `ReadableTurn`s from a Codex rollout file (`$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*-<id>.jsonl`),
/// the same turns the Claude parser makes, so the Reader and the phone render both alike.
///
/// Each line is `{"timestamp", "type", "payload"}`. Owner messages come from `event_msg` /
/// `user_message` (what was typed, without the context Codex injects); agent text, reasoning
/// summaries and tool calls from `response_item`. Tool calls are named like Claude Code's
/// (`Bash`, `Edit`, `TodoWrite`, `Read`, `WebSearch`) so icons, summaries and plan cards match.
struct CodexTurnParser: ReadableTranscriptParser {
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
    mutating func reset() { self = CodexTurnParser() }

    mutating func feed(line: Data, offset: UInt64? = nil) {
        log.lineOffset = offset
        guard !line.isEmpty, let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String, let payload = obj["payload"] as? [String: Any],
              let kind = payload["type"] as? String else { return }
        let at = (obj["timestamp"] as? String).flatMap { dates.date(from: $0) ?? datesPlain.date(from: $0) } ?? Date()
        // Lines carry no ids; the offset is stable because the file only grows.
        let lineID = offset.map { "x\($0)" }
        var images = Images(prefix: offset.map { "\($0)-\(line.count)-" })
        switch (type, kind) {
        case ("event_msg", "user_message"):
            let text = ((payload["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let pics = ((payload["images"] as? [String]) ?? []).compactMap { images.take($0) }
            guard !text.isEmpty || !pics.isEmpty else { return }
            log.append(ReadableTurn(id: lineID ?? "owner-\(log.turns.count)", kind: .owner, text: text, at: at,
                                    images: pics.isEmpty ? nil : pics))
        case ("response_item", "message"):
            guard payload["role"] as? String == "assistant" else { return }
            let text = Self.texts(payload["content"], type: "output_text").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            log.addAgentText(text, id: lineID ?? "agent-\(log.turns.count)", at: at)
        case ("response_item", "reasoning"):
            var text = Self.texts(payload["summary"], type: "summary_text")
            if text.isEmpty { text = Self.texts(payload["content"], type: "reasoning_text") }
            if let t = ReadableThinking.turn(id: lineID ?? "thinking-\(log.turns.count)", text: text, at: at) { log.append(t) }
        case ("response_item", "function_call"):
            guard let id = payload["call_id"] as? String else { return }
            let name = (payload["name"] as? String) ?? "tool"
            let args = (payload["arguments"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any] ?? [:]
            addCall(id: id, name: name, args: args, at: at)
        case ("response_item", "custom_tool_call"):
            guard let id = payload["call_id"] as? String else { return }
            let name = (payload["name"] as? String) ?? "tool"
            addCall(id: id, name: name, args: ["input": (payload["input"] as? String) ?? ""], at: at)
        case ("response_item", "local_shell_call"):
            guard let id = (payload["call_id"] as? String) ?? (payload["id"] as? String) else { return }
            let action = payload["action"] as? [String: Any] ?? [:]
            addCall(id: id, name: "shell", args: ["command": action["command"] ?? [], "workdir": action["working_directory"] ?? ""], at: at)
        case ("response_item", "web_search_call"):
            let action = payload["action"] as? [String: Any] ?? [:]
            let query = (action["query"] as? String) ?? ""
            let id = (payload["id"] as? String) ?? lineID ?? "search-\(log.turns.count)"
            log.append(ReadableTurn(id: id, kind: .tool, text: ToolSummary.line(name: "WebSearch", input: [:], result: nil), at: at,
                                    tool: "WebSearch", call: ReadableToolCall(input: query.isEmpty ? nil : query)))
        case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
            guard let id = payload["call_id"] as? String, log.contains(id) else { return }
            var shots: [ReadableImage] = []
            if let items = payload["output"] as? [[String: Any]] {
                for i in items where i["type"] as? String == "input_image" {
                    if let img = (i["image_url"] as? String).flatMap({ images.take($0) }) { shots.append(img) }
                }
            }
            applyOutput(id: id, output: payload["output"], images: shots)
        default:
            break
        }
    }

    // MARK: Calls

    /// Codex's tools under the names the Reader knows.
    private mutating func addCall(id: String, name: String, args: [String: Any], at: Date) {
        guard !log.contains(id) else { return }
        var tool = name
        var call: ReadableToolCall
        var line: String
        switch name {
        case "shell", "shell_command", "exec_command", "container.exec", "local_shell":
            let command = Self.command(args)
            tool = "Bash"
            call = ToolSummary.call(name: "Bash", input: ["command": command])
            line = ToolSummary.line(name: "Bash", input: ["command": command], result: nil)
        case "write_stdin":
            tool = "Bash"
            let chars = (args["chars"] as? String) ?? ""
            call = ReadableToolCall(input: chars.isEmpty ? nil : ToolSummary.cut(chars, ToolSummary.maxInput))
            line = chars.isEmpty ? "Waited for a command" : "Sent input to a command"
        case "apply_patch":
            let patch = (args["input"] as? String) ?? (args["patch"] as? String) ?? ""
            let files = CodexPatch.parse(patch)
            tool = "Edit"
            let hunks = ToolSummary.capped(files.flatMap(\.hunks))
            call = ReadableToolCall(path: files.first?.path, patch: hunks.isEmpty ? nil : hunks)
            let add = files.reduce(0) { $0 + $1.added }, del = files.reduce(0) { $0 + $1.removed }
            let what = files.count == 1 ? ToolSummary.shortPath(files[0].path) : "\(files.count) files"
            line = "Edited \(what) +\(add) -\(del)"
        case "update_plan":
            tool = "TodoWrite"
            let plan = (args["plan"] as? [[String: Any]]) ?? []
            let todos = plan.map { ["content": ($0["step"] as? String) ?? "", "status": ($0["status"] as? String) ?? "pending"] }
            call = ToolSummary.call(name: "TodoWrite", input: ["todos": todos])
            line = ToolSummary.line(name: "TodoWrite", input: [:], result: nil)
        case "view_image":
            tool = "Read"
            let path = (args["path"] as? String) ?? ""
            call = ToolSummary.call(name: "Read", input: ["file_path": path])
            line = ToolSummary.line(name: "Read", input: ["file_path": path], result: nil)
        default:
            call = ToolSummary.call(name: name, input: args)
            line = ToolSummary.line(name: name, input: args, result: nil)
        }
        log.append(ReadableTurn(id: id, kind: .tool, text: line, at: at, tool: tool, call: call), pendingTool: true)
    }

    private mutating func applyOutput(id: String, output: Any?, images: [ReadableImage]) {
        let (text, exitCode) = Self.outputText(output)
        log.update(id, resolved: true) { turn in
            let tool = turn.tool ?? ""
            let failed = exitCode.map { $0 != 0 } ?? false
            let result = ToolSummary.Result(isError: failed, output: text)
            turn.text = ToolSummary.amend(turn.text, tool: tool, result: result)
            if failed {
                turn.failed = true
                let d = ToolSummary.detail(text)
                turn.detail = d.isEmpty ? nil : d
            }
            var call = turn.call ?? ReadableToolCall()
            // An edit's result is only "Success. Updated the following files"; the diff says more.
            if tool != "Edit" || failed { ToolSummary.fill(&call, tool: tool, output: text, extra: nil) }
            turn.call = call
            if !images.isEmpty { turn.images = images }
        }
    }

    // MARK: Helpers

    /// The command as one line: `["bash", "-lc", "ls"]` reads as `ls`.
    static func command(_ args: [String: Any]) -> String {
        if let s = (args["command"] as? String) ?? (args["cmd"] as? String) { return s }
        guard let argv = args["command"] as? [String], !argv.isEmpty else { return "" }
        if argv.count >= 3, ["bash", "zsh", "sh", "/bin/bash", "/bin/zsh", "/bin/sh"].contains(argv[0]),
           argv[1] == "-lc" || argv[1] == "-c" { return argv[2] }
        return argv.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
    }

    /// Output text and exit code. Codex writes either plain text ("Exit code: 1\nWall time: ...\nOutput:\n..."),
    /// a JSON string `{"output", "metadata": {"exit_code"}}`, or a list of content items.
    static func outputText(_ raw: Any?) -> (String, Int?) {
        if let items = raw as? [[String: Any]] {
            return (items.compactMap { $0["type"] as? String == "input_text" ? $0["text"] as? String : nil }.joined(separator: "\n"), nil)
        }
        if let obj = raw as? [String: Any] { return outputText(obj["content"] ?? obj["output"]) }
        guard let s = raw as? String else { return ("", nil) }
        if s.hasPrefix("{"), let obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
           let out = obj["output"] as? String {
            return (out, (obj["metadata"] as? [String: Any])?["exit_code"] as? Int)
        }
        if s.hasPrefix("Exit code: ") {
            let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            let code = Int(lines[0].dropFirst("Exit code: ".count).trimmingCharacters(in: .whitespaces))
            if let o = lines.firstIndex(where: { $0 == "Output:" }) {
                return (lines[(o + 1)...].joined(separator: "\n"), code)
            }
            return (s, code)
        }
        return (s, nil)
    }

    static func texts(_ raw: Any?, type: String) -> String {
        ((raw as? [[String: Any]]) ?? []).compactMap { b in
            let t = b["type"] as? String
            return t == type || t == "text" ? b["text"] as? String : nil
        }.joined(separator: "\n\n")
    }

    /// Numbers a line's images in the order `image(in:index:)` walks them.
    struct Images {
        let prefix: String?
        var next = 0
        mutating func take(_ dataURL: String) -> ReadableImage? {
            defer { next += 1 }
            guard let prefix, let d = ReadableImageID.dataURL(dataURL) else { return nil }
            let size = ClaudeTurnParser.imageSize(base64: d.base64)
            return ReadableImage(id: prefix + String(next), mediaType: d.mediaType, width: size?.0, height: size?.1)
        }
    }

    static func image(in line: Data, index: Int) -> ReadableImageData? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return nil }
        var urls: [String] = []
        switch payload["type"] as? String {
        case "user_message": urls = (payload["images"] as? [String]) ?? []
        case "function_call_output", "custom_tool_call_output":
            urls = ((payload["output"] as? [[String: Any]]) ?? []).compactMap {
                $0["type"] as? String == "input_image" ? $0["image_url"] as? String : nil
            }
        default: break
        }
        guard urls.indices.contains(index), let d = ReadableImageID.dataURL(urls[index]) else { return nil }
        return ReadableImageData(mediaType: d.mediaType, data: d.base64)
    }
}

/// Codex's patch format: `*** Begin Patch`, then per file `*** Update File: p` (optionally
/// `*** Move to: q`), `*** Add File: p` or `*** Delete File: p`, hunks opened by `@@`, lines
/// prefixed " ", "-" or "+". Line numbers aren't in it, so hunks start at 0 (unknown).
enum CodexPatch {
    struct File {
        var path: String
        var hunks: [ReadablePatchHunk] = []
        var added: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.hasPrefix("+") }.count } }
        var removed: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.hasPrefix("-") }.count } }
    }

    static func parse(_ text: String) -> [File] {
        var files: [File] = []
        var lines: [String] = []
        func closeHunk() {
            if !lines.isEmpty, !files.isEmpty { files[files.count - 1].hunks.append(ReadablePatchHunk(oldStart: 0, newStart: 0, lines: lines)) }
            lines = []
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = String(raw)
            if l.hasPrefix("*** ") {
                closeHunk()
                for marker in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where l.hasPrefix(marker) {
                    files.append(File(path: String(l.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)))
                }
                if l.hasPrefix("*** Move to: "), !files.isEmpty {
                    files[files.count - 1].path = String(l.dropFirst("*** Move to: ".count)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            if l.hasPrefix("@@") { closeHunk(); continue }
            guard !files.isEmpty, let f = l.first, f == "+" || f == "-" || f == " " else { continue }
            lines.append(l)
        }
        closeHunk()
        return files
    }
}

extension Daemon {
    /// Codex keeps each conversation in `<home>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl`.
    /// Newest days are searched first.
    public static func codexRolloutPath(home: String?, conversationID: String) -> String? {
        let safe = conversationID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !safe.isEmpty, safe == conversationID else { return nil }
        let base = NSString(string: home ?? "~/.codex").expandingTildeInPath + "/sessions"
        let fm = FileManager.default
        func dirs(_ p: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: p)) ?? []).filter { $0.allSatisfy(\.isNumber) }.sorted(by: >)
        }
        let suffix = "-\(safe).jsonl"
        for y in dirs(base) {
            for m in dirs("\(base)/\(y)") {
                for d in dirs("\(base)/\(y)/\(m)") {
                    let day = "\(base)/\(y)/\(m)/\(d)"
                    if let f = ((try? fm.contentsOfDirectory(atPath: day)) ?? []).first(where: { $0.hasPrefix("rollout-") && $0.hasSuffix(suffix) }) {
                        return "\(day)/\(f)"
                    }
                }
            }
        }
        return nil
    }
}
