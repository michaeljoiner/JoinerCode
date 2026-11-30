package com.joinercode.android.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.PagerState
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Platform
import com.joinercode.android.app.Route
import com.joinercode.android.remote.PairingCode
import com.joinercode.android.store.StoreState

/** What waits on you on one computer: questions, permissions and open proposals. */
val StoreState.inboxCount: Int get() = attention.count { it.asksOwner } + openProposals.size

/** The badge: every computer's requests added up, so nothing waits unseen on a page you aren't on. */
@Composable
fun inboxTotal(links: List<MacLink>): Int {
    var total = 0
    for (l in links) key(l.id) {
        val state by l.store.state.collectAsState()
        total += state.inboxCount
    }
    return total
}

/** A laptop for a Mac, a monitor on a stand for a PC or a Linux computer. Drawn, so it follows the text color. */
@Composable
fun ComputerGlyph(platform: Platform, color: Color = JC.c.text2, size: Dp = 20.dp) {
    Canvas(Modifier.size(size).semantics { contentDescription = platform.label }) {
        val w = this.size.width
        val h = this.size.height
        val line = w * 0.09f
        val stroke = Stroke(width = line)
        if (platform == Platform.MAC) {
            drawRoundRect(color, Offset(w * 0.17f, h * 0.2f), Size(w * 0.66f, h * 0.46f), CornerRadius(w * 0.06f), style = stroke)
            drawLine(color, Offset(w * 0.04f, h * 0.78f), Offset(w * 0.96f, h * 0.78f), strokeWidth = line * 1.3f, cap = StrokeCap.Round)
        } else {
            drawRoundRect(color, Offset(w * 0.08f, h * 0.14f), Size(w * 0.84f, h * 0.54f), CornerRadius(w * 0.06f), style = stroke)
            drawLine(color, Offset(w * 0.5f, h * 0.68f), Offset(w * 0.5f, h * 0.84f), strokeWidth = line)
            drawLine(color, Offset(w * 0.3f, h * 0.86f), Offset(w * 0.7f, h * 0.86f), strokeWidth = line, cap = StrokeCap.Round)
        }
    }
}

/** A computer's glyph and name, as a small heading (grouped Inbox, lists). */
@Composable
fun ComputerLabel(link: MacLink, modifier: Modifier = Modifier) {
    val computer by link.computer.collectAsState()
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        ComputerGlyph(computer.platform, JC.c.text2, 16.dp)
        SectionLabel(computer.name)
    }
}

/** The green or red dot of a computer's link. */
@Composable
fun LinkDot(link: MacLink, size: Dp = 8.dp) {
    val connected by link.transport.connected.collectAsState()
    Dot(if (connected) JC.c.green else JC.c.red, size)
}

/** One dot per page, the current one filled. The last page (Add computer) shows as a small plus. */
@Composable
fun PageDots(count: Int, current: Int, lastIsAdd: Boolean, modifier: Modifier = Modifier) {
    val c = JC.c
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
        for (i in 0 until count) {
            val on = i == current
            if (lastIsAdd && i == count - 1) Icon(Icons.Filled.Add, null, Modifier.size(11.dp), tint = if (on) c.text else c.text2.copy(alpha = 0.5f))
            else Box(Modifier.size(7.dp).clip(CircleShape).background(if (on) c.text else c.text2.copy(alpha = 0.35f)))
        }
    }
}

/** Keeps a pager of computers and [AppModel.current] in step: a settled swipe picks, a pick from elsewhere scrolls. */
@Composable
private fun FollowCurrent(model: AppModel, pager: PagerState, ids: List<String>) {
    val latest by rememberUpdatedState(ids)
    LaunchedEffect(pager) {
        snapshotFlow { pager.settledPage }.collect { p -> latest.getOrNull(p)?.let(model::select) }
    }
    val current by model.current.collectAsState()
    LaunchedEffect(current, ids) {
        val i = ids.indexOf(current)
        if (i >= 0 && i != pager.currentPage && !pager.isScrollInProgress) pager.animateScrollToPage(i)
    }
}

/**
 * The Agents tab. One computer: its agents, exactly as before. Two or more: one page per computer, swiped
 * sideways, under a header with the computer's glyph, name and link dot and the page dots; the last page
 * pairs another computer. The pager lives only here, so an agent screen keeps its own gestures and the
 * system back gesture.
 */
@Composable
fun AgentsPages(model: AppModel) {
    val links by model.links.collectAsState()
    if (links.size <= 1) {
        links.firstOrNull()?.let { HomeScreen(model, it) }
        return
    }
    val ids = links.map { it.id }
    val pager = rememberPagerState(initialPage = ids.indexOf(model.currentLink?.id).coerceAtLeast(0)) { ids.size + 1 }
    FollowCurrent(model, pager, ids)
    Column(Modifier.fillMaxSize()) {
        val page = pager.currentPage
        val shown = links.getOrNull(page)
        Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 12.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (shown != null) {
                val computer by shown.computer.collectAsState()
                ComputerGlyph(computer.platform, JC.c.text, 24.dp)
                Text(computer.name, Modifier.weight(1f, fill = false), color = JC.c.text, fontSize = 24.sp, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                LinkDot(shown)
            } else {
                Text("Add computer", color = JC.c.text, fontSize = 24.sp, fontWeight = FontWeight.SemiBold)
            }
        }
        PageDots(ids.size + 1, page, lastIsAdd = true, Modifier.padding(start = 22.dp, top = 6.dp, bottom = 6.dp))
        HorizontalPager(pager, Modifier.weight(1f).fillMaxWidth(), key = { ids.getOrElse(it) { "add" } }) { i ->
            val l = links.getOrNull(i)
            if (l != null) HomeScreen(model, l, showTitle = false) else AddComputerPage(model)
        }
    }
}

/** The last page: pair another computer. */
@Composable
private fun AddComputerPage(model: AppModel) {
    val c = JC.c
    Column(Modifier.fillMaxSize().padding(horizontal = 32.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center) {
        ComputerGlyph(Platform.WINDOWS, c.text2, 44.dp)
        Spacer(Modifier.height(16.dp))
        Text("Pair another Mac or PC", color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        Text("On that computer open JoinerCode Settings, Devices, Add phone, then scan its code here.",
            Modifier.padding(top = 6.dp), color = c.text2, fontSize = 14.sp, textAlign = TextAlign.Center)
        Spacer(Modifier.height(20.dp))
        PrimaryButton("Add computer", Modifier.widthIn(min = 220.dp)) { model.open(Route.AddComputer) }
    }
}

/**
 * The computer screen, opened from Settings: its link, what it is, its notifications switch, rename, order
 * and forget. With two or more computers it pages through them like the Agents tab.
 */
@Composable
fun ComputerStatusScreen(model: AppModel, route: Route.ComputerStatus) {
    val links by model.links.collectAsState()
    val c = JC.c
    val ids = links.map { it.id }
    val start = ids.indexOf(route.computer).coerceAtLeast(0)
    val pager = rememberPagerState(initialPage = start) { ids.size }
    if (links.size > 1) FollowCurrent(model, pager, ids)
    val shown = links.getOrNull(pager.currentPage)
    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        val computer = shown?.let { key(it.id) { it.computer.collectAsState().value } }
        TopBar(model, computer?.name ?: "Computer", computer?.platform?.label) {}
        if (links.size > 1) PageDots(ids.size, pager.currentPage, lastIsAdd = false, Modifier.align(Alignment.CenterHorizontally).padding(bottom = 4.dp))
        HorizontalPager(pager, Modifier.weight(1f).fillMaxWidth(), key = { ids[it] }, userScrollEnabled = links.size > 1) { i ->
            links.getOrNull(i)?.let { ComputerStatus(model, it, index = i, count = links.size) }
        }
    }
}

@Composable
private fun ComputerStatus(model: AppModel, link: MacLink, index: Int, count: Int) {
    val c = JC.c
    val computer by link.computer.collectAsState()
    val state by link.store.state.collectAsState()
    val readOnly by link.transport.readOnly.collectAsState()
    var renaming by remember { mutableStateOf(false) }
    var confirmForget by remember { mutableStateOf(false) }
    val kind = if (computer.platform == Platform.MAC) "Mac" else "computer"

    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
        ConnectionLine(model, link, onlyWhenDown = false)
        val host = state.host
        val what = listOfNotNull(host?.osVersion ?: computer.platform.label, host?.arch, host?.name?.takeIf { it.isNotBlank() && it != computer.name })
        Text(what.joinToString(" · "), Modifier.padding(horizontal = 20.dp), color = c.text2, fontSize = 13.sp)
        Text("Key ${PairingCode.fingerprint(link.mac.macKey)} · port ${link.mac.port}", Modifier.padding(horizontal = 20.dp), color = c.text2, fontSize = 13.sp)
        if (readOnly) Text("This phone is watch only: the $kind lets it read but not act.", Modifier.padding(20.dp, 6.dp), color = c.amber, fontSize = 14.sp)
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 12.dp))

        Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Column(Modifier.weight(1f)) {
                Text("Notifications", color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium)
                Text("Requests and messages from this $kind's agents. Off: they still show in the app.", color = c.text2, fontSize = 13.sp)
            }
            Switch(computer.notifications, { model.setNotifications(link.id, it) },
                colors = SwitchDefaults.colors(checkedTrackColor = c.accent, checkedThumbColor = c.onAccent))
        }
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 4.dp))

        BuildComputersSection(model, link)

        TextButton({ renaming = true }, Modifier.padding(start = 8.dp, top = 8.dp)) { Text("Rename", color = c.accent, fontSize = 16.sp) }
        if (count > 1) {
            Row(Modifier.padding(start = 8.dp)) {
                TextButton({ model.move(link.id, -1) }, enabled = index > 0) { Text("Move left", fontSize = 16.sp) }
                TextButton({ model.move(link.id, 1) }, enabled = index < count - 1) { Text("Move right", fontSize = 16.sp) }
            }
        }
        TextButton({ confirmForget = true }, Modifier.padding(start = 8.dp)) { Text("Forget this $kind", color = c.red, fontSize = 16.sp) }
    }

    if (renaming) RenameDialog(computer.name, computer.mac.name, { renaming = false }) { model.rename(link.id, it) }
    if (confirmForget) ForgetDialog(model, link) { confirmForget = false }
}

@Composable
private fun RenameDialog(current: String, original: String, dismiss: () -> Unit, save: (String?) -> Unit) {
    var name by rememberSaveable { mutableStateOf(current) }
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text("Rename") },
        text = {
            Column {
                OutlinedTextField(name, { name = it }, singleLine = true, label = { Text("Name on this phone") })
                Text("Leave it empty to use \"$original\".", Modifier.padding(top = 6.dp), color = JC.c.text2, fontSize = 13.sp)
            }
        },
        confirmButton = { TextButton({ dismiss(); save(name) }) { Text("Save") } },
        dismissButton = { TextButton(dismiss) { Text("Cancel") } },
    )
}

@Composable
private fun ForgetDialog(model: AppModel, link: MacLink, dismiss: () -> Unit) {
    val computer by link.computer.collectAsState()
    val kind = if (computer.platform == Platform.MAC) "Mac" else "computer"
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text("Forget ${computer.name}?") },
        text = { Text("The $kind forgets this phone and this phone forgets its keys for it. Other computers stay paired. Pair again from the $kind to come back.") },
        confirmButton = { TextButton({ dismiss(); model.forget(link.id) }) { Text("Forget", color = JC.c.red) } },
        dismissButton = { TextButton(dismiss) { Text("Cancel") } },
    )
}

/** Settings: every paired computer with its link, opening its screen; a menu to rename, reorder or forget; Add computer. */
@Composable
fun ComputersSection(model: AppModel) {
    val links by model.links.collectAsState()
    val c = JC.c
    SectionLabel(if (links.size > 1) "Computers" else "Computer", modifier = Modifier.padding(start = 20.dp, top = 8.dp))
    links.forEachIndexed { i, l -> key(l.id) { ComputerRow(model, l, i, links.size) } }
    Row(Modifier.fillMaxWidth().clickable { model.open(Route.AddComputer) }.padding(horizontal = 20.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(Icons.Filled.Add, null, Modifier.size(22.dp), tint = c.accent)
        Text("Add computer", color = c.accent, fontSize = 16.sp)
    }
}

@Composable
private fun ComputerRow(model: AppModel, link: MacLink, index: Int, count: Int) {
    val c = JC.c
    val computer by link.computer.collectAsState()
    val connected by link.transport.connected.collectAsState()
    val notPaired by link.transport.notPaired.collectAsState()
    val rtt by link.transport.rttMs.collectAsState()
    var menu by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var confirmForget by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().clickable { model.open(Route.ComputerStatus(link.id)) }.padding(start = 20.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        ComputerGlyph(computer.platform, c.text, 24.dp)
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(computer.name, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Dot(if (connected) c.green else c.red, 7.dp)
                Text(
                    listOfNotNull(
                        when { connected -> "Connected" + (rtt?.let { ", $it ms" } ?: ""); notPaired -> "No longer knows this phone"; else -> "Unreachable" },
                        "notifications off".takeIf { !computer.notifications },
                    ).joinToString(" · "),
                    color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Box {
            IconButton({ menu = true }) { Icon(Icons.Filled.MoreVert, "More for ${computer.name}", tint = c.text2) }
            DropdownMenu(menu, { menu = false }) {
                DropdownMenuItem({ Text("Rename") }, { menu = false; renaming = true })
                DropdownMenuItem({ Text(if (computer.notifications) "Turn notifications off" else "Turn notifications on") },
                    { menu = false; model.setNotifications(link.id, !computer.notifications) })
                if (count > 1) {
                    DropdownMenuItem({ Text("Move up") }, { menu = false; model.move(link.id, -1) }, enabled = index > 0)
                    DropdownMenuItem({ Text("Move down") }, { menu = false; model.move(link.id, 1) }, enabled = index < count - 1)
                }
                DropdownMenuItem({ Text("Forget", color = c.red) }, { menu = false; confirmForget = true })
            }
        }
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = c.text2)
        Spacer(Modifier.width(12.dp))
    }
    if (renaming) RenameDialog(computer.name, computer.mac.name, { renaming = false }) { model.rename(link.id, it) }
    if (confirmForget) ForgetDialog(model, link) { confirmForget = false }
}
