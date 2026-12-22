package com.joinercode.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.Route
import com.joinercode.android.app.Sheet
import com.joinercode.android.app.Tab
import com.joinercode.android.R
import com.joinercode.android.protocol.SavedPage
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics

/** Beside the list, the open screen can take the whole window and give it back (a flat fold or a wide window). */
class PaneWidth(val wide: Boolean, val toggle: () -> Unit)

val LocalPaneWidth = compositionLocalOf<PaneWidth?> { null }

/** Half opened like a laptop: where the hinge starts, in dp from the window's top, and its height. */
val LocalTabletop = compositionLocalOf<Panes.Tabletop?> { null }

@Composable
fun RootScreen(model: AppModel) {
    val links by model.links.collectAsState()
    Box(Modifier.fillMaxSize().background(JC.c.bg)) {
        if (links.isEmpty()) PairingScreen(model) else Paired(model)
        Banner(model, Modifier.align(Alignment.TopCenter))
    }
}

/**
 * The paired app, laid out for the window: one screen at a time with a bottom bar on a phone or the cover
 * screen; the list and the open agent side by side, split at the hinge, with a rail when unfolded; the agent
 * above and its keys below the hinge when half opened like a laptop. The list and the open screen are movable
 * content, so folding and unfolding moves them, terminal stream, scroll position and draft included.
 */
@Composable
private fun Paired(model: AppModel) {
    val routes by model.routes.collectAsState()
    val sheet by model.sheet.collectAsState()
    val tab by model.tab.collectAsState()
    val panes = Panes.of(currentWindowShape())
    var wide by rememberSaveable { mutableStateOf(false) }
    SideEffect { model.twoPane = panes.twoPane }
    OpenOnInbox(model)
    BackHandler(enabled = routes.isNotEmpty() || sheet != null) { model.back() }

    val saved = rememberSaveableStateHolder()
    val list = remember {
        movableContentOf { t: Tab -> saved.SaveableStateProvider("tab:${t.name}") { TabBody(model, t) } }
    }
    // Keyed by route: a pick beside the list starts fresh, and each agent keeps its own draft and scroll.
    val open = remember {
        movableContentOf { r: Route -> key(r) { saved.SaveableStateProvider("route:$r") { RouteScreen(model, r) } } }
    }
    val top = routes.lastOrNull()

    when {
        top != null && panes.tabletop != null ->
            CompositionLocalProvider(LocalTabletop provides panes.tabletop) { open(top) }
        top != null && panes.twoPane && panes.canWiden && wide ->
            CompositionLocalProvider(LocalPaneWidth provides PaneWidth(true) { wide = false }) { open(top) }
        panes.twoPane -> Row(Modifier.fillMaxSize()) {
            Row(Modifier.width(panes.listEnd.dp).fillMaxHeight()) {
                Rail(model, tab)
                Box(Modifier.weight(1f).fillMaxHeight().statusBarsPadding().navigationBarsPadding()) { list(tab) }
            }
            if (panes.gap > 0f) Spacer(Modifier.width(panes.gap.dp)) else VerticalDivider(color = JC.c.line)
            Box(Modifier.weight(1f).fillMaxHeight()) {
                val control = if (panes.canWiden) PaneWidth(false) { wide = true } else null
                if (top != null) CompositionLocalProvider(LocalPaneWidth provides control) { open(top) }
                else NothingOpen(tab)
            }
        }
        panes.rail -> Row(Modifier.fillMaxSize()) {
            Rail(model, tab)
            Box(Modifier.weight(1f).fillMaxHeight()) {
                if (top != null) open(top) else Box(Modifier.statusBarsPadding().navigationBarsPadding()) { list(tab) }
            }
        }
        top != null -> open(top)
        else -> Tabs(model, tab) { list(tab) }
    }
    val s = sheet
    val sheetLink = s?.let { model.link(it.computer) }
    if (s != null && sheetLink != null) key(sheetLink.id) {
        when (s) {
            is Sheet.Approval -> ApprovalSheet(model, sheetLink, s.attentionID) { model.sheet.value = null }
            is Sheet.ProposalSheet -> ProposalSheet(model, sheetLink, s.proposalID) { model.sheet.value = null }
        }
    }
}

@Composable
private fun RouteScreen(model: AppModel, route: Route) {
    if (route == Route.AddComputer) return PairingScreen(model, adding = true)
    if (route is Route.ComputerStatus) return ComputerStatusScreen(model, route)
    // A route on a computer that was just forgotten shows nothing until back() drops it.
    val link = model.link(route.computer) ?: return
    when (route) {
        is Route.Agent -> LinkHost(model, link, route.sessionID) { AgentScreen(model, link, route.sessionID) }
        is Route.SubagentFeed -> LinkHost(model, link, route.sessionID) { SubagentScreen(model, link, route) }
        is Route.AgentFiles -> LinkHost(model, link, route.sessionID) { AgentFilesScreen(model, link, route.sessionID) }
        is Route.NewAgent -> NewAgentScreen(model, link, route)
        is Route.AddProject -> AddProjectScreen(model, link)
        is Route.RemoteJobLog -> RemoteJobLogScreen(model, link, route.jobID)
        is Route.ComputerStatus, Route.AddComputer -> Unit
    }
}

@Composable
private fun TabBody(model: AppModel, tab: Tab) {
    when (tab) {
        Tab.AGENTS -> AgentsPages(model)
        Tab.INBOX -> InboxScreen(model)
        Tab.SHOWCASE -> ShowcaseScreen(model)
        Tab.SETTINGS -> SettingsScreen(model)
    }
}

/** The open side when nothing is picked yet. */
@Composable
private fun NothingOpen(tab: Tab) {
    Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.Center) {
        Text(if (tab == Tab.AGENTS) "Pick an agent to see it here." else "Open an agent to see it here.",
            Modifier.padding(24.dp), color = JC.c.text2, fontSize = 15.sp, textAlign = TextAlign.Center)
    }
}

private val navBackground @Composable get() = JC.qi.sidebar

/**
 * The app opens on the Inbox when something waits once the first computer has answered, else on the tab
 * last used. Decided once per launch, and never while an agent is open.
 */
@Composable
private fun OpenOnInbox(model: AppModel) {
    val links by model.links.collectAsState()
    var decided by rememberSaveable { mutableStateOf(false) }
    if (decided) return
    var ready = false
    for (l in links) key(l.id) {
        val state by l.store.state.collectAsState()
        if (state.hasSnapshot) ready = true
    }
    val count = inboxTotal(links)
    LaunchedEffect(ready, count) {
        if (!ready || decided) return@LaunchedEffect
        decided = true
        if (count > 0 && model.routes.value.isEmpty()) model.tab.value = Tab.INBOX
    }
}

@Composable
private fun InboxIcon(count: Int) {
    BadgedBox(badge = { if (count > 0) Badge(containerColor = JC.qi.attention, contentColor = JC.qi.onAttention) { Text("$count") } }) {
        Icon(painterResource(R.drawable.ic_inbox), null)
    }
}

@Composable
private fun ShowcaseIcon(new: Boolean) {
    BadgedBox(badge = { if (new) Badge(Modifier.semantics { contentDescription = "New" }, containerColor = JC.c.accent) }) {
        Icon(painterResource(R.drawable.ic_showcase), null)
    }
}

@Composable
private fun AgentsIcon() = Icon(painterResource(R.drawable.ic_layers), null)

/** The tabs down the left edge, with New agent on top, for unfolded and wide windows. */
@Composable
private fun Rail(model: AppModel, tab: Tab) {
    val c = JC.c
    val links by model.links.collectAsState()
    val count = inboxTotal(links)
    val newPages = hasNewShowcase(model, links)
    val colors = NavigationRailItemDefaults.colors(
        selectedIconColor = c.accent, selectedTextColor = c.accent, indicatorColor = c.accent.copy(alpha = 0.14f),
        unselectedIconColor = c.text2, unselectedTextColor = c.text2,
    )
    NavigationRail(containerColor = navBackground, header = {
        if (tab == Tab.AGENTS) FloatingActionButton({ model.newAgent() }, containerColor = c.accent, contentColor = c.onAccent) {
            Icon(Icons.Filled.Add, "New agent")
        }
    }) {
        Spacer(Modifier.height(8.dp))
        NavigationRailItem(tab == Tab.INBOX, { model.tab.value = Tab.INBOX }, { InboxIcon(count) }, label = { Text("Inbox") }, colors = colors)
        NavigationRailItem(tab == Tab.AGENTS, { model.tab.value = Tab.AGENTS }, { AgentsIcon() }, label = { Text("Agents") }, colors = colors)
        NavigationRailItem(tab == Tab.SHOWCASE, { model.tab.value = Tab.SHOWCASE }, { ShowcaseIcon(newPages) }, label = { Text(SavedPage.COLLECTION, maxLines = 1) }, colors = colors)
        NavigationRailItem(tab == Tab.SETTINGS, { model.tab.value = Tab.SETTINGS }, { Icon(Icons.Filled.Settings, null) }, label = { Text("Settings") }, colors = colors)
    }
}

/** Phone-sized windows: the tab's screen over a bottom bar. */
@Composable
private fun Tabs(model: AppModel, tab: Tab, body: @Composable () -> Unit) {
    val c = JC.c
    val links by model.links.collectAsState()
    val count = inboxTotal(links)
    val newPages = hasNewShowcase(model, links)
    Scaffold(
        containerColor = c.bg,
        floatingActionButton = {
            if (tab == Tab.AGENTS) {
                ExtendedFloatingActionButton(
                    text = { Text("New agent") },
                    icon = { Icon(Icons.Filled.Add, null) },
                    onClick = { model.newAgent() },
                    containerColor = c.accent, contentColor = c.onAccent,
                )
            }
        },
        bottomBar = {
            NavigationBar(containerColor = navBackground) {
                val colors = NavigationBarItemDefaults.colors(
                    selectedIconColor = c.accent, selectedTextColor = c.accent, indicatorColor = c.accent.copy(alpha = 0.14f),
                    unselectedIconColor = c.text2, unselectedTextColor = c.text2,
                )
                NavigationBarItem(tab == Tab.INBOX, { model.tab.value = Tab.INBOX }, { InboxIcon(count) }, label = { Text("Inbox") }, colors = colors)
                NavigationBarItem(tab == Tab.AGENTS, { model.tab.value = Tab.AGENTS }, { AgentsIcon() }, label = { Text("Agents") }, colors = colors)
                NavigationBarItem(tab == Tab.SHOWCASE, { model.tab.value = Tab.SHOWCASE }, { ShowcaseIcon(newPages) }, label = { Text(SavedPage.COLLECTION, maxLines = 1) }, colors = colors)
                NavigationBarItem(tab == Tab.SETTINGS, { model.tab.value = Tab.SETTINGS }, { Icon(Icons.Filled.Settings, null) }, label = { Text("Settings") }, colors = colors)
            }
        },
    ) { inner ->
        Box(Modifier.padding(inner)) { body() }
    }
}

@Composable
private fun Banner(model: AppModel, modifier: Modifier) {
    val text by model.banner.collectAsState()
    AnimatedVisibility(text != null, modifier.safeDrawingPadding().padding(top = 8.dp, start = 20.dp, end = 20.dp),
        enter = slideInVertically() + fadeIn(), exit = slideOutVertically() + fadeOut()) {
        Text(text ?: "", Modifier.clip(RoundedCornerShape(QI.Metric.radiusPill)).background(JC.qi.panel)
            .padding(horizontal = 16.dp, vertical = 10.dp), color = JC.c.text, fontSize = 14.sp, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center)
    }
}
