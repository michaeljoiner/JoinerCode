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
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import kotlinx.coroutines.delay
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
 * store drops it. In the Inbox it sits under its row, which carries the headline.
 */
@Composable
fun RequestCard(model: AppModel, link: MacLink, attention: Attention, place: RequestPlace, sink: AnswerSink? = null, onAnswered: () -> Unit = {}) {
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
    Column(mod, verticalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
        if (place == RequestPlace.SHEET && session != null) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(listOfNotNull(state.project(session.projectID)?.name, session.displayTitle).filter { it.isNotBlank() }.joinToString(" · "),
                    Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(relative(attention.createdAt), color = c.text2, style = QI.Typo.secondary)
            }
        }
        if (kind == CardKind.Kind.FAILURE) {
            FailureCardBody(model, link, attention, compact, showsTitle = place != RequestPlace.INBOX, sink, onAnswered)
            return@Column
        }
        if (summary.summary != null) summary.asker?.let { Text("From $it", color = c.text2, style = QI.Typo.secondary) }
        RequestBody(summary, compact, showsHeadline = place != RequestPlace.INBOX)
        attention.planMarkdown?.takeIf { it.isNotBlank() }?.let { if (!compact || place == RequestPlace.CONVERSATION) PlanCard(it) }
        attention.pageID?.takeIf { it.isNotBlank() }?.let { PageButton(model, link, it, attention.pageTitle) }
        val folds = place == RequestPlace.INBOX && !more &&
            (summary.body != null || !attention.planMarkdown.isNullOrBlank() || attention.options.size > INBOX_OPTIONS)
        if (folds) TextButton({ more = true }, contentPadding = PaddingValues(0.dp)) { Text("More", color = c.accent, style = QI.Typo.secondary) }
        AttentionControls(model, link, attention, onAnswered, sink, openAgent = openAgent,
            maxOptions = if (place == RequestPlace.INBOX && !more) INBOX_OPTIONS else Int.MAX_VALUE,
            copyable = when (val b = summary.body) {
                is RequestSummary.Body.Command -> b.text
                else -> null
            })
    }
}

/** "View <page>" on a card that comes with a Showcase page. The card stays under the page, ready to answer. */
@Composable
private fun PageButton(model: AppModel, link: MacLink, pageID: String, title: String?) {
    var open by remember(pageID) { mutableStateOf(false) }
    NeutralButton(PagesText.viewButton(title), Modifier.fillMaxWidth()) { open = true }
    if (open) ShowcasePageLink(model, link, pageID) { open = false }
}

/** Up to three option labels this short sit side by side. */
private const val SHORT_CHOICE = 10

/** Option rows shown on an Inbox card before "More". */
private const val INBOX_OPTIONS = 4

/** A failed chat session: what broke, Retry, Open in Terminal when the driver allows it, and Copy details and Dismiss. */
@Composable
private fun FailureCardBody(model: AppModel, link: MacLink, attention: Attention, compact: Boolean, showsTitle: Boolean, sink: AnswerSink?, onAnswered: () -> Unit) {
    val c = JC.c
    val q = JC.qi
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val failure = attention.failure ?: return
    fun option(id: String) = attention.options.firstOrNull { it.id == id }
    fun submit(id: String) {
        busy = true
        sink?.begin?.invoke(when (id) { ChatFailure.RETRY_OPTION -> "Retried"; ChatFailure.DISMISS_OPTION -> "Dismissed"; else -> "Opened in Terminal" })
        // The Inbox drops the card before the reply comes, so its outcome is waited for outside it.
        (if (sink != null) model.scope else scope).launch {
            val ok = model.answer(link, attention, option(id) ?: AttentionOption(id), null); busy = false
            sink?.end?.invoke(ok)
            if (ok) onAnswered()
        }
    }
    if (showsTitle) Text(CardKind.failureTitle(failure, attention.title), color = q.errorText, style = QI.Typo.rowStrong, maxLines = 2, overflow = TextOverflow.Ellipsis)
    if (failure.kind == ChatFailure.AUTH) Text("Log in on the computer, then retry.", color = c.text2, style = QI.Typo.secondary)
    val details = listOfNotNull(attention.detail, failure.detail).filter { it.isNotBlank() }.distinct().joinToString("\n")
    if (details.isNotEmpty()) CodeBox(details, maxLines = if (compact) 4 else 30)
    Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
        AnswerButton("Retry", Modifier.weight(1f), enabled = !busy) { submit(ChatFailure.RETRY_OPTION) }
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
fun RequestBody(summary: RequestSummary, compact: Boolean, showsHeadline: Boolean = true) {
    val c = JC.c
    if (showsHeadline) Text(summary.headline, color = c.text, style = QI.Typo.rowStrong)
    summary.reason?.let { Text(it, color = c.text2, style = QI.Typo.secondary, maxLines = if (compact) 3 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis) }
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
 * A card's buttons. Permission: Allow and Deny, then "Always allow" with the exact rule when the computer named
 * one; for something that can't be undone Deny is the main button and Allow is outlined in red. Plan: Approve and
 * Keep planning. Question: its options are the buttons, side by side when they are short, and Reply for a typed
 * answer when the agent takes one.
 */
@Composable
fun AttentionControls(model: AppModel, link: MacLink, attention: Attention, onAnswered: () -> Unit = {}, sink: AnswerSink? = null,
                      openAgent: (() -> Unit)? = null, maxOptions: Int = Int.MAX_VALUE, copyable: String? = null) {
    val c = JC.c
    val q = JC.qi
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var replying by remember(attention.id) { mutableStateOf(false) }
    val text = remember { TextFieldState() }
    val gate = remember { DraftGate() }
    fun submit(option: AttentionOption?, outcome: String) {
        busy = true
        sink?.begin?.invoke(outcome)
        // The Inbox drops the card before the reply comes, so its outcome is waited for outside it.
        (if (sink != null) model.scope else scope).launch {
            val ok = model.answer(link, attention, option, null)
            busy = false
            sink?.end?.invoke(ok)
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
                val destructive = attention.request?.destructive == true
                val rule = attention.request?.alwaysRule?.takeIf { it.isNotBlank() }
                fun always(o: AttentionOption) = submit(o, rule?.let { "Always allowed: $it" } ?: "Always allowed")
                buttons.always?.let { o ->
                    if (destructive && rule != null) overflow.add("Always allow $rule" to { always(o) })
                    // From a computer that sends no request the label is the harness's own words, rule included.
                    else if (attention.request == null) overflow.add(o.label.ifEmpty { "Always allow" } to { always(o) })
                }
                buttons.others.forEach { o -> overflow.add(o.label.ifEmpty { o.id } to { submit(o, o.label.ifEmpty { "Answered" }) }) }
                openAgent?.let { overflow.add("Open agent" to it) }
                copyable?.let { t -> overflow.add("Copy command" to { copyText(context, t) }) }
                Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2), verticalAlignment = Alignment.CenterVertically) {
                    fun allowLabel(o: AttentionOption) = if (plan && (o.label.isEmpty() || o.label == "Allow")) "Approve" else o.label.ifEmpty { "Allow" }
                    fun denyLabel(o: AttentionOption) = if (plan && (o.label.isEmpty() || o.label == "Deny")) "Keep planning" else o.label.ifEmpty { "Deny" }
                    val allow = { submit(buttons.allow, if (plan) "Approved" else "Allowed") }
                    val deny = { submit(buttons.deny, if (plan) "Kept planning" else "Denied") }
                    if (destructive) {
                        buttons.deny?.let { AnswerButton(denyLabel(it), Modifier.weight(1f), enabled = !busy, onClick = deny) }
                        buttons.allow?.let { DangerOutlineButton(allowLabel(it), Modifier.weight(1f), enabled = !busy, onClick = allow) }
                    } else {
                        buttons.allow?.let { AnswerButton(allowLabel(it), Modifier.weight(1f), enabled = !busy, onClick = allow) }
                        buttons.deny?.let { NeutralButton(denyLabel(it), Modifier.weight(1f), enabled = !busy, onClick = deny) }
                    }
                    CardOverflow(overflow)
                }
                if (!destructive && rule != null) buttons.always?.let { o ->
                    TextButton({ always(o) }, enabled = !busy, contentPadding = PaddingValues(0.dp)) {
                        Text("Always allow $rule", Modifier.fillMaxWidth(), color = c.text2, style = QI.Typo.secondary)
                    }
                }
                if (!attention.isLowRisk) Text("You'll confirm with your fingerprint or screen lock.", color = c.text2, style = QI.Typo.secondary)
            }
            CardKind.Kind.QUESTION, CardKind.Kind.OTHER, CardKind.Kind.IDLE, CardKind.Kind.FAILURE -> {
                val list = remember(attention) { QuestionChoices(attention) }
                if (list.multiSelect) Text("Pick any, then ${list.submit?.label ?: "Submit"}.", color = c.text2, style = QI.Typo.secondary)
                if (!list.multiSelect && list.rows.size in 2..3 && list.rows.all { it.label.length <= SHORT_CHOICE }) {
                    Row(horizontalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
                        list.rows.forEach { row -> NeutralButton(row.label, Modifier.weight(1f), enabled = !busy) { submit(row.option, row.label) } }
                    }
                } else list.rows.take(maxOptions).forEach { row ->
                    val label = if (list.multiSelect) (if (row.ticked) "☑  " else "☐  ") + row.label else row.label
                    GhostButton(label, enabled = !busy) { submit(row.option, row.label) }
                }
                val primary: Pair<String, () -> Unit>? = when {
                    list.multiSelect -> list.submit?.let { o -> o.label.ifEmpty { "Submit" } to { submit(o, "Answered") } }
                    kind == CardKind.Kind.QUESTION -> null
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
                        primary?.let { (label, action) -> AnswerButton(label, Modifier.weight(1f), enabled = !busy, onClick = action) }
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
                    sink?.begin?.invoke("Replied")
                    (if (sink != null) model.scope else scope).launch {
                        val ok = model.answer(link, attention, null, taken.text)
                        busy = false
                        sink?.end?.invoke(ok)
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
fun ProposalCard(model: AppModel, link: MacLink, proposal: Proposal, compact: Boolean, inQueue: Boolean = false,
                 sink: AnswerSink? = null, onResolved: () -> Unit = {}) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val asker = proposal.sessionID?.let { state.session(it) }
    fun submit(approve: Boolean) {
        busy = true
        sink?.begin?.invoke(when {
            !approve -> "Dismissed"
            proposal.kind == "ship" -> "Approved to ship"
            proposal.kind == "instructionEdit" -> "Applied"
            else -> when (proposal.spawn.size) { 0 -> "Approved"; 1 -> "Started"; else -> "Started ${proposal.spawn.size} agents" }
        })
        (if (sink != null) model.scope else scope).launch {
            val ok = model.resolve(link, proposal, approve); busy = false
            sink?.end?.invoke(ok)
            if (ok) onResolved()
        }
    }
    Column(verticalArrangement = Arrangement.spacedBy(QI.Metric.space2)) {
        if (!inQueue) Row(verticalAlignment = Alignment.CenterVertically) {
            Text(listOfNotNull(state.project(proposal.projectID)?.name, asker?.displayTitle ?: "Proposal").joinToString(" · "),
                Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(relative(proposal.createdAt), color = c.text2, style = QI.Typo.secondary)
        }
        if (!inQueue) Text(proposal.title, color = c.text, style = QI.Typo.rowStrong, maxLines = if (compact) 2 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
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
                AnswerButton(label, Modifier.weight(1f), enabled = !busy) { submit(true) }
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
 * Needs you: everything that waits on you, from every computer, as a queue. First the agents that are stopped
 * until an answer, then what can wait, each in the shared order. One item is open; the rest are one line each.
 * An answered one shrinks to a grey line and the next opens.
 */
@Composable
fun InboxScreen(model: AppModel) {
    val links by model.links.collectAsState()
    val c = JC.c
    val states = links.map { l -> key(l.id) { l to l.store.state.collectAsState().value } }
    val total = states.sumOf { InboxContent.count(it.second) }
    val working = states.sumOf { InboxContent.working(it.second) }
    val entries = InboxEntry.listed(states.flatMap { (l, state) -> InboxContent.items(state).map { InboxEntry(l.id, it) } })
    val ids = entries.map { it.id }
    var queue by remember { mutableStateOf(InboxQueue()) }
    var settled by remember { mutableStateOf(0) }
    LaunchedEffect(ids) { queue = queue.listChanged(ids) }
    // The next item opened by itself: its buttons wait a moment, so a second tap can't answer it unread.
    LaunchedEffect(queue.advanced) { delay(600); settled = queue.advanced }
    // A bottom inset so the tab bar never covers the last card.
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = QI.Metric.space5)) {
        ScreenTitle("Needs you", InboxContent.subtitle(total, working))
        for (stopped in listOf(true, false)) {
            val rows = queue.rows(entries, stopped)
            if (rows.isEmpty()) continue
            SectionLabel(if (stopped) "Stopped until you answer" else "When you have a minute",
                modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 16.dp, bottom = 4.dp))
            rows.forEach { row ->
                key(row.entryID) {
                    when (row) {
                        is InboxRow.Answered -> InboxAnswerLine(row.answer)
                        is InboxRow.Waiting -> {
                            val e = row.entry
                            val (link, state) = states.first { it.first.id == e.computerID }
                            val open = queue.openID(entries) == e.id
                            val title = inboxTitle(e, open)
                            Column(Modifier.padding(horizontal = 20.dp)) {
                                InboxRowHeader(e, title, inboxWho(e, state, link.computer.value.name.takeIf { links.size > 1 }), open) {
                                    queue = queue.toggle(e.id, entries)
                                }
                                if (open) {
                                    val sink = AnswerSink(begin = { queue = queue.begin(e, title, it, entries) }, end = { ok ->
                                        queue = queue.end(e.id, ok)
                                        if (ok) model.scope.launch { delay(1_000); queue = queue.dropIfOpen(e.id) }
                                    })
                                    Box(Modifier.padding(start = 20.dp, bottom = QI.Metric.space3)) {
                                        when (val item = e.item) {
                                            is NeedsYouOrder.Item.Card -> RequestCard(model, link, item.attention, RequestPlace.INBOX, sink)
                                            is NeedsYouOrder.Item.Pending -> ProposalCard(model, link, item.proposal, compact = true, inQueue = true, sink = sink)
                                        }
                                        if (settled != queue.advanced) Box(Modifier.matchParentSize().clickable(
                                            interactionSource = null, indication = null) {})
                                    }
                                }
                            }
                        }
                    }
                }
                HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 40.dp))
            }
        }
        if (total == 0) {
            Text("Nothing needs you.", Modifier.fillMaxWidth().padding(top = 80.dp), color = c.text2, style = QI.Typo.row, textAlign = TextAlign.Center)
        }
    }
}

private fun inboxTitle(e: InboxEntry, open: Boolean): String = when (val item = e.item) {
    is NeedsYouOrder.Item.Card -> item.attention.failure?.let { CardKind.failureTitle(it, item.attention.title) }
        ?: RequestSummary.of(item.attention).let { if (open) it.headline else it.rowTitle }
    is NeedsYouOrder.Item.Pending -> item.proposal.title
}

/** "Sync fix · 4m", with the computer first when there are several. */
private fun inboxWho(e: InboxEntry, state: com.joinercode.android.store.StoreState, computer: String?): String {
    val sid = when (val item = e.item) { is NeedsYouOrder.Item.Card -> item.attention.sessionID; is NeedsYouOrder.Item.Pending -> item.proposal.sessionID }
    return listOfNotNull(computer, sid?.let { state.session(it)?.displayTitle }, compactAge(e.item.createdAt)).filter { it.isNotBlank() }.joinToString(" · ")
}

/** The line every item has: dot, title, "agent · age". Tap to open or fold it. */
@Composable
private fun InboxRowHeader(e: InboxEntry, title: String, who: String, open: Boolean, toggle: () -> Unit) {
    val c = JC.c
    val state = when (e.dot) { InboxEntry.Dot.STOPPED -> "Stopped"; InboxEntry.Dot.DANGER -> "Stopped, needs care"; InboxEntry.Dot.QUIET -> "Can wait" }
    Row(Modifier.fillMaxWidth().clickable(onClickLabel = if (open) "Fold" else "Open", onClick = toggle).heightIn(min = 48.dp).padding(vertical = 10.dp),
        verticalAlignment = Alignment.Top) {
        // Beside the title's first line.
        Box(Modifier.padding(top = 7.dp).semantics { contentDescription = state }) {
            when (e.dot) {
                InboxEntry.Dot.STOPPED -> Dot(JC.qi.attention)
                InboxEntry.Dot.DANGER -> Dot(JC.qi.error)
                InboxEntry.Dot.QUIET -> Box(Modifier.size(8.dp).border(1.5.dp, c.text2, CircleShape))
            }
        }
        Spacer(Modifier.width(QI.Metric.space3))
        // Who asks goes under it: beside it, a phone has no room left for the request itself.
        Column(Modifier.weight(1f)) {
            Text(title, Modifier.fillMaxWidth(), color = c.text, style = if (open) QI.Typo.rowStrong else QI.Typo.row,
                maxLines = if (open) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
            Text(who, color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Spacer(Modifier.width(QI.Metric.space2))
    }
}

/** An answered item: one grey line with the outcome. */
@Composable
private fun InboxAnswerLine(a: InboxAnswer) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.Check, null, Modifier.size(12.dp), tint = c.text2)
        Spacer(Modifier.width(QI.Metric.space2))
        Text(a.title, Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Spacer(Modifier.width(QI.Metric.space2))
        Text(a.outcome, Modifier.widthIn(max = 170.dp), color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}
