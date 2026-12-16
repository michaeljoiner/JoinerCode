package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.ModalBottomSheet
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
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.ModelName
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.TelemetryReport
import com.joinercode.android.protocol.TelemetryReportRow
import com.joinercode.android.protocol.TournamentCandidateSummary
import com.joinercode.android.protocol.TournamentMergeResult
import com.joinercode.android.protocol.TournamentRequest
import com.joinercode.android.protocol.TournamentRunSummary
import com.joinercode.android.protocol.TournamentSlot
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.store.StoreState
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import java.util.Locale
import java.util.UUID

// Best-of-N tournaments (daemon feature tournamentsV2), the usage sheet (telemetryReport) and the
// permission mode picker (permissionModes).

/** Tournaments the Agents list shows: from the pushes plus one `listTournaments` per connection. */
fun StoreState.tournamentsOn() = supports(DaemonFeature.TOURNAMENTS_V2, evidence = tournaments.isNotEmpty())

/** Fetches runs that started before this phone connected, once the daemon says it has tournaments. */
@Composable
fun LoadTournaments(link: MacLink, state: StoreState) {
    val known = state.features.contains(DaemonFeature.TOURNAMENTS_V2)
    LaunchedEffect(known, state.hasSnapshot) {
        if (!known || !state.hasSnapshot) return@LaunchedEffect
        runCatching { link.store.request(Command.ListTournaments, ListSerializer(TournamentRunSummary.serializer()), 20_000) }
            .onSuccess { link.store.applyTournaments(it) }
    }
}

fun LazyListScope.tournamentItems(model: AppModel, link: MacLink, state: StoreState, readOnly: Boolean) {
    if (!state.tournamentsOn() || state.tournaments.isEmpty()) return
    item(key = "t:label") { SectionLabel("Tournaments", modifier = Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp)) }
    items(state.tournaments.take(3), key = { "t:" + (it.runID ?: it.prompt) }) { run ->
        Column(Modifier.padding(horizontal = 16.dp, vertical = 6.dp)) { TournamentCard(model, link, run, readOnly) }
    }
}

@Composable
fun TournamentCard(model: AppModel, link: MacLink, run: TournamentRunSummary, readOnly: Boolean) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    var confirm by remember { mutableStateOf(false) }
    var merging by remember { mutableStateOf(false) }
    var outcome by remember(run.runID) { mutableStateOf<String?>(null) }
    val winner = run.ranked.firstOrNull { it.id == run.winnerID }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(c.surface).padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(run.prompt, Modifier.weight(1f), color = c.text, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (run.running) SpinningRing(c.accent)
            else if (run.failed) Text("Failed", color = c.red, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        }
        if (run.ranked.isEmpty()) Text(if (run.running) "Agents are working." else "No results.", color = c.text2, fontSize = 13.sp)
        run.ranked.forEachIndexed { i, cand -> CandidateRow(i + 1, cand, cand.id == run.winnerID) }
        outcome?.let { Text(it, color = c.text2, fontSize = 13.sp) }
        if (winner != null && run.runID != null && !run.running && !run.failed && !readOnly) {
            NeutralButton(if (merging) "Merging…" else "Merge winner", Modifier.fillMaxWidth(), enabled = !merging) { confirm = true }
        }
    }
    if (confirm && winner != null) {
        AlertDialog(
            onDismissRequest = { confirm = false },
            title = { Text("Merge ${candidateName(winner)}?") },
            text = { Text("Its branch ${winner.branch} is merged into the project.") },
            confirmButton = {
                TextButton({
                    confirm = false
                    merging = true
                    scope.launch {
                        outcome = runCatching { link.store.request(Command.MergeTournamentWinner(run.runID!!, winner.id), TournamentMergeResult.serializer(), 60_000) }
                            .fold({ (if (it.merged) "Merged" else "Not merged") + (it.note?.let { n -> ": $n" } ?: ".") }, { it.message ?: "Couldn't merge." })
                        merging = false
                    }
                }) { Text("Merge into the project") }
            },
            dismissButton = { TextButton({ confirm = false }) { Text("Cancel") } },
        )
    }
}

internal fun candidateName(c: TournamentCandidateSummary) =
    listOfNotNull(c.slot.harnessID, c.slot.model?.let(ModelName::display)).joinToString(" · ")

@Composable
private fun CandidateRow(rank: Int, cand: TournamentCandidateSummary, winner: Boolean) {
    val c = JC.c
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("$rank", color = if (winner) c.accent else c.text2, fontSize = 13.sp, fontWeight = FontWeight.Bold)
            Text(candidateName(cand), Modifier.weight(1f), color = c.text, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(if (cand.testPassed) "Tests pass" else "Tests fail", color = if (cand.testPassed) c.green else c.red, fontSize = 12.sp)
        }
        val parts = listOfNotNull(
            cand.judgeScore?.let { String.format(Locale.US, "Judge %.1f", it) },
            humanBytes(cand.diffBytes) + " diff",
            String.format(Locale.US, "$%.2f", cand.estimatedCostUSD),
            duration(cand.elapsedSeconds),
        )
        Text(parts.joinToString("  ·  "), color = c.text2, fontSize = 12.sp)
        cand.failureReason?.let { Text(it, color = c.text2, fontSize = 12.sp, maxLines = 2, overflow = TextOverflow.Ellipsis) }
    }
}

private fun humanBytes(n: Int) = when {
    n >= 1_048_576 -> String.format(Locale.US, "%.1f MB", n / 1_048_576.0)
    n >= 1024 -> String.format(Locale.US, "%.1f KB", n / 1024.0)
    else -> "$n B"
}

private fun duration(s: Double) = if (s >= 60) "${s.toInt() / 60}m ${s.toInt() % 60}s" else "${s.toInt()}s"

/** The same task on 2 to 6 harness and model slots. Opens from the new-agent screen. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TournamentStartSheet(model: AppModel, link: MacLink, projectID: String, prompt: String, onDismiss: () -> Unit) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    val installed = state.harnesses.filter { it.installed }
    var slots by remember { mutableStateOf(installed.take(2).map { Triple(UUID.randomUUID().toString(), it.id, null as String?) }) }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 20.dp).padding(bottom = 16.dp).navigationBarsPadding().verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Best of N", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
            Text(prompt.ifEmpty { "Write the task in the prompt box first." }, color = c.text2, fontSize = 13.sp, maxLines = 4, overflow = TextOverflow.Ellipsis)
            SectionLabel("Contenders (${slots.size} of 6)")
            slots.forEachIndexed { i, (id, harnessID, modelID) ->
                val models = state.harness(harnessID)?.models.orEmpty()
                Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        installed.forEach { h ->
                            FilterChip(h.id == harnessID, { slots = slots.toMutableList().also { it[i] = Triple(id, h.id, null) } }, { Text(h.displayName) })
                        }
                    }
                    if (models.isNotEmpty()) Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilterChip(modelID == null, { slots = slots.toMutableList().also { it[i] = Triple(id, harnessID, null) } }, { Text("Default") })
                        models.forEach { m -> FilterChip(modelID == m.id, { slots = slots.toMutableList().also { it[i] = Triple(id, harnessID, m.id) } }, { Text(m.label) }) }
                    }
                    if (slots.size > 2) TextButton({ slots = slots.filterIndexed { j, _ -> j != i } }) { Text("Remove", color = c.text2) }
                }
            }
            if (slots.size < 6 && installed.isNotEmpty()) {
                TextButton({ slots = slots + Triple(UUID.randomUUID().toString(), slots.lastOrNull()?.second ?: installed.first().id, null) }) { Text("Add a contender", color = c.accent) }
            }
            PrimaryButton("Start tournament", Modifier.fillMaxWidth(), enabled = prompt.isNotEmpty() && slots.size >= 2) {
                val request = TournamentRequest(projectID, prompt, slots.map { (id, h, m) -> TournamentSlot(id, h, m) })
                onDismiss()
                // The reply comes when the run ends; progress arrives as tournamentUpdated, so the sheet closes now.
                model.scope.launch {
                    runCatching { link.store.request(Command.StartTournament(request), 7_200_000) }.onFailure { model.show(it.message ?: "Couldn't start the tournament.") }
                }
            }
        }
    }
}

/** Token, cache and cost figures for one session, from `telemetryReport`. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TelemetrySheet(link: MacLink, session: Session, onDismiss: () -> Unit) {
    val c = JC.c
    var row by remember { mutableStateOf<TelemetryReportRow?>(null) }
    var loaded by remember { mutableStateOf(false) }
    LaunchedEffect(session.id) {
        row = runCatching { link.store.request(Command.TelemetryReportCmd(session.id), TelemetryReport.serializer(), 20_000) }
            .getOrNull()?.rows?.firstOrNull { it.kind == "session" && it.key == session.id }
        loaded = true
    }
    ModalBottomSheet(onDismiss, containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 20.dp).padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("Usage", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
            val r = row
            when {
                r != null -> listOf(
                    "Cache hit" to r.cacheHitPercent?.let { "${Math.round(it)}%" },
                    "Harness overhead" to r.harnessTaxPercent?.let { "${Math.round(it)}%" },
                    "Cost" to r.costUSD?.let { String.format(Locale.US, "$%.2f", it) },
                    "Model calls" to r.turns?.toString(),
                    "Input tokens" to r.inputTokens?.toString(),
                    "Output tokens" to r.outputTokens?.toString(),
                    "Cache read tokens" to r.cacheReadTokens?.toString(),
                    "Average turn time" to r.meanTurnLatencyMs?.let { String.format(Locale.US, "%.1fs", it / 1000) },
                ).forEach { (k, v) ->
                    if (v != null) Row(Modifier.fillMaxWidth()) { Text(k, Modifier.weight(1f), color = c.text); Text(v, color = c.text2) }
                }
                loaded -> Text("No usage recorded for this agent yet.", color = c.text2)
                else -> CircularProgressIndicator(color = c.accent)
            }
        }
    }
}

/** A permission mode's name as people say it ("acceptEdits" reads "Accept edits"). */
fun permissionModeLabel(mode: String): String {
    val spaced = buildString {
        for (ch in mode) {
            if (ch == '_' || ch == '-') continue
            if (ch.isUpperCase() && isNotEmpty()) append(' ')
            append(ch)
        }
    }.lowercase()
    return spaced.replaceFirstChar { it.uppercase() }
}

@Composable
fun PermissionModeDialog(model: AppModel, link: MacLink, session: Session, modes: List<String>, onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Permissions") },
        text = {
            Column {
                modes.forEach { m ->
                    TextButton({
                        onDismiss()
                        if (m != session.permissionMode) scope.launch { model.run(link, Command.SetPermissionMode(session.id, m)) }
                    }) { Text((if (m == session.permissionMode) "✓ " else "") + permissionModeLabel(m)) }
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onDismiss) { Text("Cancel") } },
    )
}
