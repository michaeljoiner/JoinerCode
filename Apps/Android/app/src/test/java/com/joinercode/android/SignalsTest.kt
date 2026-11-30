package com.joinercode.android

import com.joinercode.android.approvals.QuestionChoices
import com.joinercode.android.approvals.RequestSummary
import com.joinercode.android.feed.Delivery
import com.joinercode.android.feed.DeliveryMachine
import com.joinercode.android.feed.FeedMerge
import com.joinercode.android.feed.FeedModel
import com.joinercode.android.feed.PendingMessage
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DeliveryState
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.MessageDelivery
import com.joinercode.android.protocol.MessageReceipt
import com.joinercode.android.protocol.ReadableTurnsPage
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.store.ClientStore
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID

/**
 * The hook-driven fields from PROTOCOL-A (SessionSignals.swift): permission and question cards, message
 * delivery and turn markers. The JSON is written in the shape Swift's synthesized Codable produces.
 */
class SignalsTest {
    private fun decode(json: String) = ServerEvent.decode(JoinerWire.json.parseToJsonElement(json))

    private val bashCard = """{"attentionRaised":{"_0":{"id":"a1","sessionID":"s1","kind":"permission","title":"Allow Bash?",
        "detail":"git push","options":[{"id":"allow","label":"Allow","keystrokes":"","isPrimary":true,"role":"allow"},
        {"id":"always","label":"Always allow","keystrokes":"","isPrimary":false,"role":"allowAlways"},
        {"id":"deny","label":"Deny","keystrokes":"","isPrimary":false,"role":"deny"}],"acceptsText":false,
        "createdAt":"2026-11-17T10:00:00Z","version":1,
        "request":{"tool":"Bash","command":"git push","agentID":"ag1","agentType":"Explore","promptID":"p1","futureField":3}}}}"""

    @Test fun permissionCardCarriesTheRequest() {
        val a = (decode(bashCard) as ServerEvent.AttentionRaised).attention
        assertEquals("Bash", a.request?.tool)
        assertEquals("git push", a.request?.command)
        assertEquals("Explore", a.request?.agentType)
        val s = RequestSummary.of(a)
        assertEquals("Subagent (Explore) wants to run", s.verb)
        assertEquals(RequestSummary.Body.Command("git push"), s.body)
    }

    @Test fun editCardShowsFileAndDiff() {
        val json = """{"attentionRaised":{"_0":{"id":"a2","sessionID":"s1","kind":"permission","title":"Allow Edit?",
            "options":[],"acceptsText":false,"createdAt":"2026-11-17T10:00:00Z","version":1,
            "request":{"tool":"Edit","path":"/Users/me/a.swift","diff":"-old\n+new\n… 3 more lines"}}}}"""
        val s = RequestSummary.of((decode(json) as ServerEvent.AttentionRaised).attention)
        assertEquals("Wants to edit", s.verb)
        val f = s.body as RequestSummary.Body.File
        assertEquals("/Users/me/a.swift", f.path)
        assertEquals(listOf("-old", "+new", "… 3 more lines"), f.hunks.single().lines)
    }

    @Test fun webFetchCardShowsDomain() {
        val json = """{"attentionRaised":{"_0":{"id":"a3","sessionID":"s1","kind":"permission","title":"Allow WebFetch?",
            "options":[],"acceptsText":false,"createdAt":"2026-11-17T10:00:00Z","version":1,
            "request":{"tool":"WebFetch","url":"https://example.com/x","domain":"example.com"}}}}"""
        val s = RequestSummary.of((decode(json) as ServerEvent.AttentionRaised).attention)
        assertEquals(RequestSummary.Body.Domain("example.com", "https://example.com/x"), s.body)
        assertEquals("Wants to reach", s.verb)
    }

    @Test fun cardWithoutRequestStillReads() {
        val old = bashCard.replace(Regex(",\\s*\"request\":\\{[^}]*\\}"), "")
        val a = (decode(old) as ServerEvent.AttentionRaised).attention
        assertNull(a.request)
        assertEquals(RequestSummary.Body.Command("git push"), RequestSummary.of(a).body)
    }

    @Test fun multiSelectQuestionSubmitsWithDone() {
        val json = """{"attentionRaised":{"_0":{"id":"q1","sessionID":"s1","kind":"question","title":"Which colors?",
            "options":[{"id":"o0","label":"☑ Red","keystrokes":"","isPrimary":false},{"id":"o1","label":"☐ Blue","keystrokes":"","isPrimary":false},
            {"id":"done","label":"Submit","keystrokes":"","isPrimary":false}],"acceptsText":true,"createdAt":"2026-11-17T10:00:00Z","version":2,
            "request":{"tool":"AskUserQuestion","multiSelect":true}}}}"""
        val q = QuestionChoices((decode(json) as ServerEvent.AttentionRaised).attention)
        assertTrue(q.multiSelect)
        assertEquals("done", q.submit?.id)
        assertEquals(listOf("Red", "Blue"), q.rows.map { it.label })
    }

    @Test fun deliveryEventsDecode() {
        val e = decode("""{"messageDelivery":{"_0":{"id":"d1","sessionID":"s1","state":"notDelivered","text":"hi",
            "sentAt":"2026-11-17T10:00:00Z","updatedAt":"2026-11-17T10:00:12Z","reason":"The agent never took it."}}}""") as ServerEvent.Delivery
        assertEquals(DeliveryState.NOT_DELIVERED, e.delivery.deliveryState)
        assertEquals("The agent never took it.", e.delivery.reason)
        val future = decode("""{"messageDelivery":{"_0":{"id":"d2","sessionID":"s1","state":"teleported","text":"x",
            "sentAt":"2026-11-17T10:00:00Z","updatedAt":"2026-11-17T10:00:00Z"}}}""") as ServerEvent.Delivery
        assertEquals(DeliveryState.SENDING, future.delivery.deliveryState)
    }

    @Test fun turnMarkersAndAgentNotificationsDecode() {
        val m = (decode("""{"turnMarker":{"_0":{"sessionID":"s1","kind":"end","at":"2026-11-17T10:00:00Z","promptID":"p1","failed":true}}}""") as ServerEvent.Turn).marker
        assertTrue(m.isEnd); assertEquals(true, m.failed)
        val n = (decode("""{"agentNotification":{"_0":{"sessionID":"s1","body":"Build done","at":"2026-11-17T10:00:00Z"}}}""") as ServerEvent.Notification).notification
        assertNull(n.title); assertEquals("Build done", n.body)
    }

    @Test fun messageReceipt() {
        assertEquals(MessageReceipt("typed", "d1"), MessageReceipt.parse("""{"delivery":"typed","deliveryID":"d1"}"""))
        assertTrue(MessageReceipt.parse("""{"delivery":"queued"}""").queued)
        assertEquals(MessageReceipt(null, null), MessageReceipt.parse(null))
        assertEquals(MessageReceipt(null, null), MessageReceipt.parse("not json"))
    }

    @Test fun storeKeepsDeliveriesAndMarkers() {
        val store = ClientStore {}
        store.apply(decode("""{"snapshot":{"_0":{"projects":[],"accounts":[],"sessions":[],"attention":[],"harnesses":[],
            "deliveries":[{"id":"d1","sessionID":"s1","state":"sending","text":"hi","sentAt":"2026-11-17T10:00:00Z","updatedAt":"2026-11-17T10:00:00Z"}]}}}"""))
        assertEquals(DeliveryState.SENDING, store.state.value.deliveries["d1"]?.deliveryState)
        store.apply(decode("""{"turnMarker":{"_0":{"sessionID":"s1","kind":"start","at":"2026-11-17T10:00:00Z"}}}"""))
        assertEquals(1, store.state.value.turnMarkers["s1"]?.size)
        store.apply(ServerEvent.SessionRemoved("s1"))
        assertTrue(store.state.value.deliveries.isEmpty() && store.state.value.turnMarkers.isEmpty())
    }
}

class DeliveryMachineTest {
    private val t0 = Instant.ofEpochSecond(1_794_000_000)
    private val p = PendingMessage(UUID.randomUUID(), "hi", t0)
    private fun d(state: String, id: String = "d1", reason: String? = null) = MessageDelivery(id, "s1", state, "hi", t0, t0, reason = reason)
    private fun DeliveryMachine.Event.on(m: PendingMessage) = DeliveryMachine.reduce(m, this)

    @Test fun trackedSendingThenDelivered() {
        val sent = DeliveryMachine.Event.Replied(MessageReceipt("typed", "d1")).on(p)
        assertEquals(Delivery.SENDING, sent.delivery); assertEquals("d1", sent.deliveryID)
        assertEquals(Delivery.DELIVERED, DeliveryMachine.Event.Update(d("delivered")).on(sent).delivery)
    }

    @Test fun notDeliveredKeepsTheReasonAndIsFinal() {
        val sent = DeliveryMachine.Event.Replied(MessageReceipt("typed", "d1")).on(p)
        val failed = DeliveryMachine.Event.Update(d("notDelivered", reason = "Agent busy")).on(sent)
        assertEquals(Delivery.NOT_DELIVERED, failed.delivery); assertEquals("Agent busy", failed.reason)
        assertEquals(failed, DeliveryMachine.Event.Update(d("sending")).on(failed))
    }

    @Test fun otherDeliveryIDsAreIgnored() {
        val sent = DeliveryMachine.Event.Replied(MessageReceipt("typed", "d1")).on(p)
        assertEquals(sent, DeliveryMachine.Event.Update(d("delivered", id = "d9")).on(sent))
    }

    @Test fun queuedStaysQueuedWhileSending() {
        val q = DeliveryMachine.Event.Replied(MessageReceipt("queued", "d1")).on(p)
        assertEquals(Delivery.QUEUED, q.delivery)
        assertEquals(Delivery.QUEUED, DeliveryMachine.Event.Update(d("sending")).on(q).delivery)
        assertEquals(Delivery.DELIVERED, DeliveryMachine.Event.Update(d("delivered")).on(q).delivery)
    }

    @Test fun fallbackWithoutDeliveryID() {
        val sent = DeliveryMachine.Event.Replied(MessageReceipt("typed", null)).on(p)
        assertEquals(Delivery.SENT, sent.delivery)
        assertEquals(Delivery.CHECKING, DeliveryMachine.Event.Followed(FeedMerge.Arrival.Unconfirmed).on(sent).delivery)
        assertEquals(Delivery.NOT_DELIVERED, DeliveryMachine.Event.Followed(FeedMerge.Arrival.Refused("no")).on(sent).delivery)
        assertEquals(Delivery.CHECKING, DeliveryMachine.Event.Failed(uncertain = true, why = "").on(p).delivery)
    }

    @Test fun resendStartsOver() {
        val failed = DeliveryMachine.Event.Update(d("notDelivered")).on(DeliveryMachine.Event.Replied(MessageReceipt("typed", "d1")).on(p))
        val again = DeliveryMachine.Event.Resent(t0.plusSeconds(5)).on(failed)
        assertEquals(Delivery.SENDING, again.delivery); assertNull(again.deliveryID); assertEquals(t0.plusSeconds(5), again.at)
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class TrackedDeliveryTest {
    private val empty = JoinerWire.json.encodeToString(ReadableTurnsPage.serializer(), ReadableTurnsPage(true, emptyList()))

    @Test fun eventsSettleTheBubbleWithoutPolling() = runTest(StandardTestDispatcher()) {
        var fetches = 0
        var messages = 0
        val model = FeedModel("s1", request = { c, _ ->
            if (c is Command.Message) { messages++; """{"delivery":"typed","deliveryID":"d$messages"}""" } else { fetches++; empty }
        }, scope = this, decodeContext = coroutineContext)
        model.deliver("hi")
        advanceUntilIdle()
        assertEquals(0, fetches)
        val p = model.state.value.pending.single()
        assertEquals(Delivery.SENDING, p.delivery)
        model.onDeliveries(mapOf("d1" to MessageDelivery("d1", "s1", "notDelivered", "hi", reason = "Stuck")))
        assertEquals(Delivery.NOT_DELIVERED, model.state.value.pending.single().delivery)
        model.resend(p.id)
        advanceUntilIdle()
        assertEquals(0, fetches)   // a tracked message goes again without a transcript check
        assertEquals("d2", model.state.value.pending.single().deliveryID)
        model.onDeliveries(mapOf("d2" to MessageDelivery("d2", "s1", "delivered", "hi")))
        assertEquals(Delivery.DELIVERED, model.state.value.pending.single().delivery)
    }

    @Test fun anEventBeforeTheReplyStillCounts() = runTest(StandardTestDispatcher()) {
        val model = FeedModel("s1", request = { c, _ -> if (c is Command.Message) """{"delivery":"typed","deliveryID":"d1"}""" else empty },
            scope = this, decodeContext = coroutineContext,
            deliveryOf = { if (it == "d1") MessageDelivery("d1", "s1", "delivered", "hi") else null })
        model.deliver("hi")
        assertEquals(Delivery.DELIVERED, model.state.value.pending.single().delivery)
    }
}
