package com.joinercode.android.feed

import com.joinercode.android.protocol.ReadableEvent
import com.joinercode.android.protocol.ReadablePeer
import com.joinercode.android.protocol.ReadablePeerText
import com.joinercode.android.protocol.ReadableToolName
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.ToolKind
import com.joinercode.android.protocol.TurnKind
import java.time.Duration
import java.time.Instant

/** One row of the Reader (ReadableItem in ReadableTools.swift). */
sealed interface FeedItem {
    val id: String

    data class Brief(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Owner(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Agent(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Tools(val turns: List<ReadableTurn>) : FeedItem { override val id get() = "tools:" + (turns.firstOrNull()?.id ?: "") }
    data class Plan(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Question(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Proposal(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Event(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }
    data class Peer(val turn: ReadableTurn) : FeedItem { override val id get() = turn.id }

    companion object {
        /**
         * Consecutive tool calls fold into one group; only the newest plan gets its own card. The clean view
         * (`detailed` false) leaves out thinking and the CLI's chatter. Peer messages that reached the agent
         * as user text become chat bubbles, not the owner's.
         */
        fun build(turns: List<ReadableTurn>, isSubagent: Boolean, detailed: Boolean): List<FeedItem> {
            val out = ArrayList<FeedItem>()
            var run = ArrayList<ReadableTurn>()
            val lastPlan = turns.lastOrNull { ReadableToolName.kind(it.tool) == ToolKind.PLAN && it.call?.todos?.isNotEmpty() == true }?.id
            fun flush() { if (run.isNotEmpty()) { out.add(Tools(run)); run = ArrayList() } }
            // Picture paths the owner's messages attached so far (ReadableAttachments).
            val owned = HashSet<String>()
            for (t in turns) {
                if (!detailed) {
                    if (t.turnKind == TurnKind.EVENT && !cleanShows(t.event?.style ?: "info")) continue
                    if (t.tool == ReadableToolName.THINKING) continue
                }
                when (t.turnKind) {
                    TurnKind.OWNER -> {
                        flush()
                        val messages = if (isSubagent) null else ReadablePeerText.parse(t.text)
                        if (messages != null) {
                            messages.forEachIndexed { i, m ->
                                if (m.body.isEmpty()) return@forEachIndexed
                                out.add(Peer(ReadableTurn(
                                    id = if (messages.size == 1) t.id else t.id + "#peer$i", kind = "event", text = m.body, at = t.at,
                                    event = ReadableEvent("peer", peer = ReadablePeer(m.name, "incoming", if (m.digest) true else null, m.agentID)),
                                )))
                            }
                        } else {
                            if (!isSubagent) owned.addAll(ReadableAttachments.split(t.text).paths)
                            out.add(if (isSubagent) Brief(t) else Owner(t))
                        }
                    }
                    TurnKind.AGENT -> { flush(); out.add(Agent(t)) }
                    TurnKind.EVENT -> { flush(); out.add(if (t.event?.style == "peer") Peer(t) else Event(t)) }
                    TurnKind.TOOL -> {
                        val own = standalone(t)
                        when {
                            own != null -> { flush(); out.add(own) }
                            t.id == lastPlan -> { flush(); out.add(Plan(t)) }
                            t.call?.peer != null -> { flush(); out.add(Peer(t)) }
                            // A step that read the owner's picture: it shows on their bubble, not here.
                            else -> run.add(ReadableAttachments.hidingOwnerImages(t, owned))
                        }
                    }
                }
            }
            flush()
            return out
        }

        fun standalone(t: ReadableTurn): FeedItem? = when (ReadableToolName.kind(t.tool)) {
            ToolKind.QUESTION -> if (t.call?.questions?.isNotEmpty() == true) Question(t) else null
            ToolKind.PLAN_PROPOSAL -> if (t.call?.input?.isNotEmpty() == true) Proposal(t) else null
            else -> null
        }

        /** CLI lines the clean view keeps. */
        fun cleanShows(style: String): Boolean = style in setOf("command", "compact", "interrupt", "warning", "error", "peer")
    }
}

val FeedItem.turnIDs: List<String>
    get() = when (this) {
        is FeedItem.Tools -> turns.map { it.id }
        is FeedItem.Peer -> listOf(turn.id.substringBefore("#peer"))
        is FeedItem.Brief -> listOf(turn.id)
        is FeedItem.Owner -> listOf(turn.id)
        is FeedItem.Agent -> listOf(turn.id)
        is FeedItem.Plan -> listOf(turn.id)
        is FeedItem.Question -> listOf(turn.id)
        is FeedItem.Proposal -> listOf(turn.id)
        is FeedItem.Event -> listOf(turn.id)
    }

/** What kind of row a peer turn is (PeerKind in ReadablePeers.swift). */
enum class PeerKind {
    DIGEST, NOTICE, CHAT;

    companion object {
        fun of(peer: ReadablePeer?): PeerKind {
            if (peer == null) return CHAT
            if (peer.digest == true) return DIGEST
            if (peer.outgoing && peer.name.trim().lowercase() in setOf("all", "everyone", "*")) return NOTICE
            if (!peer.outgoing && peer.name == "JoinerCode" && peer.agentID == null) return NOTICE
            return CHAT
        }

        /** Who a chat bubble is from, for grouping a run; null for rows that never group. */
        fun sender(turn: ReadableTurn): String? {
            val peer = turn.event?.peer ?: turn.call?.peer
            if (of(peer) != CHAT) return null
            if (peer?.outgoing == true) return "out"
            return "in:" + (peer?.agentID ?: peer?.name ?: "")
        }
    }
}

/** Where a bubble sits in a run from one sender: name on the first, tail, avatar and delivery on the last. */
data class PeerRun(val first: Boolean = true, val last: Boolean = true, val recipients: String? = null, val delivered: Boolean = false) {
    companion object {
        /** A gap this long between rows puts a time line between them. */
        const val STAMP_GAP_SECONDS = 600L

        fun sender(item: FeedItem): String? = when (item) {
            is FeedItem.Peer -> PeerKind.sender(item.turn)
            is FeedItem.Owner -> "owner"
            else -> null
        }

        private fun span(item: FeedItem): Pair<Instant, Instant>? = when (item) {
            is FeedItem.Tools -> item.turns.firstOrNull()?.let { f -> f.at to item.turns.last().at }
            is FeedItem.Brief -> item.turn.at to item.turn.at
            is FeedItem.Owner -> item.turn.at to item.turn.at
            is FeedItem.Agent -> item.turn.at to item.turn.at
            is FeedItem.Plan -> item.turn.at to item.turn.at
            is FeedItem.Question -> item.turn.at to item.turn.at
            is FeedItem.Proposal -> item.turn.at to item.turn.at
            is FeedItem.Event -> item.turn.at to item.turn.at
            is FeedItem.Peer -> item.turn.at to item.turn.at
        }

        /** Runs for every bubble and the rows that get a time line above them, keyed by item id. Linear. */
        fun layout(items: List<FeedItem>): Pair<Map<String, PeerRun>, Map<String, Instant>> {
            val senders = items.map { sender(it) }
            val runs = HashMap<String, PeerRun>()
            var i = 0
            while (i < items.size) {
                val me = senders[i]
                if (me == null) { i++; continue }
                var end = i
                while (end + 1 < items.size && senders[end + 1] == me) end++
                val names = ArrayList<String>()
                if (me == "out") {
                    for (j in i..end) {
                        val t = (items[j] as? FeedItem.Peer)?.turn ?: continue
                        val n = (t.call?.peer ?: t.event?.peer)?.name ?: continue
                        if (n !in names) names.add(n)
                    }
                }
                for (j in i..end) {
                    runs[items[j].id] = PeerRun(j == i, j == end, if (j == i && names.isNotEmpty()) names.joinToString(", ") else null)
                }
                i = end + 1
            }
            loop@ for (j in items.indices.reversed()) {
                when (val item = items[j]) {
                    is FeedItem.Agent, is FeedItem.Question, is FeedItem.Proposal -> break@loop
                    is FeedItem.Peer -> {
                        val s = senders[j] ?: continue@loop
                        if (s == "out" && !item.turn.failed) runs[item.id] = runs[item.id]!!.copy(delivered = true)
                        break@loop
                    }
                    is FeedItem.Owner -> { runs[item.id] = runs[item.id]!!.copy(delivered = true); break@loop }
                    else -> continue@loop
                }
            }
            val stamps = HashMap<String, Instant>()
            var previous: Instant? = null
            for (item in items) {
                val (start, end) = span(item) ?: continue
                val p = previous
                if (p != null && Duration.between(p, start).seconds > STAMP_GAP_SECONDS) stamps[item.id] = start
                previous = end
            }
            return runs to stamps
        }
    }
}

/** Labels for folded tool runs (ReadableToolInfo). */
object ToolInfo {
    /** "Read 3 files, ran 2 commands, edited 2 files +40 −3, called joiner 3 times". */
    fun label(ts: List<ReadableTurn>): String {
        var thought = 0.0; var thoughts = 0; var reads = 0; var searches = 0; var commands = 0; var fetches = 0; var agents = 0; var other = 0
        var plan = false
        val edited = HashSet<String>(); var added = 0; var removed = 0
        val servers = LinkedHashMap<String, Int>()
        for (t in ts) {
            when (ReadableToolName.kind(t.tool)) {
                ToolKind.THINKING -> { thoughts++; thought += seconds(t.text) }
                ToolKind.READ -> reads++
                ToolKind.SEARCH -> searches++
                ToolKind.COMMAND -> commands++
                ToolKind.WEB -> fetches++
                ToolKind.AGENT -> agents++
                ToolKind.PLAN -> plan = true
                ToolKind.EDIT -> {
                    edited.add(t.call?.path ?: t.id)
                    for (h in t.call?.patch ?: emptyList()) {
                        added += h.lines.count { it.startsWith("+") }
                        removed += h.lines.count { it.startsWith("-") }
                    }
                }
                ToolKind.MCP -> { val s = ReadableToolName.mcpServer(t.tool) ?: "a tool"; servers[s] = (servers[s] ?: 0) + 1 }
                else -> other++
            }
        }
        fun n(k: Int, one: String, many: String) = "$k ${if (k == 1) one else many}"
        val parts = ArrayList<String>()
        if (thoughts > 0) parts.add(if (thought >= 1) "thought for " + duration(thought) else "thought")
        if (reads > 0) parts.add("read " + n(reads, "file", "files"))
        if (searches > 0) parts.add("searched " + n(searches, "time", "times"))
        if (commands > 0) parts.add("ran " + n(commands, "command", "commands"))
        if (edited.isNotEmpty()) parts.add("edited " + n(edited.size, "file", "files") + if (added + removed > 0) " +$added −$removed" else "")
        if (fetches > 0) parts.add("checked " + n(fetches, "web page", "web pages"))
        if (agents > 0) parts.add("ran " + n(agents, "subagent", "subagents"))
        for ((server, k) in servers) parts.add("called $server " + if (k == 1) "once" else "$k times")
        if (plan) parts.add("updated the plan")
        if (other > 0) parts.add("used " + n(other, "tool", "tools"))
        return parts.joinToString(", ").replaceFirstChar { it.uppercase() }
    }

    /** A step in one line: the agent's own description of a command, else the tool line. */
    fun line(t: ReadableTurn): String = t.call?.summary ?: t.text

    private fun seconds(text: String): Double {
        var total = 0.0
        val number = StringBuilder()
        for (c in text) {
            if (c.isDigit()) { number.append(c); continue }
            number.toString().toDoubleOrNull()?.let { v -> total += when (c) { 'm' -> v * 60; 'h' -> v * 3600; 's' -> v; else -> 0.0 } }
            number.clear()
        }
        return total
    }

    private fun duration(s: Double): String {
        val t = Math.round(s).toInt()
        return if (t < 60) "${t}s" else "${t / 60}m" + if (t % 60 > 0) " ${t % 60}s" else ""
    }
}

/** Files an agent mentions that the phone can preview (PreviewablePaths in FilePreviewView.swift). */
object PreviewablePaths {
    // A Windows computer's paths too: an optional drive letter and backslash separators.
    private val pattern = Regex("(?:[A-Za-z]:)?[\\w.~/\\\\@+-]*[\\w-]\\.(?:html?|md|markdown|png|jpe?g|gif|webp|pdf|svg|csv|json|txt)\\b")

    fun find(text: String): List<String> {
        val out = ArrayList<String>()
        for (token in text.take(40_000).split(Regex("\\s+"))) {
            // A URL is not a file on the Mac (the iPhone's pattern would take "//host/a.html" from one).
            if (token.toByteArray().size > 300 || token.contains("://")) continue
            for (m in pattern.findAll(token)) {
                val p = m.value.trim('.', ',', ';', ':')
                val quoted = m.range.first > 0 && token[m.range.first - 1] == '`'
                if (!(p.contains("/") || p.contains("\\") || quoted) || p.startsWith("http") || p in out) continue
                out.add(p)
                if (out.size == 4) return out
            }
        }
        return out
    }
}
