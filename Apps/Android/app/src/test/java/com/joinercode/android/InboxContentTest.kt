package com.joinercode.android

import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.protocol.Session
import com.joinercode.android.store.NeedsYouOrder
import com.joinercode.android.store.StoreState
import com.joinercode.android.ui.AgentStatus
import com.joinercode.android.ui.AgentsList
import com.joinercode.android.ui.CardKind
import com.joinercode.android.ui.InboxContent
import com.joinercode.android.ui.StateChip
import com.joinercode.android.ui.StatusMark
import com.joinercode.android.ui.StatusMarks
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

/** What the Inbox and the Agents tab list. */
class InboxContentTest {
    private val t0 = Instant.ofEpochSecond(1_800_000_000)
    private val failure = Attention("f", "s-dead", "error", "Claude is signed out", createdAt = t0.plusSeconds(5),
        failure = ChatFailure(ChatFailure.AUTH, accountID = "acc"))
    private val question = Attention("q", "s-ask", "question", "Which locales?", createdAt = t0.plusSeconds(30))
    private val idle = Attention("i", "s-idle", "idle", "Finished", createdAt = t0)
    private val proposal = Proposal("p", "proj", kind = "idea", title = "Start 3 agents", createdAt = t0.plusSeconds(1))
    private val state = StoreState(
        projects = listOf(Project("proj", "tennis")),
        sessions = listOf(
            Session("s-dead", "proj", "claude", title = "Upload", state = "exited", chatMode = true),
            Session("s-ask", "proj", "claude", title = "Localize", state = "needsInput", chatMode = true),
            Session("s-idle", "proj", "claude", title = "Idle one", state = "done"),
            Session("s-work", "proj", "codex", title = "Working one", state = "working"),
            Session("s-old", "proj", "codex", title = "Old one", state = "exited"),
            Session("s-coord", "proj", "claude", title = "Coordinator", state = "working", role = "coordinator", updatedAt = t0),
        ),
        attention = listOf(idle, failure, question),
        proposals = listOf(proposal),
        hasSnapshot = true,
    )

    @Test fun inboxListsAFailureCardInTheSharedOrder() {
        val ids = InboxContent.items(state).map { it.id }
        assertEquals(listOf("attention:q", "proposal:p", "attention:f", "attention:i"), ids)
        val card = InboxContent.items(state).filterIsInstance<NeedsYouOrder.Item.Card>().first { it.attention.id == "f" }
        assertEquals(CardKind.Kind.FAILURE, CardKind.of(card.attention))
    }

    @Test fun badgeCountsEverythingTheInboxLists() {
        assertEquals(InboxContent.items(state).size, InboxContent.count(state))
        assertEquals("4 waiting, 2 working", InboxContent.subtitle(InboxContent.count(state), InboxContent.working(state)))
        assertNull(InboxContent.subtitle(0, 0))
    }

    @Test fun cardKinds() {
        assertEquals(CardKind.Kind.QUESTION, CardKind.of(question))
        assertEquals(CardKind.Kind.IDLE, CardKind.of(idle))
        assertEquals(CardKind.Kind.PERMISSION, CardKind.of(Attention("x", kind = "permission")))
        assertEquals(CardKind.Kind.PLAN, CardKind.of(Attention("x", kind = "permission", planMarkdown = "# Plan")))
        assertEquals("Signed out", CardKind.failureTitle(ChatFailure(ChatFailure.AUTH), ""))
        assertEquals("Claude is signed out", CardKind.failureTitle(ChatFailure(ChatFailure.AUTH), failure.title))
    }

    @Test fun agentThatNeedsYouStaysUnderItsProject() {
        val g = AgentsList.groups(state, searching = false) { true }.single()
        assertTrue(g.live.any { it.id == "s-ask" })
        // The ended agent with an open failure card stays with the live ones; the plain ended one goes to History.
        assertTrue(g.live.any { it.id == "s-dead" })
        assertEquals(listOf("s-old"), g.history.map { it.id })
        // Coordinator first.
        assertEquals("s-coord", g.live.first().id)
        assertEquals(1, AgentsList.needing(state, g))
    }

    @Test fun statusMarks() {
        fun mark(id: String) = state.session(id)!!.let { StatusMarks.of(it, state.failureFor(it.id) != null) }
        assertEquals(StatusMark.FAILED, mark("s-dead"))
        assertEquals(StatusMark.ATTENTION, mark("s-ask"))
        assertEquals(StatusMark.CHECK, mark("s-idle"))
        assertEquals(StatusMark.SPINNER, mark("s-work"))
        assertEquals(StatusMark.NONE, mark("s-old"))
        assertEquals(StatusMark.HOURGLASS, StatusMarks.of(Session("r", state = "rateLimited"), false))
        assertEquals(StatusMark.PAUSE, StatusMarks.of(Session("p", state = "parked"), false))
        assertEquals(StatusMark.FAILED, StatusMarks.of(Session("e", state = "error"), false))
    }

    @Test fun stateChipOnlyWhenThereIsSomethingToSay() {
        assertEquals(StateChip.FAILED, AgentStatus.chip(state.session("s-dead")!!, failed = true))
        assertEquals(StateChip.NEEDS_YOU, AgentStatus.chip(state.session("s-ask")!!, failed = false))
        assertNull(AgentStatus.chip(state.session("s-work")!!, failed = false))
        assertNull(AgentStatus.chip(state.session("s-idle")!!, failed = false))
        val s = Session("w", worktree = com.joinercode.android.protocol.WorktreeInfo("/x/.worktrees/wt-2", "feature"),
            changes = com.joinercode.android.protocol.ChangeSummary(3, 88, 6),
            metrics = com.joinercode.android.protocol.SessionMetrics(contextPercent = 52.4))
        assertEquals("wt-2 · +88 -6 · 52%", AgentStatus.line(s))
    }
}
