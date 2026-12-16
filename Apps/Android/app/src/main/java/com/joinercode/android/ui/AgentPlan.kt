package com.joinercode.android.ui

import com.joinercode.android.app.ViewMode
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.store.NeedsYouOrder
import com.joinercode.android.store.StoreState

// The decisions behind the Quiet Inbox screens, kept free of
// Compose so they are unit tested. The screens only draw what these return.

/** Which pane the agent screen shows. */
object AgentPane {
    /**
     * A chat session always shows the Reader. Any other session shows what the owner last picked for its
     * harness ([picked]), else the Reader when one can be built and the terminal otherwise. A running session
     * whose Reader isn't available yet may still be opened in the Reader, which then says why. Null: still
     * finding out (no transcript answer yet).
     */
    fun choose(chatMode: Boolean?, available: Boolean?, loadError: Boolean, picked: ViewMode?, isRunning: Boolean): ViewMode? = when {
        chatMode == true -> ViewMode.READER
        available == false -> if (isRunning && picked == ViewMode.READER) ViewMode.READER else ViewMode.TERMINAL
        picked != null -> picked
        available == true || loadError -> ViewMode.READER
        else -> null
    }
}

/** The one status mark a row carries (5.3.2). */
enum class StatusMark { SPINNER, ATTENTION, CHECK, FAILED, HOURGLASS, PAUSE, NONE }

object StatusMarks {
    fun of(s: Session, failed: Boolean): StatusMark {
        if (failed) return StatusMark.FAILED
        val state = s.sessionState
        if (state != SessionState.EXITED && s.usageLimit != null) return StatusMark.HOURGLASS
        return when (state) {
            SessionState.STARTING, SessionState.WORKING -> StatusMark.SPINNER
            SessionState.NEEDS_INPUT -> StatusMark.ATTENTION
            SessionState.DONE -> StatusMark.CHECK
            SessionState.ERROR -> StatusMark.FAILED
            SessionState.RATE_LIMITED, SessionState.WAITING_FOR_RESOURCES -> StatusMark.HOURGLASS
            SessionState.PARKED -> StatusMark.PAUSE
            SessionState.READY, SessionState.EXITED -> StatusMark.NONE
        }
    }

    /** Done and parked rows fade as a whole. */
    fun faded(mark: StatusMark) = mark == StatusMark.CHECK || mark == StatusMark.PAUSE

    /** Words for the mark, read by TalkBack. */
    fun description(mark: StatusMark, s: Session): String? = when (mark) {
        StatusMark.SPINNER -> "Working"
        StatusMark.ATTENTION -> "Needs you"
        StatusMark.CHECK -> "Done"
        StatusMark.FAILED -> "Failed"
        StatusMark.HOURGLASS -> limitLabel(s) ?: if (s.sessionState == SessionState.WAITING_FOR_RESOURCES) "Waiting for memory" else "Rate limited"
        StatusMark.PAUSE -> "Parked"
        StatusMark.NONE -> null
    }
}

/** The state chip next to an agent's title: only when there is something to say (5.3.3). */
enum class StateChip(val text: String) { NEEDS_YOU("Needs you"), FAILED("Failed"), RATE_LIMITED("Rate limited"), WAITING("Waiting for memory") }

object AgentStatus {
    fun chip(s: Session, failed: Boolean): StateChip? = when {
        failed || s.sessionState == SessionState.ERROR -> StateChip.FAILED
        s.sessionState == SessionState.NEEDS_INPUT -> StateChip.NEEDS_YOU
        s.sessionState == SessionState.RATE_LIMITED || (s.usageLimit != null && s.sessionState != SessionState.EXITED) -> StateChip.RATE_LIMITED
        s.sessionState == SessionState.WAITING_FOR_RESOURCES -> StateChip.WAITING
        else -> null
    }

    /** The status chip's segments: worktree (or branch), changes, pull request, context. "wt-2 · +88 -6 · PR 12 · 52%". */
    fun segments(s: Session): List<String> {
        val out = ArrayList<String>()
        s.worktree?.let { w ->
            val name = w.path.trimEnd('/', '\\').substringAfterLast('/').substringAfterLast('\\').ifBlank { w.branch }
            if (name.isNotBlank()) out.add(name)
        }
        s.changes?.takeIf { it.insertions > 0 || it.deletions > 0 }?.let { out.add("+${it.insertions} -${it.deletions}") }
        s.pr?.takeIf { it.number > 0 }?.let { out.add("PR ${it.number}") }
        s.metrics?.contextPercent?.let { out.add("${Math.round(it)}%") }
        return out
    }

    fun line(s: Session): String? = segments(s).takeIf { it.isNotEmpty() }?.joinToString(" · ")
}

/** The agent "..." menu (5.3.5): three labeled groups, items that don't apply left out. Phones have no Panels. */
object AgentMenuSpec {
    enum class Item(val label: String) {
        STOP("Stop agent"), RESTART("Restart"), RESUME("Resume"), COMPACT("Compact"), HAND_OFF("Hand off"), FORK("Fork"),
        STEPS("Steps"), SUBAGENTS("Subagents"), OPEN_IN_TERMINAL("Open in Terminal"), BACK_TO_CHAT("Back to chat"),
        SHOW_TERMINAL("Show terminal"), SHOW_READER("Show Reader"),
        MODEL("Model and effort"), PERMISSIONS("Permissions"), CHECKPOINTS("Checkpoints"), FILES("Files"), USAGE("Usage"), RENAME("Rename…"),
    }

    enum class Group(val title: String) { CONTROL("Control"), VIEW("View"), SESSION("Session") }

    data class Section(val group: Group, val items: List<Item>)

    /** [pane]: what the screen shows now, for the Show terminal and Show Reader switch of a terminal session. */
    fun sections(s: Session, state: StoreState, readOnly: Boolean, subagents: Int, pane: ViewMode?): List<Section> {
        val caps = s.driverCapabilities
        val v2 = caps != null && state.supports(DaemonFeature.CHAT_DRIVERS_V2, evidence = true)
        val chatFirst = state.supports(DaemonFeature.CHAT_FIRST, evidence = state.harnesses.any { it.chatDriver != null })
        val running = s.isRunning
        val claude = s.harnessID == "claude"
        val chat = s.chatMode == true
        val harness = state.harness(s.harnessID)
        val write = !readOnly

        val control = buildList {
            if (write && running) { add(Item.STOP); add(Item.RESTART) }
            if (write && !running) add(Item.RESUME)
            // A daemon that says what its driver can do decides; an older one keeps today's Claude-only rule.
            val compact = if (chatFirst && caps != null) caps.compact == true else claude
            if (write && running && compact) add(Item.COMPACT)
            if (write && running && claude) { add(Item.HAND_OFF); add(Item.FORK) }
        }
        val view = buildList {
            add(Item.STEPS)
            if (subagents > 0) add(Item.SUBAGENTS)
            if (write && running && v2 && chat && caps?.canHandoffToTerminal == true) add(Item.OPEN_IN_TERMINAL)
            val hasDriver = v2 || harness?.chatDriver != null
            // Coordinators stay in the terminal for now (decision A5).
            if (write && running && !chat && !s.isCoordinator && hasDriver && (v2 || chatFirst)) add(Item.BACK_TO_CHAT)
            if (!chat) when (pane) {
                ViewMode.READER -> add(Item.SHOW_TERMINAL)
                ViewMode.TERMINAL -> add(Item.SHOW_READER)
                null -> Unit
            }
        }
        val session = buildList {
            val models = !harness?.models.isNullOrEmpty() || !harness?.effortLevels.isNullOrEmpty()
            if (write && running && models && (chatFirst || caps?.liveModel == true)) add(Item.MODEL)
            val modes = caps?.permissionModes.orEmpty()
            if (write && running && modes.isNotEmpty() && state.supports(DaemonFeature.PERMISSION_MODES, evidence = true)) add(Item.PERMISSIONS)
            if (v2 && caps?.checkpoints == true) add(Item.CHECKPOINTS)
            add(Item.FILES)
            if (state.supports(DaemonFeature.TELEMETRY_REPORT)) add(Item.USAGE)
            // A coordinator is always shown as "Coordinator", so a new name would never appear.
            if (write && !s.isCoordinator) add(Item.RENAME)
        }
        return listOf(Section(Group.CONTROL, control), Section(Group.VIEW, view), Section(Group.SESSION, session)).filter { it.items.isNotEmpty() }
    }
}

/** What the Inbox lists for one computer: every open card and open proposal, in [NeedsYouOrder]. */
object InboxContent {
    fun items(state: StoreState): List<NeedsYouOrder.Item> =
        NeedsYouOrder.merged(state.inboxAttention, state.openProposals)

    fun count(state: StoreState): Int = state.attention.size + state.openProposals.size

    fun working(state: StoreState): Int = state.sessions.count {
        it.sessionState == SessionState.WORKING || it.sessionState == SessionState.STARTING
    }

    /** "2 waiting, 3 working". Null when both are zero. */
    fun subtitle(waiting: Int, working: Int): String? = when {
        waiting == 0 && working == 0 -> null
        else -> "$waiting waiting, $working working"
    }
}

/** What a card offers, by kind (5.3.6, phone column). */
object CardKind {
    enum class Kind { PERMISSION, PLAN, QUESTION, FAILURE, IDLE, OTHER }

    fun of(a: Attention): Kind = when {
        a.isFailure -> Kind.FAILURE
        a.isPermission && !a.planMarkdown.isNullOrBlank() -> Kind.PLAN
        a.isPermission -> Kind.PERMISSION
        a.kind == "question" -> Kind.QUESTION
        a.kind == "idle" -> Kind.IDLE
        else -> Kind.OTHER
    }

    /** A failure card's title: the daemon's own words, else one from the kind. */
    fun failureTitle(f: ChatFailure, title: String): String = title.ifBlank {
        when (f.kind) {
            ChatFailure.AUTH -> "Signed out"
            ChatFailure.MODEL -> "Model not available"
            ChatFailure.START_FAILED -> "Did not start"
            ChatFailure.CRASHED -> "Stopped unexpectedly"
            else -> "Failed"
        }
    }
}

/** The Agents tab: every project with its agents nested, coordinator first, ended ones under History (5.3.2, 5.4). */
object AgentsList {
    data class Group(val project: Project, val live: List<Session>, val history: List<Session>) {
        val isEmpty: Boolean get() = live.isEmpty() && history.isEmpty()
    }

    /**
     * Agents that need you stay under their project (the Inbox holds the cards). An ended agent with an open
     * failure card stays with the live ones until the card is answered or dismissed.
     */
    fun groups(state: StoreState, searching: Boolean, matches: (Session) -> Boolean): List<Group> =
        Project.sidebarOrder(state.projects).mapNotNull { p ->
            val list = state.sessionsIn(p.id).filter(matches)
            val (live, ended) = list.partition { it.isRunning || state.failureFor(it.id) != null }
            // A project with no agents keeps its header while not searching, so its New agent action stays in reach.
            if (list.isEmpty() && (searching || p.id == "joinercode-scratch" || p.id == Project.GENERAL_ID)) null
            else Group(p, live.sortedWith(compareByDescending<Session> { it.isCoordinator }.thenByDescending { it.updatedAt }),
                ended.sortedByDescending { it.updatedAt })
        }

    /** How many agents in the group wait on you (the project's badge). */
    fun needing(state: StoreState, g: Group): Int =
        g.live.count { s -> s.sessionState == SessionState.NEEDS_INPUT || state.attention.any { it.sessionID == s.id && it.asksOwner } }

    fun working(g: Group): Int = g.live.count { it.sessionState == SessionState.WORKING || it.sessionState == SessionState.STARTING }

    /** Subagents running under a session: the row's "+N". */
    fun runningSubagents(state: StoreState, sessionID: String): Int = state.subagents[sessionID].orEmpty().count { it.state == "running" }
}
