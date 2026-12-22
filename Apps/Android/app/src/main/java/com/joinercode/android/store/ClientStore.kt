package com.joinercode.android.store

import com.joinercode.android.protocol.Account
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.BuildHostState
import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.CommandEnvelope
import com.joinercode.android.protocol.HarnessInfo
import com.joinercode.android.protocol.HostInfo
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.MessageDelivery
import com.joinercode.android.protocol.TurnMarker
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.Subagent
import com.joinercode.android.protocol.TournamentRunSummary
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonObject

/** One pushed Reader page and its per-session sequence number. */
data class ReaderPush(val seq: Int, val page: com.joinercode.android.protocol.ReadableTurnsPage)

/** Everything the screens list, replaced as a whole on each change (cheap: lists of small values). */
data class StoreState(
    val projects: List<Project> = emptyList(),
    val accounts: List<Account> = emptyList(),
    val sessions: List<Session> = emptyList(),
    val attention: List<Attention> = emptyList(),
    val harnesses: List<HarnessInfo> = emptyList(),
    val proposals: List<Proposal> = emptyList(),
    val tasks: List<com.joinercode.android.protocol.BoardTask> = emptyList(),
    val subagents: Map<String, List<Subagent>> = emptyMap(),
    /** Bumps per session each time its readable turns change; feeds refetch when theirs moves. */
    val turnsRevision: Map<String, Int> = emptyMap(),
    /** The newest page the daemon pushed per session (`readerDelta`); cleared on a new connection. */
    val readerDelta: Map<String, ReaderPush> = emptyMap(),
    /** Keyed "sessionID/subagentID". */
    val subagentTurnsRevision: Map<String, Int> = emptyMap(),
    val hasSnapshot: Boolean = false,
    /** What the computer said it is, from the last snapshot. */
    val host: HostInfo? = null,
    /** Message deliveries by id: still sending, or settled lately. */
    val deliveries: Map<String, MessageDelivery> = emptyMap(),
    /** Turn starts and ends per session as they arrive (not in the snapshot), newest last, at most 200. */
    val turnMarkers: Map<String, List<TurnMarker>> = emptyMap(),
    /** The computer's build computers. Null: it sent none (no remote builds there, or an older computer). */
    val buildHosts: List<BuildHostState>? = null,
    /** Recent remote jobs, newest first. */
    val remoteJobs: List<RemoteJob> = emptyList(),
    /** Optional daemon features from its welcome (`DaemonFeature`). Empty when no welcome reached this phone. */
    val features: Set<String> = emptySet(),
    /** Tournament runs pushed with `tournamentUpdated`, newest first, at most 20. */
    val tournaments: List<TournamentRunSummary> = emptyList(),
    /** The Showcase as last listed (`ClientStore.loadPages`) and kept up by events, newest first. Null until listed. */
    val pages: List<SavedPage>? = null,
    /** When a page was last saved, from the snapshot and `pageUpserted`. Null: none known, or an older computer. */
    val latestPageAt: java.time.Instant? = null,
    /** Pages were saved while this phone was away, so the list is asked for again. */
    val pagesStale: Boolean = false,
) {
    /**
     * True when the daemon listed [feature]. A phone behind the gateway never sees the daemon's welcome, so
     * with no features known at all, [evidence] (a field only a daemon with the feature fills in) stands in
     * for it. Features without evidence stay off then.
     */
    fun supports(feature: String, evidence: Boolean = false) = if (features.isEmpty()) evidence else feature in features

    /** The computer keeps a Showcase with types and versions. Behind the gateway there is no welcome, so a page time or version stands in. */
    val seesShowcase: Boolean get() = supports(DaemonFeature.SHOWCASE, evidence = latestPageAt != null || pages.orEmpty().any { it.version != null })

    fun page(id: String) = pages?.firstOrNull { it.id == id }

    /** Some session carries chat driver fields, so the daemon has chatDriversV2. */
    val seesChatDrivers: Boolean get() = sessions.any { it.driverCapabilities != null }

    fun remoteJob(id: String?) = id?.let { j -> remoteJobs.firstOrNull { it.id == j } }

    fun session(id: String) = sessions.firstOrNull { it.id == id }
    fun project(id: String) = projects.firstOrNull { it.id == id }
    fun harness(id: String) = harnesses.firstOrNull { it.id == id }
    fun account(id: String?) = id?.let { a -> accounts.firstOrNull { it.id == a } }
    fun attentionFor(sessionID: String) = attention.firstOrNull { it.sessionID == sessionID }
    /** The permissions and questions a session waits on, oldest first. Subagents can ask in parallel. */
    fun requestsFor(sessionID: String) = attention.filter { it.sessionID == sessionID && it.asksOwner }.sortedBy { it.createdAt }
    /**
     * The cards an agent screen shows: its permissions and questions ([requestsFor]) plus its failure cards
     * (`Attention.failure`), in [NeedsYouOrder].
     */
    fun cardsFor(sessionID: String) =
        NeedsYouOrder.sorted(attention.filter { it.sessionID == sessionID && (it.asksOwner || it.isFailure) })
    /** The open failure card of an ended chat session, if any. The agent list marks such a session as failed. */
    fun failureFor(sessionID: String) = attention.firstOrNull { it.sessionID == sessionID && it.isFailure }
    fun sessionsIn(projectID: String) = sessions.filter { it.projectID == projectID }.sortedBy { it.startedAt }

    /** Permission and question items with their sessions, oldest first. */
    val needsYou: List<Pair<Attention, Session>>
        get() = attention.filter { it.asksOwner }
            .mapNotNull { a -> session(a.sessionID)?.let { a to it } }
            .sortedBy { it.first.createdAt }

    /** Every open card, failures and idle prompts included, in [NeedsYouOrder]. What the Inbox shows. */
    val inboxAttention: List<Attention>
        get() = NeedsYouOrder.sorted(attention)

    /** Open proposals waiting on a decision (notices excluded), oldest first. */
    val pendingProposals: List<Proposal>
        get() = proposals.filter { it.isOpen && it.kind != "notice" }.sortedBy { it.createdAt }

    val openProposals: List<Proposal>
        get() = proposals.filter { it.isOpen }.sortedByDescending { it.createdAt }
}

class RequestError(message: String) : Exception(message) {
    companion object {
        // The same words as ClientStore.swift: ReadableFeedMerge.deliveryUncertain matches on them.
        const val TIMEOUT = "The daemon did not answer in time."
        const val LOST = "Lost the connection to the daemon."
    }
}

/**
 * Client mirror of the daemon's state (ClientStore.swift). It only applies `ServerEvent`s. Thread safe:
 * events arrive on the transport's reader thread, requests come from the UI.
 */
class ClientStore(private val sendEnvelope: (CommandEnvelope) -> Unit) {
    private val _state = MutableStateFlow(StoreState())
    val state: StateFlow<StoreState> = _state

    /** Every event after it is applied, for notifications. */
    private val _events = MutableSharedFlow<ServerEvent>(extraBufferCapacity = 64)
    val events: SharedFlow<ServerEvent> = _events

    private val pending = HashMap<String, CompletableDeferred<String?>>()

    @Synchronized
    fun apply(event: ServerEvent) {
        val s = _state.value
        _state.value = when (event) {
            is ServerEvent.Snapshot -> s.copy(
                projects = event.state.projects, accounts = event.state.accounts, sessions = event.state.sessions,
                attention = event.state.attention, harnesses = event.state.harnesses,
                tasks = event.state.tasks.orEmpty(),
                proposals = event.state.proposals ?: emptyList(), subagents = event.state.subagents ?: emptyMap(),
                // Deliveries the snapshot no longer lists settled long ago: keep ours so a bubble doesn't go back to sending.
                deliveries = pruned(s.deliveries + (event.state.deliveries ?: emptyList()).associateBy { it.id }, java.time.Instant.now()),
                hasSnapshot = true,
                readerDelta = emptyMap(),
                host = event.state.host ?: s.host,
                buildHosts = event.state.buildHosts ?: s.buildHosts,
                remoteJobs = event.state.remoteJobs?.let(::newestFirst) ?: s.remoteJobs,
                latestPageAt = event.state.latestPageAt ?: s.latestPageAt,
                // Something was saved while this phone was away: list again when next asked.
                pagesStale = s.pagesStale || ShowcaseList.savedSince(s.pages, event.state.latestPageAt),
            )
            is ServerEvent.ProjectUpserted -> s.copy(projects = s.projects.upsert(event.project) { it.id })
            is ServerEvent.ProjectRemoved -> s.copy(projects = s.projects.filter { it.id != event.id })
            is ServerEvent.AccountUpserted -> s.copy(accounts = s.accounts.upsert(event.account) { it.id })
            is ServerEvent.AccountRemoved -> s.copy(accounts = s.accounts.filter { it.id != event.id })
            is ServerEvent.TaskUpserted -> s.copy(tasks = s.tasks.upsert(event.task) { it.id })
            is ServerEvent.TaskRemoved -> s.copy(tasks = s.tasks.filterNot { it.id == event.id })
            is ServerEvent.SessionUpserted -> s.copy(sessions = s.sessions.upsert(event.session) { it.id })
            is ServerEvent.SessionRemoved -> s.copy(
                sessions = s.sessions.filter { it.id != event.id },
                subagents = s.subagents - event.id,
                attention = s.attention.filter { it.sessionID != event.id },
                turnMarkers = s.turnMarkers - event.id,
                deliveries = s.deliveries.filterValues { it.sessionID != event.id },
            )
            is ServerEvent.AttentionRaised -> s.copy(attention = s.attention.upsert(event.attention) { it.id })
            is ServerEvent.AttentionResolved -> s.copy(attention = s.attention.filter { it.id != event.id })
            is ServerEvent.Harnesses -> s.copy(harnesses = event.list)
            is ServerEvent.ProposalUpserted -> s.copy(proposals = s.proposals.upsert(event.proposal) { it.id })
            is ServerEvent.ProposalRemoved -> s.copy(proposals = s.proposals.filter { it.id != event.id })
            is ServerEvent.TurnsChanged -> s.copy(turnsRevision = s.turnsRevision + (event.sessionID to (s.turnsRevision[event.sessionID] ?: 0) + 1))
            is ServerEvent.ReaderDelta ->
                // Keeps the newest: a lower or equal seq (late, duplicate) is dropped.
                if ((s.readerDelta[event.sessionID]?.seq ?: -1) >= event.seq) s
                else s.copy(readerDelta = s.readerDelta + (event.sessionID to ReaderPush(event.seq, event.page)))
            is ServerEvent.Subagents -> s.copy(subagents = if (event.list.isEmpty()) s.subagents - event.sessionID else s.subagents + (event.sessionID to event.list))
            is ServerEvent.SubagentTurnsChanged -> {
                val key = event.sessionID + "/" + event.subagentID
                s.copy(subagentTurnsRevision = s.subagentTurnsRevision + (key to (s.subagentTurnsRevision[key] ?: 0) + 1))
            }
            is ServerEvent.Reply -> {
                pending.remove(event.requestID)?.let { d ->
                    if (event.ok) d.complete(event.payloadJSON) else d.completeExceptionally(RequestError(event.error ?: "Failed."))
                }
                s
            }
            is ServerEvent.Delivery -> s.copy(deliveries = pruned(s.deliveries + (event.delivery.id to event.delivery), event.delivery.updatedAt))
            is ServerEvent.Turn -> {
                val m = event.marker
                s.copy(turnMarkers = s.turnMarkers + (m.sessionID to ((s.turnMarkers[m.sessionID] ?: emptyList()) + m).takeLast(200)))
            }
            is ServerEvent.Welcome -> s.copy(features = event.features.orEmpty().toSet())
            is ServerEvent.TournamentUpdated -> {
                val run = event.run
                val i = if (run.runID == null) -1 else s.tournaments.indexOfFirst { it.runID == run.runID }
                s.copy(tournaments = if (i >= 0) s.tournaments.toMutableList().also { it[i] = run } else (listOf(run) + s.tournaments).take(20))
            }
            is ServerEvent.BuildHosts -> s.copy(buildHosts = event.hosts)
            is ServerEvent.RemoteJobUpserted -> s.copy(remoteJobs = newestFirst(s.remoteJobs.upsert(event.job) { it.id }).take(MAX_JOBS))
            is ServerEvent.PageUpserted -> s.copy(
                latestPageAt = maxOf(s.latestPageAt ?: java.time.Instant.EPOCH, event.page.updatedAt),
                pages = s.pages?.let { ShowcaseList.upserted(it, event.page) },
            )
            is ServerEvent.PageRemoved -> s.copy(pages = s.pages?.filter { it.id != event.id })
            is ServerEvent.Notification, is ServerEvent.RemoteJobOutput, is ServerEvent.Unknown -> s
        }
        _events.tryEmit(event)
    }

    /**
     * Lists the Showcase. After the first time events keep it current, so this asks again only when [again] is
     * set, the computer is an older one that sends no page events, or pages were saved while this phone was away.
     */
    suspend fun loadPages(again: Boolean = false): List<SavedPage> {
        val s = _state.value
        s.pages?.let { if (!again && !s.pagesStale && s.seesShowcase) return it }
        val list = request(Command.ListPages, kotlinx.serialization.builtins.ListSerializer(SavedPage.serializer()), 20_000)
        synchronized(this) { _state.value = _state.value.copy(pages = list, pagesStale = false) }
        return list
    }

    /** Build computers and jobs fetched with `buildHosts` and `remoteJobs` (computers send them in the snapshot too). */
    @Synchronized
    fun applyRemoteBuilds(hosts: List<BuildHostState>?, jobs: List<RemoteJob>?) {
        val s = _state.value
        _state.value = s.copy(buildHosts = hosts ?: s.buildHosts, remoteJobs = jobs?.let { newestFirst(it).take(MAX_JOBS) } ?: s.remoteJobs)
    }

    /** Runs fetched with `listTournaments`; a run already pushed keeps its pushed (newer) copy. */
    @Synchronized
    fun applyTournaments(listed: List<TournamentRunSummary>) {
        val s = _state.value
        val known = s.tournaments.mapNotNull { it.runID }.toSet()
        _state.value = s.copy(tournaments = (s.tournaments + listed.filter { it.runID == null || it.runID !in known }).take(20))
    }

    /** The saved copy shown before the Mac answers (read only). */
    fun restore(saved: StoreState) {
        if (!_state.value.hasSnapshot) _state.value = saved.copy(hasSnapshot = false)
    }

    /** The link dropped: nothing will answer the requests in flight, so they fail now. */
    @Synchronized
    fun connectionLost() {
        val waiting = pending.values.toList()
        pending.clear()
        waiting.forEach { it.completeExceptionally(RequestError(RequestError.LOST)) }
    }

    /** Sends a command and waits for its reply's payload JSON, or throws the daemon's error. */
    suspend fun request(command: Command, timeoutMs: Long = 30_000, requestID: String? = null): String? {
        val envelope = if (requestID != null) CommandEnvelope(command, requestID) else CommandEnvelope(command)
        val d = CompletableDeferred<String?>()
        synchronized(this) { pending[envelope.requestID] = d }
        try {
            withContext(Dispatchers.IO) { sendEnvelope(envelope) }
        } catch (e: Exception) {
            synchronized(this) { pending.remove(envelope.requestID) }
            throw RequestError(e.message ?: RequestError.LOST)
        }
        val result = withTimeoutOrNull(timeoutMs) { runCatching { d.await() } }
        synchronized(this) { pending.remove(envelope.requestID) }
        return when {
            result == null -> throw RequestError(RequestError.TIMEOUT)
            result.isFailure -> throw result.exceptionOrNull()!!
            else -> result.getOrNull()
        }
    }

    suspend fun <T> request(command: Command, serializer: KSerializer<T>, timeoutMs: Long = 30_000): T {
        val json = request(command, timeoutMs) ?: throw RequestError("Empty reply.")
        return withContext(Dispatchers.Default) { JoinerWire.json.decodeFromString(serializer, json) }
    }

    companion object {
        const val MAX_JOBS = 50

        fun newestFirst(jobs: List<RemoteJob>) = jobs.sortedByDescending { it.queuedAt }

        /** Drops deliveries that settled more than half an hour before `now`, so the map stays small. */
        fun pruned(d: Map<String, MessageDelivery>, now: java.time.Instant): Map<String, MessageDelivery> {
            val floor = now.minusSeconds(1800)
            return if (d.values.none { it.deliveryState != com.joinercode.android.protocol.DeliveryState.SENDING && it.updatedAt.isBefore(floor) }) d
            else d.filterValues { it.deliveryState == com.joinercode.android.protocol.DeliveryState.SENDING || !it.updatedAt.isBefore(floor) }
        }

        fun encodeEnvelope(e: CommandEnvelope): String = JoinerWire.json.encodeToString(JsonObject.serializer(), e.toJson())
    }
}

private inline fun <T> List<T>.upsert(item: T, id: (T) -> String): List<T> {
    val i = indexOfFirst { id(it) == id(item) }
    if (i < 0) return this + item
    if (this[i] == item) return this
    return toMutableList().also { it[i] = item }
}

/** How the Showcase list follows events (ClientStore.swift). Pure, so the tests can pin it. */
object ShowcaseList {
    /** The page first, whatever place it had. */
    fun upserted(pages: List<SavedPage>, page: SavedPage): List<SavedPage> = listOf(page) + pages.filter { it.id != page.id }

    /** A snapshot that names a save newer than anything in the list held. */
    fun savedSince(pages: List<SavedPage>?, latest: java.time.Instant?): Boolean {
        if (pages == null || latest == null) return false
        val newest = pages.maxOfOrNull { it.updatedAt } ?: return true
        return latest.isAfter(newest)
    }
}
