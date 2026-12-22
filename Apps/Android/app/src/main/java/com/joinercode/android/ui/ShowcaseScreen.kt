package com.joinercode.android.ui

import android.graphics.Bitmap
import androidx.compose.animation.Crossfade
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.PageThumbnails
import com.joinercode.android.app.Route
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.protocol.ServerEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant

/** What the gallery lists. Pure, so the tests can pin it. */
object ShowcaseGallery {
    data class Entry(val computerID: String, val computer: String, val page: SavedPage) {
        val id: String get() = "$computerID/${page.id}"
    }

    /** Every computer's pages together, newest first. */
    fun listed(entries: List<Entry>): List<Entry> = entries.sortedByDescending { it.page.updatedAt }

    fun projects(entries: List<Entry>): List<String> =
        entries.mapNotNull { it.page.projectName?.takeIf(String::isNotBlank) }.distinct().sortedBy { it.lowercase() }

    /** A type or project that is no longer in the list filters nothing. */
    fun filtered(entries: List<Entry>, type: String?, project: String?, query: String): List<Entry> {
        val kind = type?.takeIf { it in ShowcaseLogic.types(entries.map(Entry::page)) }
        val name = project?.takeIf { it in projects(entries) }
        val q = query.trim()
        return entries.filter { e ->
            val p = e.page
            (kind == null || p.knownType == kind) && (name == null || p.projectName == name) &&
                (q.isEmpty() || listOf(p.title, p.summary, p.projectName, p.agentTitle).any { it?.contains(q, ignoreCase = true) == true })
        }
    }

    /** "Trail Notes · Mac mini"; the computer only when there are several. */
    fun source(e: Entry, showsComputer: Boolean): String =
        listOfNotNull(e.page.projectName?.takeIf(String::isNotBlank) ?: e.page.agentTitle, e.computer.takeIf { showsComputer })
            .filter { it.isNotBlank() }.joinToString(" · ")
}

/** Something was saved on some computer since the Showcase was last on screen. Also sets the first run's starting point. */
@Composable
fun hasNewShowcase(model: AppModel, links: List<MacLink>): Boolean {
    var new = false
    for (l in links) key(l.id) {
        val state by l.store.state.collectAsState()
        val seen by model.showcaseSeen(l.id).collectAsState(model.showcaseSeenAt(l.id))
        LaunchedEffect(l.id, state.hasSnapshot, state.latestPageAt, seen) {
            ShowcaseMarker.baseline(state.latestPageAt, seen, state.hasSnapshot, tellsTimes = state.supports(DaemonFeature.SHOWCASE, evidence = false))?.let { model.markShowcaseSeen(l.id, it) }
        }
        if (ShowcaseMarker.isNew(state.latestPageAt, seen)) new = true
    }
    return new
}

/**
 * The Showcase tab: what agents made for the owner to look at, across every computer, newest first, as pictures of
 * the pages. The computers keep the pages after the agent is gone; the ones seen here also open while a computer is
 * out of reach. Hold a tile for its agent or to delete it.
 */
@Composable
fun ShowcaseScreen(model: AppModel) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    val links by model.links.collectAsState()
    val kept = remember { mutableStateMapOf<String, List<SavedPage>>() }
    val asked = remember { mutableStateMapOf<String, Boolean>() }
    val problems = remember { mutableStateMapOf<String, String>() }
    // What was new when the tab opened: opening it clears the badge, not the marks on the tiles.
    val since = remember { links.associate { it.id to model.showcaseSeenAt(it.id) } }
    var query by rememberSaveable { mutableStateOf("") }
    var type by rememberSaveable { mutableStateOf<String?>(null) }
    var project by rememberSaveable { mutableStateOf<String?>(null) }
    var open by remember { mutableStateOf<ShowcaseGallery.Entry?>(null) }
    var deleting by remember { mutableStateOf<ShowcaseGallery.Entry?>(null) }
    val notes = mutableListOf<String>()
    val connectedIDs = mutableSetOf<String>()

    val all = ShowcaseGallery.listed(links.flatMap { link ->
        key(link.id) {
            val state by link.store.state.collectAsState()
            val connected by link.transport.connected.collectAsState()
            val computer by link.computer.collectAsState()
            LaunchedEffect(link.id, connected, state.hasSnapshot) {
                if (state.pages == null && link.id !in kept) kept[link.id] = withContext(Dispatchers.IO) { model.pageCache(link.id).list() }
                if (connected && state.hasSnapshot && state.supports(DaemonFeature.PAGES, evidence = model.demo)) {
                    try { link.store.loadPages(again = false); problems.remove(link.id) }
                    catch (e: CancellationException) { throw e }
                    catch (e: Exception) { problems[link.id] = e.message ?: "Couldn't load the ${SavedPage.COLLECTION}." }
                }
                asked[link.id] = true
            }
            // The copy on the phone follows the list.
            LaunchedEffect(state.pages) { state.pages?.let { if (!model.demo) withContext(Dispatchers.IO) { model.pageCache(link.id).save(it) } } }
            // On screen, so everything saved is seen.
            LaunchedEffect(link.id, state.latestPageAt, state.pages) {
                ShowcaseMarker.opened(state.latestPageAt, state.pages)?.let { model.markShowcaseSeen(link.id, it) }
            }
            if (connected) connectedIDs += link.id
            if (asked[link.id] == true) {
                if (!connected) notes += PagesText.outOfReach(computer.name)
                else problems[link.id]?.let { notes += "${computer.name}: $it" }
            }
            (state.pages ?: kept[link.id].orEmpty()).map { ShowcaseGallery.Entry(link.id, computer.name, it) }
        }
    })
    val types = ShowcaseLogic.types(all.map { it.page })
    val projects = ShowcaseGallery.projects(all)
    val shown = ShowcaseGallery.filtered(all, type, project, query)
    val full: (androidx.compose.foundation.lazy.grid.LazyGridItemSpanScope.() -> GridItemSpan) = { GridItemSpan(maxLineSpan) }

    LazyVerticalGrid(GridCells.Adaptive(152.dp), Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 20.dp, end = 20.dp, bottom = 32.dp),
        horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
        item("head", span = full) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(Modifier.padding(horizontal = 0.dp)) { Text(SavedPage.COLLECTION, Modifier.padding(top = 20.dp, bottom = 4.dp), color = c.text, fontSize = 28.sp, fontWeight = FontWeight.Bold) }
                if (all.isNotEmpty()) {
                    OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(),
                        placeholder = { Text("Search pages", color = c.text2) }, singleLine = true,
                        leadingIcon = { Icon(Icons.Filled.Search, null, tint = c.text2) }, shape = RoundedCornerShape(QI.Metric.radiusButton),
                        colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = c.line, focusedBorderColor = c.accent,
                            unfocusedContainerColor = c.surface, focusedContainerColor = c.surface))
                    if (types.size >= 2 || projects.size >= 2) Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (projects.size >= 2) ProjectChip(projects, project) { project = it }
                        if (types.size >= 2) {
                            FilterChip(type == null || type !in types, { type = null }, { Text("All") })
                            for (t in types) FilterChip(type == t, { type = t }, { Text(t.replaceFirstChar { it.uppercase() }) })
                        }
                    }
                }
                for (n in notes) Text(n, color = c.text2, fontSize = 14.sp)
            }
        }
        items(shown, key = { it.id }) { e ->
            val link = links.firstOrNull { it.id == e.computerID } ?: return@items
            val agent = e.page.sessionID?.takeIf { link.store.state.value.session(it) != null }
            ShowcaseTile(model, link, e, isNew = ShowcaseMarker.isNew(e.page.updatedAt, since[e.computerID]), showsComputer = links.size > 1,
                open = { open = e }, openAgent = agent?.let { id -> { model.openFromList(Route.Agent(link.id, id)) } },
                delete = { deleting = e }.takeIf { e.computerID in connectedIDs })
        }
        if (shown.isEmpty()) item("empty", span = full) {
            Box(Modifier.fillMaxWidth().padding(vertical = 64.dp), contentAlignment = Alignment.Center) {
                when {
                    all.isNotEmpty() -> Text("No matches. Try another search or filter.", color = c.text2, textAlign = TextAlign.Center)
                    links.all { asked[it.id] == true } -> Text(PagesText.EMPTY, color = c.text2, textAlign = TextAlign.Center)
                    else -> CircularProgressIndicator(color = c.accent)
                }
            }
        }
    }

    open?.let { e -> links.firstOrNull { it.id == e.computerID }?.let { ShowcaseViewer(model, it, e.page) { open = null } } }
    deleting?.let { e ->
        AlertDialog({ deleting = null },
            title = { Text("Delete this page?") },
            text = { Text("\"${e.page.title}\" goes from ${e.computer} and this phone. The file it was made from stays.") },
            confirmButton = {
                TextButton({
                    deleting = null
                    val link = links.firstOrNull { it.id == e.computerID } ?: return@TextButton
                    scope.launch {
                        try {
                            link.store.request(Command.RemovePage(e.page.id), 20_000)
                            // Computers that send no page events are told here.
                            link.store.apply(ServerEvent.PageRemoved(e.page.id))
                        } catch (x: CancellationException) { throw x }
                        catch (x: Exception) { problems[e.computerID] = "Couldn't delete the page. ${x.message.orEmpty()}".trim() }
                    }
                }) { Text("Delete", color = c.red) }
            },
            dismissButton = { TextButton({ deleting = null }) { Text("Cancel", color = c.accent) } })
    }
}

@Composable
private fun ProjectChip(projects: List<String>, picked: String?, pick: (String?) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        FilterChip(picked != null && picked in projects, { open = true }, { Text(picked?.takeIf { it in projects } ?: "All projects") },
            trailingIcon = { Icon(Icons.Filled.KeyboardArrowDown, null) })
        DropdownMenu(open, { open = false }) {
            DropdownMenuItem({ Text("All projects") }, { open = false; pick(null) })
            for (p in projects) DropdownMenuItem({ Text(p) }, { open = false; pick(p) })
        }
    }
}

/** One page: a picture of it, its title, then where it came from. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ShowcaseTile(model: AppModel, link: MacLink, e: ShowcaseGallery.Entry, isNew: Boolean, showsComputer: Boolean,
                         open: () -> Unit, openAgent: (() -> Unit)?, delete: (() -> Unit)?) {
    val c = JC.c
    val p = e.page
    var menu by remember { mutableStateOf(false) }
    val picture by produceState<Bitmap?>(model.thumbnails.held(link.id, p), PageThumbnails.key(link.id, p)) {
        if (value == null) value = model.thumbnails.thumbnail(model, link, p)
    }
    val shape = RoundedCornerShape(QI.Metric.radiusCard)
    val source = ShowcaseGallery.source(e, showsComputer)
    Column(Modifier.combinedClickable(onLongClickLabel = "More", onLongClick = { menu = openAgent != null || delete != null }, onClick = open)) {
        Box(Modifier.fillMaxWidth().aspectRatio(0.8f).clip(shape).background(JC.qi.panel).border(1.dp, c.line, shape)) {
            Crossfade(picture, label = "thumbnail") { b ->
                if (b != null) Image(b.asImageBitmap(), null, Modifier.fillMaxSize(), alignment = Alignment.TopCenter, contentScale = ContentScale.Crop)
                else Column(Modifier.fillMaxSize(), Arrangement.spacedBy(8.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
                    PageGlyph(p, c.text2, 28.dp)
                    p.typeName?.let { Text(it, color = c.text2, fontSize = 13.sp) }
                }
            }
            if (isNew) Text("New", Modifier.align(Alignment.TopEnd).padding(8.dp).clip(RoundedCornerShape(QI.Metric.radiusPill)).background(c.accent)
                .padding(horizontal = 8.dp, vertical = 2.dp), color = c.onAccent, fontSize = 11.sp, fontWeight = FontWeight.Bold)
            DropdownMenu(menu, { menu = false }) {
                openAgent?.let { DropdownMenuItem({ Text("Open agent") }, { menu = false; it() }) }
                delete?.let { DropdownMenuItem({ Text("Delete", color = c.red) }, { menu = false; it() }) }
            }
        }
        Column(Modifier.padding(top = 8.dp).clearAndSetSemantics {
            contentDescription = listOfNotNull("New".takeIf { isNew }, p.typeName, p.title, p.summary, source).filter { it.isNotBlank() }.joinToString(", ")
        }) {
            Text(p.title, color = c.text, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (source.isNotEmpty()) Text(source, color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(relative(p.updatedAt), color = c.text2, fontSize = 13.sp, maxLines = 1)
        }
    }
}
