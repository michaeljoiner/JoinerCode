package com.joinercode.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.ui.platform.LocalContext
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.store.NeedsYouOrder
import com.joinercode.android.app.AppModel
import com.joinercode.android.approvals.PermissionButtons
import com.joinercode.android.approvals.QuestionChoices
import com.joinercode.android.approvals.RequestSummary
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.app.Sheet
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import com.joinercode.android.protocol.Proposal
import kotlinx.coroutines.launch

/** Where a request card shows: the card drops what its place already says. */
enum class RequestPlace { INBOX, CONVERSATION, SHEET }

/**
 * A card, the same everywhere it shows: the Inbox, the agent's screen and the sheet a notification opens
 * (5.4, compact card). Context line, title, the body, numbered options, then one filled button, one quiet
 * one and "...". It goes away by itself when answered anywhere, because the computer resolves it and the
 * store drops it. In the Inbox, tapping the card opens the agent.
 */
@Composable
fun RequestCard(model: AppModel, link: MacLink, attention: Attention, place: RequestPlace, onAnswered: () -> Unit = {}) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val q = JC.qi
    val session = state.session(attention.sessionID)
    val kind = CardKind.of(attention)
    val summary = remember(attention) { RequestSummary.of(attention) }
    var more by remember(attention.id) { mutableStateOf(false) }
    val compact = place != RequestPlace.SHEET && !more
    val openAgent: (() -> Unit)? = if (place == RequestPlace.CONVERSATION || session == null) null else {
        { model.openFromList(Route.Agent(link.id, session.id)) }
    }
    val shape = RoundedCornerShape(QI.Metric.radiusCard)
    var mod = Modifier.fillMaxWidth()
    if (place == RequestPlace.CONVERSATION) mod = mod.clip(shape).background(q.panel).border(1.dp, q.separator, shape)
        .padding(horizontal = QI.Metric.cardPaddingHorizontal, vertical = QI.Metric.cardPaddingVertical)
    if (place == RequestPlace.INBOX && openAgent != null) mod = mod.clickable(onClick = openAgent)
    Column(mod, verticalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
        if (place != RequestPlace.CONVERSATION && session != null) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(listOfNotNull(state.project(session.projectID)?.name, session.displayTitle).filter { it.isNotBlank() }.joinToString(" · "),
                    Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(relative(attention.createdAt), color = c.text2, style = QI.Typo.secondary)
            }
        }
        if (kind == CardKind.Kind.FAILURE) {
            FailureCardBody(model, link, attention, compact, onAnswered)
            return@Column
        }
        if (kind == CardKind.Kind.PERMISSION || kind == CardKind.Kind.PLAN) Text(summary.verb, color = c.text2, style = QI.Typo.secondary)
        RequestBody(summary, compact, titleLines = if (place == RequestPlace.INBOX && !more) 2 else Int.MAX_VALUE)
        attention.planMarkdown?.takeIf { it.isNotBlank() }?.let { if (!compact || place == RequestPlace.CONVERSATION) PlanCard(it) }
        val folds = place == RequestPlace.INBOX && !more &&
            (summary.body != null || !attention.planMarkdown.isNullOrBlank() || attention.options.size > INBOX_OPTIONS)
        if (folds) TextButton({ more = true }, contentPadding = PaddingValues(0.dp)) { Text("More", color = c.accent, style = QI.Typo.secondary) }
        AttentionControls(model, link, attention, onAnswered, openAgent = openAgent,
            maxOptions = if (place == RequestPlace.INBOX && !more) INBOX_OPTIONS else Int.MAX_VALUE,
            copyable = when (val b = summary.body) {
                is RequestSummary.Body.Command -> b.text
                else -> null
            })
    }
}

/** Option rows shown on an Inbox card before "More". */
private const val INBOX_OPTIONS = 4

/** A failed chat session: what broke, Retry, Open in Terminal when the driver allows it, and Copy details and Dismiss. */
@Composable
private fun FailureCardBody(model: AppModel, link: MacLink, attention: Attention, compact: Boolean, onAnswered: () -> Unit) {
    val c = JC.c
    val q = JC.qi
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val failure = attention.failure ?: return
    fun option(id: String) = attention.options.firstOrNull { it.id == id }
    fun submit(id: String) {
        busy = true
        scope.launch { val ok = model.answer(link, attention, option(id) ?: AttentionOption(id), null); busy = false; if (ok) onAnswered() }
    }
    Text(CardKind.failureTitle(failure, attention.title), color = q.errorText, style = QI.Typo.rowStrong, maxLines = 2, overflow = TextOverflow.Ellipsis)
    if (failure.kind == ChatFailure.AUTH) Text("Log in on the computer, then retry.", color = c.text2, style = QI.Typo.secondary)
    val details = listOfNotNull(attention.detail, failure.detail).filter { it.isNotBlank() }.distinct().joinToString("\n")
    if (details.isNotEmpty()) CodeBox(details, maxLines = if (compact) 4 else 30)
    Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
        PrimaryButton("Retry", Modifier.weight(1f), tint = q.attention, ink = q.onAttention, enabled = !busy) { submit(ChatFailure.RETRY_OPTION) }
        if (option(ChatFailure.TERMINAL_OPTION) != null) {
            NeutralButton("Open in Terminal", Modifier.weight(1f), enabled = !busy) { submit(ChatFailure.TERMINAL_OPTION) }
        }
        CardOverflow(buildList {
            add("Copy details" to { copyText(context, listOf(attention.title, details).filter { it.isNotBlank() }.joinToString("\n")) })
            add("Dismiss" to { submit(ChatFailure.DISMISS_OPTION) })
        })
    }
}

/** The "..." at the end of a card's button row. Nothing to offer: no button. */
@Composable
fun CardOverflow(items: List<Pair<String, () -> Unit>>) {
    if (items.isEmpty()) return
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton({ open = true }, Modifier.size(QI.Metric.buttonHeight)) { Icon(Icons.Filled.MoreVert, "More", tint = JC.c.text2) }
        DropdownMenu(open, { open = false }) {
            items.forEach { (label, action) -> DropdownMenuItem({ Text(label) }, { open = false; action() }) }
        }
    }
}

private fun copyText(context: Context, text: String) {
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("JoinerCode", text))
}

/** The body of a request: the command, the file and a short diff, the site, or plain text. */
@Composable
fun RequestBody(summary: RequestSummary, compact: Boolean, titleLines: Int = Int.MAX_VALUE) {
    val c = JC.c
    summary.title?.takeIf { it.isNotEmpty() }?.let { Text(it, color = c.text, style = QI.Typo.rowStrong, maxLines = titleLines, overflow = TextOverflow.Ellipsis) }
    when (val b = summary.body) {
        is RequestSummary.Body.Command -> CodeBox(b.text, maxLines = if (compact) 6 else Int.MAX_VALUE)
        is RequestSummary.Body.File -> {
            Text(abbreviatePath(b.path), color = c.text, style = QI.Typo.code, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (b.hunks.isNotEmpty()) DiffBox(b.hunks, maxLines = if (compact) 8 else 40)
        }
        is RequestSummary.Body.Domain -> {
            Text(b.host, color = c.text, style = QI.Typo.code)
            b.url?.let { Text(it, color = c.text2, style = QI.Typo.code, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        }
        is RequestSummary.Body.Text -> Text(b.text, color = c.text2, style = QI.Typo.secondary, maxLines = if (compact) 4 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        null -> Unit
    }
}

/** "/Users/me/x/y.swift" as "~/x/y.swift", "C:\\Users\\me\\x\\y.cs" as "~\\x\\y.cs". */
fun abbreviatePath(p: String): String = com.joinercode.android.protocol.HostPath.abbreviate(p)

/**
 * A card's buttons. Permission: Allow (filled), Deny, and Always allow in "...". Plan: Approve and Keep
 * planning. Question: numbered option rows, "Answer 1" (the recommended option, else the first), Reply for a
 * typed answer when the agent takes one. Exactly one filled button, in the attention color.
 */
@Composable
fun AttentionControls(model: AppModel, link: MacLink, attention: Attention, onAnswered: () -> Unit = {},
                      openAgent: (() -> Unit)? = null, maxOptions: Int = Int.MAX_VALUE, copyable: String? = null) {
    val c = JC.c
    val q = JC.qi
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var replying by remember(attention.id) { mutableStateOf(false) }
    val text = remember { TextFieldState() }
    val gate = remember { DraftGate() }
    fun submit(option: AttentionOption?, typed: String? = null) {
        busy = true
        scope.launch {
            val ok = model.answer(link, attention, option, typed)
            busy = false
            if (ok) onAnswered()
        }
    }
    val response = attention.responseMode
    if (response == com.joinercode.android.protocol.AttentionResponse.MESSAGE || response == com.joinercode.android.protocol.AttentionResponse.NOT_RESUMABLE) {
        StaleCardControls(model, link, attention, response == com.joinercode.android.protocol.AttentionResponse.MESSAGE, onAnswered)
        return
    }
    val kind = CardKind.of(attention)
    val overflow = ArrayList<Pair<String, () -> Unit>>()
    Column(verticalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
        when (kind) {
            CardKind.Kind.PERMISSION, CardKind.Kind.PLAN -> {
                val plan = kind == CardKind.Kind.PLAN
                val buttons = remember(attention) { PermissionButtons(attention) }
                buttons.always?.let { o -> overflow.add(o.label.ifEmpty { "Always allow" } to { submit(o) }) }
                buttons.others.forEach { o -> overflow.add(o.label.ifEmpty { o.id } to { submit(o) }) }
                openAgent?.let { overflow.add("Open agent" to it) }
                copyable?.let { t -> overflow.add("Copy command" to { copyText(context, t) }) }
                Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
                    buttons.allow?.let { PrimaryButton(it.label.ifEmpty { if (plan) "Approve" else "Allow" }, Modifier.weight(1f), tint = q.attention, ink = q.onAttention, enabled = !busy) { submit(it) } }
                    buttons.deny?.let { NeutralButton(it.label.ifEmpty { if (plan) "Keep planning" else "Deny" }, Modifier.weight(1f), enabled = !busy) { submit(it) } }
                    CardOverflow(overflow)
                }
                if (!attention.isLowRisk) Text("Your fingerprint or screen lock is asked for before Allow.", color = c.text2, style = QI.Typo.secondary)
            }
            CardKind.Kind.QUESTION, CardKind.Kind.OTHER, CardKind.Kind.IDLE, CardKind.Kind.FAILURE -> {
                val list = remember(attention) { QuestionChoices(attention) }
                if (list.multiSelect) Text("Pick any, then ${list.submit?.label ?: "Submit"}.", color = c.text2, style = QI.Typo.secondary)
                list.rows.take(maxOptions).forEachIndexed { i, row ->
                    val label = when {
                        list.multiSelect -> (if (row.ticked) "☑  " else "☐  ") + row.label
                        list.rows.size > 1 -> "${i + 1}   ${row.label}"
                        else -> row.label
                    }
                    GhostButton(label, enabled = !busy) { submit(row.option) }
                }
                // The recommended option is the one the harness marks primary, else the first.
                val recommended = list.rows.indexOfFirst { it.option.isPrimary }.takeIf { it >= 0 } ?: 0
                val primary: Pair<String, () -> Unit>? = when {
                    list.multiSelect -> list.submit?.let { o -> o.label.ifEmpty { "Submit" } to { submit(o) } }
                    kind == CardKind.Kind.QUESTION && list.rows.isNotEmpty() -> "Answer ${recommended + 1}" to { submit(list.rows[recommended].option) }
                    kind == CardKind.Kind.IDLE -> openAgent?.let { "Reply" to it }
                    else -> openAgent?.let { "Open agent" to it }
                }
                val canReply = attention.acceptsText && list.rows.isNotEmpty()
                if (kind == CardKind.Kind.QUESTION || kind == CardKind.Kind.OTHER) openAgent?.let { if (primary?.first != "Open agent") overflow.add("Open agent" to it) }
                if (kind == CardKind.Kind.QUESTION) overflow.add("Copy question" to {
                    copyText(context, listOf(attention.title, attention.detail ?: "").filter { it.isNotBlank() }.joinToString("\n"))
                })
                if (primary != null || canReply || overflow.isNotEmpty()) {
                    Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
                        primary?.let { (label, action) -> PrimaryButton(label, Modifier.weight(1f), tint = q.attention, ink = q.onAttention, enabled = !busy, onClick = action) }
                        if (canReply) NeutralButton(if (replying) "Hide reply" else "Reply", Modifier.weight(1f), enabled = !busy) { replying = !replying }
                        if (primary == null && !canReply) Spacer(Modifier.weight(1f))
                        CardOverflow(overflow)
                    }
                }
            }
        }
        val showsComposer = !attention.isPermission && attention.acceptsText && (replying || attention.options.isEmpty())
        if (showsComposer) {
            Composer(text, "Or type an answer", busy) {
                val taken = gate.take(text.text.toString())
                if (taken != null) {
                    text.clearText()
                    busy = true
                    scope.launch {
                        val ok = model.answer(link, attention, null, taken.text)
                        busy = false
                        if (ok) onAnswered()
                        else if (gate.canRestore(taken, text.text.toString())) text.setTextAndPlaceCursorAtEnd(taken.text)
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ApprovalSheet(model: AppModel, link: MacLink, attentionID: String, onDismiss: () -> Unit) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val live = state.attention.firstOrNull { it.id == attentionID }
    // The computer drops the request (a pushed state change) before it replies to the answer, so a request
    // that was showing keeps showing until the sheet closes. "Already handled" is only for one gone at open.
    var shown by remember { mutableStateOf<Attention?>(null) }
    if (live != null) shown = live
    val attention = live ?: shown
    val session = attention?.let { state.session(it.sessionID) }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    // A question can come back with the next one under the same id, so the sheet closes when the request is gone.
    LaunchedEffect(live == null) { if (live == null && shown != null) onDismiss() }
    ModalBottomSheet(onDismiss, sheetState = sheetState, containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 22.dp).padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            if (attention != null && session != null) {
                Column(Modifier.heightIn(max = 560.dp).verticalScroll(rememberScrollState())) {
                    // A question can come back with the next one under the same id, so only a permission closes on answer.
                    RequestCard(model, link, attention, RequestPlace.SHEET) { if (attention.isPermission) onDismiss() }
                }
                TextButton({ onDismiss(); if (model.routes.value.lastOrNull() != Route.Agent(link.id, session.id)) model.open(Route.Agent(link.id, session.id)) }) {
                    Text("Open agent", color = c.accent)
                }
            } else {
                Text("This request was already handled.", color = c.text, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp), textAlign = TextAlign.Center)
                PrimaryButton("Done", Modifier.fillMaxWidth(), onClick = onDismiss)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ProposalSheet(model: AppModel, link: MacLink, proposalID: String, onDismiss: () -> Unit) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val live = state.proposals.firstOrNull { it.id == proposalID && it.isOpen }
    // Approving closes the proposal in a pushed state change before the computer replies, which used to
    // flip the sheet to "already answered" under the person who just answered it. A proposal that was
    // showing keeps showing, and the sheet closes once it is resolved.
    var shown by remember { mutableStateOf<Proposal?>(null) }
    if (live != null) shown = live
    val p = live ?: shown
    LaunchedEffect(live == null) { if (live == null && shown != null) onDismiss() }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 22.dp).padding(bottom = 16.dp).navigationBarsPadding().verticalScroll(rememberScrollState())) {
            if (p != null) ProposalCard(model, link, p, compact = false, onResolved = onDismiss)
            else {
                Text("This proposal was already answered.", color = c.text, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp), textAlign = TextAlign.Center)
                PrimaryButton("Done", Modifier.fillMaxWidth(), onClick = onDismiss)
            }
        }
    }
}

/** Agents to start, work to ship, an instruction edit or a notice. Nothing in it happens until approved. */
@Composable
fun ProposalCard(model: AppModel, link: MacLink, proposal: Proposal, compact: Boolean, onResolved: () -> Unit = {}) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val q = JC.qi
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val asker = proposal.sessionID?.let { state.session(it) }
    fun submit(approve: Boolean) {
        busy = true
        scope.launch { val ok = model.resolve(link, proposal, approve); busy = false; if (ok) onResolved() }
    }
    Column(verticalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(listOfNotNull(state.project(proposal.projectID)?.name, asker?.displayTitle ?: "Proposal").joinToString(" · "),
                Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(relative(proposal.createdAt), color = c.text2, style = QI.Typo.secondary)
        }
        Text(proposal.title, color = c.text, style = QI.Typo.rowStrong, maxLines = if (compact) 2 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        proposal.spawn.take(if (compact) 4 else Int.MAX_VALUE).forEach { s ->
            Text(listOfNotNull(s.title, state.harness(s.harnessID)?.displayName ?: s.harnessID, s.model).joinToString(" · "),
                color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (proposal.tasks.isNotEmpty()) {
            Text(if (proposal.tasks.size == 1) "Task: ${proposal.tasks[0]}" else "${proposal.tasks.size} tasks: ${proposal.tasks.joinToString(", ")}",
                color = c.text2, style = QI.Typo.secondary, maxLines = if (compact) 2 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        }
        if (!compact) {
            proposal.diff?.takeIf { it.isNotEmpty() }?.let { CodeBox(it) }
            if (proposal.body.isNotEmpty()) Text(proposal.body, color = c.text2, style = QI.Typo.secondary)
        } else if (proposal.body.isNotEmpty()) {
            Text(proposal.body, color = c.text2, style = QI.Typo.secondary, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
            if (proposal.kind != "notice") {
                val label = when (proposal.kind) {
                    "idea" -> when (proposal.spawn.size) { 0 -> "Approve"; 1 -> "Start"; else -> "Start ${proposal.spawn.size}" }
                    "ship" -> "Ship"
                    "instructionEdit" -> "Apply"
                    else -> "Approve"
                }
                PrimaryButton(label, Modifier.weight(1f), tint = q.attention, ink = q.onAttention, enabled = !busy) { submit(true) }
            }
            NeutralButton("Dismiss", Modifier.weight(1f), enabled = !busy) { submit(false) }
            CardOverflow(buildList {
                if (compact) add("Details" to { model.sheet.value = Sheet.ProposalSheet(link.id, proposal.id) })
                asker?.let { a -> add((if (a.isCoordinator) "Open coordinator" else "Open agent") to { model.openFromList(Route.Agent(link.id, a.id)) }) }
            })
        }
        if (!proposal.approvesWithOneTap) Text("Your fingerprint or screen lock is asked for before approving.", color = c.text2, style = QI.Typo.secondary)
    }
}

/**
 * Needs you: everything that waits on you, from every computer, in the shared order (questions and
 * permissions, proposals, failures, idle prompts; oldest first in each). Grouped under each computer's name
 * when there are two or more.
 */
@Composable
fun InboxScreen(model: AppModel) {
    val links by model.links.collectAsState()
    val c = JC.c
    val total = inboxTotal(links)
    var working = 0
    for (l in links) key(l.id) {
        val state by l.store.state.collectAsState()
        working += InboxContent.working(state)
    }
    // A bottom inset so the tab bar never covers the last card.
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = QI.Metric.space5)) {
        ScreenTitle("Needs you", InboxContent.subtitle(total, working))
        if (total == 0) {
            Text("Nothing needs you.", Modifier.fillMaxWidth().padding(top = 80.dp), color = c.text2, style = QI.Typo.row, textAlign = TextAlign.Center)
        }
        for (l in links) key(l.id) { InboxSection(model, l, grouped = links.size > 1) }
    }
}

@Composable
private fun InboxSection(model: AppModel, link: MacLink, grouped: Boolean) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val items = InboxContent.items(state)
    if (items.isEmpty()) return
    if (grouped) ComputerLabel(link, Modifier.padding(start = 20.dp, end = 20.dp, top = 16.dp, bottom = 2.dp))
    items.forEach { item ->
        key(item.id) {
            Column(Modifier.padding(horizontal = 20.dp, vertical = QI.Metric.cardPaddingVertical)) {
                when (item) {
                    is NeedsYouOrder.Item.Card -> RequestCard(model, link, item.attention, RequestPlace.INBOX)
                    is NeedsYouOrder.Item.Pending -> ProposalCard(model, link, item.proposal, compact = true)
                }
            }
            HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 20.dp))
        }
    }
}
