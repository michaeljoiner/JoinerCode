import Foundation

// Transcript browser: past conversations of a project across harnesses (Claude Code, Codex, OpenCode,
// Antigravity, Pi), read from each harness's own storage by the daemon. Read-only; resuming or
// forking one starts a new session.

/// One past conversation. Reply element of `Command.listTranscripts`.
public struct TranscriptSummary: Codable, Sendable, Hashable, Identifiable {
    /// Stable handle for `.transcriptTurns` and `.openTranscript` ("<harness>:<conversation id>").
    public var id: String
    public var harnessID: HarnessID
    /// The account whose config dir holds it, when it is not the harness default.
    public var accountID: AccountID?
    /// The harness's own conversation id (what `--resume` takes).
    public var conversationID: String
    public var title: String
    /// Folder the conversation ran in.
    public var cwd: String?
    public var startedAt: Date?
    public var updatedAt: Date
    public var messageCount: Int?
    /// Where a search matched (a short excerpt), when the list was filtered by a query.
    public var snippet: String?
    /// The harness can resume it in a new session.
    public var canResume: Bool
    /// A live tab already on this conversation.
    public var sessionID: SessionID?

    public init(id: String, harnessID: HarnessID, accountID: AccountID? = nil, conversationID: String, title: String,
                cwd: String? = nil, startedAt: Date? = nil, updatedAt: Date, messageCount: Int? = nil,
                snippet: String? = nil, canResume: Bool, sessionID: SessionID? = nil) {
        self.id = id; self.harnessID = harnessID; self.accountID = accountID; self.conversationID = conversationID
        self.title = title; self.cwd = cwd; self.startedAt = startedAt; self.updatedAt = updatedAt
        self.messageCount = messageCount; self.snippet = snippet; self.canResume = canResume; self.sessionID = sessionID
    }
}

/// A point a conversation can be rewound to (Claude Code: a prompt you sent, with file checkpoints).
public struct TranscriptCheckpoint: Codable, Sendable, Hashable, Identifiable {
    /// The harness's message id (Claude: the user message uuid).
    public var id: String
    public var text: String
    public var at: Date
    /// Claude kept file snapshots for this prompt, so files can be restored too.
    public var hasFileSnapshot: Bool

    public init(id: String, text: String, at: Date, hasFileSnapshot: Bool) {
        self.id = id; self.text = text; self.at = at; self.hasFileSnapshot = hasFileSnapshot
    }
}
