package com.joinercode.android

import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.store.NeedsYouOrder
import com.joinercode.android.store.StoreState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

/** Same cases as `NeedsYouOrderTests.swift` and `needs_you_order.rs`. Change all three together. */
class NeedsYouOrderTest {
    private val t0 = Instant.ofEpochSecond(1_800_000_000)

    private fun card(id: String, kind: String, secs: Long) =
        Attention(id, "s-$id", kind, id, createdAt = t0.plusSeconds(secs))

    @Test fun groups() {
        assertEquals(0, NeedsYouOrder.group("permission"))
        assertEquals(0, NeedsYouOrder.group("question"))
        assertEquals(1, NeedsYouOrder.PROPOSAL_GROUP)
        assertEquals(2, NeedsYouOrder.group("error"))
        assertEquals(2, NeedsYouOrder.group("limit"))
        assertEquals(2, NeedsYouOrder.group("resources"))
        assertEquals(3, NeedsYouOrder.group("idle"))
        // A kind this build doesn't know sits with the failures.
        assertEquals(2, NeedsYouOrder.group("somethingNew"))
    }

    @Test fun mixedCards() {
        val input = listOf(
            card("idle-old", "idle", 0),
            card("err-new", "error", 50),
            card("perm-new", "permission", 40),
            card("limit-old", "limit", 5),
            card("q-old", "question", 10),
            card("res-mid", "resources", 20),
            card("tie-b", "question", 30),
            card("tie-a", "permission", 30),
        )
        assertEquals(
            listOf("q-old", "tie-a", "tie-b", "perm-new", "limit-old", "res-mid", "err-new", "idle-old"),
            NeedsYouOrder.sorted(input).map { it.id },
        )
    }

    @Test fun proposalsSitBetweenQuestionsAndFailures() {
        val proposal = Proposal("pr1", "p1", kind = "idea", title = "Split", createdAt = t0.minusSeconds(100))
        val items = NeedsYouOrder.merged(listOf(card("idle", "idle", 0), card("err", "error", -200), card("q", "question", 100)),
            listOf(proposal))
        assertEquals(listOf("attention:q", "proposal:pr1", "attention:err", "attention:idle"), items.map { it.id })
    }

    @Test fun emptyStaysEmpty() {
        assertTrue(NeedsYouOrder.sorted(emptyList()).isEmpty())
    }

    // The store's two derived lists.

    private val failed = card("fail", "error", 0).copy(sessionID = "s1", failure = ChatFailure(ChatFailure.START_FAILED, detail = "exit 1"))
    private val plainError = card("err", "error", 1).copy(sessionID = "s1")
    private val question = card("q", "question", 5).copy(sessionID = "s1")
    private val idle = card("idle", "idle", -5).copy(sessionID = "s2")
    private val state = StoreState(attention = listOf(idle, plainError, failed, question))

    @Test fun inboxAttentionHasEveryCardInOrder() {
        assertEquals(listOf("q", "fail", "err", "idle"), state.inboxAttention.map { it.id })
    }

    @Test fun cardsForAddsFailureCardsToRequests() {
        assertEquals(listOf("q"), state.requestsFor("s1").map { it.id })
        assertEquals(listOf("q", "fail"), state.cardsFor("s1").map { it.id })
        assertTrue(state.cardsFor("s2").isEmpty())
        assertEquals("fail", state.failureFor("s1")?.id)
        assertNull(state.failureFor("s2"))
    }
}
