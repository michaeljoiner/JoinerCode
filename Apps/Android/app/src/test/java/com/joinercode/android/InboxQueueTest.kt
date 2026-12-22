package com.joinercode.android

import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionRequest
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.store.NeedsYouOrder
import com.joinercode.android.ui.InboxEntry
import com.joinercode.android.ui.InboxQueue
import com.joinercode.android.ui.InboxRow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.Instant

class InboxQueueTest {
    private fun card(id: String, kind: String = "permission", at: Long = 0, request: AttentionRequest? = null, failure: ChatFailure? = null) =
        InboxEntry("m", NeedsYouOrder.Item.Card(Attention(id, "s", kind, createdAt = Instant.ofEpochSecond(at), request = request, failure = failure)))
    private val a = card("a", at = 1)
    private val b = card("b", at = 2)
    private val f = card("f", at = 3, failure = ChatFailure(ChatFailure.AUTH))
    private val i = card("i", "idle")
    private val p = InboxEntry("m", NeedsYouOrder.Item.Pending(Proposal("p", "proj")))
    private val all = listOf(a, b, f, p, i)

    private fun InboxQueue.show(e: List<InboxEntry>, stopped: Boolean = true) = rows(e, stopped).map {
        when (it) { is InboxRow.Waiting -> it.entryID; is InboxRow.Answered -> it.answer.outcome }
    }

    @Test fun stoppedFirstThenWhatCanWait() {
        val listed = InboxEntry.listed(listOf(i, p, f, b, a))
        assertEquals(listOf(true, true, true, false, false), listed.map { it.isStopped })
        assertEquals(setOf(p, i), listed.takeLast(2).toSet())
        assertEquals(InboxEntry.Dot.DANGER, f.dot)
        assertEquals(InboxEntry.Dot.STOPPED, a.dot)
        assertEquals(InboxEntry.Dot.DANGER, card("x", request = AttentionRequest(destructive = true)).dot)
        assertEquals(InboxEntry.Dot.QUIET, p.dot)
    }

    @Test fun anAnswerShowsOnceTakenAndTheNextOpens() {
        var q = InboxQueue().listChanged(all.map { it.id })
        assertEquals(a.id, q.openID(all))
        q = q.toggle(b.id, all).begin(b, "Which?", "Blue", all)
        val left = all - b
        // Gone from the computer, not confirmed yet: nothing is claimed.
        q = q.listChanged(left.map { it.id })
        assertEquals(listOf(a.id, f.id), q.show(left))
        assertEquals(f.id, q.openID(left))
        assertEquals(1, q.advanced)
        q = q.end(b.id, true)
        assertEquals(listOf(a.id, "Blue", f.id), q.show(left))
    }

    @Test fun aConfirmedAnswerWaitsForTheComputerToClearIt() {
        val q = InboxQueue().listChanged(all.map { it.id }).begin(a, "x", "Allowed", all).end(a.id, true)
        assertEquals(listOf(a.id, b.id, f.id), q.show(all))
        assertEquals(listOf("Allowed", b.id, f.id), q.show(all - a))
    }

    @Test fun aFailedOrPartialAnswerLeavesNoLine() {
        val q = InboxQueue().listChanged(all.map { it.id }).begin(a, "x", "Allowed", all)
        assertEquals(listOf(b.id, f.id), q.end(a.id, false).show(all - a))
        // The next part of the same question is still open.
        assertEquals(emptyList<Any>(), q.end(a.id, true).dropIfOpen(a.id).answers)
    }

    @Test fun newItemsDontStealTheOpenOneAndFoldingStays() {
        val q = InboxQueue().listChanged(listOf(b.id, f.id)).listChanged(all.map { it.id })
        assertEquals(b.id, q.openID(all))
        assertNull(q.toggle(b.id, all).openID(all))
    }
}
