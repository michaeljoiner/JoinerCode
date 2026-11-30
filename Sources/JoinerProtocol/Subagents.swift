import Foundation

// Subagents: the helper agents a session's harness spawns on its own (Claude Code's Task/Agent tool,
// OpenCode's task tool, ...). They run inside the parent's process with no terminal, so clients show
// them read-only: a list on the parent tab and each one's conversation as readable turns.

public struct Subagent: Codable, Sendable, Identifiable, Hashable {
    public enum State: String, Codable, Sendable { case running, done, failed }

    /// The harness's own id for the subagent ("a93a0aed647d8be4d", "ses_..."). Unique within the parent.
    public var id: String
    /// The JoinerCode session that spawned it (directly or through another subagent).
    public var sessionID: SessionID
    /// What it was asked to do, in a few words ("Research AI coding news").
    public var title: String
    /// Its type when the harness has types ("Explore", "general-purpose").
    public var kind: String?
    public var state: State
    public var startedAt: Date
    public var endedAt: Date?
    /// 1 for a subagent of the main agent, 2 for one spawned by a subagent, and so on.
    public var depth: Int
    /// The subagent that spawned this one, when `depth` > 1.
    public var parentID: String?
    /// The latest tool line ("Read Sources/Foo.swift"), so a running one shows what it's doing.
    public var activity: String?
    /// Tool calls so far.
    public var toolCount: Int
    /// False when the harness only reports that it exists (no conversation to show).
    public var hasTranscript: Bool

    public init(id: String, sessionID: SessionID, title: String, kind: String? = nil, state: State = .running,
                startedAt: Date = .now, endedAt: Date? = nil, depth: Int = 1, parentID: String? = nil,
                activity: String? = nil, toolCount: Int = 0, hasTranscript: Bool = true) {
        self.id = id; self.sessionID = sessionID; self.title = title; self.kind = kind; self.state = state
        self.startedAt = startedAt; self.endedAt = endedAt; self.depth = depth; self.parentID = parentID
        self.activity = activity; self.toolCount = toolCount; self.hasTranscript = hasTranscript
    }

    public var isRunning: Bool { state == .running }
}

/// What a harness's event stream says about one of its subagents (Mac only plumbing between the
/// harness parsers and the daemon; never sent on the wire).
public enum SubagentSignal: Sendable, Equatable {
    case started(id: String, title: String, kind: String?, parentID: String?, at: Date)
    /// A tool call started or finished inside the subagent.
    case activity(id: String, line: String, callID: String?)
    case finished(id: String, failed: Bool)
    /// Its transcript grew (clients viewing it refetch).
    case turnsChanged(id: String)
}
