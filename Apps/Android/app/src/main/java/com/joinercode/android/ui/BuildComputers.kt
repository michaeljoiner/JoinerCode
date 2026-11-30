package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Platform
import com.joinercode.android.app.Route
import com.joinercode.android.protocol.BuildHostHealth
import com.joinercode.android.protocol.BuildHostState
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.RemoteJobLogChunk
import com.joinercode.android.protocol.RemoteJobPhase
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import com.joinercode.android.notify.RemoteJobNotices
import java.time.Duration
import java.time.Instant

/** Plain words for what a computer said about remote builds, and whether that means it has none yet. */
object RemoteBuildWords {
    const val NOT_AVAILABLE = "Remote builds are not available on this computer yet."

    /** The daemon's "not available yet", or an older one that doesn't know the command. */
    fun unavailable(e: Throwable): Boolean {
        val m = e.message?.lowercase() ?: return false
        return "not available" in m || "malformed" in m || "unknown command" in m
    }

    fun cancelFailed(e: Throwable): String {
        val m = e.message ?: ""
        return when {
            "read" in m.lowercase() && "only" in m.lowercase() || "watch only" in m.lowercase() -> "This phone is watch only, so it can't cancel builds."
            m == RequestError.LOST -> "Couldn't reach the computer to cancel the build."
            m.isNotBlank() -> m
            else -> "Couldn't cancel the build."
        }
    }

    fun gigabytes(bytes: Long): String = "${bytes / BuildHostHealth.GB} GB"

    fun elapsed(from: Instant, to: Instant): String {
        val s = Duration.between(from, to).seconds.coerceAtLeast(0)
        return when {
            s < 60 -> "${s}s"
            s < 3600 -> "${s / 60}m ${s % 60}s"
            else -> "${s / 3600}h ${s % 3600 / 60}m"
        }
    }

    /** "idle", "running cargo build", "not reachable: timed out", with blockers after a comma. */
    fun status(h: BuildHostState, enabled: Boolean = h.host.enabled): String {
        val health = h.health ?: return if (enabled) "Not checked yet" else "Turned off"
        if (!enabled) return "Turned off"
        if (!health.reachable) return "Not reachable" + (health.error?.let { ": $it" } ?: "")
        val first = health.busyWith?.let { "Running $it" } ?: "Idle"
        return (listOf(first) + health.blockers).joinToString(", ")
    }

    /** Strips terminal colour codes from log text. */
    fun plain(text: String): String = text.replace(Regex("\u001B\\[[0-9;?]*[ -/]*[@-~]"), "").replace("\r\n", "\n")
}

/**
 * The computer screen's build computers: the ones this computer sends builds to, each with its state, meters,
 * tools and running job, then the recent jobs. A phone can't add or edit them (the computer refuses that), so
 * this only reads, opens logs and cancels.
 */
@Composable
fun BuildComputersSection(model: AppModel, link: MacLink) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    val connected by link.transport.connected.collectAsState()
    var unavailable by remember(link.id) { mutableStateOf(false) }
    var loading by remember(link.id) { mutableStateOf(state.buildHosts == null) }
    var problem by remember(link.id) { mutableStateOf<String?>(null) }

    LaunchedEffect(link.id, connected) {
        if (!connected) return@LaunchedEffect
        try {
            val hosts = link.store.request(Command.BuildHostsCmd(null), ListSerializer(BuildHostState.serializer()), 20_000)
            val jobs = link.store.request(Command.RemoteJobs(20), ListSerializer(RemoteJob.serializer()), 20_000)
            link.store.applyRemoteBuilds(hosts, jobs)
            unavailable = false; problem = null
        } catch (e: Exception) {
            if (RemoteBuildWords.unavailable(e)) unavailable = true
            else if (state.buildHosts == null) problem = e.message ?: "Couldn't load the build computers."
        }
        loading = false
    }

    SectionLabel("Build computers", modifier = Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp))
    val hosts = state.buildHosts
    when {
        unavailable && hosts.isNullOrEmpty() ->
            Text(RemoteBuildWords.NOT_AVAILABLE, Modifier.padding(horizontal = 20.dp, vertical = 6.dp), color = c.text2, fontSize = 14.sp)
        hosts == null && loading -> Row(Modifier.padding(horizontal = 20.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            CircularProgressIndicator(Modifier.width(16.dp).height(16.dp), color = c.text2, strokeWidth = 2.dp)
            Text("Loading", color = c.text2, fontSize = 14.sp)
        }
        hosts == null -> Text(problem ?: if (connected) RemoteBuildWords.NOT_AVAILABLE else "Connect to the computer to see its build computers.",
            Modifier.padding(horizontal = 20.dp, vertical = 6.dp), color = c.text2, fontSize = 14.sp)
        hosts.isEmpty() -> Text("No build computers. Add them in JoinerCode on the computer, under Settings, Build computers.",
            Modifier.padding(horizontal = 20.dp, vertical = 6.dp), color = c.text2, fontSize = 14.sp)
        else -> hosts.forEach { h -> key(h.id) { BuildHostCard(model, link, h, state.remoteJob(h.activeJobID)) } }
    }

    val recent = state.remoteJobs.filter { j -> hosts?.none { it.activeJobID == j.id } ?: true }.take(10)
    if (recent.isNotEmpty()) {
        SectionLabel("Recent builds", modifier = Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp))
        recent.forEach { j -> key(j.id) { JobRow(model, link, j) } }
    }
}

@Composable
private fun BuildHostCard(model: AppModel, link: MacLink, h: BuildHostState, job: RemoteJob?) {
    val c = JC.c
    val health = h.health
    val platform = Platform.of(h.host.os ?: health?.os)
    val reachable = health?.reachable == true && h.host.enabled
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp).clip(RoundedCornerShape(14.dp)).background(c.surface).padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            ComputerGlyph(platform, c.text, 22.dp)
            Column(Modifier.weight(1f)) {
                Text(h.host.name, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(listOfNotNull(h.host.address, health?.osVersion?.let { "${osName(platform)} $it" }).joinToString(" · "),
                    color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Dot(when { !reachable -> c.red; health.healthy -> c.green; else -> c.amber })
        }
        Text(RemoteBuildWords.status(h), color = if (reachable) c.text2 else c.red, fontSize = 13.sp)
        if (health != null && reachable) {
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                health.cpuLoadPercent?.let { Meter("CPU", it / 100f, "$it%", Modifier.weight(1f)) }
                health.memoryFreePercent?.let { Meter("Memory free", it / 100f, "$it%", Modifier.weight(1f)) }
                health.freeDiskBytes?.let { free ->
                    val gb = free / BuildHostHealth.GB
                    Meter("Disk free", (gb / 200f).coerceAtMost(1f), RemoteBuildWords.gigabytes(free), Modifier.weight(1f))
                }
            }
            val tools = health.tools.orEmpty().toSortedMap()
            if (tools.isNotEmpty()) {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    tools.forEach { (name, version) -> Chip("$name $version") }
                }
            }
            health.warnings.forEach { Text(it, color = c.amber, fontSize = 12.sp) }
        }
        if (job != null) ActiveJob(model, link, job)
    }
}

@Composable
private fun Meter(label: String, fraction: Float, value: String, modifier: Modifier) {
    val c = JC.c
    Column(modifier) {
        Text("$label $value", color = c.text2, fontSize = 11.sp, maxLines = 1)
        Box(Modifier.padding(top = 3.dp).fillMaxWidth().height(4.dp).clip(RoundedCornerShape(2.dp)).background(c.line)) {
            Box(Modifier.fillMaxHeight().fillMaxWidth(fraction.coerceIn(0f, 1f)).background(c.accent))
        }
    }
}

@Composable
private fun Chip(text: String) {
    Text(text, Modifier.clip(RoundedCornerShape(50)).background(JC.c.bg).padding(horizontal = 9.dp, vertical = 4.dp),
        color = JC.c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 1)
}

/** Ticks once a second while the job runs and the screen shows it; stops when it finishes. */
@Composable
private fun runningClock(job: RemoteJob): Instant {
    val running = !job.jobPhase.finished
    val now by produceState(Instant.now(), running) {
        while (running) { value = Instant.now(); delay(1000) }
    }
    return job.endedAt ?: now
}

@Composable
private fun ActiveJob(model: AppModel, link: MacLink, job: RemoteJob) {
    val c = JC.c
    val end = runningClock(job)
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(c.bg)
        .clickable { model.open(Route.RemoteJobLog(link.id, job.id)) }.padding(start = 12.dp, top = 8.dp, bottom = 8.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(job.label.ifBlank { job.command }, color = c.text, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(listOfNotNull(job.jobPhase.label, RemoteBuildWords.elapsed(job.startedAt ?: job.queuedAt, end), job.sessionTitle).joinToString(" · "),
                color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        CancelButton(model, link, job)
    }
}

/** "Building on mini · 2:14" under an agent's header while a build it started runs on a build computer. Opens the log. */
@Composable
fun RemoteJobStrip(model: AppModel, link: MacLink, job: RemoteJob) {
    val c = JC.c
    val end = runningClock(job)
    val words = RemoteJobNotices.stripText(job)
    val text = if (job.jobPhase == RemoteJobPhase.QUEUED) words
        else "$words · ${RemoteJobNotices.clock(Duration.between(job.startedAt ?: job.queuedAt, end).seconds)}"
    Row(Modifier.padding(horizontal = 16.dp, vertical = 4.dp).fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(c.surface)
        .clickable(onClickLabel = "Open the log") { model.open(Route.RemoteJobLog(link.id, job.id)) }
        .semantics(mergeDescendants = true) {}
        .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), color = c.accent, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(job.label.ifBlank { job.command }, color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(start = 8.dp).widthIn(max = 160.dp))
    }
}

@Composable
private fun CancelButton(model: AppModel, link: MacLink, job: RemoteJob) {
    val readOnly by link.transport.readOnly.collectAsState()
    val scope = rememberCoroutineScope()
    var busy by remember(job.id) { mutableStateOf(false) }
    if (job.jobPhase.finished || readOnly) return
    TextButton({
        busy = true
        scope.launch {
            runCatching { link.store.request(Command.CancelRemoteJob(job.id), 20_000) }
                .onFailure { model.show(RemoteBuildWords.cancelFailed(it)) }
            busy = false
        }
    }, enabled = !busy) { Text("Cancel", color = JC.c.red) }
}

@Composable
private fun JobRow(model: AppModel, link: MacLink, job: RemoteJob) {
    val c = JC.c
    val end = runningClock(job)
    val color = when (job.jobPhase) {
        RemoteJobPhase.SUCCEEDED -> c.green
        RemoteJobPhase.FAILED, RemoteJobPhase.TIMED_OUT -> c.red
        RemoteJobPhase.CANCELLED -> c.text2
        else -> c.accent
    }
    Row(Modifier.fillMaxWidth().clickable { model.open(Route.RemoteJobLog(link.id, job.id)) }.padding(horizontal = 20.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Dot(color, 8.dp)
        Column(Modifier.weight(1f)) {
            Text(job.label.ifBlank { job.command }, color = c.text, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(listOfNotNull(job.host, job.jobPhase.label, RemoteBuildWords.elapsed(job.startedAt ?: job.queuedAt, end),
                relative(job.queuedAt)).joinToString(" · "), color = c.text2, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/**
 * One job's log: loaded with `remoteJobLog`, then followed with `watchRemoteJob` while the job runs. The watch
 * is turned off when the screen goes away or the job ends.
 */
@Composable
fun RemoteJobLogScreen(model: AppModel, link: MacLink, jobID: String) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    val job = state.remoteJob(jobID)
    var text by remember(jobID) { mutableStateOf("") }
    var problem by remember(jobID) { mutableStateOf<String?>(null) }
    var loaded by remember(jobID) { mutableStateOf(false) }
    val finished = job?.jobPhase?.finished ?: true

    // Load the log to its end, then follow live output; when the job ends, read whatever the stream missed.
    LaunchedEffect(jobID, finished) {
        suspend fun readFrom(start: Int): Int {
            var from = start
            while (true) {
                val chunk = link.store.request(Command.RemoteJobLog(jobID, from), RemoteJobLogChunk.serializer(), 20_000)
                if (chunk.text.isNotEmpty()) text = trimmed(text + RemoteBuildWords.plain(chunk.text))
                val moved = chunk.nextByte != from
                from = chunk.nextByte
                if (chunk.done || !moved || chunk.text.isEmpty()) return from
            }
        }
        try {
            text = ""
            // Watch first, so output written while the log loads isn't lost for good; a finished job reloads in full.
            if (!finished) link.store.request(Command.WatchRemoteJob(jobID, true), 20_000)
            readFrom(0)
            loaded = true
            if (finished) return@LaunchedEffect
            link.store.events.collect { e ->
                if (e is ServerEvent.RemoteJobOutput && e.jobID == jobID) {
                    text = trimmed(text + RemoteBuildWords.plain(String(e.bytes, Charsets.UTF_8)))
                }
            }
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) {
                // The job ended (this effect restarts and reads the rest) or the screen closed.
                throw e
            }
            problem = if (RemoteBuildWords.unavailable(e)) RemoteBuildWords.NOT_AVAILABLE else e.message ?: "Couldn't load the log."
            loaded = true
        }
    }
    DisposableEffect(jobID) {
        onDispose {
            // Best effort: the computer also stops the stream when the connection drops.
            if (link.transport.connected.value) model.scope.launch { runCatching { link.store.request(Command.WatchRemoteJob(jobID, false), 10_000) } }
        }
    }

    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        TopBar(model, job?.label?.ifBlank { null } ?: "Build log",
            job?.let { listOfNotNull(it.host, it.jobPhase.label, it.exitCode?.let { x -> "exit $x" }).joinToString(" · ") }) {
            job?.let { CancelButton(model, link, it) }
        }
        job?.let { j ->
            Text(j.command, Modifier.padding(horizontal = 16.dp), color = c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 2,
                overflow = TextOverflow.Ellipsis)
            j.error?.let { Text(it, Modifier.padding(horizontal = 16.dp, vertical = 2.dp), color = c.red, fontSize = 13.sp) }
        }
        val lines = remember(text) { text.split('\n').let { if (it.lastOrNull()?.isEmpty() == true) it.dropLast(1) else it } }
        val list = rememberLazyListState()
        LaunchedEffect(lines.size) { if (lines.isNotEmpty() && !finished) list.scrollToItem(lines.size - 1) }
        Box(Modifier.weight(1f).fillMaxWidth().padding(top = 8.dp).background(Color.Black)) {
            when {
                problem != null -> Text(problem ?: "", Modifier.padding(16.dp), color = Color(0xFFBBBBBB), fontSize = 14.sp)
                !loaded -> CircularProgressIndicator(Modifier.align(Alignment.Center), color = c.accent)
                lines.isEmpty() -> Text("No output yet.", Modifier.padding(16.dp), color = Color(0xFF999999), fontSize = 14.sp)
                else -> LazyColumn(Modifier.fillMaxSize().navigationBarsPadding().padding(horizontal = 10.dp), state = list) {
                    item { Spacer(Modifier.height(8.dp)) }
                    itemsIndexed(lines) { _, line ->
                        Text(line, color = TerminalColors.foreground, fontSize = 12.sp, fontFamily = FontFamily.Monospace, lineHeight = 16.sp)
                    }
                    item { Spacer(Modifier.height(12.dp)) }
                }
            }
        }
    }
}

private fun osName(p: Platform) = when (p) { Platform.MAC -> "macOS"; Platform.WINDOWS -> "Windows"; Platform.LINUX -> "Linux" }

/** Keeps the last 256 KB of a log so a long build can't fill the phone's memory. */
private fun trimmed(s: String): String = if (s.length <= 262_144) s else s.substring(s.length - 262_144).substringAfter('\n')
