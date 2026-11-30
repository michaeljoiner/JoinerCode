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
import androidx.compose.ui.text.font.FontFamily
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
 * A permission or a question, the same everywhere it shows: the Inbox, the agent's screen and the sheet a
 * notification opens. It goes away by itself when the request is answered anywhere, because the computer
 * resolves it and the store drops it.
 */
@Composable
fun RequestCard(model: AppModel, link: MacLink, attention: Attention, place: RequestPlace, onAnswered: () -> Unit = {}) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val session = state.session(attention.sessionID)
    val summary = remember(attention) { RequestSummary.of(attention) }
    val compact = place != RequestPlace.SHEET
    var mod = Modifier.fillMaxWidth()
    if (place == RequestPlace.CONVERSATION) mod = mod.clip(RoundedCornerShape(18.dp)).background(c.amber.copy(alpha = 0.08f)).padding(14.dp)
    Column(mod, verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (place != RequestPlace.CONVERSATION && session != null) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                val h = state.harness(session.harnessID)
                HarnessMark(h?.colorHex, h?.displayName ?: session.harnessID, size = 22.dp)
                Spacer(Modifier.width(10.dp))
                Text(listOfNotNull(state.project(session.projectID)?.name, session.title).filter { it.isNotBlank() }.joinToString(" · "),
                    Modifier.weight(1f), color = c.text, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(relative(attention.createdAt), color = c.text2, fontSize = 13.sp)
            }
        }
        Text(summary.verb, color = c.amber, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        RequestBody(summary, compact)
        AttentionControls(model, link, attention, onAnswered)
        if (place == RequestPlace.INBOX && session != null) {
            TextButton({ model.openFromList(Route.Agent(link.id, session.id)) }, contentPadding = PaddingValues(0.dp)) { Text("Open agent", color = c.accent) }
        }
    }
}

/** The body of a request: the command, the file and a short diff, the site, or plain text. */
@Composable
fun RequestBody(summary: RequestSummary, compact: Boolean) {
    val c = JC.c
    summary.title?.takeIf { it.isNotEmpty() }?.let { Text(it, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.SemiBold) }
    when (val b = summary.body) {
        is RequestSummary.Body.Command -> CodeBox(b.text, maxLines = if (compact) 8 else Int.MAX_VALUE)
        is RequestSummary.Body.File -> {
            Text(abbreviatePath(b.path), color = c.text, fontSize = 13.sp, fontFamily = FontFamily.Monospace, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (b.hunks.isNotEmpty()) DiffBox(b.hunks, maxLines = if (compact) 10 else 40)
        }
        is RequestSummary.Body.Domain -> {
            Text(b.host, color = c.text, fontSize = 15.sp, fontFamily = FontFamily.Monospace)
            b.url?.let { Text(it, color = c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        }
        is RequestSummary.Body.Text -> Text(b.text, color = c.text2, fontSize = 14.sp, maxLines = if (compact) 8 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        null -> Unit
    }
}

/** "/Users/me/x/y.swift" as "~/x/y.swift", "C:\\Users\\me\\x\\y.cs" as "~\\x\\y.cs". */
fun abbreviatePath(p: String): String = com.joinercode.android.protocol.HostPath.abbreviate(p)

/** Allow, Always allow and Deny for a permission; the choices (one or several) and a typed answer for a question. */
@Composable
fun AttentionControls(model: AppModel, link: MacLink, attention: Attention, onAnswered: () -> Unit = {}) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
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
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (attention.isPermission) {
            val buttons = remember(attention) { PermissionButtons(attention) }
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                buttons.deny?.let { NeutralButton(it.label.ifEmpty { "Deny" }, Modifier.weight(1f), enabled = !busy) { submit(it) } }
                buttons.allow?.let { PrimaryButton(it.label.ifEmpty { "Allow" }, Modifier.weight(1f), tint = c.amber, ink = c.amberInk, enabled = !busy) { submit(it) } }
            }
            buttons.always?.let { NeutralButton(it.label.ifEmpty { "Always allow" }, Modifier.fillMaxWidth(), enabled = !busy) { submit(it) } }
            buttons.others.forEach { o -> GhostButton(o.label, enabled = !busy) { submit(o) } }
            if (!attention.isLowRisk) Text("Your fingerprint or screen lock is asked for before Allow.", color = c.text2, fontSize = 13.sp)
        } else {
            val list = remember(attention) { QuestionChoices(attention) }
            if (list.multiSelect) Text("Pick any, then ${list.submit?.label ?: "Submit"}.", color = c.text2, fontSize = 13.sp)
            list.rows.forEachIndexed { i, row ->
                val label = when {
                    list.multiSelect -> (if (row.ticked) "☑  " else "☐  ") + row.label
                    list.rows.size > 1 -> "${i + 1}   ${row.label}"
                    else -> row.label
                }
                GhostButton(label, enabled = !busy) { submit(row.option) }
            }
            list.submit?.let { PrimaryButton(it.label, Modifier.fillMaxWidth(), enabled = !busy) { submit(it) } }
        }
        if (!attention.isPermission && attention.acceptsText) {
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
    val attention = state.attention.firstOrNull { it.id == attentionID }
    val session = attention?.let { state.session(it.sessionID) }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    // A question can come back with the next one under the same id, so the sheet closes when the request is gone.
    var seen by remember { mutableStateOf(false) }
    LaunchedEffect(attention == null) { if (attention != null) seen = true else if (seen) onDismiss() }
    ModalBottomSheet(onDismiss, sheetState = sheetState, containerColor = if (c.dark) androidx.compose.ui.graphics.Color(0xFF1A1A1C) else androidx.compose.ui.graphics.Color.White) {
        Column(Modifier.padding(horizontal = 22.dp).padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            if (attention != null && session != null) {
                Column(Modifier.heightIn(max = 560.dp).verticalScroll(rememberScrollState())) {
                    // A question can come back with the next one under the same id, so only a permission closes on answer.
                    RequestCard(model, link, attention, RequestPlace.SHEET) { if (attention.isPermission) onDismiss() }
                }
                TextButton({ onDismiss(); if (model.routes.value.lastOrNull() != Route.Agent(link.id, session.id)) model.open(Route.Agent(link.id, session.id)) }) {
                    Text("Open the conversation", color = c.accent)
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
    val p = state.proposals.firstOrNull { it.id == proposalID && it.isOpen }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = if (c.dark) androidx.compose.ui.graphics.Color(0xFF1A1A1C) else androidx.compose.ui.graphics.Color.White) {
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
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val asker = proposal.sessionID?.let { state.session(it) }
    fun submit(approve: Boolean) {
        busy = true
        scope.launch { val ok = model.resolve(link, proposal, approve); busy = false; if (ok) onResolved() }
    }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(listOfNotNull(state.project(proposal.projectID)?.name, asker?.title ?: "Proposal").joinToString(" · "),
                Modifier.weight(1f), color = c.text, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(relative(proposal.createdAt), color = c.text2, fontSize = 13.sp)
        }
        Text(proposal.title, color = c.text, fontSize = 16.sp)
        proposal.spawn.forEach { s ->
            Text(listOfNotNull(s.title, state.harness(s.harnessID)?.displayName ?: s.harnessID, s.model).joinToString(" · "),
                color = c.text2, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (proposal.tasks.isNotEmpty()) {
            Text(if (proposal.tasks.size == 1) "Task: ${proposal.tasks[0]}" else "${proposal.tasks.size} tasks: ${proposal.tasks.joinToString(", ")}",
                color = c.text2, fontSize = 14.sp, maxLines = if (compact) 2 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        }
        proposal.diff?.takeIf { it.isNotEmpty() }?.let { CodeBox(it, maxLines = if (compact) 8 else Int.MAX_VALUE) }
        if (proposal.body.isNotEmpty()) Text(proposal.body, color = c.text2, fontSize = 14.sp, maxLines = if (compact) 3 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            NeutralButton("Dismiss", Modifier.weight(1f), enabled = !busy) { submit(false) }
            if (proposal.kind != "notice") {
                val label = when (proposal.kind) {
                    "idea" -> when (proposal.spawn.size) { 0 -> "Approve"; 1 -> "Start"; else -> "Start ${proposal.spawn.size}" }
                    "ship" -> "Ship"
                    "instructionEdit" -> "Apply"
                    else -> "OK"
                }
                PrimaryButton(label, Modifier.weight(1f), tint = c.amber, ink = c.amberInk, enabled = !busy) { submit(true) }
            }
        }
        if (!proposal.approvesWithOneTap) Text("Your fingerprint or screen lock is asked for before approving.", color = c.text2, fontSize = 13.sp)
        if (compact) TextButton({ model.sheet.value = Sheet.ProposalSheet(link.id, proposal.id) }) { Text("Details", color = c.accent) }
    }
}

/**
 * Everything that waits on you, from every computer: one list, grouped under each computer's name when
 * there are two or more. With one computer it reads as it always has.
 */
@Composable
fun InboxScreen(model: AppModel) {
    val links by model.links.collectAsState()
    val c = JC.c
    val total = inboxTotal(links)
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
        ScreenTitle("Inbox")
        if (total == 0) {
            Text("Nothing needs you.", Modifier.fillMaxWidth().padding(top = 80.dp), color = c.text2, fontSize = 16.sp, textAlign = TextAlign.Center)
        }
        for (l in links) key(l.id) { InboxSection(model, l, grouped = links.size > 1) }
    }
}

@Composable
private fun InboxSection(model: AppModel, link: MacLink, grouped: Boolean) {
    val state by link.store.state.collectAsState()
    val c = JC.c
    val items = state.attention.filter { it.asksOwner }.sortedBy { it.createdAt }
    val proposals = state.openProposals
    if (items.isEmpty() && proposals.isEmpty()) return
    if (grouped) ComputerLabel(link, Modifier.padding(start = 20.dp, end = 20.dp, top = 16.dp, bottom = 2.dp))
    proposals.forEach { p ->
        Column(Modifier.padding(horizontal = 20.dp, vertical = 10.dp)) { ProposalCard(model, link, p, compact = true) }
        HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 20.dp))
    }
    items.forEach { a ->
        Column(Modifier.padding(horizontal = 20.dp, vertical = 12.dp)) { RequestCard(model, link, a, RequestPlace.INBOX) }
        HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 20.dp))
    }
}
