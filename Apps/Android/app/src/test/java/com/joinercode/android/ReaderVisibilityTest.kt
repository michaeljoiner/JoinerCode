package com.joinercode.android

import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.ReaderVisibility
import com.joinercode.android.feed.ScrollMode
import com.joinercode.android.feed.ScrollTracker
import com.joinercode.android.protocol.ReadableEvent
import com.joinercode.android.protocol.ReadableTodo
import com.joinercode.android.protocol.ReadableToolCall
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.ui.LOOP_DETECTOR_PREFIX
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

private val at: Instant = Instant.ofEpochSecond(1_794_000_000)
private fun owner(id: String) = ReadableTurn(id, "owner", "hi", at = at)
private fun agent(id: String) = ReadableTurn(id, "agent", "ok", at = at)
private fun tool(id: String, name: String = "Bash", failed: Boolean = false, streaming: Boolean? = null) =
    ReadableTurn(id, "tool", "$name x", failed = failed, at = at, tool = name, streaming = streaming)
private fun event(id: String, style: String) = ReadableTurn(id, "event", style, at = at, event = ReadableEvent(style))

class ReaderVisibilityTest {
    private val question = ReadableTurn("q", "tool", "AskUserQuestion", at = at, tool = "AskUserQuestion",
        call = ReadableToolCall(questions = listOf(com.joinercode.android.protocol.ReadableQuestion("Which?", options = emptyList()))))
    private val proposal = ReadableTurn("pp", "tool", "ExitPlanMode", at = at, tool = "ExitPlanMode", call = ReadableToolCall(input = "# Plan"))
    private val plan = ReadableTurn("pl", "tool", "TodoWrite", at = at, tool = "TodoWrite", call = ReadableToolCall(todos = listOf(ReadableTodo("a"))))
    private val turns = listOf(
        owner("u"), tool("t1"), tool("th", "Thinking"), tool("bad", failed = true), tool("t2", "Read"), plan, question, proposal,
        event("e1", "duration"), event("e2", "error"), agent("a"),
    )

    private fun ids(v: ReaderVisibility) = FeedItem.build(turns, false, v).map { it.id }

    @Test fun showAllKeepsEverything() {
        val items = FeedItem.build(turns, false, ReaderVisibility.SHOW_ALL)
        assertTrue(items.any { it is FeedItem.Event && it.id == "e1" })
        assertEquals(4, (items.first { it is FeedItem.Tools } as FeedItem.Tools).turns.size)
    }

    @Test fun hideSuccessfulFoldsRunsAndKeepsFailuresAndAttention() {
        val got = ids(ReaderVisibility.HIDE_SUCCESSFUL)
        assertEquals(listOf("u", "tools:t1", "tools:bad", "tools:t2", "pl", "q", "pp", "e2", "a"), got)
    }

    @Test fun zenKeepsMessagesRepliesErrorsAndQuestions() {
        assertEquals(listOf("u", "tools:bad", "q", "pp", "e2", "a"), ids(ReaderVisibility.ZEN))
    }

    @Test fun errorsApprovalsAndQuestionsShowInEveryMode() {
        for (v in ReaderVisibility.entries) {
            val got = ids(v)
            assertTrue("$v error", "e2" in got)
            assertTrue("$v question", "q" in got)
            assertTrue("$v proposal", "pp" in got)
            assertTrue("$v failed", got.any { it.startsWith("tools:") && it.contains("bad") } || v == ReaderVisibility.SHOW_ALL)
        }
    }

    @Test fun streamingThinkingGetsItsOwnRowUntilItFinishes() {
        val live = listOf(owner("u"), tool("t1"), tool("th", "Thinking", streaming = true))
        for (v in listOf(ReaderVisibility.SHOW_ALL, ReaderVisibility.HIDE_SUCCESSFUL)) {
            val items = FeedItem.build(live, false, v)
            assertEquals(listOf("u", "tools:t1", "th"), items.map { it.id })
            assertTrue(items.last() is FeedItem.Thinking)
        }
        // Zen shows the live row too, as on the iPhone; the finished steps stay out.
        assertEquals(listOf("u", "th"), FeedItem.build(live, false, ReaderVisibility.ZEN).map { it.id })
        // Finished: folds into the run in Show all, and disappears in the shorter views.
        val done = listOf(owner("u"), tool("t1"), tool("th", "Thinking", streaming = false))
        val all = FeedItem.build(done, false, ReaderVisibility.SHOW_ALL)
        assertEquals(2, (all[1] as FeedItem.Tools).turns.size)
        assertEquals(1, (FeedItem.build(done, false, ReaderVisibility.HIDE_SUCCESSFUL)[1] as FeedItem.Tools).turns.size)
    }

    @Test fun migratesTheOldDetailedSwitch() {
        assertEquals(ReaderVisibility.SHOW_ALL, ReaderVisibility.migrate(null, true))
        assertEquals(ReaderVisibility.HIDE_SUCCESSFUL, ReaderVisibility.migrate(null, false))
        assertEquals(ReaderVisibility.HIDE_SUCCESSFUL, ReaderVisibility.migrate(null, null))
        // A saved mode wins over the old key; an unknown name falls back.
        assertEquals(ReaderVisibility.ZEN, ReaderVisibility.migrate("ZEN", true))
        assertEquals(ReaderVisibility.SHOW_ALL, ReaderVisibility.migrate("nonsense", true))
    }

    @Test fun loopDetectorPrefixMatchesTheDaemonText() {
        assertEquals("[JoinerCode loop detector]", LOOP_DETECTOR_PREFIX)
    }
}

class ScrollTrackerTest {
    @Test fun scrollingUpFreesTheListAndNothingFollows() {
        val t = ScrollTracker()
        assertTrue(t.follows)
        t.userScrolledAway()
        assertEquals(ScrollMode.FREE_SCROLLING, t.mode)
        assertFalse(t.follows)
        t.itemsChanged(listOf(FeedItem.Agent(agent("a"))))
        assertEquals(ScrollMode.FREE_SCROLLING, t.mode)
        t.reachedEnd()
        assertEquals(ScrollMode.FOLLOW_END, t.mode)
    }

    @Test fun jumpToLatestFollowsAgain() {
        val t = ScrollTracker()
        t.userScrolledAway(); t.jumpToLatest()
        assertEquals(ScrollMode.FOLLOW_END, t.mode)
    }

    @Test fun sendingAnchorsThenSettlesOnceTheReplyStarts() {
        val t = ScrollTracker()
        t.userScrolledAway()
        t.userSent()
        assertEquals(ScrollMode.ANCHOR_NEW_TURN, t.mode)
        assertTrue(t.follows)
        t.itemsChanged(listOf(FeedItem.Owner(owner("u"))))
        assertEquals(ScrollMode.ANCHOR_NEW_TURN, t.mode)
        t.itemsChanged(listOf(FeedItem.Owner(owner("u")), FeedItem.Agent(agent("a"))))
        assertEquals(ScrollMode.FOLLOW_END, t.mode)
    }
}
