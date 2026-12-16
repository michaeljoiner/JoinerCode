import Foundation

/// Where a background task stands.
public enum BackgroundTaskStatus: String, Codable, Sendable, CaseIterable {
    case running
    case completed
    case failed
    /// Stopped by the agent (KillShell, TaskStop) or the owner.
    case killed
    /// Over, with no word on how: the agent's process ended, or it stopped listing the task.
    case ended

    /// A status this build doesn't know decodes as `.ended`, so a newer daemon never leaves a task spinning.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BackgroundTaskStatus(rawValue: raw) ?? .ended
    }
}

public enum BackgroundTaskKind: String, Codable, Sendable {
    /// A shell command (Bash with `run_in_background`, or one moved to the background).
    case shell
    /// A subagent running in the background.
    case agent
    case other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BackgroundTaskKind(rawValue: raw) ?? .other
    }
}

/// Work a chat agent started that goes on after its tool call returned: a background shell command or
/// subagent (`Session.backgroundTasks`). Ended tasks stay listed for a while with their result.
public struct SessionBackgroundTask: Codable, Sendable, Hashable, Identifiable {
    /// The tool call that started it, or the agent's task id when no call is known.
    public var id: String
    /// The agent's own id for it (the shell id the agent reports), when known.
    public var taskID: String?
    public var kind: BackgroundTaskKind
    /// One line: the call's description, else its command.
    public var title: String
    /// The command, for a shell task.
    public var command: String?
    public var status: BackgroundTaskStatus
    public var startedAt: Date
    public var endedAt: Date?
    public var exitCode: Int?
    /// What the agent was told when it ended, one line.
    public var summary: String?
    /// The daemon knows where its output goes: `.backgroundTaskOutput` can read it.
    public var hasOutput: Bool?

    public var isRunning: Bool { status == .running }

    public init(id: String, taskID: String? = nil, kind: BackgroundTaskKind = .shell, title: String, command: String? = nil,
                status: BackgroundTaskStatus = .running, startedAt: Date, endedAt: Date? = nil, exitCode: Int? = nil,
                summary: String? = nil, hasOutput: Bool? = nil) {
        self.id = id; self.taskID = taskID; self.kind = kind; self.title = title; self.command = command
        self.status = status; self.startedAt = startedAt; self.endedAt = endedAt; self.exitCode = exitCode
        self.summary = summary; self.hasOutput = hasOutput
    }
}

/// Reply payload of `Command.backgroundTaskOutput`: the end of a task's output file.
public struct BackgroundTaskOutput: Codable, Sendable, Hashable {
    public var taskID: String
    /// The last bytes of the file as text (UTF-8, damaged characters replaced). Empty when there is none yet.
    public var text: String
    /// The whole file's size in bytes.
    public var size: Int
    /// `text` starts partway through the file.
    public var truncated: Bool
    /// False when the daemon has no output file for the task (not reported, or gone).
    public var available: Bool

    public init(taskID: String, text: String, size: Int, truncated: Bool, available: Bool) {
        self.taskID = taskID; self.text = text; self.size = size; self.truncated = truncated; self.available = available
    }

    /// The most a reply carries.
    public static let maxBytes = 64 * 1024
}
