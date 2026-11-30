package com.joinercode.android

import com.joinercode.android.feed.Delivery
import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.FeedMerge
import com.joinercode.android.feed.FeedModel
import com.joinercode.android.feed.PeerRun
import com.joinercode.android.feed.PreviewablePaths
import com.joinercode.android.feed.ToolInfo
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.ReadableEvent
import com.joinercode.android.protocol.ReadablePatchHunk
import com.joinercode.android.protocol.ReadablePeer
import com.joinercode.android.protocol.ReadablePeerText
import com.joinercode.android.protocol.ReadableToolCall
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.ReadableTurnsPage
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID

private val t0: Instant = Instant.ofEpochSecond(1_794_000_000)
private fun owner(id: String, text: String, at: Instant = t0) = ReadableTurn(id, "owner", text, at = at)
private fun agent(id: String, text: String, streaming: Boolean? = null) = ReadableTurn(id, "agent", text, at = t0, streaming = streaming)
private fun tool(id: String, name: String = "Bash", at: Instant = t0) = ReadableTurn(id, "tool", "$name x", at = at, tool = name)

class FeedMergeTest {
    @Test fun deduplicatedKeepsLastCopyInFirstPlace() {
        val out = FeedMerge.deduplicated(listOf(agent("a", "1"), tool("t"), agent("a", "2")))
        assertEquals(listOf("t", "a"), out.map { it.id })
        assertEquals("2", out.last().text)
    }

    @Test fun shownPendingMatchesByTextThenByTime() {
        val p1 = FeedMerge.Pending(UUID.randomUUID(), "fix the  build [Image #1]", t0)
        val p2 = FeedMerge.Pending(UUID.randomUUID(), "second", t0.plusSeconds(1))
        // Same text after normalizing.
        assertEquals(setOf(p1.id), FeedMerge.shownPending(listOf(p1, p2), listOf(owner("u", "fix the build"))))
        // Reworded: takes the oldest unmatched one sent before it.
        assertEquals(setOf(p1.id), FeedMerge.shownPending(listOf(p1, p2), listOf(owner("u", "something else", t0.plusSeconds(2)))))
        // A turn from long before both clears nothing.
        assertTrue(FeedMerge.shownPending(listOf(p2), listOf(owner("u", "other", t0.minusSeconds(60)))).isEmpty())
    }

    @Test fun arrivedAndIsSent() {
        val turns = listOf(owner("u1", "old", t0.minusSeconds(600)), owner("u2", "deploy now please", t0.plusSeconds(1)))
        assertTrue(FeedMerge.arrived("deploy now", t0, turns))
        assertFalse(FeedMerge.arrived("old", t0, turns))
        assertTrue(FeedMerge.isSent(ReadableTurn("c", "event", "/model opus", event = ReadableEvent("command"))))
        assertFalse(FeedMerge.isSent(owner("p", "Message from kernel (another agent, not the user): hi")))
    }

    @Test fun deliveryResults() {
        assertEquals(FeedMerge.SendResult.Uncertain, FeedMerge.sendResult(RequestError(RequestError.TIMEOUT)))
        assertEquals(FeedMerge.SendResult.Refused("nope"), FeedMerge.sendResult(RequestError("nope")))
    }

    @Test fun followGivesUpOnlyAfterARefusal() = runTest {
        var refreshed = 0
        val refused = FeedMerge.follow("hi", t0, FeedMerge.SendResult.Refused("no"), { true }, { false },
            { refreshed++; emptyList() }, sleep = {})
        assertEquals(FeedMerge.Arrival.Refused("no"), refused)
        assertEquals(2, refreshed)
        val seen = FeedMerge.follow("hi", t0, FeedMerge.SendResult.Sent, { true }, { false },
            { listOf(owner("u", "hi", t0)) }, sleep = {})
        assertEquals(FeedMerge.Arrival.Arrived, seen)
        val quiet = FeedMerge.follow("hi", t0, FeedMerge.SendResult.Uncertain, { true }, { false }, { emptyList() }, sleep = {})
        assertEquals(FeedMerge.Arrival.Unconfirmed, quiet)
    }

    @Test fun matchesIgnoresCaseAndAccents() {
        val turns = listOf(agent("a", "Café opened"), tool("t"))
        assertEquals(listOf("a"), FeedMerge.matches("cafe", turns, setOf("a", "t")))
        assertTrue(FeedMerge.matches("cafe", turns, setOf("t")).isEmpty())
    }
}

class FeedItemsTest {
    @Test fun buildFoldsToolsAndSplitsPeers() {
        val todos = ReadableTurn("plan", "tool", "TodoWrite", at = t0, tool = "TodoWrite",
            call = ReadableToolCall(todos = listOf(com.joinercode.android.protocol.ReadableTodo("a"))))
        val peerIn = owner("p", "Message from kernel (another agent, not the user): kernel: ready\n\nMessage from JoinerCode: note")
        val peerOut = ReadableTurn("o", "tool", "message_send", at = t0, tool = "mcp__joiner__message_send",
            call = ReadableToolCall(input = "go", peer = ReadablePeer("kernel", "outgoing")))
        val thinking = tool("th", "Thinking")
        val turns = listOf(owner("u", "hi"), tool("t1"), thinking, tool("t2", "Read"), todos, agent("a", "ok"), peerIn, peerOut,
            ReadableTurn("e", "event", "Worked for 2m", event = ReadableEvent("duration")))
        val clean = FeedItem.build(turns, isSubagent = false, detailed = false)
        assertEquals(listOf("u", "tools:t1", "plan", "a", "p#peer0", "p#peer1", "o"), clean.map { it.id })
        assertEquals(2, (clean[1] as FeedItem.Tools).turns.size)
        val first = (clean[4] as FeedItem.Peer).turn
        assertEquals("ready", first.text)
        assertEquals("kernel", first.event?.peer?.name)
        val detailed = FeedItem.build(turns, isSubagent = false, detailed = true)
        assertEquals(3, (detailed[1] as FeedItem.Tools).turns.size)
        assertTrue(detailed.last() is FeedItem.Event)
        assertTrue(FeedItem.build(listOf(owner("u", "brief")), isSubagent = true, detailed = false).single() is FeedItem.Brief)
    }

    @Test fun peerRunsAndStamps() {
        fun inc(id: String, at: Instant) = ReadableTurn(id, "event", "m", at = at, event = ReadableEvent("peer", peer = ReadablePeer("kernel", "incoming")))
        fun out(id: String, to: String) = ReadableTurn(id, "tool", "s", at = t0.plusSeconds(1000), call = ReadableToolCall(input = "x", peer = ReadablePeer(to, "outgoing")))
        val items = FeedItem.build(listOf(inc("i1", t0), inc("i2", t0), out("o1", "kernel"), out("o2", "shop")), false, true)
        val (runs, stamps) = PeerRun.layout(items)
        assertEquals(PeerRun(first = true, last = false), runs["i1"])
        assertEquals(PeerRun(first = false, last = true), runs["i2"])
        assertEquals("kernel, shop", runs["o1"]?.recipients)
        assertTrue(runs["o2"]!!.delivered && runs["o2"]!!.last)
        assertEquals(setOf("o1"), stamps.keys)
    }

    @Test fun toolLabels() {
        val edit = ReadableTurn("e", "tool", "Edit", tool = "Edit", call = ReadableToolCall(path = "/a",
            patch = listOf(ReadablePatchHunk(1, 1, listOf("+a", "+b", "-c", " d")))))
        val label = ToolInfo.label(listOf(tool("r", "Read"), tool("r2", "read"), tool("b"), edit, tool("m", "mcp__joiner__ui_tap"), tool("m2", "mcp__joiner__x")))
        assertEquals("Read 2 files, ran 1 command, edited 1 file +2 −1, called joiner 2 times", label)
    }

    @Test fun previewablePaths() {
        assertEquals(listOf("out/site/index.html", "notes.md"), PreviewablePaths.find("Wrote out/site/index.html and `notes.md`, see https://x.io/a.html."))
    }

    @Test fun peerTextHandBack() {
        val m = ReadablePeerText.parse("<agent-message from=\"abc\">\n[Subagent hand-back] trust note. The report follows:\n  Line one\n  Line two\n</agent-message>")!!.single()
        assertEquals("abc", m.agentID); assertEquals("Line one\nLine two", m.body)
        val d = ReadablePeerText.parse("Message from JoinerCode: JoinerCode digest (automatic, not from the user): - a done\nCheck peers_list and task_list, then decide the next step.")!!.single()
        assertTrue(d.digest); assertEquals("- a done", d.body)
        assertNull(ReadablePeerText.parse("just text"))
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class FeedModelTest {
    private fun page(vararg turns: ReadableTurn, cursor: String? = turns.lastOrNull()?.id, revision: String? = null, order: List<String>? = null, hasEarlier: Boolean? = null) =
        JoinerWire.json.encodeToString(ReadableTurnsPage.serializer(), ReadableTurnsPage(true, turns.toList(), cursor, hasEarlier = hasEarlier, revision = revision, order = order))

    @Test fun firstPageThenDeltaThenNewTurn() = runTest {
        val asked = ArrayList<String?>()
        val replies = ArrayDeque(listOf(
            page(owner("u1", "hi"), agent("a1", "Hel", streaming = true), revision = "r1", hasEarlier = true),
            JoinerWire.json.encodeToString(ReadableTurnsPage.serializer(), ReadableTurnsPage(true,
                listOf(ReadableTurn("a1", "agent", "lo", at = t0, textFrom = 3), tool("t1")), "t1", revision = "r2", order = listOf("u1", "a1", "t1"))),
        ))
        val model = FeedModel("s1", request = { c, _ -> asked += (c as Command.ReadableTurns).after; replies.removeFirst() },
            scope = this, decodeContext = coroutineContext)
        model.refresh()
        assertEquals(listOf("u1", "a1"), model.state.value.turns.map { it.id })
        assertTrue(model.state.value.hasEarlier)
        model.refresh()
        assertEquals("Hello", model.state.value.turns[1].text)
        assertEquals(listOf("u1", "a1", "t1"), model.state.value.turns.map { it.id })
        assertEquals(listOf("delta::", "delta:r1:a1"), asked)
        assertEquals(listOf("u1", "a1", "tools:t1"), model.state.value.items.map { it.id })
    }

    @Test fun aDeltaThatDoesNotFitAsksAgainForWholeTurns() = runTest {
        val asked = ArrayList<String?>()
        val replies = ArrayDeque(listOf(
            page(agent("a1", "Hello"), revision = "r1"),
            JoinerWire.json.encodeToString(ReadableTurnsPage.serializer(), ReadableTurnsPage(true,
                listOf(ReadableTurn("a1", "agent", "x", at = t0, textFrom = 99)), "a1", revision = "r2", order = listOf("a1"))),
            page(agent("a1", "Hello world"), revision = "r3"),
        ))
        val model = FeedModel("s1", request = { c, _ -> asked += (c as Command.ReadableTurns).after; replies.removeFirst() },
            scope = this, decodeContext = coroutineContext)
        model.refresh(); model.refresh()
        assertEquals(listOf("delta::", "delta:r1:a1", "delta::a1"), asked)
        assertEquals("Hello world", model.state.value.turns.single().text)
    }

    @Test fun mergeDropsGoneStreamingTurnsAndReplacesAnotherConversation() = runTest {
        val model = FeedModel("s1", request = { _, _ -> null }, scope = this, decodeContext = coroutineContext)
        model.apply(ReadableTurnsPage(true, listOf(owner("u1", "a"), agent("s", "partial", streaming = true), tool("t0")), "t0"), first = true)
        model.apply(ReadableTurnsPage(true, listOf(tool("t0"), agent("a2", "final")), "a2"))
        assertEquals(listOf("u1", "t0", "a2"), model.state.value.turns.map { it.id })
        model.apply(ReadableTurnsPage(true, listOf(owner("x1", "fork")), "x1", hasEarlier = false))
        assertEquals(listOf("x1"), model.state.value.turns.map { it.id })
        model.apply(ReadableTurnsPage(false, reason = "gone"))
        assertEquals(false, model.state.value.available)
        assertTrue(model.state.value.turns.isEmpty())
    }

    @Test fun pendingBubbleClearsWhenTheMessageShowsUp() = runTest(StandardTestDispatcher()) {
        var transcript = listOf(owner("u1", "first"))
        val model = FeedModel("s1", request = { c, _ ->
            when (c) {
                is Command.Message -> """{"delivery":"sent"}"""
                else -> page(*transcript.toTypedArray())
            }
        }, scope = this, decodeContext = coroutineContext)
        model.refresh()
        model.deliver("ship it", now = Instant.now())
        assertEquals(Delivery.SENT, model.state.value.pending.single().delivery)
        transcript = transcript + owner("u2", "ship it", Instant.now())
        advanceUntilIdle()
        assertTrue(model.state.value.pending.isEmpty())
        assertEquals(listOf("u1", "u2"), model.state.value.turns.map { it.id })
    }

    @Test fun refusedMessageIsMarkedNotDelivered() = runTest(StandardTestDispatcher()) {
        val model = FeedModel("s1", request = { c, _ ->
            if (c is Command.Message) throw RequestError("this device is read-only") else page(owner("u1", "first"))
        }, scope = this, decodeContext = coroutineContext)
        model.refresh()
        model.deliver("hi")
        advanceUntilIdle()
        val p = model.state.value.pending.single()
        assertEquals(Delivery.NOT_DELIVERED, p.delivery)
        assertEquals("this device is read-only", p.reason)
    }
}
