package com.joinercode.android.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.HostPath
import com.joinercode.android.protocol.LinkAddress
import com.joinercode.android.protocol.LinkTap
import com.joinercode.android.protocol.LinkTarget
import com.joinercode.android.protocol.LinkedFolder
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.app.AppModel
import com.joinercode.android.store.ClientStore
import com.joinercode.android.terminal.TerminalLinks
import com.joinercode.android.terminal.TerminalRow
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.nullable
import com.joinercode.android.app.MacLink

/** The words the link screens use. Pure, so the tests can pin them. */
object LinkText {
    const val MISSING = "That file isn't there any more."
    const val TOO_OLD = "Your computer's JoinerCode is too old to open this link. Update it on the computer."
    const val CANT_OPEN = "This phone can't open that kind of link."
    const val EMPTY_FOLDER = "Nothing in this folder."
    const val TRUNCATED = "Only the first files are listed."

    fun missing(path: String?): String = path?.takeIf { it.isNotEmpty() }?.let { "$MISSING\n${HostPath.name(it)}" } ?: MISSING

    fun host(url: String): String {
        val uri = runCatching { java.net.URI(url) }.getOrNull() ?: return url
        val host = uri.host ?: return url.substringAfter("://").substringBefore('/')
        return if (uri.port >= 0) "$host:${uri.port}" else host
    }
}

/** What is open over an agent's screen because of a link. */
sealed class LinkView(val id: Long) {
    class Page(id: Long, val address: String, val title: String?) : LinkView(id)
    class Preview(id: Long, val path: String) : LinkView(id)
    class Folder(id: Long, val path: String) : LinkView(id)
    class Notice(id: Long, val message: String) : LinkView(id)
    /** A page of the Showcase, named by a `joiner-page://` link. */
    class Showcase(id: Long, val pageID: String) : LinkView(id)
}

/**
 * The one opener for what an agent links to: [resolve] asks the computer what a tap points at, [open] shows a
 * [LinkTarget] the right way. Without `links` on the computer, a visible web address still opens in the browser
 * and a visible path that `readFile` can preview still opens in the preview.
 */
class LinkOpener(private val store: ClientStore, val sessionID: String, private val scope: CoroutineScope, private val context: Context) {
    val views = mutableStateListOf<LinkView>()
    /** A tap is being resolved: further taps are ignored until it's done. */
    var busy by mutableStateOf(false)
        private set
    private var next = 0L

    val supported: Boolean get() = store.state.value.supports(DaemonFeature.LINKS)

    private fun push(make: (Long) -> LinkView) { views.add(make(next++)) }
    fun close(view: LinkView) { views.remove(view) }
    fun notice(message: String) = push { LinkView.Notice(it, message) }

    /** A page of the Showcase: it opens in the app, never in the browser. */
    fun openPage(id: String) = push { LinkView.Showcase(it, id) }

    /** A file the agent made or mentioned, absolute on the computer: a page for HTML, the usual preview otherwise. */
    fun openFile(path: String, preview: String? = null) {
        if (supported && path.startsWith("/") && (preview == "html" || LinkAddress.extension(path) in HTML)) push { LinkView.Page(it, LinkAddress.fileUrl(path), null) }
        else push { LinkView.Preview(it, path) }
    }

    fun open(target: LinkTarget) {
        when (target.kind) {
            LinkTarget.WEB -> target.url?.let { u ->
                val page = SavedPage.idFromLink(u)
                when {
                    page != null -> openPage(page)
                    LinkAddress.isWebSafe(u) -> browse(u)
                    else -> notice(LinkText.CANT_OPEN)
                }
            } ?: notice(LinkText.CANT_OPEN)
            LinkTarget.LOCAL -> target.url?.let { u -> push { LinkView.Page(it, u, target.title) } } ?: notice(LinkText.CANT_OPEN)
            LinkTarget.FILE -> target.path?.let { p ->
                if (target.preview == "html" || LinkAddress.extension(p) in HTML) push { LinkView.Page(it, LinkAddress.fileUrl(p), target.title) }
                else push { LinkView.Preview(it, p) }
            } ?: notice(LinkText.CANT_OPEN)
            LinkTarget.FOLDER -> target.path?.let { p -> push { LinkView.Folder(it, p) } } ?: notice(LinkText.CANT_OPEN)
            LinkTarget.MISSING -> notice(LinkText.missing(target.path))
            else -> notice(LinkText.CANT_OPEN)
        }
    }

    /** Asks the computer what [tap] points at and opens it. Nothing there: nothing happens. */
    fun resolve(tap: LinkTap, otherwise: () -> Unit = {}) {
        if (busy) return
        busy = true
        scope.launch {
            try {
                val json = store.request(Command.ResolveLink(sessionID, tap), 20_000)
                val target = json?.takeIf { it.isNotBlank() && it.trim() != "null" }
                    ?.let { com.joinercode.android.protocol.JoinerWire.json.decodeFromString(LinkTarget.serializer().nullable, it) }
                if (target != null) open(target) else otherwise()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                notice(e.message ?: "Couldn't open that link.")
            } finally {
                busy = false
            }
        }
    }

    /** A tap on terminal row [index] at [offset] that [hit]. */
    fun tapTerminal(rows: List<TerminalRow>, index: Int, offset: Int, hit: TerminalLinks.Hit) {
        if (busy) return
        when (hit) {
            // The row may hold only the first part of it: the computer sees the rows below too.
            is TerminalLinks.Hit.Url -> if (SavedPage.idFromLink(hit.url) != null) openPage(SavedPage.idFromLink(hit.url)!!)
                else if (supported) resolve(TerminalLinks.tap(rows, index, offset, hit)) { if (LinkAddress.isWebSafe(hit.url)) browse(hit.url) }
                else if (LinkAddress.isWebSafe(hit.url)) browse(hit.url) else openAddress(hit.url)
            is TerminalLinks.Hit.Hyperlink -> if (LinkAddress.isWebSafe(hit.address)) browse(hit.address) else openAddress(hit.address)
            is TerminalLinks.Hit.Path, TerminalLinks.Hit.Text ->
                if (supported) resolve(TerminalLinks.tap(rows, index, offset, hit))
                else if (hit is TerminalLinks.Hit.Path && TerminalLinks.previewable(hit.path)) push { LinkView.Preview(it, hit.path) }
        }
    }

    /** A link whose address is known: a Markdown destination, however relative. */
    fun openAddress(address: String) {
        SavedPage.idFromLink(address)?.let { return openPage(it) }
        if (supported) resolve(LinkTap.of(address)) else fallback(address)
    }

    private fun fallback(address: String) {
        if (LinkAddress.isLocal(address)) return notice(LinkText.TOO_OLD)
        val path = LinkAddress.pathOf(address)
        if (path != null && TerminalLinks.previewable(path)) push { LinkView.Preview(it, path) }
    }

    /** A link from rendered Markdown or a page. */
    fun openUri(uri: String, platform: UriHandler) {
        when {
            SavedPage.idFromLink(uri) != null -> openPage(SavedPage.idFromLink(uri)!!)
            LinkAddress.isWebSafe(uri) -> runCatching { platform.openUri(uri) }
            LinkAddress.isLocal(uri) || LinkAddress.scheme(uri).let { it == null || it == "file" } -> openAddress(uri)
        }
    }

    /** The system browser, for http, https and mailto only. */
    fun browse(url: String) {
        if (!LinkAddress.isWebSafe(url)) return
        runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    }

    companion object {
        val HTML = setOf("html", "htm", "xhtml")
    }
}

val LocalLinkOpener = staticCompositionLocalOf<LinkOpener?> { null }

private class LinkUriHandler(private val opener: LinkOpener, private val platform: UriHandler) : UriHandler {
    override fun openUri(uri: String) = opener.openUri(uri, platform)
}

/**
 * Wraps an agent's screens: what they show can open links (terminal taps, Markdown links, the Links list) and
 * what a link opens shows over them. A spinner shows while the computer works out a tap.
 */
@Composable
fun LinkHost(model: AppModel, link: MacLink, sessionID: String, content: @Composable () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val opener = remember(link, sessionID) { LinkOpener(link.store, sessionID, scope, context.applicationContext) }
    val platform = LocalUriHandler.current
    val handler = remember(opener, platform) { LinkUriHandler(opener, platform) }
    CompositionLocalProvider(LocalLinkOpener provides opener, LocalUriHandler provides handler) {
        Box {
            content()
            // Only when the computer takes a moment: most taps on plain text come back at once with nothing.
            var slow by remember { mutableStateOf(false) }
            LaunchedEffect(opener.busy) { slow = false; if (opener.busy) { kotlinx.coroutines.delay(350); slow = true } }
            if (slow) CircularProgressIndicator(Modifier.align(Alignment.TopCenter).statusBarsPadding().padding(top = 10.dp).size(22.dp),
                strokeWidth = 2.dp, color = JC.c.accent)
        }
        for (v in opener.views.toList()) key(v.id) {
            when (v) {
                is LinkView.Page -> LinkedPageDialog(link.store, sessionID, v.address, v.title, opener) { opener.close(v) }
                is LinkView.Preview -> FilePreviewDialog(HostPath.name(v.path), v.path,
                    load = { link.store.request(Command.ReadFile(sessionID, v.path), com.joinercode.android.protocol.FilePreview.serializer(), 30_000) }, onClose = { opener.close(v) })
                is LinkView.Showcase -> ShowcasePageLink(model, link, v.pageID) { opener.close(v) }
                is LinkView.Folder -> LinkedFolderDialog(link.store, sessionID, v.path, opener) { opener.close(v) }
                is LinkView.Notice -> AlertDialog({ opener.close(v) },
                    text = { Text(v.message, color = JC.c.text) },
                    confirmButton = { TextButton({ opener.close(v) }) { Text("OK", color = JC.c.accent) } })
            }
        }
    }
}

/** A folder the agent linked or works in; folders inside it open in the same window, with a way back. */
@Composable
fun LinkedFolderDialog(store: ClientStore, sessionID: String, path: String, opener: LinkOpener, onClose: () -> Unit) {
    val c = JC.c
    val trail = remember { mutableStateListOf(path) }
    val here = trail.last()
    var folder by remember { mutableStateOf<LinkedFolder?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    LaunchedEffect(here, attempt) {
        folder = null; problem = null
        runCatching { store.request(Command.ListLinkedFolder(sessionID, here), LinkedFolder.serializer(), 30_000) }
            .onSuccess { folder = it }
            .onFailure { if (it is CancellationException) throw it; problem = it.message ?: "Couldn't list the folder." }
    }
    fun back() { if (trail.size > 1) trail.removeAt(trail.size - 1) else onClose() }
    Dialog({ back() }, DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxSize().background(c.bg).safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                if (trail.size > 1) TextButton({ back() }) { Text("Back", color = c.accent, fontWeight = FontWeight.SemiBold) }
                Text(HostPath.name(here), Modifier.weight(1f).padding(start = 12.dp), color = c.text, fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                TextButton(onClose) { Text("Done", color = c.accent, fontWeight = FontWeight.SemiBold) }
            }
            val f = folder
            when {
                problem != null -> Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(problem!!, color = c.text2, textAlign = TextAlign.Center)
                    TextButton({ attempt += 1 }) { Text("Try again", color = c.accent) }
                }
                f == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) }
                f.entries.isEmpty() -> Text(LinkText.EMPTY_FOLDER, Modifier.fillMaxWidth().padding(32.dp), color = c.text2, textAlign = TextAlign.Center)
                else -> LazyColumn {
                    items(f.entries, key = { it.path }) { e ->
                        Row(Modifier.fillMaxWidth().clickable {
                            if (e.isFolder) trail.add(e.path) else opener.openFile(e.path, e.kind)
                        }.padding(horizontal = 20.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                            if (e.isFolder) FolderGlyph(c.accent, 20.dp) else FileGlyph(c.accent, 20.dp)
                            Column(Modifier.weight(1f).padding(start = 12.dp)) {
                                Text(e.name, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                if (!e.isFolder) Text(AgentFileList.size(e.size), color = c.text2, fontSize = 13.sp)
                            }
                            Text(relative(e.modified), Modifier.padding(start = 8.dp), color = c.text2, fontSize = 13.sp)
                        }
                        HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 52.dp))
                    }
                    if (f.truncated == true) item { Text(LinkText.TRUNCATED, Modifier.padding(16.dp), color = c.text2, fontSize = 13.sp) }
                }
            }
        }
    }
}

/** A folder drawn the way [FileGlyph] is: an outline. */
@Composable
fun FolderGlyph(color: androidx.compose.ui.graphics.Color, size: androidx.compose.ui.unit.Dp = 16.dp) {
    androidx.compose.foundation.Canvas(Modifier.size(size)) {
        val w = this.size.width
        val h = this.size.height
        val p = androidx.compose.ui.graphics.Path().apply {
            moveTo(w * 0.1f, h * 0.22f); lineTo(w * 0.4f, h * 0.22f); lineTo(w * 0.5f, h * 0.34f); lineTo(w * 0.9f, h * 0.34f)
            lineTo(w * 0.9f, h * 0.8f); lineTo(w * 0.1f, h * 0.8f); close()
        }
        drawPath(p, color, style = androidx.compose.ui.graphics.drawscope.Stroke(width = w * 0.09f, join = androidx.compose.ui.graphics.StrokeJoin.Round))
    }
}
