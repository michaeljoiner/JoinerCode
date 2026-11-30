package com.joinercode.android

import com.joinercode.android.notify.RemoteJobNotices
import com.joinercode.android.protocol.RemoteJob
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

class RemoteJobNoticesTest {
    private val now = Instant.parse("2026-11-27T12:00:00Z")
    private fun job(id: String, phase: String, ran: Long = 60, endedAgo: Long = 5, session: String? = "s1", exit: Int? = null,
                    tail: String? = null) = RemoteJob(
        id = id, host = "mini", projectID = "p1", sessionID = session, sessionTitle = "old title", label = "cargo build",
        command = "cargo build", cwd = "/x", phase = phase,
        queuedAt = now.minusSeconds(ran + endedAgo + 3), startedAt = now.minusSeconds(ran + endedAgo),
        endedAt = if (phase in setOf("queued", "syncing", "running", "pulling")) null else now.minusSeconds(endedAgo),
        exitCode = exit, tail = tail)

    private fun notices(previous: List<RemoteJob>?, current: List<RemoteJob>) =
        RemoteJobNotices.notices(previous, current, now, project = { if (it == "p1") "atlas" else null }, agent = { if (it == "s1") "Release" else null })

    @Test fun firstLookSaysNothing() {
        assertTrue(notices(null, listOf(job("a", "failed", exit = 1))).isEmpty())
    }

    @Test fun failedJobSaysWhyOnce() {
        val running = job("a", "running")
        val failed = job("a", "failed", exit = 65, tail = "Compiling\nerror: no such module 'Foo'\n")
        val n = notices(listOf(running), listOf(failed)).single()
        assertTrue(n.failed)
        assertEquals("Build failed on mini", n.title)
        assertEquals("atlas · Release: cargo build failed (exit 65): error: no such module 'Foo'", n.body)
        assertEquals("s1", n.sessionID)
        assertTrue("already finished before", notices(listOf(failed), listOf(failed)).isEmpty())
    }

    @Test fun timedOutUsesTheErrorAndFallsBackToTheTabTitle() {
        val n = notices(emptyList(), listOf(job("a", "timedOut", session = "gone").copy(error = "no output for 30 minutes"))).single()
        assertEquals("atlas · old title: cargo build timed out: no output for 30 minutes", n.body)
    }

    @Test fun onlyLongSuccessesAndNeverCancelled() {
        val before = listOf(job("short", "running"), job("long", "running"), job("cancel", "running"))
        val after = listOf(job("short", "succeeded", ran = 299), job("long", "succeeded", ran = 314), job("cancel", "cancelled", ran = 900))
        val n = notices(before, after).single()
        assertEquals("long", n.jobID)
        assertEquals("Build finished on mini", n.title)
        assertEquals("atlas · Release: cargo build succeeded after 5m 14s", n.body)
    }

    @Test fun staleJobsStayQuiet() {
        assertTrue(notices(emptyList(), listOf(job("a", "failed", endedAgo = 3601))).isEmpty())
        assertEquals(1, notices(emptyList(), listOf(job("a", "failed", endedAgo = 3600))).size)
    }

    @Test fun stripWordsAndLiveJob() {
        assertEquals("Waiting for mini", RemoteJobNotices.stripText(job("a", "queued")))
        assertEquals("Copying to mini", RemoteJobNotices.stripText(job("a", "syncing")))
        assertEquals("Building on mini", RemoteJobNotices.stripText(job("a", "running")))
        assertEquals("Bringing back from mini", RemoteJobNotices.stripText(job("a", "pulling")))
        val jobs = listOf(job("new", "running"), job("other", "running", session = "s2"), job("old", "failed"))
        assertEquals("new", RemoteJobNotices.live("s1", jobs)?.id)
        assertNull(RemoteJobNotices.live("s3", jobs))
        assertNull(RemoteJobNotices.live("s1", listOf(job("old", "failed"))))
        assertEquals("2:14", RemoteJobNotices.clock(134))
        assertEquals("1:02:14", RemoteJobNotices.clock(3734))
        assertEquals("1h 4m", RemoteJobNotices.duration(3840))
    }
}
