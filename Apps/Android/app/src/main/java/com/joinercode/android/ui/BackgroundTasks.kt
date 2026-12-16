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
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.MacLink
import com.joinercode.android.protocol.BackgroundTaskOutput
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.SessionBackgroundTask
import kotlinx.coroutines.delay
import java.time.Duration
import java.time.Instant

/** Wording for a chat agent's background work (BackgroundTasksChip.swift on the Mac). */
object BackgroundTasksText {
    /** Running tasks, and ended ones from the last ten minutes (the daemon drops them too). */
    fun visible(tasks: List<SessionBackgroundTask>, now: Instant = Instant.now()): List<SessionBackgroundTask> =
        tasks.filter { it.isRunning || Duration.between(it.endedAt ?: now, now).seconds < 600 }

    /** "1 background task", "2 background tasks" while any runs; else how they ended. */
    fun label(tasks: List<SessionBackgroundTask>): String {
        fun n(count: Int) = if (count == 1) "1 background task" else "$count background tasks"
        val running = tasks.count { it.isRunning }
        if (running > 0) return n(running)
        val failed = tasks.count { it.taskStatus == "failed" }
        if (failed > 0) return n(failed) + " failed"
        return n(tasks.size) + " finished"
    }

    /** "Running", "Done", "Failed, exit 1", "Stopped", "Ended". */
    fun status(t: SessionBackgroundTask): String = when (t.taskStatus) {
        "running" -> "Running"
        "completed" -> "Done"
        "failed" -> t.exitCode?.let { "Failed, exit $it" } ?: "Failed"
        "killed" -> "Stopped"
        else -> "Ended"
    }

    /** "45s", "3m 10s", "1h 4m". */
    fun elapsed(seconds: Long): String {
        val n = maxOf(0L, seconds)
        return when {
            n < 60 -> "${n}s"
            n < 3600 -> "${n / 60}m ${n % 60}s"
            else -> "${n / 3600}h ${n % 3600 / 60}m"
        }
    }

    /** Running ones first (oldest first), then the ended ones, newest first. */
    fun ordered(tasks: List<SessionBackgroundTask>): List<SessionBackgroundTask> =
        tasks.filter { it.isRunning }.sortedBy { it.startedAt } +
            tasks.filter { !it.isRunning }.sortedByDescending { it.endedAt ?: it.startedAt }

    /** What the output box says for a task before or instead of text. */
    fun outputText(t: SessionBackgroundTask, output: BackgroundTaskOutput?, error: String?): String {
        if (error != null) return error
        if (output == null) return if (t.hasOutput == true) "Reading the output…" else "No output to show."
        if (!output.available) return "No output to show."
        if (output.text.isEmpty()) return if (t.isRunning) "No output yet." else "It wrote no output."
        return (if (output.truncated) "…\n" else "") + output.text
    }
}

/** "0:12" counting up from [since]. It ticks once a second only while it is on screen. */
@Composable
fun ElapsedText(since: Instant, modifier: Modifier = Modifier, color: androidx.compose.ui.graphics.Color = JC.c.text2, fontSize: Int = 12) {
    val seconds by produceState(Duration.between(since, Instant.now()).seconds, since) {
        while (true) {
            value = Duration.between(since, Instant.now()).seconds
            delay(1_000)
        }
    }
    val n = maxOf(0L, seconds)
    val text = if (n >= 3600) "%d:%02d:%02d".format(n / 3600, n % 3600 / 60, n % 60) else "%d:%02d".format(n / 60, n % 60)
    Text(text, modifier, color = color, fontSize = fontSize.sp, fontFamily = FontFamily.Monospace)
}

/** The chip above the message box while background work is listed; opens [BackgroundTasksSheet]. */
@Composable
fun BackgroundTasksChip(link: MacLink, sessionID: String) {
    val state by link.store.state.collectAsState()
    val tasks = BackgroundTasksText.visible(state.session(sessionID)?.backgroundTasks.orEmpty())
    if (tasks.isEmpty()) return
    var open by remember(sessionID) { mutableStateOf(false) }
    val c = JC.c
    val running = tasks.count { it.isRunning }
    val failed = running == 0 && tasks.any { it.taskStatus == "failed" }
    val label = BackgroundTasksText.label(tasks)
    Row(Modifier.padding(horizontal = 20.dp, vertical = 2.dp).clip(RoundedCornerShape(50)).background(c.surface)
        .clickable { open = true }.padding(horizontal = 12.dp, vertical = 7.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        if (running > 0) SpinningRing(c.accent, 12.dp)
        else Icon(if (failed) Icons.Filled.Close else Icons.Filled.Check, null, Modifier.size(14.dp), tint = if (failed) c.red else c.text2)
        Text(label, color = if (failed) c.red else c.text2, fontSize = 13.sp)
    }
    if (open) BackgroundTasksSheet(link, sessionID) { open = false }
}

/** Each task on one line, and the end of the chosen one's output below. Output is read only while this is open. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BackgroundTasksSheet(link: MacLink, sessionID: String, onDismiss: () -> Unit) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    val tasks = BackgroundTasksText.ordered(BackgroundTasksText.visible(state.session(sessionID)?.backgroundTasks.orEmpty()))
    var selected by remember { mutableStateOf<String?>(null) }
    val chosen = tasks.firstOrNull { it.id == selected } ?: tasks.firstOrNull()
    var output by remember { mutableStateOf<BackgroundTaskOutput?>(null) }
    var outputError by remember { mutableStateOf<String?>(null) }
    val canRead = state.supports(DaemonFeature.BACKGROUND_TASKS, evidence = true)
    // Reads now, then every two seconds while the task runs; restarts when another is chosen or the task ends.
    LaunchedEffect(chosen?.id, chosen?.taskStatus, chosen?.hasOutput) {
        output = null; outputError = null
        val t = chosen ?: return@LaunchedEffect
        if (!canRead || t.hasOutput != true) return@LaunchedEffect
        while (true) {
            runCatching { link.store.request(Command.BackgroundTaskOutputCmd(sessionID, t.id, null), BackgroundTaskOutput.serializer(), 20_000) }
                .onSuccess { output = it; outputError = null }
                .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; outputError = "Couldn't read the output." }
            if (!t.isRunning) return@LaunchedEffect
            delay(2_000)
        }
    }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = JC.qi.panel) {
        Column(Modifier.padding(horizontal = 20.dp).padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Background tasks", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
            if (tasks.isEmpty()) Text("Nothing is running in the background.", color = c.text2)
            tasks.forEach { t ->
                val picked = chosen?.id == t.id
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(if (picked) c.surface else androidx.compose.ui.graphics.Color.Transparent)
                    .clickable { selected = t.id }.padding(horizontal = 12.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    when (t.taskStatus) {
                        "running" -> SpinningRing(c.accent, 14.dp)
                        "completed" -> Icon(Icons.Filled.Check, null, Modifier.size(14.dp), tint = c.green)
                        "failed" -> Icon(Icons.Filled.Close, null, Modifier.size(14.dp), tint = c.red)
                        else -> Text("–", Modifier.width(14.dp), color = c.text2, fontSize = 13.sp)
                    }
                    Text(t.title, Modifier.weight(1f), color = c.text, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(BackgroundTasksText.status(t), color = if (t.taskStatus == "failed") c.red else c.text2, fontSize = 13.sp)
                    if (t.isRunning) ElapsedText(t.startedAt, fontSize = 13)
                    else Text(BackgroundTasksText.elapsed(Duration.between(t.startedAt, t.endedAt ?: t.startedAt).seconds), color = c.text2, fontSize = 13.sp)
                }
            }
            chosen?.let { t ->
                t.command?.takeIf { it != t.title }?.let {
                    Text(it, color = c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 3, overflow = TextOverflow.Ellipsis)
                }
                t.summary?.takeIf { !t.isRunning }?.let { Text(it, color = if (t.taskStatus == "failed") c.red else c.text2, fontSize = 13.sp, maxLines = 4) }
                val text = BackgroundTasksText.outputText(t, output, outputError)
                val scroll = rememberScrollState()
                // The end of the output is the news: keep it in view as it grows.
                LaunchedEffect(output?.text) { scroll.scrollTo(scroll.maxValue) }
                SelectionContainer {
                    Text(text, Modifier.fillMaxWidth().heightIn(max = 300.dp).clip(RoundedCornerShape(12.dp)).background(c.codeFill)
                        .verticalScroll(scroll).padding(10.dp),
                        color = if (output?.text?.isNotEmpty() == true) c.text else c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
                }
            }
        }
    }
}
