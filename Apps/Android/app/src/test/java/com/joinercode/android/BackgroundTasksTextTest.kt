package com.joinercode.android

import com.joinercode.android.protocol.BackgroundTaskOutput
import com.joinercode.android.protocol.SessionBackgroundTask
import com.joinercode.android.ui.BackgroundTasksText
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant

class BackgroundTasksTextTest {
    private val now: Instant = Instant.ofEpochSecond(1_794_000_000)
    private fun task(id: String, status: String, ended: Long? = null, exit: Int? = null) =
        SessionBackgroundTask(id, title = id, status = status, startedAt = now.minusSeconds(1_000), endedAt = ended?.let { now.minusSeconds(it) }, exitCode = exit)

    @Test fun labelsCountRunningThenFailures() {
        assertEquals("2 background tasks", BackgroundTasksText.label(listOf(task("a", "running"), task("b", "running"), task("c", "failed", 5))))
        assertEquals("1 background task", BackgroundTasksText.label(listOf(task("a", "running"))))
        assertEquals("1 background task failed", BackgroundTasksText.label(listOf(task("a", "failed", 5), task("b", "completed", 5))))
        assertEquals("2 background tasks finished", BackgroundTasksText.label(listOf(task("a", "completed", 5), task("b", "killed", 5))))
    }

    @Test fun endedTasksFadeAfterTenMinutes() {
        val all = listOf(task("run", "running"), task("fresh", "completed", 30), task("old", "completed", 700))
        assertEquals(listOf("run", "fresh"), BackgroundTasksText.visible(all, now).map { it.id })
    }

    @Test fun statusAndElapsedWords() {
        assertEquals("Failed, exit 2", BackgroundTasksText.status(task("a", "failed", 1, exit = 2)))
        assertEquals("Ended", BackgroundTasksText.status(task("a", "something new")))
        assertEquals("3m 10s", BackgroundTasksText.elapsed(190))
        assertEquals("1h 4m", BackgroundTasksText.elapsed(3_840))
    }

    @Test fun outputBoxWords() {
        val t = task("a", "running").copy(hasOutput = true)
        assertEquals("Reading the output…", BackgroundTasksText.outputText(t, null, null))
        assertEquals("No output yet.", BackgroundTasksText.outputText(t, BackgroundTaskOutput("a", available = true), null))
        assertEquals("…\nend", BackgroundTasksText.outputText(t, BackgroundTaskOutput("a", "end", 9, truncated = true, available = true), null))
        assertEquals("Couldn't read the output.", BackgroundTasksText.outputText(t, null, "Couldn't read the output."))
    }
}
