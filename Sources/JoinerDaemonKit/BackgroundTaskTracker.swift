import Foundation
import JoinerProtocol

// Background work a chat agent started, read from Claude's stream-json output (Claude Code 2.1.3xx).
// Shapes, read loosely since none is a documented contract:
//   - start: an `assistant` line's `tool_use` block, Bash (or Agent/Task) with `input.run_in_background`
//     true; or a Bash result that says it was moved to the background (a timeout, Ctrl-B);
//   - id and output file: the `tool_result` text, "Command running in background with ID: <id>. Output is
//     being written to: <path>" (or "(ID: <id>) ... Output is being written to: <path>", "agentId: <id>",
//     "output_file: <path>"), and the user line's `tool_use_result` (`backgroundTaskId`, `outputFilePath`);
//   - end: a `<task-notification>` (task-id, tool-use-id, output-file, status, summary) in a user line, a
//     `system` line with subtype `task_notification` (task_id, tool_use_id, status, output_file, summary),
//     a KillShell / TaskStop call naming it, or `background_tasks_changed` (the full set of live tasks)
//     no longer listing it. The daemon ends what is left when the process exits.

/// A background task with the daemon-side facts clients don't get (where its output goes).
public struct TrackedBackgroundTask: Sendable, Equatable {
    public var task: SessionBackgroundTask
    /// The output file the agent reported. Only the daemon reads it (`.backgroundTaskOutput`).
    public var outputPath: String?

    public init(task: SessionBackgroundTask, outputPath: String? = nil) {
        self.task = task; self.outputPath = outputPath
    }
}

struct BackgroundTaskTracker {
    private(set) var tasks: [TrackedBackgroundTask] = []
    /// Set when `tasks` changed; `take()` clears it.
    private var dirty = false
    /// Foreground shell calls still waiting for their result, which may say they moved to the background.
    private var shellCalls: [String: (command: String?, description: String?, at: Date)] = [:]
    private var shellCallOrder: [String] = []

    static let shellTools: Set<String> = ["Bash", "PowerShell"]
    static let agentTools: Set<String> = ["Agent", "Task"]
    static let stopTools: Set<String> = ["KillShell", "KillBash", "TaskStop"]
    /// Tasks kept per process; the oldest ended ones go first.
    static let maxTasks = 50
    static let maxTitle = 200

    /// The whole list when it changed since the last call, else nil.
    mutating func take() -> [TrackedBackgroundTask]? {
        guard dirty else { return nil }
        dirty = false
        return tasks
    }

    /// One parsed stream-json line.
    mutating func apply(_ obj: [String: Any], now: Date) {
        switch obj["type"] as? String {
        case "assistant":
            // A subagent's own calls (`parent_tool_use_id` set) report to the subagent, not the session.
            guard obj["parent_tool_use_id"] is NSNull || obj["parent_tool_use_id"] == nil,
                  let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
            for block in content where block["type"] as? String == "tool_use" { toolUse(block, now: now) }
        case "user":
            userLine(obj, now: now)
        case "system":
            systemLine(obj, now: now)
        default:
            return
        }
    }

    /// The process ended: whatever still runs went with it.
    mutating func endAllRunning(now: Date) {
        for i in tasks.indices where tasks[i].task.isRunning { end(i, status: .ended, now: now) }
    }

    // MARK: Lines

    private mutating func toolUse(_ block: [String: Any], now: Date) {
        guard let id = block["id"] as? String, let name = block["name"] as? String else { return }
        let input = block["input"] as? [String: Any] ?? [:]
        let background = Self.flag(input["run_in_background"])
        let description = Self.oneLine(input["description"] as? String)
        if Self.shellTools.contains(name) {
            let command = (input["command"] as? String).map { String($0.prefix(4000)) }
            if background {
                start(id: id, kind: .shell, title: description ?? Self.oneLine(command) ?? name, command: command, now: now)
            } else {
                shellCalls[id] = (command, description, now)
                shellCallOrder.append(id)
                if shellCallOrder.count > 32 { shellCalls[shellCallOrder.removeFirst()] = nil }
            }
        } else if Self.agentTools.contains(name), background {
            let title = description ?? Self.oneLine(input["prompt"] as? String) ?? "Background agent"
            start(id: id, kind: .agent, title: title, command: nil, now: now)
        } else if Self.stopTools.contains(name) {
            let target = ["shell_id", "task_id", "bash_id", "id"].lazy.compactMap { input[$0] as? String }.first
            if let target, let i = index(taskID: target, toolUseID: target), tasks[i].task.isRunning {
                end(i, status: .killed, now: now)
            }
        }
    }

    private mutating func userLine(_ obj: [String: Any], now: Date) {
        let message = obj["message"] as? [String: Any]
        let structured = obj["tool_use_result"] as? [String: Any] ?? obj["toolUseResult"] as? [String: Any]
        if let text = message?["content"] as? String {
            notices(in: text, now: now)
            return
        }
        guard let content = message?["content"] as? [[String: Any]] else { return }
        for block in content {
            switch block["type"] as? String {
            case "tool_result":
                guard let useID = block["tool_use_id"] as? String else { continue }
                let text = Self.text(block["content"])
                toolResult(useID, text: text, isError: Self.flag(block["is_error"]),
                           structured: content.count == 1 ? structured : nil, now: now)
            case "text":
                notices(in: (block["text"] as? String) ?? "", now: now)
            default:
                continue
            }
        }
    }

    private mutating func toolResult(_ useID: String, text: String, isError: Bool, structured: [String: Any]?, now: Date) {
        let reportedID = (structured.flatMap { s in ["backgroundTaskId", "background_task_id", "agentId", "agent_id", "taskId", "task_id"]
            .lazy.compactMap { s[$0] as? String }.first }) ?? Self.reportedID(in: text)
        let reportedPath = (structured.flatMap { s in ["outputFilePath", "output_file", "outputFile"]
            .lazy.compactMap { s[$0] as? String }.first }) ?? Self.reportedPath(in: text)
        if let i = index(taskID: nil, toolUseID: useID) {
            // Refused or failed to start: it never ran.
            if isError, reportedID == nil, tasks[i].task.isRunning {
                tasks.remove(at: i); dirty = true
                return
            }
            if let reportedID, tasks[i].task.taskID != reportedID { tasks[i].task.taskID = reportedID; dirty = true }
            if let reportedPath { setPath(i, reportedPath) }
            return
        }
        // A foreground command that went to the background (its timeout, or Ctrl-B).
        guard let call = shellCalls.removeValue(forKey: useID) else { return }
        shellCallOrder.removeAll { $0 == useID }
        guard !isError, let reportedID, Self.movedToBackground(text) || structured?["backgroundTaskId"] != nil else { return }
        start(id: useID, kind: .shell, title: call.description ?? Self.oneLine(call.command) ?? "Shell command",
              command: call.command, now: call.at)
        if let i = index(taskID: nil, toolUseID: useID) {
            tasks[i].task.taskID = reportedID
            if let reportedPath { setPath(i, reportedPath) }
        }
    }

    private mutating func systemLine(_ obj: [String: Any], now: Date) {
        let subtype = obj["subtype"] as? String ?? ""
        let taskID = obj["task_id"] as? String
        let useID = obj["tool_use_id"] as? String
        switch subtype {
        case "task_started":
            // Foreground subagents report here too: only a task already known, or a shell, is listed.
            guard taskID != nil || useID != nil else { return }
            if let i = index(taskID: taskID, toolUseID: useID) {
                if let taskID, tasks[i].task.taskID == nil { tasks[i].task.taskID = taskID; dirty = true }
            } else if let type = obj["task_type"] as? String, type.contains("bash") || type.contains("shell") {
                let title = Self.oneLine(obj["description"] as? String) ?? "Background task"
                start(id: useID ?? taskID ?? UUID().uuidString, kind: .shell, title: title, command: nil, now: now)
                if let taskID, let i = index(taskID: nil, toolUseID: useID ?? taskID) { tasks[i].task.taskID = taskID }
            }
            if let path = obj["output_file"] as? String, let i = index(taskID: taskID, toolUseID: useID) { setPath(i, path) }
        case "task_notification":
            notice(taskID: taskID, toolUseID: useID, status: obj["status"] as? String, summary: obj["summary"] as? String,
                   outputFile: obj["output_file"] as? String, now: now)
        case "task_updated":
            let patch = obj["patch"] as? [String: Any] ?? obj
            guard let status = patch["status"] as? String, status != "running", status != "pending" else { return }
            notice(taskID: taskID, toolUseID: useID, status: status, summary: nil, outputFile: nil, now: now)
        case "background_tasks_changed":
            guard let list = obj["tasks"] as? [[String: Any]] else { return }
            var live = Set<String>()
            for t in list {
                for k in ["task_id", "id", "tool_use_id"] { if let v = t[k] as? String { live.insert(v) } }
            }
            // A task with a known id that the agent no longer lists has ended, however it ended.
            for i in tasks.indices where tasks[i].task.isRunning {
                guard let tid = tasks[i].task.taskID, !live.contains(tid), !live.contains(tasks[i].task.id) else { continue }
                end(i, status: .ended, now: now)
            }
        default:
            return
        }
    }

    /// Every `<task-notification>` in a user line.
    private mutating func notices(in text: String, now: Date) {
        guard text.contains("<task-notification>") else { return }
        var rest = Substring(text)
        while let open = rest.range(of: "<task-notification>") {
            let after = rest[open.upperBound...]
            let close = after.range(of: "</task-notification>")
            let body = String(close.map { after[..<$0.lowerBound] } ?? after)
            notice(taskID: Self.tag("task-id", in: body), toolUseID: Self.tag("tool-use-id", in: body),
                   status: Self.tag("status", in: body), summary: Self.tag("summary", in: body).map(Self.unescape),
                   outputFile: Self.tag("output-file", in: body), now: now)
            guard let close else { break }
            rest = after[close.upperBound...]
        }
    }

    private mutating func notice(taskID: String?, toolUseID: String?, status raw: String?, summary: String?,
                                 outputFile: String?, now: Date) {
        guard let i = index(taskID: taskID, toolUseID: toolUseID) else { return }
        if let taskID, tasks[i].task.taskID == nil { tasks[i].task.taskID = taskID; dirty = true }
        if let outputFile { setPath(i, outputFile) }
        let line = Self.oneLine(summary)
        if let line, tasks[i].task.summary != line { tasks[i].task.summary = line; dirty = true }
        if let code = line.flatMap(Self.exitCode), tasks[i].task.exitCode != code { tasks[i].task.exitCode = code; dirty = true }
        guard let status = Self.status(raw) else { return }
        let current = tasks[i].task.status
        // A kill the agent asked for stays a kill; anything else learns how it ended.
        if current == .killed || (current != .running && current != .ended && status == .ended) { return }
        end(i, status: status, now: now)
    }

    // MARK: State

    private mutating func start(id: String, kind: BackgroundTaskKind, title: String, command: String?, now: Date) {
        guard index(taskID: nil, toolUseID: id) == nil else { return }
        tasks.append(TrackedBackgroundTask(task: SessionBackgroundTask(id: id, kind: kind, title: String(title.prefix(Self.maxTitle)),
                                                                command: command, startedAt: now)))
        if tasks.count > Self.maxTasks, let old = tasks.firstIndex(where: { !$0.task.isRunning }) { tasks.remove(at: old) }
        dirty = true
    }

    private mutating func end(_ i: Int, status: BackgroundTaskStatus, now: Date) {
        guard tasks[i].task.status != status else { return }
        tasks[i].task.status = status
        if tasks[i].task.endedAt == nil || status != .ended { tasks[i].task.endedAt = now }
        dirty = true
    }

    private mutating func setPath(_ i: Int, _ path: String) {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.hasPrefix("/"), tasks[i].outputPath != p else { return }
        tasks[i].outputPath = p
        tasks[i].task.hasOutput = true
        dirty = true
    }

    private func index(taskID: String?, toolUseID: String?) -> Int? {
        if let toolUseID, let i = tasks.lastIndex(where: { $0.task.id == toolUseID }) { return i }
        if let taskID, let i = tasks.lastIndex(where: { $0.task.taskID == taskID || $0.task.id == taskID }) { return i }
        return nil
    }

    // MARK: Text

    static func flag(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let s = v as? String { return s == "true" }
        return false
    }

    /// The text of a `tool_result` content (a string, or text blocks).
    static func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let blocks = v as? [[String: Any]] {
            return blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        }
        return ""
    }

    static func movedToBackground(_ text: String) -> Bool {
        text.contains("moved to the background") || text.contains("running in background") || text.contains("backgrounded")
    }

    /// The id a result reports: "with ID: x", "(ID: x)", "agentId: x", "task_id: x".
    static func reportedID(in text: String) -> String? {
        let head = text.prefix(2000)
        for marker in ["with ID: ", "(ID: ", "agentId: ", "task_id: ", "shell_id: "] {
            guard let r = head.range(of: marker) else { continue }
            let id = head[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            if !id.isEmpty { return String(id) }
        }
        return nil
    }

    /// The output file a result reports: "Output is being written to: <path>" or "output_file: <path>".
    static func reportedPath(in text: String) -> String? {
        let head = text.prefix(4000)
        for marker in ["Output is being written to: ", "output_file: ", "Output file: "] {
            guard let r = head.range(of: marker) else { continue }
            var path = String(head[r.upperBound...].prefix { !$0.isWhitespace })
            while let last = path.last, ".,;)".contains(last) { path.removeLast() }
            if path.hasPrefix("/") { return path }
        }
        return nil
    }

    static func status(_ raw: String?) -> BackgroundTaskStatus? {
        switch raw?.lowercased() {
        case "completed", "complete", "succeeded", "success", "done": .completed
        case "failed", "error", "errored": .failed
        case "killed", "stopped", "cancelled", "canceled", "aborted": .killed
        case nil, "", "running", "pending": nil
        default: .ended
        }
    }

    static func exitCode(_ summary: String) -> Int? {
        guard let r = summary.range(of: "exit code ") else { return nil }
        let rest = summary[r.upperBound...]
        let digits = rest.prefix { $0.isNumber || $0 == "-" }
        return Int(digits)
    }

    static func oneLine(_ s: String?) -> String? {
        guard let s else { return nil }
        let line = s.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return line.map { String($0.prefix(maxTitle)) }
    }

    static func tag(_ name: String, in s: String) -> String? {
        guard let open = s.range(of: "<\(name)>"),
              let close = s.range(of: "</\(name)>", range: open.upperBound..<s.endIndex) else { return nil }
        let v = s[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
