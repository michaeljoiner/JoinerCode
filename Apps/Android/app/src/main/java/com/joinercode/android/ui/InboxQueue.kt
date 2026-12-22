package com.joinercode.android.ui

import com.joinercode.android.protocol.Attention
import com.joinercode.android.store.NeedsYouOrder

/** One thing waiting on the owner, on one computer. */
data class InboxEntry(val computerID: String, val item: NeedsYouOrder.Item) {
    enum class Dot { STOPPED, DANGER, QUIET }

    val id: String get() = computerID + "/" + item.id
    private val attention: Attention? get() = (item as? NeedsYouOrder.Item.Card)?.attention

    /** An agent can't go on until this is answered: a question, a permission request or a failure. */
    val isStopped: Boolean get() = attention?.let { it.asksOwner || it.isFailure || it.kind == "error" } ?: false

    val dot: Dot get() = when {
        !isStopped -> Dot.QUIET
        attention?.let { it.isFailure || it.kind == "error" || it.request?.destructive == true } == true -> Dot.DANGER
        else -> Dot.STOPPED
    }

    companion object {
        /** As the page lists them: the stopped ones first, each part in [NeedsYouOrder]. */
        fun listed(entries: List<InboxEntry>): List<InboxEntry> =
            entries.sortedWith(compareBy({ !it.isStopped }, { it.item.group }, { it.item.createdAt }, { it.id }))
    }
}

/** An answer given here, as the grey line that takes the item's place. [after]: the row above it, null at the top. */
data class InboxAnswer(val id: String, val title: String, val outcome: String, val stopped: Boolean, val after: String?,
                       val confirmed: Boolean = false)

sealed interface InboxRow {
    val entryID: String
    data class Waiting(val entry: InboxEntry) : InboxRow { override val entryID get() = entry.id }
    data class Answered(val answer: InboxAnswer) : InboxRow { override val entryID get() = answer.id }
}

/**
 * Which item is open and what was answered here (InboxQueue.swift). Plain values: every change gives a new
 * one. An answer shows only once the computer took it and the item is gone.
 */
data class InboxQueue(
    /** The owner's pick. Null: the first item. Empty: everything folded. */
    val picked: String? = null,
    val answers: List<InboxAnswer> = emptyList(),
    val ids: List<String> = emptyList(),
    /** Counts the times the next item opened by itself, so the page can hold its buttons for a moment. */
    val advanced: Int = 0,
) {
    fun openID(entries: List<InboxEntry>): String? = when {
        picked == "" -> null
        picked != null && entries.any { it.id == picked } -> picked
        else -> entries.firstOrNull()?.id
    }

    fun toggle(id: String, entries: List<InboxEntry>) = copy(picked = if (openID(entries) == id) "" else id)

    /** The list changed. When the open item went, the one after it opens; one that is open stays open. */
    fun listChanged(new: List<String>): InboxQueue {
        val open = if (picked == "") null else picked ?: ids.firstOrNull()
        val at = ids.indexOf(open)
        return when {
            open == null || at < 0 -> copy(ids = new)
            open in new -> copy(ids = new, picked = open)
            else -> copy(ids = new, picked = ids.drop(at + 1).firstOrNull { it in new }, advanced = advanced + 1)
        }
    }

    fun rows(entries: List<InboxEntry>, stopped: Boolean): List<InboxRow> {
        val live = entries.mapTo(HashSet()) { it.id }
        val rows = entries.filter { it.isStopped == stopped }.mapTo(ArrayList<InboxRow>()) { InboxRow.Waiting(it) }
        for (a in answers) if (a.confirmed && a.stopped == stopped && a.id !in live) {
            rows.add(rows.indexOfFirst { it.entryID == a.after } + 1, InboxRow.Answered(a))
        }
        return rows
    }

    fun begin(entry: InboxEntry, title: String, outcome: String, entries: List<InboxEntry>): InboxQueue {
        val section = rows(entries, entry.isStopped)
        val at = section.indexOfFirst { it.entryID == entry.id }
        return copy(answers = answers.filter { it.id != entry.id } +
            InboxAnswer(entry.id, title, outcome, entry.isStopped, section.getOrNull(at - 1)?.entryID))
    }

    fun end(id: String, ok: Boolean): InboxQueue =
        if (!ok) copy(answers = answers.filter { it.id != id })
        else copy(answers = answers.map { if (it.id == id) it.copy(confirmed = true) else it }.takeLast(KEPT))

    /** A question that came back with its next part is still open: that wasn't its outcome. */
    fun dropIfOpen(id: String): InboxQueue = if (id in ids) copy(answers = answers.filter { it.id != id }) else this

    companion object { const val KEPT = 6 }
}

/** Lets a card tell the Inbox what was answered. Absent on the agent's screen and on sheets. */
class AnswerSink(val begin: (String) -> Unit, val end: (Boolean) -> Unit)
