import Foundation

// Reader v2 wire additions: chat driver capabilities, queued messages, interrupt, handoff, turn
// checkpoints, tournaments. Everything here is additive: optional fields, and enums that decode a
// value they don't know instead of throwing. Commands carrying these types need a daemon whose
// welcome lists `DaemonFeature.chatDriversV2`; an older daemon answers "malformed command" without
// the request id (see `Command` notes), so callers use a timeout.

/// What the chat driver behind a session can do. Mirrors the daemon's `DriverCapabilities`. A missing
/// key decodes as false, so a field added later never breaks an older reader of this struct.
public struct SessionDriverCapabilities: Codable, Sendable, Hashable {
    public var streaming: Bool
    public var thinking: Bool
    public var approvals: Bool
    public var questions: Bool
    public var planning: Bool
    public var subagents: Bool
    public var checkpoints: Bool
    public var interrupt: Bool
    public var resume: Bool
    public var steer: Bool
    /// Permission modes the agent can be switched between (`.setPermissionMode`). Nil or empty: none.
    public var permissionModes: [String]?
    /// The session can be handed to a terminal (`Command.handoffSession`).
    public var canHandoffToTerminal: Bool
    // The three below are written as true or left out, never false, so older lines stay byte-for-byte the
    // same. Test them with `== true`.
    /// The driver can compact the conversation on request.
    public var compact: Bool?
    /// The model and effort can be changed while the session runs (`Command.setSessionModel`).
    public var liveModel: Bool?
    /// Messages can carry images.
    public var images: Bool?

    public init(streaming: Bool = false, thinking: Bool = false, approvals: Bool = false, questions: Bool = false,
                planning: Bool = false, subagents: Bool = false, checkpoints: Bool = false, interrupt: Bool = false,
                resume: Bool = false, steer: Bool = false, canHandoffToTerminal: Bool = false,
                permissionModes: [String]? = nil, compact: Bool? = nil, liveModel: Bool? = nil, images: Bool? = nil) {
        self.permissionModes = permissionModes
        self.compact = compact == true ? true : nil
        self.liveModel = liveModel == true ? true : nil
        self.images = images == true ? true : nil
        self.streaming = streaming; self.thinking = thinking; self.approvals = approvals
        self.questions = questions; self.planning = planning; self.subagents = subagents
        self.checkpoints = checkpoints; self.interrupt = interrupt; self.resume = resume
        self.steer = steer; self.canHandoffToTerminal = canHandoffToTerminal
    }

    private enum CodingKeys: String, CodingKey {
        case streaming, thinking, approvals, questions, planning, subagents, checkpoints, interrupt, resume
        case steer, canHandoffToTerminal, permissionModes, compact, liveModel, images
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func flag(_ k: CodingKeys) -> Bool { (try? c.decodeIfPresent(Bool.self, forKey: k)) ?? false }
        streaming = flag(.streaming); thinking = flag(.thinking); approvals = flag(.approvals)
        questions = flag(.questions); planning = flag(.planning); subagents = flag(.subagents)
        checkpoints = flag(.checkpoints); interrupt = flag(.interrupt); resume = flag(.resume)
        steer = flag(.steer); canHandoffToTerminal = flag(.canHandoffToTerminal)
        permissionModes = try? c.decodeIfPresent([String].self, forKey: .permissionModes)
        func onlyTrue(_ k: CodingKeys) -> Bool? { flag(k) ? true : nil }
        compact = onlyTrue(.compact); liveModel = onlyTrue(.liveModel); images = onlyTrue(.images)
    }
}

/// How a message sent while the agent is busy is delivered.
public enum MessageMode: String, Codable, Sendable, CaseIterable {
    /// Held by the daemon and sent when the current turn ends.
    case queue
    /// Sent into the running turn.
    case steer

    /// A mode this build doesn't know decodes as `.queue`, the gentler one.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MessageMode(rawValue: raw) ?? .queue
    }
}

/// A message the daemon holds for a busy session (`Session.queuedMessages`).
public struct QueuedUserMessage: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var text: String
    public var mode: MessageMode
    public var queuedAt: Date

    public init(id: String = UUID().uuidString, text: String, mode: MessageMode = .queue, queuedAt: Date = .now) {
        self.id = id; self.text = text; self.mode = mode; self.queuedAt = queuedAt
    }
}

/// Whether a card (`Attention`) can still be answered on the agent's live control channel. The wire
/// carries it as a string (`Attention.responseCapability`); this is the typed reading of it.
public enum AttentionResponseCapability: String, Codable, Sendable {
    /// The control channel is open: the answer goes straight to the agent.
    case live
    /// The channel is gone (daemon restart): the answer goes as a chat message instead.
    case message
    /// Cannot be answered any more.
    case notResumable

    /// A value this build doesn't know decodes as `.message`: the answer still goes somewhere
    /// harmless instead of hanging on a channel that may not exist.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AttentionResponseCapability(rawValue: raw) ?? .message
    }
}

public extension Attention {
    /// `responseCapability` read as a value. Nil from older daemons and for cards that have no live
    /// channel (hook and terminal cards): answer them the usual way.
    var responseMode: AttentionResponseCapability? {
        responseCapability.map { AttentionResponseCapability(rawValue: $0) ?? .message }
    }
}

// MARK: Replies

/// Reply payload of `.messageWithMode`. `delivery` is as for `.message`.
public struct MessageWithModeReply: Codable, Sendable, Hashable {
    /// "typed", "queued", "api" or "steered".
    public var delivery: String
    public var deliveryID: String?
    /// Set when the daemon holds the message (`Session.queuedMessages`): pass it to `.editQueuedMessage`.
    public var queuedMessageID: String?

    public init(delivery: String, deliveryID: String? = nil, queuedMessageID: String? = nil) {
        self.delivery = delivery; self.deliveryID = deliveryID; self.queuedMessageID = queuedMessageID
    }
}

/// Reply payload of `.handoffSession`: the mode the session is in afterwards.
public struct HandoffResult: Codable, Sendable, Hashable {
    /// `Session.chatMode` after the handoff.
    public var chatMode: Bool
    public init(chatMode: Bool) { self.chatMode = chatMode }
}

/// One per-turn checkpoint of a session's files, newest last in `.listCheckpoints` replies.
public struct TurnCheckpointSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String { refName }
    public var sessionID: SessionID
    public var turn: Int
    /// Pass to `.checkpointDiff` and `.restoreCheckpoint`.
    public var refName: String
    public var commitSHA: String
    public var treeSHA: String?
    public var createdAt: Date
    /// Diff stat against the previous checkpoint, when the daemon computed it.
    public var filesChanged: Int?
    public var additions: Int?
    public var deletions: Int?

    public init(sessionID: SessionID, turn: Int, refName: String, commitSHA: String, treeSHA: String? = nil,
                createdAt: Date = .now, filesChanged: Int? = nil, additions: Int? = nil, deletions: Int? = nil) {
        self.sessionID = sessionID; self.turn = turn; self.refName = refName; self.commitSHA = commitSHA
        self.treeSHA = treeSHA; self.createdAt = createdAt; self.filesChanged = filesChanged
        self.additions = additions; self.deletions = deletions
    }
}

/// Reply payload of `.checkpointDiff`. Encodes as `{"diff": "..."}` like `.fileDiff`.
public struct CheckpointDiffReply: Codable, Sendable, Hashable {
    public var diff: String
    /// True when the daemon cut the diff to its size cap.
    public var truncated: Bool?
    public init(diff: String, truncated: Bool? = nil) { self.diff = diff; self.truncated = truncated }
}

/// Reply payload of `.restoreCheckpoint`.
public struct CheckpointRestoreResult: Codable, Sendable, Hashable {
    /// The files are back at the checkpoint.
    public var filesRestored: Bool
    /// The harness's conversation was rolled back too. False when the harness can't.
    public var conversationRolledBack: Bool?
    public var note: String?
    public init(filesRestored: Bool, conversationRolledBack: Bool? = nil, note: String? = nil) {
        self.filesRestored = filesRestored; self.conversationRolledBack = conversationRolledBack; self.note = note
    }
}

// MARK: Tournament (Best-of-N)

/// One contender: a harness (and optionally model and effort) given the same task.
public struct TournamentSlot: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var harnessID: HarnessID
    public var model: String?
    public var effort: String?
    public init(id: String = UUID().uuidString, harnessID: HarnessID, model: String? = nil, effort: String? = nil) {
        self.id = id; self.harnessID = harnessID; self.model = model; self.effort = effort
    }
}

/// Request of `.startTournament`: the same task to several contenders in their own worktrees.
public struct TournamentRequest: Codable, Sendable, Hashable {
    public var projectID: ProjectID
    public var prompt: String
    public var slots: [TournamentSlot]
    /// Candidates running at once. Nil: the daemon's default.
    public var maxParallel: Int?
    /// Remove the losers' worktrees when done. Nil means true.
    public var cleanupLosers: Bool?

    public init(projectID: ProjectID, prompt: String, slots: [TournamentSlot], maxParallel: Int? = nil,
                cleanupLosers: Bool? = nil) {
        self.projectID = projectID; self.prompt = prompt; self.slots = slots
        self.maxParallel = maxParallel; self.cleanupLosers = cleanupLosers
    }
}

/// How one contender did. Mirrors the daemon's `TournamentCandidateOutcome`.
public struct TournamentCandidateSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String { slot.id }
    public var slot: TournamentSlot
    public var worktreePath: String
    public var branch: String
    public var diffBytes: Int
    public var testPassed: Bool
    public var testOutputTail: String?
    public var elapsedSeconds: Double
    public var estimatedCostUSD: Double
    public var judgeScore: Double?
    public var judgeNotes: String?
    /// Why it was ruled out. Nil for a candidate that ran clean.
    public var failureReason: String?

    public init(slot: TournamentSlot, worktreePath: String, branch: String, diffBytes: Int, testPassed: Bool,
                testOutputTail: String? = nil, elapsedSeconds: Double = 0, estimatedCostUSD: Double = 0,
                judgeScore: Double? = nil, judgeNotes: String? = nil, failureReason: String? = nil) {
        self.slot = slot; self.worktreePath = worktreePath; self.branch = branch; self.diffBytes = diffBytes
        self.testPassed = testPassed; self.testOutputTail = testOutputTail; self.elapsedSeconds = elapsedSeconds
        self.estimatedCostUSD = estimatedCostUSD; self.judgeScore = judgeScore; self.judgeNotes = judgeNotes
        self.failureReason = failureReason
    }
}

/// Reply payload of `.startTournament`, sent when the run ends.
public struct TournamentRunSummary: Codable, Sendable, Hashable {
    public var prompt: String
    /// Best first.
    public var ranked: [TournamentCandidateSummary]
    /// `TournamentCandidateSummary.id` of the winner. Nil when no candidate passed.
    public var winnerID: String?
    public var judgeInvokedCount: Int
    public var cleanedWorktrees: [String]
    /// Identifies the run in `.mergeTournamentWinner` and `.tournamentUpdated`. Nil from older daemons.
    public var runID: String?
    /// "running", "done" or "failed". Nil from older daemons (a reply is always a finished run).
    public var status: String?
    public var projectID: ProjectID?

    public init(prompt: String, ranked: [TournamentCandidateSummary], winnerID: String? = nil,
                judgeInvokedCount: Int = 0, cleanedWorktrees: [String] = [],
                runID: String? = nil, status: String? = nil, projectID: ProjectID? = nil) {
        self.runID = runID; self.status = status; self.projectID = projectID
        self.prompt = prompt; self.ranked = ranked; self.winnerID = winnerID
        self.judgeInvokedCount = judgeInvokedCount; self.cleanedWorktrees = cleanedWorktrees
    }
}

/// Reply payload of `.mergeTournamentWinner`.
public struct TournamentMergeResult: Codable, Sendable, Hashable {
    public var merged: Bool
    public var branch: String?
    public var note: String?
    public init(merged: Bool, branch: String? = nil, note: String? = nil) {
        self.merged = merged; self.branch = branch; self.note = note
    }
}

/// Reply payload of `.forkFromCheckpoint`.
public struct ForkResult: Codable, Sendable, Hashable {
    public var sessionID: SessionID
    public init(sessionID: SessionID) { self.sessionID = sessionID }
}

// MARK: Telemetry

/// One line of the telemetry report: a session or a harness. Mirrors the daemon's `TelemetryTotals`
/// (cache hit = cache reads over all prompt tokens, harness tax = system prompt and tool schema share).
/// Percentages are 0...100.
public struct TelemetryReportRow: Codable, Sendable, Hashable, Identifiable {
    public var id: String { kind + ":" + key }
    /// A session id or a harness id.
    public var key: String
    /// "session" or "harness".
    public var kind: String
    public var harnessID: HarnessID?
    public var cacheHitPercent: Double?
    public var harnessTaxPercent: Double?
    public var costUSD: Double?
    /// Turns that passed their checks, when known (for `costPerPass`).
    public var passes: Int?
    public var costPerPass: Double?
    public var meanTurnLatencyMs: Double?
    /// Model calls counted.
    public var turns: Int?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?

    public init(key: String, kind: String, harnessID: HarnessID? = nil, cacheHitPercent: Double? = nil,
                harnessTaxPercent: Double? = nil, costUSD: Double? = nil, passes: Int? = nil, costPerPass: Double? = nil,
                meanTurnLatencyMs: Double? = nil, turns: Int? = nil, inputTokens: Int? = nil,
                outputTokens: Int? = nil, cacheReadTokens: Int? = nil) {
        self.key = key; self.kind = kind; self.harnessID = harnessID; self.cacheHitPercent = cacheHitPercent
        self.harnessTaxPercent = harnessTaxPercent; self.costUSD = costUSD; self.passes = passes
        self.costPerPass = costPerPass; self.meanTurnLatencyMs = meanTurnLatencyMs; self.turns = turns
        self.inputTokens = inputTokens; self.outputTokens = outputTokens; self.cacheReadTokens = cacheReadTokens
    }
}

/// Reply payload of `.telemetryReport`. The daemon's own `TelemetryReport` (OTLPReceiver.swift) is a
/// different type; inside JoinerDaemonKit write `JoinerProtocol.TelemetryReport` for this one.
public struct TelemetryReport: Codable, Sendable, Hashable {
    public var rows: [TelemetryReportRow]
    /// When counting started. Nil when unknown.
    public var since: Date?
    public init(rows: [TelemetryReportRow], since: Date? = nil) { self.rows = rows; self.since = since }
}
