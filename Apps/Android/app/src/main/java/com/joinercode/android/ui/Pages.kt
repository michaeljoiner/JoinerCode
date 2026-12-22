package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.filled.AccountBox
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import com.joinercode.android.protocol.LinkAddress
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** What the Showcase list says. Pure, so the tests can pin it. */
object PagesText {
    const val EMPTY = "Nothing in the ${SavedPage.COLLECTION} yet. Ask an agent for a plan, a preview or a report. It stays here after the agent is gone."
    const val DELETED = "That page was deleted."
    const val NEW_VERSION = "New version"
    fun outOfReach(name: String) = "$name is out of reach. Pages you've opened before still open."
    fun notKept(name: String) = "$name is out of reach, and this page hasn't been opened on this phone yet."
    fun notKeptVersion(name: String) = "$name is out of reach. Earlier versions open only while it is connected."
    fun viewing(number: Int) = "Viewing version $number"
    /** "Project · agent", whichever are known. */
    fun source(p: SavedPage) = listOfNotNull(p.projectName, p.agentTitle).filter { it.isNotBlank() }.joinToString(" · ")
    /** The row's second line: [source], then "v3" once a page has been saved more than once. */
    fun detail(p: SavedPage) = listOfNotNull(source(p).ifEmpty { null }, if (p.currentVersion > 1) "v${p.currentVersion}" else null).joinToString(" · ")
    /** "View Launch plan", on a question that comes with a page. */
    fun viewButton(title: String?) = "View " + (title?.trim()?.takeIf { it.isNotEmpty() } ?: "page")
    /** "Version 2, 10:42 AM", with the day when it isn't today. */
    fun versionLabel(v: SavedPage.Version, now: Instant = Instant.now(), zone: ZoneId = ZoneId.systemDefault(), locale: Locale = Locale.getDefault()): String {
        val t = v.at.atZone(zone)
        val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale).format(t)
        val today = t.toLocalDate() == now.atZone(zone).toLocalDate()
        return if (today) "Version ${v.number}, $time" else "Version ${v.number}, ${DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale).format(t)} $time"
    }
}

/** The dot on the Showcase row: something was saved since the list was last opened. */
object ShowcaseMarker {
    /** True when [latest] is newer than [seen]. No stored date yet (the first time) never shows it. */
    fun isNew(latest: Instant?, seen: Instant?): Boolean = latest != null && seen != null && latest.toEpochMilli() > seen.toEpochMilli()

    /**
     * What to store as seen the first time a computer's state arrives, so what is already there doesn't count as
     * new: its newest save, or the start of time when it has none (the first save then does count). A computer too
     * old to tell save times ([tellsTimes] false) counts from now. Null when
     * a date is stored already or the state isn't the computer's yet.
     */
    fun baseline(latest: Instant?, seen: Instant?, hasSnapshot: Boolean, tellsTimes: Boolean = true, now: Instant = Instant.now()): Instant? =
        if (seen == null && hasSnapshot) latest ?: if (tellsTimes) Instant.EPOCH else now else null

    /** The date to store when the list is open: the newest save known. */
    fun opened(latest: Instant?, pages: List<SavedPage>?): Instant? = listOfNotNull(latest, pages?.maxOfOrNull { it.updatedAt }).maxOrNull()
}

/** The type filter and the version bar. */
object ShowcaseLogic {
    /** The types present in [pages], in the usual order. */
    fun types(pages: List<SavedPage>): List<String> = SavedPage.TYPES.filter { t -> pages.any { it.knownType == t } }

    /** The chips show when there is something to choose between. */
    fun showsFilter(pages: List<SavedPage>): Boolean = types(pages).size >= 2

    fun filtered(pages: List<SavedPage>, type: String?): List<SavedPage> =
        if (type == null || type !in types(pages)) pages else pages.filter { it.knownType == type }

    /** [live] was saved again since [shown] was loaded. Versions decide when both have one, else the save time. */
    fun isNewer(live: SavedPage?, shown: SavedPage): Boolean {
        if (live == null) return false
        val a = live.version
        val b = shown.version
        return if (a != null && b != null) a > b else live.updatedAt.isAfter(shown.updatedAt)
    }
}

/** Opens an address from a page in the system browser: http, https and mailto only, never inside the page view. */
fun browseOutside(context: android.content.Context, url: String) {
    if (!LinkAddress.isWebSafe(url)) return
    runCatching { context.startActivity(android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(url)).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)) }
}

/** An icon for the page's type; a plain page and a report get the document outline. */
@Composable
fun PageGlyph(page: SavedPage, color: Color, size: Dp = 20.dp) {
    val label = page.typeName
    val icon = when (page.knownType) {
        "plan" -> Icons.AutoMirrored.Filled.List
        "overview" -> Icons.Filled.Info
        "preview" -> Icons.Filled.PlayArrow
        "screenshots" -> Icons.Filled.AccountBox
        else -> null
    }
    if (icon != null) Icon(icon, label, Modifier.size(size), tint = color)
    else Box(Modifier.semantics { contentDescription = label ?: "Page" }) { FileGlyph(color, size) }
}

/**
 * A page of the Showcase. When the page is saved again while it is open, a bar offers the new version and the
 * reader keeps what they are reading. A menu opens an earlier version, with a way back to the latest. Only the
 * current version is kept on the phone, and a kept copy is only used for the version the list shows.
 */
@Composable
fun ShowcaseViewer(model: AppModel, link: MacLink, page: SavedPage, onClose: () -> Unit) {
    val context = LocalContext.current
    val state by link.store.state.collectAsState()
    val computer by link.computer.collectAsState()
    val cache = remember(link.id) { model.pageCache(link.id) }
    val live = state.page(page.id)
    // The entry whose latest content is wanted, and the earlier version wanted instead of it, if any.
    var target by remember { mutableStateOf(page) }
    var earlier by remember { mutableStateOf<Int?>(null) }
    // What is on screen: loaded last, so the bars tell the truth while a load is under way or has failed.
    var shown by remember { mutableStateOf<Pair<SavedPage, Int?>?>(null) }
    val key = "${target.id}:${target.currentVersion}:${target.updatedAt}:${target.size}:$earlier"
    val head = live ?: target
    val versions = head.versions.orEmpty()
    val onScreen = shown

    fun showLatest() { earlier = null; live?.let { target = it } }

    FilePreviewDialog(target.title, key, load = {
        val entry = target
        val wanted = earlier
        val json = if (wanted != null) {
            if (!link.transport.connected.value) throw RequestError(PagesText.notKeptVersion(computer.name))
            link.store.request(Command.ReadPage(entry.id, wanted), 60_000) ?: throw RequestError("Empty reply.")
        } else {
            withContext(Dispatchers.IO) { cache.content(entry) } ?: run {
                if (!link.transport.connected.value) throw RequestError(PagesText.notKept(computer.name))
                val fresh = link.store.request(Command.ReadPage(entry.id), 60_000) ?: throw RequestError("Empty reply.")
                if (!model.demo) withContext(Dispatchers.IO) { cache.save(fresh, entry) }
                fresh
            }
        }
        val file = withContext(Dispatchers.Default) { JoinerWire.json.decodeFromString(FilePreview.serializer(), json) }
        shown = entry to wanted
        file
    }, onClose,
        actions = {
            if (versions.size > 1) VersionsMenu(versions, onScreen?.second ?: head.currentVersion) { v ->
                if (v.number == versions.first().number) showLatest() else { earlier = v.number; live?.let { target = it } }
            }
        },
        banner = {
            val viewing = onScreen?.second
            when {
                viewing != null -> ViewerBar(PagesText.viewing(viewing), "Show latest", "Show the latest version") { showLatest() }
                onScreen != null && ShowcaseLogic.isNewer(live, onScreen.first) -> ViewerBar(PagesText.NEW_VERSION, "Show", "Show the new version") { showLatest() }
            }
        },
        onLink = { browseOutside(context, it) })
}

@Composable
private fun RowScope.VersionsMenu(versions: List<SavedPage.Version>, current: Int, pick: (SavedPage.Version) -> Unit) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    Box {
        TextButton({ open = true }, Modifier.semantics { contentDescription = "Versions, showing version $current" }) {
            Text("v$current", color = c.accent, fontWeight = FontWeight.SemiBold)
            Icon(Icons.Filled.KeyboardArrowDown, null, tint = c.accent)
        }
        DropdownMenu(open, { open = false }) {
            versions.forEachIndexed { i, v ->
                DropdownMenuItem({ Text(PagesText.versionLabel(v) + if (i == 0) " (latest)" else "", color = if (v.number == current) c.accent else c.text) },
                    { open = false; pick(v) })
            }
        }
    }
}

@Composable
private fun ViewerBar(text: String, action: String, actionLabel: String, onAction: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().background(c.surface).padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), color = c.text, fontSize = 14.sp, fontWeight = FontWeight.Medium)
        TextButton(onAction, Modifier.semantics { contentDescription = actionLabel }) { Text(action, color = c.accent, fontWeight = FontWeight.SemiBold) }
    }
}

/**
 * The page a link or a question names, found in the held list, asked for from the computer, or read from the
 * copies on this phone. A page that is gone says so; the screen under it stays as it was.
 */
@Composable
fun ShowcasePageLink(model: AppModel, link: MacLink, pageID: String, onClose: () -> Unit) {
    val c = JC.c
    val computer by link.computer.collectAsState()
    var page by remember(pageID) { mutableStateOf(link.store.state.value.page(pageID)) }
    var message by remember(pageID) { mutableStateOf<String?>(null) }
    LaunchedEffect(pageID) {
        if (page != null) return@LaunchedEffect
        if (link.transport.connected.value) {
            runCatching { link.store.loadPages(again = true) }
                .onSuccess { list -> list.firstOrNull { it.id == pageID }?.let { page = it } ?: run { message = PagesText.DELETED } }
                .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; message = it.message ?: "Couldn't open that page." }
        } else {
            val held = withContext(Dispatchers.IO) { model.pageCache(link.id).list() }.firstOrNull { it.id == pageID }
            if (held != null) page = held else message = PagesText.notKept(computer.name)
        }
    }
    val p = page
    if (p != null) ShowcaseViewer(model, link, p, onClose)
    else message?.let { m ->
        AlertDialog(onClose, text = { Text(m, color = c.text) }, confirmButton = { TextButton(onClose) { Text("OK", color = c.accent) } })
    }
}
