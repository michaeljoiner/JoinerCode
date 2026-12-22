package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import java.time.Instant

// Reader v2 wire additions (Sources/JoinerProtocol/ReaderV2.swift). Everything is optional or has a
// default, so a daemon that doesn't know them never breaks a decode.

/** What the chat driver behind a session can do. A missing key reads as false. */
@Serializable
data class SessionDriverCapabilities(
    val streaming: Boolean = false,
    val thinking: Boolean = false,
    val approvals: Boolean = false,
    val questions: Boolean = false,
    val planning: Boolean = false,
    val subagents: Boolean = false,
    val checkpoints: Boolean = false,
    val interrupt: Boolean = false,
    val resume: Boolean = false,
    val steer: Boolean = false,
    val canHandoffToTerminal: Boolean = false,
    /** Modes the agent can be switched between (`setPermissionMode`). Null or empty: none. */
    val permissionModes: List<String>? = null,
    // The three below are sent as true or left out, never false. Test them with `== true`.
    /** The driver can compact the conversation on request. */
    val compact: Boolean? = null,
    /** The model and effort can be changed while the session runs ([Command.SetSessionModel]). */
    val liveModel: Boolean? = null,
    /** Messages can carry images. */
    val images: Boolean? = null,
)

object MessageMode {
    const val QUEUE = "queue"
    const val STEER = "steer"
}

@Serializable
data class QueuedUserMessage(
    val id: String,
    val text: String = "",
    /** "queue" or "steer"; anything else reads as queue. */
    val mode: String = MessageMode.QUEUE,
    @Serializable(with = InstantSerializer::class) val queuedAt: Instant = Instant.EPOCH,
) {
    val steers: Boolean get() = mode == MessageMode.STEER
}

enum class AttentionResponse { LIVE, MESSAGE, NOT_RESUMABLE }

/** Reply of `messageWithMode`. [queuedMessageID] is set when the daemon holds the message. */
@Serializable
data class MessageWithModeReply(val delivery: String = "", val deliveryID: String? = null, val queuedMessageID: String? = null)

@Serializable
data class HandoffResult(val chatMode: Boolean = false)

@Serializable
data class TurnCheckpointSummary(
    val sessionID: String = "",
    val turn: Int = 0,
    val refName: String,
    val commitSHA: String = "",
    val treeSHA: String? = null,
    @Serializable(with = InstantSerializer::class) val createdAt: Instant = Instant.EPOCH,
    val filesChanged: Int? = null,
    val additions: Int? = null,
    val deletions: Int? = null,
)

@Serializable
data class CheckpointDiffReply(val diff: String = "", val truncated: Boolean? = null)

@Serializable
data class CheckpointRestoreResult(val filesRestored: Boolean = false, val conversationRolledBack: Boolean? = null, val note: String? = null)

@Serializable
data class TournamentSlot(val id: String, val harnessID: String, val model: String? = null, val effort: String? = null)

@Serializable
data class TournamentRequest(
    val projectID: String,
    val prompt: String,
    val slots: List<TournamentSlot>,
    val maxParallel: Int? = null,
    val cleanupLosers: Boolean? = null,
)

@Serializable
data class TournamentCandidateSummary(
    val slot: TournamentSlot,
    val worktreePath: String = "",
    val branch: String = "",
    val diffBytes: Int = 0,
    val testPassed: Boolean = false,
    val testOutputTail: String? = null,
    val elapsedSeconds: Double = 0.0,
    val estimatedCostUSD: Double = 0.0,
    val judgeScore: Double? = null,
    val judgeNotes: String? = null,
    val failureReason: String? = null,
) {
    val id: String get() = slot.id
}

@Serializable
data class TournamentRunSummary(
    val prompt: String = "",
    val ranked: List<TournamentCandidateSummary> = emptyList(),
    val winnerID: String? = null,
    val judgeInvokedCount: Int = 0,
    val cleanedWorktrees: List<String> = emptyList(),
    /** Identifies the run in `mergeTournamentWinner` and `tournamentUpdated`. Null from older daemons. */
    val runID: String? = null,
    /** "running", "done" or "failed". Null from older daemons (a reply is always a finished run). */
    val status: String? = null,
    val projectID: String? = null,
) {
    val running: Boolean get() = status == "running"
    val failed: Boolean get() = status == "failed"
}

/** Reply of `mergeTournamentWinner`. */
@Serializable
data class TournamentMergeResult(val merged: Boolean = false, val branch: String? = null, val note: String? = null)

/** Reply of `forkFromCheckpoint`: the new session. */
@Serializable
data class ForkResult(val sessionID: String)

/** One line of the telemetry report: a session or a harness. Percentages are 0...100. */
@Serializable
data class TelemetryReportRow(
    val key: String,
    /** "session" or "harness". */
    val kind: String = "session",
    val harnessID: String? = null,
    val cacheHitPercent: Double? = null,
    val harnessTaxPercent: Double? = null,
    val costUSD: Double? = null,
    val passes: Int? = null,
    val costPerPass: Double? = null,
    val meanTurnLatencyMs: Double? = null,
    val turns: Int? = null,
    val inputTokens: Int? = null,
    val outputTokens: Int? = null,
    val cacheReadTokens: Int? = null,
)

/** Reply of `telemetryReport`. */
@Serializable
data class TelemetryReport(
    val rows: List<TelemetryReportRow> = emptyList(),
    @Serializable(with = InstantSerializer::class) val since: Instant? = null,
)

/** The daemon features a phone gates on (`DaemonFeature` in Wire.swift). */
object DaemonFeature {
    const val CHAT_DRIVERS_V2 = "chatDriversV2"
    const val TELEMETRY_REPORT = "telemetryReport"
    const val TOURNAMENTS_V2 = "tournamentsV2"
    const val PERMISSION_MODES = "permissionModes"
    const val CHECKPOINT_FORK = "checkpointFork"
    /** The daemon picks chat or terminal, fills `HarnessInfo.chatDriver` and raises failure cards. */
    const val CHAT_FIRST = "chatFirst"
    /** `Session.backgroundTasks` and `backgroundTaskOutput`. */
    const val BACKGROUND_TASKS = "backgroundTasks"
    /** `listPages`, `readPage` and `removePage`. */
    const val PAGES = "pages"
    /** Page types, versions and live updates (`pageUpserted`, `pageRemoved`), `readPage` with a version, `Attention.pageID`. */
    const val SHOWCASE = "showcase"
    /** `resolveLink`, `listLinks`, `listLinkedFolder` and `readLinked`. */
    const val LINKS = "links"
}
