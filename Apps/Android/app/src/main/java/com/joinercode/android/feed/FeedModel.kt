package com.joinercode.android.feed

import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.MessageDelivery
import com.joinercode.android.protocol.MessageReceipt
import com.joinercode.android.protocol.ReadableCursor
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.ReadableTurnsPage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant
import java.util.UUID

data class FeedState(
    val turns: List<ReadableTurn> = emptyList(),
    val items: List<FeedItem> = emptyList(),
    val runs: Map<String, PeerRun> = emptyMap(),
    val stamps: Map<String, Instant> = emptyMap(),
    /** Null until the first reply arrives. */
    val available: Boolean? = null,
    val reason: String? = null,
    val hasEarlier: Boolean = false,
    val loadingEarlier: Boolean = false,
    val pending: List<PendingMessage> = emptyList(),
    val loadError: String? = null,
    /** The owner's attached pictures by path, as the image a step got when the agent read one. */
    val ownerPictures: Map<String, com.joinercode.android.protocol.ReadableImage> = emptyMap(),
)

/**
 * Fetches and holds one conversation (ReadableModel in ReadableView.swift). Pages are upserts keyed by turn
 * id; delta pages are expanded against what is held. Use from one thread (the main dispatcher in the app,
 * the test dispatcher in tests): like the Swift model on the main actor, its state only changes between
 * suspension points.
 */
class FeedModel(
    private val sessionID: String,
    private val subagentID: String? = null,
    private val request: suspend (Command, Long) -> String?,
    private val isConnected: () -> Boolean = { true },
    private val isWorking: () -> Boolean = { false },
    private val scope: CoroutineScope,
    detailed: Boolean = false,
    /** The Mac's latest word on a delivery id, for an event that came in before the send's reply. */
    private val deliveryOf: (String) -> MessageDelivery? = { null },
    private val decodeContext: kotlin.coroutines.CoroutineContext = Dispatchers.Default,
) {
    private val _state = MutableStateFlow(FeedState())
    val state: StateFlow<FeedState> = _state

    var detailed: Boolean = detailed
        set(value) { if (field != value) { field = value; rebuild(_state.value.turns) } }

    private var cap = MAX_TURNS
    private var fetching = false
    private var again = false
    private var cursor: String? = null
    private var deltas: Boolean? = null
    private var revision: String? = null
    private var generation = 0
    private val asksForDeltas get() = subagentID == null && deltas != false

    private fun update(f: (FeedState) -> FeedState) { _state.value = f(_state.value) }

    private fun rebuild(turns: List<ReadableTurn>) {
        val items = FeedItem.build(turns, subagentID != null, detailed)
        val (runs, stamps) = PeerRun.layout(items)
        val owned = ReadableAttachments.ownerImages(turns)
        val pictures = if (owned.isEmpty()) emptyMap() else ReadableAttachments.readImages(turns, owned)
        update { it.copy(turns = turns, items = items, runs = runs, stamps = stamps, ownerPictures = pictures) }
    }

    private fun command(after: String?): Command =
        subagentID?.let { Command.SubagentTurns(sessionID, it, after) } ?: Command.ReadableTurns(sessionID, after)

    private suspend fun decode(json: String?): ReadableTurnsPage {
        json ?: throw IllegalStateException("The computer sent an empty reply.")
        return withContext(decodeContext) { JoinerWire.json.decodeFromString(ReadableTurnsPage.serializer(), json) }
    }

    /**
     * Fetches what is new since the newest turn held. Overlapping calls collapse into one follow-up;
     * `restart` starts over instead (after a reconnect the one in flight went out on the old link).
     */
    suspend fun refresh(restart: Boolean = false) {
        if (fetching && !restart) { again = true; return }
        generation += 1
        val gen = generation
        fetching = true
        try {
            var failures = 0
            do {
                again = false
                val turns = _state.value.turns
                val after = if (turns.isEmpty()) null else (cursor ?: turns.last().id)
                val delta = asksForDeltas
                val asked = if (delta) ReadableCursor.delta(if (turns.isEmpty()) null else revision, after) else after
                try {
                    var page = decode(request(command(asked), 15_000))
                    if (gen != generation) return
                    update { it.copy(loadError = null) }
                    if (delta && page.available) {
                        deltas = page.revision != null
                        revision = page.revision
                        val whole = page.expanded(_state.value.turns)
                        if (whole == null) { revision = null; again = true; continue }
                        page = whole
                    }
                    apply(page, first = after == null)
                } catch (e: Exception) {
                    if (e is kotlinx.coroutines.CancellationException) throw e
                    if (gen != generation) return
                    failures += 1
                    if (!isConnected()) { update { it.copy(loadError = "Waiting for the computer.") }; return }
                    if (failures >= 3) { update { it.copy(loadError = "Couldn't load the conversation. ${e.message ?: ""}".trim()) }; return }
                    delay(1_000L * failures)
                    if (gen != generation) return
                    again = true
                }
            } while (again)
        } finally {
            if (gen == generation) fetching = false
        }
    }

    /** Up to 150 turns before the oldest one held. */
    suspend fun showEarlier() {
        val s = _state.value
        val oldest = s.turns.firstOrNull()?.id ?: return
        if (!s.hasEarlier || s.loadingEarlier) return
        update { it.copy(loadingEarlier = true) }
        try {
            val back = ReadableCursor.before(oldest)
            val asked = if (asksForDeltas && deltas == true) ReadableCursor.delta(null, back) else back
            val page = runCatching { decode(request(command(asked), 30_000)) }.getOrNull() ?: return
            val more = page.hasEarlier
            if (!page.available || more == null) { update { it.copy(hasEarlier = false) }; return }
            val known = _state.value.turns.map { it.id }.toSet()
            val older = FeedMerge.deduplicated(page.turns).filter { it.id !in known }
            update { it.copy(hasEarlier = more && older.isNotEmpty()) }
            if (older.isEmpty()) return
            cap += older.size
            rebuild(FeedMerge.deduplicated(older + _state.value.turns))
        } finally {
            update { it.copy(loadingEarlier = false) }
        }
    }

    /** Merges a page (ReadableModel.apply). */
    fun apply(rawPage: ReadableTurnsPage, first: Boolean = false) {
        val page = rawPage.copy(turns = FeedMerge.deduplicated(rawPage.turns))
        update { it.copy(available = page.available, reason = page.reason) }
        if (!page.available) {
            cursor = null; revision = null
            update { it.copy(turns = emptyList(), items = emptyList(), runs = emptyMap(), stamps = emptyMap()) }
            return
        }
        page.cursor?.let { cursor = it }
        var turns = _state.value.turns
        if (first || turns.isEmpty()) page.hasEarlier?.let { more -> update { it.copy(hasEarlier = more) } }
        val before = turns
        val known = HashMap<String, Int>()
        turns.forEachIndexed { i, t -> known[t.id] = i }
        // A new owner line may be one of our pending messages showing up: matched by text.
        val sent = if (turns.isEmpty()) emptyList() else page.turns.filter { known[it.id] == null && FeedMerge.isSent(it) }
        val pending = _state.value.pending
        if (sent.isNotEmpty() && pending.isNotEmpty()) {
            val shown = FeedMerge.shownPending(pending.map { FeedMerge.Pending(it.id, it.text, it.at) }, sent)
            if (shown.isNotEmpty()) update { s -> s.copy(pending = s.pending.filter { it.id !in shown }) }
        }
        if (turns.isNotEmpty() && page.turns.isNotEmpty() && page.turns.none { known[it.id] != null }) {
            // Shares nothing with what is held: a different conversation (resume or fork).
            turns = page.turns
            cap = MAX_TURNS
            val more = page.hasEarlier ?: false
            update { it.copy(hasEarlier = more) }
        } else if (page.turns.isNotEmpty()) {
            val pageIDs = page.turns.map { it.id }.toSet()
            val cut = page.turns.mapNotNull { known[it.id] }.minOrNull() ?: turns.size
            val merged = ArrayList<ReadableTurn>()
            merged += turns.subList(0, cut).filter { it.id !in pageIDs && it.streaming != true }
            merged += page.turns
            merged += turns.subList(cut, turns.size).filter { it.id !in pageIDs && it.streaming != true }
            turns = FeedMerge.deduplicated(merged)
        }
        if (turns.size > cap) {
            turns = turns.drop(turns.size - cap)
            update { it.copy(hasEarlier = true) }
        }
        if (turns != before || _state.value.items.isEmpty()) rebuild(turns)
    }

    // MARK: Messages on their way

    fun dropPending(id: UUID) = update { s -> s.copy(pending = s.pending.filter { it.id != id }) }

    private fun reduce(id: UUID, e: DeliveryMachine.Event) = update { s ->
        s.copy(pending = s.pending.map { if (it.id == id) DeliveryMachine.reduce(it, e) else it })
    }

    private fun pending(id: UUID) = _state.value.pending.firstOrNull { it.id == id }
    private fun isPending(id: UUID) = pending(id) != null

    /** The Mac's delivery events, as the store holds them. Settles the bubbles they name. */
    fun onDeliveries(deliveries: Map<String, MessageDelivery>) {
        val mine = _state.value.pending.filter { p -> p.deliveryID?.let { deliveries[it] } != null }
        for (p in mine) deliveries[p.deliveryID]?.let { reduce(p.id, DeliveryMachine.Event.Update(it)) }
    }

    /** Sends a message and follows it until it is delivered or not. Never throws. */
    suspend fun deliver(text: String, now: Instant = Instant.now()) {
        val p = PendingMessage(UUID.randomUUID(), text, now)
        update { it.copy(pending = it.pending + p) }
        send(p.id, text)
    }

    /**
     * Sends again in the same bubble. A message the Mac tracked and called not delivered goes again at once;
     * otherwise this first checks that it didn't arrive late.
     */
    suspend fun resend(id: UUID) {
        val p = pending(id) ?: return
        if (!p.tracked) {
            reduce(id, DeliveryMachine.Event.Failed(uncertain = true, why = ""))
            refresh()
            if (!isPending(id)) return
            if (FeedMerge.arrived(p.text, p.at, _state.value.turns)) { dropPending(id); return }
        }
        reduce(id, DeliveryMachine.Event.Resent(Instant.now()))
        send(id, p.text)
    }

    private suspend fun send(id: UUID, text: String) {
        val result = try {
            val receipt = MessageReceipt.parse(request(Command.Message(sessionID, text), 15_000))
            reduce(id, DeliveryMachine.Event.Replied(receipt))
            if (receipt.queued) FeedMerge.SendResult.Queued else FeedMerge.SendResult.Sent
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            val r = FeedMerge.sendResult(e)
            reduce(id, DeliveryMachine.Event.Failed(r == FeedMerge.SendResult.Uncertain, (r as? FeedMerge.SendResult.Refused)?.why ?: ""))
            r
        }
        val p = pending(id) ?: return
        val tracked = p.deliveryID
        if (tracked != null) {
            // The Mac reports what happens: its events settle the bubble (see onDeliveries). No transcript polling.
            deliveryOf(tracked)?.let { reduce(id, DeliveryMachine.Event.Update(it)) }
            return
        }
        if (result is FeedMerge.SendResult.Refused) return
        // Fallback for agents whose deliveries the Mac doesn't report: follow the transcript.
        val since = p.at
        scope.launch {
            val arrival = FeedMerge.follow(text, since, result,
                stillPending = { isPending(id) },
                working = isWorking,
                refresh = { refresh(); _state.value.turns })
            if (!isPending(id)) return@launch
            if (arrival == FeedMerge.Arrival.Arrived) dropPending(id) else reduce(id, DeliveryMachine.Event.Followed(arrival))
        }
    }

    /** A step's whole output, for a step whose page cut it short. */
    suspend fun fullOutput(turnID: String): ReadableTurn? = runCatching {
        decode(request(Command.ReadableTurns(sessionID, ReadableCursor.output(turnID)), 20_000))
    }.getOrNull()?.turns?.firstOrNull { it.id == turnID && it.call?.outputCut != true }

    companion object {
        const val MAX_TURNS = 500
    }
}
