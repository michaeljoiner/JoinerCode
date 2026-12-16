package com.joinercode.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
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
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.store.RequestError
import com.joinercode.android.store.StoreState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.ListSerializer

/** What the Pages list says. Pure, so the tests can pin it. */
object PagesText {
    const val EMPTY = "No pages yet. Ask an agent for a page or a report. It stays here after the agent is gone."
    fun outOfReach(name: String) = "$name is out of reach. Pages you've opened before still open."
    fun notKept(name: String) = "$name is out of reach, and this page hasn't been opened on this phone yet."
    /** "Project · agent", whichever are known. */
    fun source(p: SavedPage) = listOfNotNull(p.projectName, p.agentTitle).filter { it.isNotBlank() }.joinToString(" · ")
}

/** Pages shows for a computer that keeps them, or one this phone already holds pages of. */
@Composable
fun showsPages(model: AppModel, link: MacLink, state: StoreState): Boolean {
    val kept by produceState(false, link.id) { value = withContext(Dispatchers.IO) { model.pageCache(link.id).list().isNotEmpty() } }
    return state.supports(DaemonFeature.PAGES, evidence = kept || model.demo)
}

/** The Pages row at the top of a computer's agents. */
@Composable
fun PagesRow(open: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().heightIn(min = QI.Metric.rowHeight).clickable(onClick = open).padding(start = 18.dp, end = 20.dp),
        verticalAlignment = Alignment.CenterVertically) {
        FileGlyph(c.text, 18.dp)
        Text("Pages", Modifier.weight(1f).padding(start = QI.Metric.space3), color = c.text, style = QI.Typo.rowStrong)
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = c.text2)
    }
    HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 20.dp))
}

/**
 * Pages and reports agents saved for the owner, newest first. The computer keeps them after the agent or the file is
 * gone; the ones opened here also open while the computer is out of reach. Hold a row to delete it.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun PagesScreen(model: AppModel, link: MacLink) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    val cache = remember(link.id) { model.pageCache(link.id) }
    val connected by link.transport.connected.collectAsState()
    val readOnly by link.transport.readOnly.collectAsState()
    val computer by link.computer.collectAsState()
    var pages by remember { mutableStateOf<List<SavedPage>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    var open by remember { mutableStateOf<SavedPage?>(null) }
    var deleting by remember { mutableStateOf<SavedPage?>(null) }

    LaunchedEffect(link.id, connected, attempt) {
        problem = null
        if (pages == null) withContext(Dispatchers.IO) { cache.list() }.takeIf { it.isNotEmpty() }?.let { pages = it }
        if (!connected) { problem = PagesText.outOfReach(computer.name); return@LaunchedEffect }
        runCatching { link.store.request(Command.ListPages, ListSerializer(SavedPage.serializer()), 20_000) }
            .onSuccess {
                pages = it
                problem = null
                if (!model.demo) withContext(Dispatchers.IO) { cache.save(it) }
            }
            .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; problem = it.message ?: "Couldn't load the pages." }
    }

    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        TopBar(model, "Pages", computer.name) {}
        val list = pages
        if (problem != null) Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp)) {
            Text(problem!!, color = c.text2, fontSize = 14.sp)
            if (connected) TextButton({ attempt += 1 }) { Text("Try again", color = c.accent) }
        }
        when {
            list == null -> if (problem == null) Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) }
            list.isEmpty() -> Text(PagesText.EMPTY, Modifier.fillMaxWidth().padding(32.dp), color = c.text2, textAlign = TextAlign.Center)
            else -> LazyColumn {
                items(list, key = { it.id }) { p ->
                    Row(Modifier.fillMaxWidth()
                        .combinedClickable(onLongClickLabel = "Delete", onLongClick = { if (!readOnly && connected) deleting = p }) { open = p }
                        .padding(horizontal = 20.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        FileGlyph(c.accent, 20.dp)
                        Column(Modifier.weight(1f).padding(start = 12.dp)) {
                            Text(p.title, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            val source = PagesText.source(p)
                            if (source.isNotEmpty()) Text(source, color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        Text(relative(p.updatedAt), Modifier.padding(start = 8.dp), color = c.text2, fontSize = 13.sp)
                    }
                    HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 52.dp))
                }
            }
        }
    }

    open?.let { p ->
        FilePreviewDialog(p.title, p.id, load = {
            val kept = withContext(Dispatchers.IO) { cache.content(p) }
            val json = kept ?: run {
                if (!connected) throw RequestError(PagesText.notKept(computer.name))
                val fresh = link.store.request(Command.ReadPage(p.id), 60_000) ?: throw RequestError("Empty reply.")
                if (!model.demo) withContext(Dispatchers.IO) { cache.save(fresh, p) }
                fresh
            }
            withContext(Dispatchers.Default) { JoinerWire.json.decodeFromString(FilePreview.serializer(), json) }
        }) { open = null }
    }
    deleting?.let { p ->
        AlertDialog({ deleting = null },
            title = { Text("Delete this page?") },
            text = { Text("\"${p.title}\" goes from ${computer.name} and this phone. The file it was made from stays.") },
            confirmButton = {
                TextButton({
                    deleting = null
                    scope.launch {
                        runCatching { link.store.request(Command.RemovePage(p.id), 20_000) }
                            .onSuccess {
                                pages = pages?.filter { it.id != p.id }
                                val left = pages.orEmpty()
                                if (!model.demo) withContext(Dispatchers.IO) { cache.save(left) }
                            }
                            .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; problem = "Couldn't delete the page. ${it.message.orEmpty()}".trim() }
                    }
                }) { Text("Delete", color = c.red) }
            },
            dismissButton = { TextButton({ deleting = null }) { Text("Cancel", color = c.accent) } })
    }
}

/** Opens the Pages screen of the computer whose list this is. */
fun openPages(model: AppModel, link: MacLink) = model.openFromList(Route.Pages(link.id))
