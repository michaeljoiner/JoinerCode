@file:UseSerializers(InstantSerializer::class)

package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.UseSerializers
import java.time.Instant

// Ported from Sources/JoinerProtocol/BackgroundTasks.swift.

/**
 * Work a chat agent started that goes on after its tool call returned: a background shell command or
 * subagent (`Session.backgroundTasks`). Ended tasks stay listed for a while with their result.
 */
@Serializable
data class SessionBackgroundTask(
    /** The tool call that started it, or the agent's task id when no call is known. */
    val id: String,
    /** The agent's own id for it (the shell id the agent reports), when known. */
    val taskID: String? = null,
    /** "shell", "agent" or "other"; read through [taskKind]. */
    val kind: String = "shell",
    /** One line: the call's description, else its command. */
    val title: String = "",
    val command: String? = null,
    /** "running", "completed", "failed", "killed" or "ended"; read through [taskStatus]. */
    val status: String = "running",
    val startedAt: Instant = Instant.EPOCH,
    val endedAt: Instant? = null,
    val exitCode: Int? = null,
    /** What the agent was told when it ended, one line. */
    val summary: String? = null,
    /** The daemon knows where its output goes: `backgroundTaskOutput` can read it. */
    val hasOutput: Boolean? = null,
) {
    /** A status this build doesn't know reads as ended, so a newer daemon never leaves a task spinning. */
    val taskStatus: String get() = if (status in STATUSES) status else "ended"
    /** A kind this build doesn't know reads as other. */
    val taskKind: String get() = if (kind in KINDS) kind else "other"
    val isRunning: Boolean get() = taskStatus == "running"

    companion object {
        private val STATUSES = setOf("running", "completed", "failed", "killed", "ended")
        private val KINDS = setOf("shell", "agent", "other")
    }
}

/** Reply of `backgroundTaskOutput`: the end of a task's output file. */
@Serializable
data class BackgroundTaskOutput(
    val taskID: String,
    /** The last bytes of the file as text. Empty when there is none yet. */
    val text: String = "",
    /** The whole file's size in bytes. */
    val size: Long = 0,
    /** [text] starts partway through the file. */
    val truncated: Boolean = false,
    /** False when the daemon has no output file for the task (not reported, or gone). */
    val available: Boolean = false,
) {
    companion object {
        /** The most a reply carries. */
        const val MAX_BYTES = 64 * 1024
    }
}
