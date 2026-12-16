package com.joinercode.android.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.FileProvider
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.ui.res.painterResource
import com.joinercode.android.R
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.ui.platform.LocalContext
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.foundation.text.input.clearText
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.store.StoreState
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.app.Sheet
import com.joinercode.android.app.ViewMode
import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.FeedModel
import com.joinercode.android.feed.ReaderVisibility
import com.joinercode.android.feed.ScrollMode
import com.joinercode.android.feed.ScrollTracker
import com.joinercode.android.feed.ToolInfo
import com.joinercode.android.feed.Delivery
import com.joinercode.android.feed.PendingMessage
import com.joinercode.android.notify.RemoteJobNotices
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.protocol.TurnMarker
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

@Composable
private fun rememberFeed(model: AppModel, link: MacLink, sessionID: String, subagentID: String?): FeedModel {
    val scope = rememberCoroutineScope()
    val visibility by model.visibility.collectAsState()
    val feed = remember(sessionID, subagentID) {
        FeedModel(sessionID, subagentID,
            request = { c, t -> link.store.request(c, t) },
            isConnected = { link.transport.connected.value },
            isWorking = { link.store.state.value.session(sessionID)?.sessionState == SessionState.WORKING },
            scope = scope, visibility = model.visibility.value,
            deliveryOf = { link.store.state.value.deliveries[it] },
            requestWithID = { c, t, id -> link.store.request(c, t, id) })
    }
    feed.visibility = visibility
    val state by link.store.state.collectAsState()
    val connected by link.transport.connected.collectAsState()
    val rev = if (subagentID == null) state.turnsRevision[sessionID] ?: 0 else state.subagentTurnsRevision["$sessionID/$subagentID"] ?: 0
    // Pages the daemon pushes (readerDelta) are applied with no pull; the change event that follows each
    // is then skipped. A page that doesn't fit what is held falls back to the pull.
    if (subagentID == null) {
        LaunchedEffect(feed) {
            link.store.state.map { it.readerDelta[sessionID] }.distinctUntilChanged().collect { push ->
                if (push != null && !feed.applyPush(push.page)) feed.refresh()
            }
        }
    }
    // Open fetch, then one per change event from the Mac. No polling.
    var seenRev by remember(feed) { mutableStateOf<Int?>(null) }
    LaunchedEffect(feed, rev) {
        val bumps = rev - (seenRev ?: rev)
        seenRev = rev
        if (bumps > 0 && feed.spendPush(bumps)) return@LaunchedEffect
        feed.refresh()
    }
    // A fetch made while the link was down failed; fetch again once it's up. Only when the link comes
    // back: at open the fetch above is already on its way, and restarting it sent the first page twice.
    var wasConnected by remember(feed) { mutableStateOf(connected) }
    LaunchedEffect(feed, connected) {
        val cameBack = connected && !wasConnected
        wasConnected = connected
        if (cameBack) feed.refresh(restart = true)
    }
    // The Mac's delivery events settle the bubbles of messages sent from here.
    LaunchedEffect(feed) { link.store.state.map { it.deliveries }.distinctUntilChanged().collect { feed.onDeliveries(it) } }
    // Keeps the Mac's ten-minute transcript watch alive while this screen is open (not a content poll).
    LaunchedEffect(feed) { while (true) { delay(480_000); feed.refresh() } }
    return feed
}

@Composable
fun AgentScreen(model: AppModel, link: MacLink, sessionID: String) {
    val state by link.store.state.collectAsState()
    val readOnly by link.transport.readOnly.collectAsState()
    val online by link.transport.connected.collectAsState()
    val c = JC.c
    val session = state.session(sessionID)
    val feed = rememberFeed(model, link, sessionID, null)
    if (session == null) {
        Column(Modifier.fillMaxSize().statusBarsPadding()) {
            TopBar(model, "Agent", null) {}
            Text("This agent is gone.", Modifier.fillMaxWidth().padding(top = 80.dp), color = c.text2, textAlign = TextAlign.Center)
        }
        return
    }
    // Its permissions and questions plus its failure card, so a failure shows on the agent it belongs to.
    val requests = state.cardsFor(sessionID)
    val proposals = state.pendingProposals.filter { it.sessionID == sessionID }
    val subagents = state.subagents[sessionID] ?: emptyList()
    val draftPrefs = LocalContext.current.getSharedPreferences("agentDrafts", android.content.Context.MODE_PRIVATE)
    val draftKey = "${link.id}/$sessionID"
    val draft = rememberSaveable(draftKey, saver = TextFieldState.Saver) {
        TextFieldState(draftPrefs.getString(draftKey, null).orEmpty())
    }
    LaunchedEffect(draftKey, draft) {
        snapshotFlow { draft.text.toString() }.collect { text ->
            if (text.isEmpty()) draftPrefs.edit().remove(draftKey).apply()
            else draftPrefs.edit().putString(draftKey, text).apply()
        }
    }
    val gate = remember(sessionID) { DraftGate() }
    var sendMode by remember(sessionID) { mutableStateOf(com.joinercode.android.protocol.MessageMode.QUEUE) }
    var checkpoints by remember(sessionID) { mutableStateOf(false) }
    var usage by remember(sessionID) { mutableStateOf(false) }
    var status by remember(sessionID) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val appContext = LocalContext.current.applicationContext
    val attachments = remember(sessionID) { OutgoingAttachments(appContext, link.store, scope) }

    val feedState by feed.state.collectAsState()
    var picked by remember(session.harnessID) { mutableStateOf(model.viewMode(session.harnessID)) }
    // Live agents open immediately in the terminal unless a saved preference or legacy chat needs the feed.
    val mode = AgentPane.choose(session.chatMode, feedState.available, feedState.loadError != null, picked ?: ViewMode.TERMINAL.takeIf { session.isRunning }, session.isRunning)
    var directKeys by remember(draftKey, session.runs, session.startedAt, mode, online, readOnly, session.isRunning) {
        mutableStateOf(false)
    }
    val terminal = if (mode == ViewMode.TERMINAL) rememberTerminalParts(
        model, link, session, directKeys, { directKeys = it },
        canSuggest = requests.isEmpty() && draft.text.isEmpty() && attachments.isEmpty,
        onCommand = { if (draft.text.isEmpty()) draft.setTextAndPlaceCursorAtEnd(it) }
    ) else null
    // Half opened like a laptop: the agent above the hinge, its keys and the message box below. The keyboard
    // covers the bottom half, so while it's up the usual layout comes back. Same structure either way, so the
    // terminal keeps the keyboard's focus.
    val keyboardUp = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    val split = LocalTabletop.current?.takeIf { !keyboardUp }
    val statusTop = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()
    if (checkpoints) CheckpointsSheet(model, link, session) { checkpoints = false }
    if (usage) TelemetrySheet(link, session) { usage = false }
    if (status) StatusSheet(session) { status = false }

    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding().imePadding()) {
        Column(if (split != null) Modifier.height((split.top.dp - statusTop).coerceAtLeast(0.dp)) else Modifier.weight(1f)) {
            TopBar(model, session.displayTitle, subtitle(state.project(session.projectID)?.name, state.harness(session.harnessID)?.displayName ?: session.harnessID, state.account(session.accountID)?.label)) {
                AgentMenu(model, link, session, state, readOnly, subagents.size, mode, { model.open(Route.SubagentFeed(link.id, sessionID, "", "")) },
                    { model.open(Route.AgentFiles(link.id, sessionID)) }, { checkpoints = true }, { usage = true },
                    { m -> picked = m; model.setViewMode(session.harnessID, m) })
            }
            if (session.chatMode != true && feedState.available == true) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp)) {
                    listOf(ViewMode.TERMINAL, ViewMode.READER).forEach { pane ->
                        TextButton(onClick = {
                            picked = pane
                            model.setViewMode(session.harnessID, pane)
                        }, modifier = Modifier.weight(1f)) {
                            Text(if (pane == ViewMode.TERMINAL) "Terminal" else "Activity",
                                color = if (mode == pane) c.accent else c.text2)
                        }
                    }
                }
            }
            // The state chip only when there is something to say, then one line of status chip text.
            val chip = AgentStatus.chip(session, state.failureFor(sessionID) != null)
            val line = AgentStatus.line(session)
            if (chip != null || line != null) {
                Row(Modifier.fillMaxWidth().clickable(enabled = line != null) { status = true }.padding(horizontal = 20.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
                    chip?.let { StateChipView(it) }
                    line?.let { Text(it, color = c.text2, style = QI.Typo.chip, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                }
            }
            state.tasks.firstOrNull { it.id == session.taskID }?.let { task ->
                val check = task.verification
                val hasDetail = !task.note.isNullOrBlank() || !check?.note.isNullOrBlank() || !check?.problems.isNullOrEmpty()
                if (hasDetail || task.title.isNotBlank()) {
                    var expanded by remember(task.id) { mutableStateOf(false) }
                    Text("Task #${task.number} · ${check?.state?.let { "Checks $it" } ?: "Task update"}  ${if (expanded) "−" else "+"}",
                        Modifier.fillMaxWidth().clickable { expanded = !expanded }.padding(horizontal = 20.dp, vertical = 6.dp),
                        color = if (check?.state == "failed") c.red else c.accent, style = QI.Typo.chip)
                    if (expanded) {
                        Column(Modifier.padding(horizontal = 20.dp, vertical = 4.dp).heightIn(max = 148.dp).verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(task.title, color = c.text, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                            task.note?.takeIf { it.isNotBlank() }?.let { note ->
                                Text(note, color = c.text, fontSize = 14.sp)
                            }
                            if (check != null) {
                                check.note?.takeIf { it.isNotBlank() }?.let { note ->
                                    Text(note, color = c.text2, fontSize = 13.sp)
                                }
                                check.problems.filter { it.isNotBlank() }.forEach { problem ->
                                    Text(problem, color = c.red, fontSize = 13.sp)
                                }
                            }
                        }
                    }
                }
            }
            proposals.firstOrNull()?.let { p ->
                Banner(if (proposals.size == 1) p.title else "${proposals.size} proposals wait for you", "Review") { model.sheet.value = Sheet.ProposalSheet(link.id, p.id) }
            }
            if (subagents.isNotEmpty()) {
                Text("${subagents.size} ${if (subagents.size == 1) "subagent" else "subagents"}, ${subagents.count { it.state == "running" }} running",
                    Modifier.clickable { model.open(Route.SubagentFeed(link.id, sessionID, "", "")) }.padding(horizontal = 20.dp, vertical = 6.dp),
                    color = c.accent, fontSize = 13.sp)
            }
            RemoteJobNotices.live(sessionID, state.remoteJobs)?.let { RemoteJobStrip(model, link, it) }
            when (mode) {
                ViewMode.READER -> Feed(feed, link, sessionID, null, session, Modifier.weight(1f), session.displayTitle,
                    footer = {
                        requests.forEach { RequestCard(model, link, it, RequestPlace.CONVERSATION) }
                    })
                ViewMode.TERMINAL -> {
                    requests.firstOrNull()?.let { a ->
                        Banner(if (requests.size == 1) a.title else "${requests.size} requests wait for you", "Answer") { model.sheet.value = Sheet.Approval(link.id, a.id) }
                    }
                    terminal?.screen?.invoke(Modifier.weight(1f).padding(horizontal = 12.dp, vertical = 6.dp))
                }
                null -> Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) }
            }
        }
        if (split != null) Spacer(Modifier.height(split.gap.dp))
        Column(if (split != null) Modifier.weight(1f).padding(top = 8.dp) else Modifier) {
            terminal?.let { t -> Box(Modifier.padding(horizontal = 12.dp)) { t.keys() } }
            if (mode == ViewMode.TERMINAL) {
                TerminalDeliveryLine(feedState.pending.lastOrNull(),
                    canCheck = !readOnly && !directKeys && online && session.isRunning,
                    canEdit = !readOnly && !directKeys && session.isRunning && draft.text.isEmpty() && attachments.isEmpty,
                    check = { id -> scope.launch { feed.retrySameRequest(id) } },
                    edit = { if (draft.text.isEmpty()) draft.setTextAndPlaceCursorAtEnd(it) })
            }
            if (!online && !readOnly && session.isRunning) {
                Text("Offline · Drafts stay on this phone", Modifier.padding(horizontal = 20.dp), color = c.text2, fontSize = 13.sp)
            }
            if (mode == ViewMode.READER) BackgroundTasksChip(link, sessionID)
            if (!readOnly && session.isRunning && state.chatV2(session)) SendModeBar(model, link, session, sendMode) { sendMode = it }
            Box(Modifier.navigationBarsPadding().padding(horizontal = 12.dp, vertical = 6.dp)) {
                when {
                    readOnly -> Text("This phone is watch only.", Modifier.fillMaxWidth().padding(12.dp), color = c.text2, textAlign = TextAlign.Center)
                    directKeys -> Unit
                    session.isRunning -> Composer(draft, "Message the agent", false, attachments, connected = online,
                        sendLabel = if (session.sessionState == SessionState.WORKING) (if (state.chatV2(session) && sendMode == com.joinercode.android.protocol.MessageMode.STEER) "Steer" else "Queue") else "Send") {
                        // The text and the paths of what was uploaded, in the Mac composer's format: paths escaped after the text.
                        val paths = attachments.donePaths
                        val whole = OutgoingAttachments.compose(draft.text.toString(), paths, link.store.state.value.host?.os)
                        val taken = if (link.transport.connected.value && !link.transport.readOnly.value) gate.take(whole) else null
                        if (taken != null) { draft.clearText(); attachments.clear()
                            // While the agent works, a v2 daemon takes the message as a queue or steer one.
                            val mode = if (state.chatV2(session) && session.sessionState == SessionState.WORKING) sendMode else null
                            scope.launch { feed.deliver(taken.text, mode = mode) }
                        }
                    }
                    // An open failure card carries the way out (Retry), so the screen keeps one filled button.
                    state.failureFor(sessionID) != null -> Unit
                    else -> PrimaryButton(if (session.canResumeConversation == true) "Resume" else "Start again", Modifier.fillMaxWidth()) {
                        scope.launch { model.run(link, Command.ResumeSession(sessionID)) }
                    }
                }
            }
        }
    }
}

/** What the composer's last message did, in words for the Terminal view, where the bubbles aren't shown. */
object TerminalDelivery {
    fun words(d: Delivery): String = when (d) {
        Delivery.SENDING -> "Sending…"
        Delivery.CHECKING -> "Delivery unconfirmed. Check before resending."
        Delivery.DELIVERED -> "Delivered"
        Delivery.SENT -> "Sent to computer"
        Delivery.QUEUED -> "Waits until the agent is idle"
        Delivery.NOT_DELIVERED -> "Not delivered"
    }
}

/** One line under the terminal keys for the newest message sent from the composer. A settled "Sent" fades after a few seconds. */
@Composable
private fun TerminalDeliveryLine(p: PendingMessage?, canCheck: Boolean, canEdit: Boolean, check: (java.util.UUID) -> Unit, edit: (String) -> Unit) {
    if (p == null) return
    var hidden by remember(p.id, p.delivery) { mutableStateOf(false) }
    if (p.delivery == Delivery.DELIVERED || p.delivery == Delivery.SENT) {
        LaunchedEffect(p.id, p.delivery) { delay(4_000); hidden = true }
    }
    if (hidden) return
    val c = JC.c
    val message = when {
        p.delivery == Delivery.CHECKING && !p.reason.isNullOrBlank() -> p.reason
        p.failed && !p.reason.isNullOrBlank() -> "${TerminalDelivery.words(p.delivery)}. ${p.reason}"
        else -> TerminalDelivery.words(p.delivery)
    }
    Row(Modifier.padding(horizontal = 20.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(message, Modifier.weight(1f), color = if (p.failed) c.red else c.text2, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
        if (canCheck && p.delivery == Delivery.CHECKING && p.canRetrySameRequest) TextButton({ check(p.id) }) { Text("Check status") }
        if (canEdit && (p.failed || p.delivery == Delivery.CHECKING)) TextButton({ edit(p.text) }) { Text("Edit draft") }
    }
}

private fun subtitle(vararg parts: String?) = parts.filterNotNull().filter { it.isNotBlank() }.joinToString(" · ")

/** Subagents of a session: the list, then one subagent's conversation (read only). */
@Composable
fun SubagentScreen(model: AppModel, link: MacLink, route: Route.SubagentFeed) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    if (route.subagentID.isEmpty()) {
        val list = (state.subagents[route.sessionID] ?: emptyList()).sortedByDescending { it.startedAt }
        Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
            TopBar(model, "Subagents", state.session(route.sessionID)?.title) {}
            LazyColumn(contentPadding = PaddingValues(bottom = 24.dp)) {
                items(list, key = { it.id }) { a ->
                    Column(Modifier.fillMaxWidth().clickable(enabled = a.hasTranscript) { model.open(Route.SubagentFeed(link.id, route.sessionID, a.id, a.title)) }
                        .padding(horizontal = 20.dp, vertical = 12.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(a.title, Modifier.weight(1f), color = c.text, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(when (a.state) { "running" -> "Running"; "failed" -> "Failed"; else -> "Done" },
                                color = if (a.state == "failed") JC.qi.errorText else c.text2, fontSize = 13.sp)
                        }
                        Text(listOfNotNull(a.kind, "${a.toolCount} tool calls", a.activity).joinToString(" · "), color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 20.dp))
                }
            }
        }
        return
    }
    val feed = rememberFeed(model, link, route.sessionID, route.subagentID)
    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        TopBar(model, route.title, "Subagent of ${state.session(route.sessionID)?.title ?: "an agent"}") {}
        Feed(feed, link, route.sessionID, route.subagentID, null, Modifier.weight(1f).navigationBarsPadding(), null) {}
    }
}

/**
 * The conversation, opened at the latest message: a reversed list, so the newest item sits at the bottom
 * and growing text stays in view. It follows new messages while the reader is at the end; scrolled up, a
 * "Jump to latest" button appears instead.
 */
@Composable
private fun Feed(feed: FeedModel, link: MacLink, sessionID: String, subagentID: String?, session: Session?, modifier: Modifier,
                 selfName: String?, footer: @Composable () -> Unit) {
    val s by feed.state.collectAsState()
    val c = JC.c
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val ctx = remember(feed) { FeedContext(link.store, sessionID, subagentID, feed, selfName) }
    val clean = feed.visibility != ReaderVisibility.SHOW_ALL
    ctx.gallery = remember(s.items, s.ownerPictures) { com.joinercode.android.feed.FeedGallery.images(s.items, s.ownerPictures) }
    // Reversed list: index 0 is the status line at the bottom, so "at the end" means the first item is fully in view.
    val atEnd by remember { derivedStateOf { listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset == 0 } }
    val tracker = remember(feed) { ScrollTracker() }
    var mode by remember(feed) { mutableStateOf(tracker.mode) }
    fun sync() { mode = tracker.mode }
    var programmatic by remember { mutableStateOf(false) }
    suspend fun toEnd(animate: Boolean) {
        programmatic = true
        try { if (animate) listState.animateScrollToItem(0) else listState.scrollToItem(0) } finally { programmatic = false }
    }
    // The reader's own drag away from the end switches to free scrolling; reaching the end again follows once more.
    LaunchedEffect(listState, tracker) {
        snapshotFlow { Triple(atEnd, listState.isScrollInProgress, programmatic) }.collect { (end, moving, ours) ->
            if (end) tracker.reachedEnd() else if (moving && !ours) tracker.userScrolledAway()
            sync()
        }
    }
    val newest = s.items.lastOrNull()?.id
    val pendingCount = s.pending.size
    // Follows the end when something new arrives, unless the reader scrolled up. Growing text needs no scroll: the list is reversed.
    LaunchedEffect(newest) { tracker.itemsChanged(s.items); sync(); if (tracker.follows) toEnd(false) }
    // The owner's own message (or the daemon's stand-in for it) goes to the end whatever the reader was looking at.
    val newestOwner = s.items.lastOrNull { it is FeedItem.Owner } as? FeedItem.Owner
    var lastOwn by remember(feed) { mutableStateOf(newestOwner?.id) }
    LaunchedEffect(newestOwner?.id) {
        val own = newestOwner
        if (own != null && own.id != lastOwn && subagentID == null && own.turn.at.isAfter(java.time.Instant.now().minusSeconds(30))) {
            tracker.userSent(); sync(); toEnd(true)
        }
        lastOwn = own?.id
    }
    // A message just sent goes to the end whatever the reader was looking at, as on the iPhone.
    var lastPending by remember { mutableStateOf(pendingCount) }
    LaunchedEffect(pendingCount) {
        if (pendingCount > lastPending) { tracker.userSent(); sync(); toEnd(true) }
        lastPending = pendingCount
    }
    Box(modifier.fillMaxWidth()) {
        LazyColumn(Modifier.fillMaxSize(), state = listState, reverseLayout = true,
            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 12.dp)) {
            item(key = "status") {
                Column(Modifier.padding(top = 10.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    footer()
                    if (session != null) StatusLine(session, s.items, s.turns, clean, link.store.state.collectAsState().value.turnMarkers[session.id]?.lastOrNull())
                }
            }
            items(s.pending.asReversed(), key = { "pending:" + it.id }) { p -> Box(Modifier.padding(top = 14.dp)) { PendingBubble(p, feed) } }
            val items = s.items
            items(items.size, key = { items[items.size - 1 - it].id }) { ri ->
                val i = items.size - 1 - ri
                val item = items[i]
                val gap = if (i == 0) 0 else gap(items[i - 1], item)
                Box(Modifier.padding(top = gap.dp)) { FeedRow(item, s.runs[item.id], s.stamps[item.id], i == items.size - 1, ctx, clean, s.ownerPictures) }
            }
            if (s.hasEarlier) item(key = "earlier") {
                TextButton({ scope.launch { feed.showEarlier() } }, Modifier.fillMaxWidth().padding(bottom = 12.dp), enabled = !s.loadingEarlier) {
                    if (s.loadingEarlier) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp) else Text("Show earlier", color = c.accent)
                }
            }
        }
        if (s.items.isEmpty() && s.pending.isEmpty()) {
            Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                when {
                    s.loadError != null -> {
                        Text(s.loadError!!, color = c.text2, textAlign = TextAlign.Center)
                        TextButton({ scope.launch { feed.refresh(restart = true) } }) { Text("Try again", color = c.accent) }
                    }
                    s.available == null -> {
                        CircularProgressIndicator(color = c.accent)
                        if (s.slowFirstPage) {
                            Text("Still loading the conversation.", color = c.text2, textAlign = TextAlign.Center,
                                modifier = Modifier.padding(top = 12.dp))
                            TextButton({ scope.launch { feed.refresh(restart = true) } }) { Text("Try again", color = c.accent) }
                        }
                    }
                    s.available == false -> Text(s.reason ?: "No conversation to show for this agent.", color = c.text2, textAlign = TextAlign.Center)
                    else -> Text("Nothing here yet.", color = c.text2)
                }
            }
        }
        if (mode == ScrollMode.FREE_SCROLLING && !atEnd) {
            Row(Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp).clip(RoundedCornerShape(50))
                .background(JC.qi.panel).border(1.dp, JC.qi.separator, RoundedCornerShape(50))
                .clickable { tracker.jumpToLatest(); sync(); scope.launch { toEnd(true) } }.padding(horizontal = 14.dp, vertical = 9.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp), tint = c.text)
                Text("Jump to latest", color = c.text, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            }
        }
    }
}

/** Spacing between rows, as on the iPhone: runs of a sender sit tight, bubbles keep clear of replies. */
private fun gap(prev: FeedItem, cur: FeedItem): Int = when {
    prev is FeedItem.Tools && cur is FeedItem.Tools -> 6
    cur is FeedItem.Tools -> 8
    prev is FeedItem.Tools && cur is FeedItem.Agent -> 6
    prev is FeedItem.Tools || prev is FeedItem.Plan || cur is FeedItem.Plan -> 12
    prev is FeedItem.Peer && cur is FeedItem.Peer -> if (com.joinercode.android.feed.PeerRun.sender(prev) != null &&
        com.joinercode.android.feed.PeerRun.sender(prev) == com.joinercode.android.feed.PeerRun.sender(cur)) 3 else 14
    prev is FeedItem.Owner && cur is FeedItem.Owner -> 3
    prev is FeedItem.Peer || cur is FeedItem.Peer -> 20
    prev is FeedItem.Agent && cur is FeedItem.Owner -> 22
    else -> 18
}

@Composable
private fun StatusLine(s: Session, items: List<FeedItem>, turns: List<com.joinercode.android.protocol.ReadableTurn>, clean: Boolean, lastTurn: TurnMarker?) {
    val c = JC.c
    val state = s.sessionState
    if (state == SessionState.WORKING || state == SessionState.STARTING) {
        // "Thinking", "Writing", "Running <tool>" from the newest turn while it streams; else what the harness
        // reported; else just "Working". The clean view folds the steps, so it names the running step by its line.
        var doing = ToolInfo.workingActivity(turns, s.activity)
        val live = (items.lastOrNull() as? FeedItem.Tools)?.turns?.lastOrNull()
        if ((doing == null || (doing.startsWith("Running ") && clean)) && live?.streaming == true) doing = ToolInfo.line(live)
        // Time since the owner's last message.
        val since = turns.lastOrNull { it.turnKind == com.joinercode.android.protocol.TurnKind.OWNER }?.at ?: lastTurn?.takeIf { !it.isEnd }?.at ?: s.updatedAt
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SpinningRing(c.accent)
            Text(doing ?: "Working", color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            ElapsedText(since, color = c.text2.copy(alpha = 0.8f))
        }
    } else if (items.isNotEmpty()) {
        val at = timeText(s.updatedAt)
        val text = when (state) {
            SessionState.DONE -> "Finished at $at. Your turn."
            SessionState.EXITED -> "Stopped at $at. This agent has ended."
            SessionState.ERROR -> "Stopped with an error at $at" + (s.lastMessage?.let { ": " + it.take(140) } ?: ".")
            SessionState.RATE_LIMITED -> "Paused: the account hit its rate limit."
            SessionState.WAITING_FOR_RESOURCES -> "Waiting for the computer to free up resources."
            SessionState.PARKED -> "Parked."
            else -> null
        }
        if (text != null) Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            StateBadge(state)
            Text(text, color = c.text2, fontSize = 13.sp)
        }
        // Claude's StopFailure hook: the last turn ended on an API error, which the transcript doesn't always show.
        if (lastTurn?.isEnd == true && lastTurn.failed == true) {
            Text("The last turn stopped on an error at ${timeText(lastTurn.at)}.", color = c.red, fontSize = 13.sp)
        }
    }
}

@Composable
private fun Banner(text: String, action: String, onClick: () -> Unit) {
    val c = JC.c
    val shape = RoundedCornerShape(QI.Metric.radiusCard)
    Row(Modifier.padding(horizontal = 16.dp, vertical = 4.dp).fillMaxWidth().clip(shape).background(JC.qi.panel).border(1.dp, JC.qi.separator, shape)
        .clickable(onClick = onClick).padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), color = c.text, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(action, color = c.accent, style = QI.Typo.button)
    }
}

@Composable
fun TopBar(model: AppModel, title: String, subtitle: String?, actions: @Composable () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 4.dp, top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton({ model.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = c.text) }
        LocalPaneWidth.current?.let { w ->
            IconButton(w.toggle) { Icon(Icons.Filled.Menu, if (w.wide) "Show the list" else "Hide the list", tint = c.text) }
        }
        Column(Modifier.weight(1f)) {
            Text(title, color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!subtitle.isNullOrBlank()) Text(subtitle, color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        actions()
    }
}

/**
 * The agent "..." menu (5.3.5): Control, View and Session as labeled sections in the shared order, with the
 * icons of 5.2. What is in it comes from [AgentMenuSpec]; items that don't apply are left out.
 */
@Composable
private fun AgentMenu(model: AppModel, link: MacLink, s: Session, state: StoreState, readOnly: Boolean, subagents: Int, pane: ViewMode?,
                      openSubagents: () -> Unit, openFiles: () -> Unit, openCheckpoints: () -> Unit, openUsage: () -> Unit, showMode: (ViewMode) -> Unit) {
    val scope = rememberCoroutineScope()
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    var steps by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var sessionSheet by remember { mutableStateOf(false) }
    var confirmBack by remember { mutableStateOf(false) }
    val visibility by model.visibility.collectAsState()
    fun backToChat() = scope.launch { if (model.run(link, Command.HandoffSession(s.id, true))) showMode(ViewMode.READER) }
    fun act(item: AgentMenuSpec.Item) {
        when (item) {
            AgentMenuSpec.Item.STOP -> scope.launch { model.run(link, Command.StopSession(s.id), secured = "Stop this agent") }
            AgentMenuSpec.Item.RESTART -> scope.launch { model.run(link, Command.RestartSession(s.id, false), secured = "Restart this agent") }
            AgentMenuSpec.Item.RESUME -> scope.launch { model.run(link, Command.ResumeSession(s.id)) }
            AgentMenuSpec.Item.COMPACT -> scope.launch { model.run(link, Command.SessionActionCmd(s.id, "compact")) }
            AgentMenuSpec.Item.HAND_OFF -> scope.launch { model.run(link, Command.SessionActionCmd(s.id, "handOff")) }
            AgentMenuSpec.Item.FORK -> scope.launch { model.run(link, Command.SessionActionCmd(s.id, "fork")) }
            AgentMenuSpec.Item.STEPS -> Unit
            AgentMenuSpec.Item.SUBAGENTS -> openSubagents()
            AgentMenuSpec.Item.OPEN_IN_TERMINAL -> {
                if (!s.queuedMessages.isNullOrEmpty()) model.show("Send or cancel the queued messages first.")
                else scope.launch { if (model.run(link, Command.HandoffSession(s.id, false))) showMode(ViewMode.TERMINAL) }
            }
            AgentMenuSpec.Item.BACK_TO_CHAT -> if (s.sessionState == SessionState.WORKING) confirmBack = true else backToChat()
            AgentMenuSpec.Item.SHOW_TERMINAL -> showMode(ViewMode.TERMINAL)
            AgentMenuSpec.Item.SHOW_READER -> showMode(ViewMode.READER)
            AgentMenuSpec.Item.MODEL, AgentMenuSpec.Item.PERMISSIONS -> sessionSheet = true
            AgentMenuSpec.Item.CHECKPOINTS -> openCheckpoints()
            AgentMenuSpec.Item.FILES -> openFiles()
            AgentMenuSpec.Item.USAGE -> openUsage()
            AgentMenuSpec.Item.RENAME -> renaming = true
        }
    }
    Box {
        IconButton({ open = true; steps = false }) { Icon(Icons.Filled.MoreVert, "More actions", tint = c.text) }
        DropdownMenu(open, { open = false }) {
            AgentMenuSpec.sections(s, state, readOnly, subagents, pane).forEachIndexed { i, section ->
                if (i > 0) HorizontalDivider(color = c.line)
                Text(section.group.title.uppercase(), Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 2.dp),
                    color = c.text2, style = QI.Typo.section)
                section.items.forEach { item ->
                    val label = when (item) {
                        AgentMenuSpec.Item.SUBAGENTS -> "Subagents ($subagents)"
                        AgentMenuSpec.Item.STEPS -> "Steps: " + visibility.label
                        else -> item.label
                    }
                    DropdownMenuItem({ Text(label) }, {
                        if (item == AgentMenuSpec.Item.STEPS) steps = !steps else { open = false; act(item) }
                    }, leadingIcon = { MenuIcon(item) })
                    if (item == AgentMenuSpec.Item.STEPS && steps) {
                        ReaderVisibility.entries.forEach { mode ->
                            DropdownMenuItem({ Text(mode.label) }, { open = false; model.setVisibility(mode) },
                                leadingIcon = { if (visibility == mode) Icon(Icons.Filled.Check, "Selected", tint = c.accent) else Spacer(Modifier.size(24.dp)) },
                                contentPadding = PaddingValues(start = 28.dp, end = 12.dp))
                        }
                    }
                }
            }
        }
    }
    if (sessionSheet) SessionSheet(model, link, s, state) { sessionSheet = false }
    if (confirmBack) {
        AlertDialog(
            onDismissRequest = { confirmBack = false },
            title = { Text("Back to chat") },
            text = { Text("This stops the current turn.") },
            confirmButton = { TextButton({ confirmBack = false; backToChat() }) { Text("Stop and switch") } },
            dismissButton = { TextButton({ confirmBack = false }) { Text("Cancel") } },
        )
    }
    if (renaming) {
        var name by remember { mutableStateOf(s.title) }
        AlertDialog(
            onDismissRequest = { renaming = false },
            title = { Text("Rename agent") },
            text = { OutlinedTextField(name, { name = it }, singleLine = true) },
            confirmButton = {
                TextButton({ renaming = false; val t = name.trim(); if (t.isNotEmpty()) scope.launch { model.run(link, Command.RenameSession(s.id, t)) } }) { Text("Rename") }
            },
            dismissButton = { TextButton({ renaming = false }) { Text("Cancel") } },
        )
    }
}

/** The icon of 5.2 for a menu item; an empty slot keeps the labels lined up. */
@Composable
private fun MenuIcon(item: AgentMenuSpec.Item) {
    val tint = JC.c.text2
    val m = Modifier.size(20.dp)
    when (item) {
        AgentMenuSpec.Item.STOP -> Icon(painterResource(R.drawable.ic_stop), null, m, tint = tint)
        AgentMenuSpec.Item.RESTART -> Icon(Icons.Filled.Refresh, null, m, tint = tint)
        AgentMenuSpec.Item.RESUME -> Icon(Icons.Filled.PlayArrow, null, m, tint = tint)
        AgentMenuSpec.Item.STEPS -> Icon(Icons.AutoMirrored.Filled.List, null, m, tint = tint)
        AgentMenuSpec.Item.SUBAGENTS -> Icon(painterResource(R.drawable.ic_layers), null, m, tint = tint)
        AgentMenuSpec.Item.OPEN_IN_TERMINAL, AgentMenuSpec.Item.SHOW_TERMINAL -> Icon(painterResource(R.drawable.ic_terminal), null, m, tint = tint)
        AgentMenuSpec.Item.CHECKPOINTS -> Icon(painterResource(R.drawable.ic_history), null, m, tint = tint)
        AgentMenuSpec.Item.USAGE -> Icon(painterResource(R.drawable.ic_bar_chart), null, m, tint = tint)
        AgentMenuSpec.Item.PERMISSIONS -> Icon(Icons.Filled.Lock, null, m, tint = tint)
        AgentMenuSpec.Item.MODEL -> Icon(Icons.Filled.Settings, null, m, tint = tint)
        AgentMenuSpec.Item.RENAME -> Icon(Icons.Filled.Edit, null, m, tint = tint)
        else -> Spacer(m)
    }
}

/** The message field with its send button, and an attach button (photos, camera, files) when [attachments] is given. */
@Composable
fun Composer(text: TextFieldState, prompt: String, busy: Boolean, attachments: OutgoingAttachments? = null, sendLabel: String = "Send", connected: Boolean = true, send: () -> Unit) {
    val c = JC.c
    val context = LocalContext.current
    var menu by remember { mutableStateOf(false) }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { attachments?.add(it) }
    val files = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { attachments?.add(it) }
    var shot by remember { mutableStateOf<java.io.File?>(null) }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
        val f = shot
        shot = null
        if (ok && f != null) attachments?.add(listOf(FileProvider.getUriForFile(context, context.packageName + ".fileprovider", f)), cleanup = f) else f?.delete()
    }
    val dictation = rememberDictation({ text.text.toString() }, { text.setTextAndPlaceCursorAtEnd(it) })
    val shape = RoundedCornerShape(QI.Metric.radiusComposer)
    Column(Modifier.fillMaxWidth().clip(shape).background(JC.qi.panel).border(1.dp, JC.qi.separator, shape)) {
        dictation.notice?.let { Text(it, Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp), color = c.text2, fontSize = 13.sp) }
        if (attachments != null) AttachmentChips(attachments, Modifier.padding(start = 12.dp, end = 12.dp, top = 10.dp))
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
            if (attachments != null) {
                Box(Modifier.padding(start = 6.dp, bottom = 6.dp)) {
                    IconButton({ menu = true }, Modifier.size(40.dp).clip(CircleShape).background(c.surface)) {
                        Icon(Icons.Filled.Add, "Attach", tint = c.text, modifier = Modifier.size(22.dp))
                    }
                    DropdownMenu(menu, { menu = false }) {
                        DropdownMenuItem({ Text("Photo library") }, { menu = false; photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) })
                        DropdownMenuItem({ Text("Take photo") }, {
                            menu = false
                            runCatching {
                                val dir = java.io.File(context.cacheDir, "camera").apply { mkdirs() }
                                val f = java.io.File.createTempFile("camera-", ".jpg", dir)
                                shot = f
                                camera.launch(FileProvider.getUriForFile(context, context.packageName + ".fileprovider", f))
                            }.onFailure { attachments.notice = "Couldn't open the camera." }
                        })
                        DropdownMenuItem({ Text("Files") }, { menu = false; files.launch(arrayOf("*/*")) })
                    }
                }
            }
            val clear = androidx.compose.ui.graphics.Color.Transparent
            TextField(text, Modifier.weight(1f).heightIn(min = 52.dp, max = 180.dp), placeholder = { Text(prompt, color = c.text2) },
                colors = TextFieldDefaults.colors(focusedContainerColor = clear, unfocusedContainerColor = clear,
                    focusedIndicatorColor = clear, unfocusedIndicatorColor = clear, cursorColor = c.accent))
            MicButton(dictation)
            // Text or an uploaded attachment is enough; sending waits for uploads and for failed ones to be retried or removed.
            val hasContent = text.text.isNotBlank() || (attachments?.donePaths?.isNotEmpty() == true)
            val ready = connected && hasContent && !busy && attachments?.uploading != true && attachments?.failed != true
            IconButton(send, Modifier.padding(6.dp).size(40.dp).clip(CircleShape).background(if (ready) c.accent else c.surface), enabled = ready) {
                if (busy) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                else Icon(Icons.AutoMirrored.Filled.Send, sendLabel, tint = if (ready) c.onAccent else c.text2, modifier = Modifier.size(20.dp))
            }
            Spacer(Modifier.width(0.dp))
        }
    }
}
