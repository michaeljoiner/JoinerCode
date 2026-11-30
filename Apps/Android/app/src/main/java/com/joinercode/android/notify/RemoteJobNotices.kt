package com.joinercode.android.notify

import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.RemoteJobPhase
import java.time.Duration
import java.time.Instant

/**
 * What a remote job tells the owner: a notice when it fails or a long one finishes, and the agent screen's
 * "Building on mini" line while it runs. Same rules and words as the Mac (`JoinerMacUI/BuildsModel.swift`)
 * and the iPhone (`Apps/iOS/Core/Computer.swift`).
 */
object RemoteJobNotices {
    /** A job that runs at least this long says when it finishes. */
    const val LONG_SECONDS = 300L
    /** A job that ended longer ago than this says nothing when the phone first hears of it. */
    const val STALE_SECONDS = 3600L

    data class Notice(val jobID: String, val sessionID: String?, val failed: Boolean, val title: String, val body: String)

    /**
     * Notices for jobs that finished between [previous] and [current]. Null [previous] is the first look: jobs that
     * ended before it say nothing. Cancelled jobs say nothing either: someone chose that.
     */
    fun notices(previous: Collection<RemoteJob>?, current: Collection<RemoteJob>, now: Instant,
                project: (String) -> String?, agent: (String) -> String?): List<Notice> {
        if (previous == null) return emptyList()
        val before = previous.associateBy { it.id }
        return current.mapNotNull { j ->
            if (!j.jobPhase.finished) return@mapNotNull null
            if (before[j.id]?.jobPhase?.finished == true) return@mapNotNull null
            j.endedAt?.let { if (Duration.between(it, now).seconds > STALE_SECONDS) return@mapNotNull null }
            val place = listOfNotNull(j.projectID?.let(project), j.sessionID?.let(agent) ?: j.sessionTitle).joinToString(" · ")
            val lead = if (place.isEmpty()) "" else "$place: "
            val label = j.label.ifBlank { j.command }
            when (j.jobPhase) {
                RemoteJobPhase.FAILED, RemoteJobPhase.TIMED_OUT -> {
                    val head = if (j.jobPhase == RemoteJobPhase.TIMED_OUT) "$label timed out"
                        else "$label failed" + (j.exitCode?.let { " (exit $it)" } ?: "")
                    val last = j.error ?: lastLine(j.tail)
                    Notice(j.id, j.sessionID, true, "Build failed on ${j.host}", lead + listOfNotNull(head, last).joinToString(": "))
                }
                RemoteJobPhase.SUCCEEDED -> {
                    val ended = j.endedAt ?: return@mapNotNull null
                    val took = Duration.between(j.startedAt ?: j.queuedAt, ended).seconds
                    if (took < LONG_SECONDS) null
                    else Notice(j.id, j.sessionID, false, "Build finished on ${j.host}", lead + "$label succeeded after ${duration(took)}")
                }
                else -> null
            }
        }
    }

    /** "45s", "2m 14s", "1h 4m". */
    fun duration(seconds: Long): String {
        val n = seconds.coerceAtLeast(0)
        return when {
            n < 60 -> "${n}s"
            n < 3600 -> if (n % 60 == 0L) "${n / 60}m" else "${n / 60}m ${n % 60}s"
            else -> "${n / 3600}h ${n % 3600 / 60}m"
        }
    }

    /** "0:45", "2:14", "1:02:14": the running clock on the strip. */
    fun clock(seconds: Long): String {
        val n = seconds.coerceAtLeast(0)
        val h = n / 3600; val m = n % 3600 / 60; val s = n % 60
        return if (h > 0) "%d:%02d:%02d".format(h, m, s) else "%d:%02d".format(m, s)
    }

    fun lastLine(tail: String?): String? =
        tail?.lines()?.lastOrNull { it.isNotBlank() }?.trim()?.take(160)?.takeIf { it.isNotEmpty() }

    /** "Building on mini", "Copying to mini": the agent screen's words for a job in flight. */
    fun stripText(j: RemoteJob): String = when (j.jobPhase) {
        RemoteJobPhase.QUEUED -> "Waiting for ${j.host}"
        RemoteJobPhase.SYNCING -> "Copying to ${j.host}"
        RemoteJobPhase.PULLING -> "Bringing back from ${j.host}"
        else -> "Building on ${j.host}"
    }

    /** The newest unfinished job an agent started, if any ([jobs] is newest first). */
    fun live(sessionID: String, jobs: List<RemoteJob>): RemoteJob? =
        jobs.firstOrNull { it.sessionID == sessionID && !it.jobPhase.finished }
}
