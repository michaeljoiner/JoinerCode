package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.protocol.CheckpointDiffReply
import com.joinercode.android.protocol.CheckpointRestoreResult
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.ForkResult
import com.joinercode.android.store.StoreState
import com.joinercode.android.protocol.MessageMode
import com.joinercode.android.protocol.QueuedUserMessage
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.protocol.TurnCheckpointSummary
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer

// Reader v2 controls. Each is gated on the daemon's welcome features (`StoreState.supports`), so an
// older daemon never receives one of the new commands.

/** The session's driver can be asked for the v2 commands. */
fun StoreState.chatV2(s: Session) = s.driverCapabilities != null && supports(DaemonFeature.CHAT_DRIVERS_V2, evidence = true)

/** Stop, the Queue or Steer toggle and the messages the daemon holds, shown above the composer while the agent works. */
@Composable
fun SendModeBar(model: AppModel, link: MacLink, session: Session, sendMode: String, onMode: (String) -> Unit) {
    val caps = session.driverCapabilities ?: return
    val c = JC.c
    val scope = rememberCoroutineScope()
    val working = session.sessionState == SessionState.WORKING
    val queued = session.queuedMessages.orEmpty()
    var editing by remember { mutableStateOf<QueuedUserMessage?>(null) }
    if (!working && queued.isEmpty()) return
    Column(Modifier.padding(horizontal = 12.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (working) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                if (caps.interrupt) {
                    TextButton({ scope.launch { model.run(link, Command.InterruptSession(session.id)) } }) { Text("Stop", color = c.text, fontWeight = FontWeight.SemiBold) }
                }
                FilterChip(sendMode == MessageMode.QUEUE, { onMode(MessageMode.QUEUE) }, { Text("Queue") })
                if (caps.steer) FilterChip(sendMode == MessageMode.STEER, { onMode(MessageMode.STEER) }, { Text("Steer") })
                Text(if (sendMode == MessageMode.STEER && caps.steer) "Goes into the turn now" else "Sent when the turn ends", color = c.text2, fontSize = 12.sp)
            }
        }
        queued.forEach { q ->
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(c.surface).padding(start = 12.dp),
                verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text((if (q.steers) "Steer: " else "Queued: ") + q.text, Modifier.weight(1f), color = c.text, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                // Send now: takes the held message off the queue and steers it into the running turn.
                if (!q.steers && caps.steer) {
                    TextButton({
                        scope.launch {
                            model.run(link, Command.EditQueuedMessage(session.id, q.id, null))
                            model.run(link, Command.MessageWithMode(session.id, q.text, MessageMode.STEER))
                        }
                    }) { Text("Send now", color = c.accent, fontWeight = FontWeight.SemiBold) }
                }
                TextButton({ editing = q }) { Text("Edit", color = c.accent) }
                TextButton({ scope.launch { model.run(link, Command.EditQueuedMessage(session.id, q.id, null)) } }) { Text("Cancel", color = c.text2) }
            }
        }
    }
    editing?.let { q ->
        var text by remember(q.id) { mutableStateOf(q.text) }
        AlertDialog(
            onDismissRequest = { editing = null },
            title = { Text("Edit queued message") },
            text = { OutlinedTextField(text, { text = it }) },
            confirmButton = {
                TextButton({
                    editing = null
                    val t = text.trim()
                    if (t.isNotEmpty()) scope.launch { model.run(link, Command.EditQueuedMessage(session.id, q.id, t)) }
                }) { Text("Save") }
            },
            dismissButton = { TextButton({ editing = null }) { Text("Cancel") } },
        )
    }
}

/** The plan an ExitPlanMode card asks to approve. */
@Composable
fun PlanCard(markdown: String) {
    val c = JC.c
    Column(Modifier.fillMaxWidth().heightIn(max = 320.dp).clip(RoundedCornerShape(12.dp)).background(c.codeFill)
        .verticalScroll(rememberScrollState()).padding(12.dp)) {
        MarkdownText(markdown, fontSize = 14)
    }
}

/**
 * A card whose live channel is gone (the computer restarted): its answer goes to the agent as a chat message,
 * or, when the card can't be answered at all, not anywhere.
 */
@Composable
fun StaleCardControls(model: AppModel, link: MacLink, attention: com.joinercode.android.protocol.Attention, resumable: Boolean, onAnswered: () -> Unit) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (!resumable) {
            Text("The agent can't take an answer to this any more. Send it a message in the conversation instead.", color = c.text2, fontSize = 13.sp)
            return@Column
        }
        Text("This request lost its connection to the agent. Your choice is sent as a message.", color = c.text2, fontSize = 13.sp)
        attention.options.forEach { o ->
            GhostButton(o.label.ifEmpty { o.id }, enabled = !busy) {
                busy = true
                scope.launch {
                    val ok = model.run(link, Command.Message(attention.sessionID, o.label.ifEmpty { o.id }))
                    busy = false
                    if (ok) onAnswered()
                }
            }
        }
    }
}

/** Per-turn checkpoints of the session's files: the list, a turn's diff, and Restore when the harness can roll back. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CheckpointsSheet(model: AppModel, link: MacLink, session: Session, onDismiss: () -> Unit) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    var list by remember { mutableStateOf<List<TurnCheckpointSummary>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var shown by remember { mutableStateOf<TurnCheckpointSummary?>(null) }
    var diff by remember { mutableStateOf<CheckpointDiffReply?>(null) }
    var confirm by remember { mutableStateOf<TurnCheckpointSummary?>(null) }
    var result by remember { mutableStateOf<CheckpointRestoreResult?>(null) }
    var forking by remember { mutableStateOf(false) }
    val state by link.store.state.collectAsState()
    val readOnly by link.transport.readOnly.collectAsState()
    val canFork = state.supports(DaemonFeature.CHECKPOINT_FORK) && !readOnly
    val canRestore = session.driverCapabilities?.resume == true
    LaunchedEffect(session.id) {
        runCatching { link.store.request(Command.ListCheckpoints(session.id), ListSerializer(TurnCheckpointSummary.serializer()), 20_000) }
            .onSuccess { list = it.sortedByDescending { c -> c.turn } }
            .onFailure { problem = it.message ?: "Couldn't load the checkpoints." }
    }
    LaunchedEffect(shown) {
        diff = null
        val cp = shown ?: return@LaunchedEffect
        // This turn's changes: from the checkpoint before it, or from this one to the files as they are now.
        val older = list.orEmpty().filter { it.turn < cp.turn }.maxByOrNull { it.turn }
        val cmd = if (older != null) Command.CheckpointDiff(session.id, older.refName, cp.refName) else Command.CheckpointDiff(session.id, cp.refName, null)
        diff = runCatching { link.store.request(cmd, CheckpointDiffReply.serializer(), 30_000) }
            .getOrElse { CheckpointDiffReply(it.message ?: "Couldn't load the diff.") }
    }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 20.dp).padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            val cp = shown
            if (cp == null) {
                Text("Checkpoints", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                val l = list
                when {
                    problem != null -> Text(problem!!, color = c.text2)
                    l == null -> CircularProgressIndicator(color = c.accent)
                    l.isEmpty() -> Text("No checkpoints yet. One is saved at the end of each turn.", color = c.text2)
                    else -> Column(Modifier.heightIn(max = 520.dp).verticalScroll(rememberScrollState())) {
                        l.forEach { item ->
                            Column(Modifier.fillMaxWidth().clickableRow { shown = item }.padding(vertical = 10.dp)) {
                                Text("Turn ${item.turn}", color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium)
                                Text(listOfNotNull(item.filesChanged?.let { "$it files" }, item.additions?.let { "+$it" }, item.deletions?.let { "-$it" },
                                    relative(item.createdAt)).joinToString(" · "), color = c.text2, fontSize = 13.sp)
                            }
                        }
                    }
                }
            } else {
                Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    TextButton({ shown = null; result = null }) { Text("Back", color = c.accent) }
                    Text("Turn ${cp.turn}", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                }
                val d = diff
                if (d == null) CircularProgressIndicator(color = c.accent) else {
                    Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()).clip(RoundedCornerShape(12.dp)).background(c.codeFill).padding(10.dp)) {
                        Text(colorDiff(d.diff, c), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                        if (d.truncated == true) Text("The diff was cut to its size limit.", color = c.text2, fontSize = 12.sp)
                    }
                }
                NeutralButton("Restore files to this turn", Modifier.fillMaxWidth(), enabled = canRestore) { confirm = cp }
                if (canFork) NeutralButton(if (forking) "Forking…" else "Fork a new agent from this turn", Modifier.fillMaxWidth(), enabled = !forking) {
                    forking = true
                    scope.launch {
                        runCatching { link.store.request(Command.ForkFromCheckpoint(session.id, cp.refName), ForkResult.serializer(), 60_000) }
                            .onSuccess { onDismiss(); model.open(Route.Agent(link.id, it.sessionID)) }
                            .onFailure { model.show(it.message ?: "Couldn't fork."); forking = false }
                    }
                }
                if (!canRestore) Text("This agent can't roll its conversation back, so restoring is turned off here.", color = c.text2, fontSize = 13.sp)
                result?.let { r ->
                    Text((if (r.filesRestored) "Files restored." else "Nothing was restored.") + (r.note?.let { " $it" } ?: ""), color = c.text2, fontSize = 13.sp)
                }
            }
        }
    }
    confirm?.let { cp ->
        AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text("Restore turn ${cp.turn}?") },
            text = { Text("The files go back to how they were at the end of this turn. Changes made since are lost.") },
            confirmButton = {
                TextButton({
                    confirm = null
                    scope.launch {
                        result = runCatching { link.store.request(Command.RestoreCheckpoint(session.id, cp.refName), CheckpointRestoreResult.serializer(), 60_000) }
                            .getOrElse { model.show(it.message ?: "Couldn't restore."); null }
                    }
                }) { Text("Restore") }
            },
            dismissButton = { TextButton({ confirm = null }) { Text("Cancel") } },
        )
    }
}

private fun Modifier.clickableRow(onClick: () -> Unit): Modifier = this.then(Modifier.clickable(onClick = onClick))

private fun colorDiff(diff: String, c: JCColors): AnnotatedString = buildAnnotatedString {
    diff.lineSequence().forEach { line ->
        val color = when {
            line.startsWith("+++") || line.startsWith("---") -> c.text2
            line.startsWith("+") -> c.green
            line.startsWith("-") -> c.red
            line.startsWith("@@") -> c.accent
            else -> c.text
        }
        withStyle(SpanStyle(color = color)) { append(line); append('\n') }
    }
}
