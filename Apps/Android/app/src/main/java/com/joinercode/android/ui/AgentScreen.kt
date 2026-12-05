package com.joinercode.android.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.FileProvider
import androidx.compose.foundation.background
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.app.Sheet
import com.joinercode.android.app.ViewMode
import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.FeedModel
import com.joinercode.android.feed.ToolInfo
import com.joinercode.android.feed.Delivery
import com.joinercode.android.feed.PendingMessage
import com.joinercode.android.notify.RemoteJobNotices
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.ModelName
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
    val detailed by model.detailed.collectAsState()
    val feed = remember(sessionID, subagentID) {
        FeedModel(sessionID, subagentID,
            request = { c, t -> link.store.request(c, t) },
            isConnected = { link.transport.connected.value },
            isWorking = { link.store.state.value.session(sessionID)?.sessionState == SessionState.WORKING },
            scope = scope, detailed = model.detailed.value,
            deliveryOf = { link.store.state.value.deliveries[it] })
    }
    feed.detailed = detailed
    val state by link.store.state.collectAsState()
    val connected by link.transport.connected.collectAsState()
    val rev = if (subagentID == null) state.turnsRevision[sessionID] ?: 0 else state.subagentTurnsRevision["$sessionID/$subagentID"] ?: 0
    // Open fetch, then one per change event from the Mac. No polling.
    LaunchedEffect(feed, rev) { feed.refresh() }
    // A fetch made while the link was down failed; fetch again once it's up.
    LaunchedEffect(feed, connected) { if (connected) feed.refresh(restart = true) }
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
    val requests = state.requestsFor(sessionID)
    val proposals = state.pendingProposals.filter { it.sessionID == sessionID }
    val subagents = state.subagents[sessionID] ?: emptyList()
    val draft = rememberSaveable(sessionID, saver = TextFieldState.Saver) { TextFieldState() }
    val gate = remember(sessionID) { DraftGate() }
    val scope = rememberCoroutineScope()
    val appContext = LocalContext.current.applicationContext
    val attachments = remember(sessionID) { OutgoingAttachments(appContext, link.store, scope) }

    val feedState by feed.state.collectAsState()
    var picked by remember(session.harnessID) { mutableStateOf(model.viewMode(session.harnessID)) }
    // What the owner picked for this harness, else Reader when the session has turns, else Terminal.
    // Reader unavailable (no transcript yet): a running session may still be opened in Reader, which then says why.
    val mode = when {
        feedState.available == false -> if (session.isRunning && picked == ViewMode.READER) ViewMode.READER else ViewMode.TERMINAL
        picked != null -> picked
        feedState.available == true || feedState.loadError != null -> ViewMode.READER
        else -> null
    }
    val terminal = if (mode == ViewMode.TERMINAL) rememberTerminalParts(model, link, session) else null
    // Half opened like a laptop: the agent above the hinge, its keys and the message box below. The keyboard
    // covers the bottom half, so while it's up the usual layout comes back. Same structure either way, so the
    // terminal keeps the keyboard's focus.
    val keyboardUp = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    val split = LocalTabletop.current?.takeIf { !keyboardUp }
    val statusTop = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()

    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding().imePadding()) {
        Column(if (split != null) Modifier.height((split.top.dp - statusTop).coerceAtLeast(0.dp)) else Modifier.weight(1f)) {
            TopBar(model, session.title, subtitle(state.project(session.projectID)?.name, state.harness(session.harnessID)?.displayName ?: session.harnessID, state.account(session.accountID)?.label)) {
                AgentMenu(model, link, session, subagents.size, { model.open(Route.SubagentFeed(link.id, sessionID, "", "")) },
                    { model.open(Route.AgentFiles(link.id, sessionID)) })
            }
            Row(Modifier.padding(horizontal = 20.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
                StateLabel(session)
                contextLine(session)?.let { Text("  ·  $it", color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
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
            if (feedState.available != false || session.isRunning) ModePicker(mode) { picked = it; model.setViewMode(session.harnessID, it) }
            when (mode) {
                ViewMode.READER -> Feed(feed, link, sessionID, null, session, Modifier.weight(1f), session.title,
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
            if (mode == ViewMode.TERMINAL) TerminalDeliveryLine(feedState.pending.lastOrNull())
            Box(Modifier.navigationBarsPadding().padding(horizontal = 12.dp, vertical = 6.dp)) {
                when {
                    readOnly -> Text("This phone is watch only.", Modifier.fillMaxWidth().padding(12.dp), color = c.text2, textAlign = TextAlign.Center)
                    session.isRunning -> Composer(draft, "Message the agent", false, attachments) {
                        // The text and the paths of what was uploaded, in the Mac composer's format: paths escaped after the text.
                        val paths = attachments.donePaths
                        val whole = OutgoingAttachments.compose(draft.text.toString(), paths, link.store.state.value.host?.os)
                        val taken = gate.take(whole)
                        if (taken != null) { draft.clearText(); attachments.clear(); scope.launch { feed.deliver(taken.text) } }
                    }
                    else -> PrimaryButton(if (session.canResumeConversation == true) "Resume conversation" else "Start again", Modifier.fillMaxWidth()) {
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
        Delivery.SENDING, Delivery.CHECKING -> "Sending…"
        Delivery.DELIVERED, Delivery.SENT -> "Sent"
        Delivery.QUEUED -> "Waits until the agent is idle"
        Delivery.NOT_DELIVERED -> "Not delivered"
    }
}

/** One line under the terminal keys for the newest message sent from the composer. A settled "Sent" fades after a few seconds. */
@Composable
private fun TerminalDeliveryLine(p: PendingMessage?) {
    if (p == null) return
    var hidden by remember(p.id, p.delivery) { mutableStateOf(false) }
    if (p.delivery == Delivery.DELIVERED || p.delivery == Delivery.SENT) {
        LaunchedEffect(p.id, p.delivery) { delay(4_000); hidden = true }
    }
    if (hidden) return
    val c = JC.c
    Text(TerminalDelivery.words(p.delivery) + (if (p.failed && !p.reason.isNullOrBlank()) ". ${p.reason}" else ""),
        Modifier.padding(horizontal = 20.dp, vertical = 2.dp), color = if (p.failed) c.red else c.text2, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
}

/** Reader or Terminal, a two-segment switch under the header. */
@Composable
private fun ModePicker(mode: ViewMode?, pick: (ViewMode) -> Unit) {
    val c = JC.c
    Row(Modifier.padding(horizontal = 16.dp, vertical = 4.dp).clip(RoundedCornerShape(50)).background(c.surface).padding(3.dp)) {
        ViewMode.entries.forEach { m ->
            val on = m == mode
            Text(m.title, Modifier.clip(RoundedCornerShape(50)).background(if (on) c.accent else androidx.compose.ui.graphics.Color.Transparent)
                .clickable { pick(m) }.padding(horizontal = 16.dp, vertical = 6.dp),
                color = if (on) c.onAccent else c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        }
    }
}

private fun subtitle(vararg parts: String?) = parts.filterNotNull().filter { it.isNotBlank() }.joinToString(" · ")

private fun contextLine(s: Session): String? {
    val parts = ArrayList<String>()
    s.metrics?.contextPercent?.let { parts.add("Context ${Math.round(it)}%") }
    (s.metrics?.model ?: s.model)?.let { parts.add(ModelName.display(it)) }
    (s.metrics?.effort ?: s.effort)?.let { parts.add(it) }
    return parts.takeIf { it.isNotEmpty() }?.joinToString(" · ")
}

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
                                color = when (a.state) { "running" -> c.accent; "failed" -> c.red; else -> c.green }, fontSize = 13.sp)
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
    val clean = !feed.detailed
    ctx.gallery = remember(s.items, s.ownerPictures) { com.joinercode.android.feed.FeedGallery.images(s.items, s.ownerPictures) }
    val atEnd by remember { derivedStateOf { listState.firstVisibleItemIndex <= 1 } }
    val newest = s.items.lastOrNull()?.id
    val pendingCount = s.pending.size
    // Follows the end when something new arrives, unless the reader scrolled up.
    LaunchedEffect(newest) { if (atEnd) listState.scrollToItem(0) }
    // A message just sent goes to the end whatever the reader was looking at, as on the iPhone.
    var lastPending by remember { mutableStateOf(pendingCount) }
    LaunchedEffect(pendingCount) {
        if (pendingCount > lastPending) listState.animateScrollToItem(0)
        lastPending = pendingCount
    }
    Box(modifier.fillMaxWidth()) {
        LazyColumn(Modifier.fillMaxSize(), state = listState, reverseLayout = true,
            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 12.dp)) {
            item(key = "status") {
                Column(Modifier.padding(top = 10.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    footer()
                    if (session != null) StatusLine(session, s.items, clean, link.store.state.collectAsState().value.turnMarkers[session.id]?.lastOrNull())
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
                    s.available == null -> CircularProgressIndicator(color = c.accent)
                    s.available == false -> Text(s.reason ?: "No conversation to show for this agent.", color = c.text2, textAlign = TextAlign.Center)
                    else -> Text("Nothing here yet.", color = c.text2)
                }
            }
        }
        if (!atEnd) {
            Row(Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp).clip(RoundedCornerShape(50))
                .background(if (c.dark) androidx.compose.ui.graphics.Color(0xFF2C2C2E) else androidx.compose.ui.graphics.Color.White)
                .clickable { scope.launch { listState.animateScrollToItem(0) } }.padding(horizontal = 14.dp, vertical = 9.dp),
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
private fun StatusLine(s: Session, items: List<FeedItem>, clean: Boolean, lastTurn: TurnMarker?) {
    val c = JC.c
    val state = s.sessionState
    if (state == SessionState.WORKING || state == SessionState.STARTING) {
        val live = (items.lastOrNull() as? FeedItem.Tools)?.turns?.lastOrNull()
        val doing = live?.let { if (clean) ToolInfo.line(it) else null } ?: s.activity
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SpinningRing(c.accent)
            Text(doing?.let { "Working: $it" } ?: "Working", color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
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
    Row(Modifier.padding(horizontal = 16.dp, vertical = 4.dp).fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.amber.copy(alpha = 0.10f))
        .clickable(onClick = onClick).padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), color = c.amber, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(action, color = c.amber, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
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

@Composable
private fun AgentMenu(model: AppModel, link: MacLink, s: Session, subagents: Int, openSubagents: () -> Unit, openFiles: () -> Unit) {
    val scope = rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    val detailed by model.detailed.collectAsState()
    Box {
        IconButton({ open = true }) { Icon(Icons.Filled.MoreVert, "More actions", tint = JC.c.text) }
        DropdownMenu(open, { open = false }) {
            fun item(label: String, action: () -> Unit) = @Composable { DropdownMenuItem({ Text(label) }, { open = false; action() }) }
            if (s.isRunning) {
                item("Stop") { scope.launch { model.run(link, Command.StopSession(s.id), secured = "Stop this agent") } }()
                item("Restart") { scope.launch { model.run(link, Command.RestartSession(s.id, false), secured = "Restart this agent") } }()
            } else {
                item("Resume") { scope.launch { model.run(link, Command.ResumeSession(s.id)) } }()
            }
            item("Rename") { renaming = true }()
            item(if (detailed) "Show fewer steps" else "Show every step") { model.setDetailed(!detailed) }()
            item("Files", openFiles)()
            if (subagents > 0) item("Subagents ($subagents)", openSubagents)()
            if (s.harnessID == "claude" && s.isRunning) {
                HorizontalDivider()
                item("Fork") { scope.launch { model.run(link, Command.SessionActionCmd(s.id, "fork")) } }()
                item("Hand off") { scope.launch { model.run(link, Command.SessionActionCmd(s.id, "handOff")) } }()
                item("Compact") { scope.launch { model.run(link, Command.SessionActionCmd(s.id, "compact")) } }()
            }
        }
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

/** The message field with its send button, and an attach button (photos, camera, files) when [attachments] is given. */
@Composable
fun Composer(text: TextFieldState, prompt: String, busy: Boolean, attachments: OutgoingAttachments? = null, send: () -> Unit) {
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
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(26.dp)).background(if (c.dark) androidx.compose.ui.graphics.Color(0xFF1C1C1E) else androidx.compose.ui.graphics.Color.White)) {
        dictation.notice?.let { Text(it, Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp), color = c.text2, fontSize = 13.sp) }
        if (attachments != null) AttachmentChips(attachments, Modifier.padding(start = 12.dp, end = 12.dp, top = 10.dp))
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
            if (attachments != null) {
                Box(Modifier.padding(start = 6.dp, bottom = 6.dp)) {
                    IconButton({ menu = true }, Modifier.size(40.dp).clip(CircleShape).background(c.surface)) {
                        Icon(Icons.Filled.Add, "Attach", tint = c.text, modifier = Modifier.size(22.dp))
                    }
                    DropdownMenu(menu, { menu = false }) {
                        DropdownMenuItem({ Text("Photos") }, { menu = false; photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) })
                        DropdownMenuItem({ Text("Camera") }, {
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
            TextField(text, Modifier.weight(1f).heightIn(min = 52.dp, max = 180.dp), placeholder = { Text(prompt, color = c.text2) },
                colors = TextFieldDefaults.colors(focusedContainerColor = androidx.compose.ui.graphics.Color.Transparent,
                    unfocusedContainerColor = androidx.compose.ui.graphics.Color.Transparent, focusedIndicatorColor = androidx.compose.ui.graphics.Color.Transparent,
                    unfocusedIndicatorColor = androidx.compose.ui.graphics.Color.Transparent, cursorColor = c.accent))
            MicButton(dictation)
            // Text or an uploaded attachment is enough; sending waits for uploads and for failed ones to be retried or removed.
            val hasContent = text.text.isNotBlank() || (attachments?.donePaths?.isNotEmpty() == true)
            val ready = hasContent && !busy && attachments?.uploading != true && attachments?.failed != true
            IconButton(send, Modifier.padding(6.dp).size(40.dp).clip(CircleShape).background(if (ready) c.accent else c.surface), enabled = ready) {
                if (busy) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                else Icon(Icons.AutoMirrored.Filled.Send, "Send", tint = if (ready) c.onAccent else c.text2, modifier = Modifier.size(20.dp))
            }
            Spacer(Modifier.width(0.dp))
        }
    }
}
