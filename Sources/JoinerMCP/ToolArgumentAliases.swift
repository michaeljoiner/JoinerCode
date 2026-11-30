import Foundation

/// Argument names agents reach for that a tool spells differently, and defaults for arguments agents
/// leave out. Deferred tools are often called before their schema is loaded, so `message_send` gets
/// `message` instead of `body` or `wait_for_resources` gets `{}`. Applied before validation, only when
/// the real name is missing.
enum ToolArgumentAliases {
    static let aliases: [String: [String: String]] = [
        "message_send": ["message": "body", "text": "body", "content": "body", "peer": "to", "recipient": "to"],
        "claim_files": ["paths": "patterns", "files": "patterns", "globs": "patterns", "pattern": "patterns"],
        "release_files": ["paths": "patterns", "files": "patterns", "globs": "patterns", "pattern": "patterns"],
        "task_get": ["task": "id", "taskId": "id", "task_id": "id", "number": "id"],
        "task_update": ["task": "id", "taskId": "id", "task_id": "id", "number": "id"],
        "task_claim": ["task": "id", "taskId": "id", "task_id": "id", "number": "id"],
        "task_complete": ["task": "id", "taskId": "id", "task_id": "id", "number": "id", "note": "summary"],
        "heavy_job_end": ["id": "jobId", "job": "jobId", "job_id": "jobId", "ticket": "jobId"],
        // Seen Nov 15: `description` lost the label (the slot showed as "manual heavy job" for 29 min) and
        // `expectedMinutes` lost the estimate the line's order and wait estimates use.
        "heavy_job_begin": ["description": "label", "name": "label", "title": "label", "job": "label", "command": "label",
                            "expectedMinutes": "expected_minutes", "expected": "expected_minutes", "minutes": "expected_minutes",
                            "estimate_minutes": "expected_minutes", "eta_minutes": "expected_minutes",
                            "timeout": "timeoutSeconds", "timeout_seconds": "timeoutSeconds", "wait_id": "waitId"],
        "wait_for_resources": ["timeout": "timeoutSeconds", "timeout_seconds": "timeoutSeconds", "wait_id": "waitId"],
    ]

    /// Integer arguments agents send as numeric strings ("3").
    static let numericStrings: Set<String> = ["expected_minutes", "timeoutSeconds"]

    static let defaults: [String: [String: JSONValue]] = [
        "wait_for_resources": ["kind": .string("heavy_job")],
        "heavy_job_begin": ["label": .string("manual heavy job")],
    ]

    static func apply(tool: String, to args: JSONValue) -> JSONValue {
        guard var obj = args.objectValue else { return args }
        for (alias, real) in aliases[tool] ?? [:] where obj[real] == nil || obj[real] == .null {
            guard let v = obj[alias], v != .null else { continue }
            // A single pattern given as a string still makes a list.
            obj[real] = real == "patterns" && v.stringValue != nil ? .array([v]) : v
            obj[alias] = nil
        }
        for (key, v) in defaults[tool] ?? [:] where obj[key] == nil || obj[key] == .null { obj[key] = v }
        for key in numericStrings {
            if let raw = obj[key]?.stringValue, let n = Int(raw.trimmingCharacters(in: .whitespaces)) { obj[key] = .int(n) }
        }
        // Task status as agents write it ("inProgress", "in-progress", "doing") in the schema's spelling, so
        // the enum check doesn't reject a status the board itself understands.
        if tool == "task_update" || tool == "task_list", let raw = obj["status"]?.stringValue {
            obj["status"] = .string(Self.taskStatus(raw))
        }
        // "Coordinator," or "kernel." written as a recipient.
        if tool == "message_send", let to = obj["to"]?.stringValue {
            obj["to"] = .string(to.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",;:."))))
        }
        return .object(obj)
    }

    static func taskStatus(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        switch s {
        case "inprogress", "in_progress", "doing", "working", "started", "active": return "in_progress"
        case "todo", "to_do", "open", "pending": return "pending"
        case "in_review", "review", "ready_for_review": return "review"
        case "done", "complete", "completed", "closed", "finished": return "done"
        default: return raw
        }
    }
}
