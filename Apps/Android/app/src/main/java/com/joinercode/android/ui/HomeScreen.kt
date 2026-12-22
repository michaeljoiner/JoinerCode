package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.heightIn
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.R
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Session
import com.joinercode.android.store.StoreState

/**
 * One computer's agents. `showTitle` false: the computer pages draw their own header above (two or more
 * computers); with one computer the screen is as it always was.
 */
@Composable
fun HomeScreen(model: AppModel, link: MacLink, showTitle: Boolean = true) {
    val state by link.store.state.collectAsState()
    val computer by link.computer.collectAsState()
    val c = JC.c
    val readOnly by link.transport.readOnly.collectAsState()
    LoadTournaments(link, state)
    var query by rememberSaveable { mutableStateOf("") }
    var folded by remember { mutableStateOf(setOf<String>()) }
    var showHistory by remember { mutableStateOf(setOf<String>()) }
    val searching = query.isNotBlank()

    fun matches(s: Session): Boolean {
        val q = query.trim().lowercase()
        if (q.isEmpty()) return true
        return listOf(s.title, s.displayTitle, state.project(s.projectID)?.name ?: "", s.activity ?: "", state.harness(s.harnessID)?.displayName ?: "")
            .any { it.lowercase().contains(q) }
    }

    // Agents that need you stay under their project; the Inbox holds their cards and the row carries the dot.
    val groups = AgentsList.groups(state, searching, ::matches)

    LazyColumn(Modifier.fillMaxSize(), contentPadding = androidx.compose.foundation.layout.PaddingValues(bottom = 96.dp)) {
        if (showTitle) item { ScreenTitle("Agents") }
        item {
            OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                placeholder = { Text("Search agents and projects", color = c.text2) }, singleLine = true,
                leadingIcon = { Icon(Icons.Filled.Search, null, tint = c.text2) }, shape = RoundedCornerShape(QI.Metric.radiusButton),
                colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = c.line, focusedBorderColor = c.accent,
                    unfocusedContainerColor = c.surface, focusedContainerColor = c.surface))
        }
        item { ConnectionLine(model, link, onlyWhenDown = true) }
        tournamentItems(model, link, state, readOnly)
        for (g in groups) {
            val p = g.project
            val isFolded = !searching && p.id in folded
            item(key = "h:" + p.id) {
                ProjectHeader(model, link, state, g, isFolded, enabled = !searching) {
                    folded = if (p.id in folded) folded - p.id else folded + p.id
                }
            }
            if (!isFolded) {
                items(g.live, key = { it.id }) { s -> SessionRow(model, link, state, s) }
                if (g.history.isNotEmpty()) {
                    val open = searching || p.id in showHistory
                    item(key = "e:" + p.id) {
                        HistoryRow(g.history.size, open) { showHistory = if (p.id in showHistory) showHistory - p.id else showHistory + p.id }
                    }
                    if (open) items(g.history, key = { it.id }) { s -> SessionRow(model, link, state, s, ended = true) }
                }
            }
        }
        if (groups.all { it.isEmpty }) {
            item {
                Column(Modifier.fillMaxWidth().padding(top = 80.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(if (searching) "No matches" else if (state.hasSnapshot) "No agents yet" else "Connecting to ${computer.name}",
                        color = c.text, style = QI.Typo.rowStrong)
                    Text(if (searching) "Try another search." else if (state.hasSnapshot) "Tap New agent to start one." else "",
                        color = c.text2, style = QI.Typo.secondary, modifier = Modifier.padding(top = 6.dp))
                }
            }
        }
    }
}

/** Tile, name, then the needs-you badge, or the number working while folded. Tap folds; "+" starts an agent. */
@Composable
private fun ProjectHeader(model: AppModel, link: MacLink, state: StoreState, g: AgentsList.Group, folded: Boolean, enabled: Boolean, toggle: () -> Unit) {
    val c = JC.c
    val q = JC.qi
    val p = g.project
    val needing = AgentsList.needing(state, g)
    val working = AgentsList.working(g)
    Row(Modifier.fillMaxWidth().heightIn(min = QI.Metric.rowHeight).clickable(enabled = enabled, onClick = toggle)
        .padding(start = 16.dp, end = 12.dp, top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        ProjectTile(p)
        Spacer(Modifier.width(QI.Metric.space3))
        // One share of the row for both, so the badge and "+" line up from project to project.
        Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
            Text(p.name, Modifier.weight(1f, fill = false), color = c.text, style = QI.Typo.rowStrong, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(if (folded) Icons.AutoMirrored.Filled.KeyboardArrowRight else Icons.Filled.KeyboardArrowDown,
                if (folded) "Unfold" else "Fold", Modifier.padding(start = 2.dp).size(18.dp), tint = c.text2)
        }
        when {
            needing > 0 -> Text("$needing", Modifier.clip(RoundedCornerShape(QI.Metric.radiusPill)).background(q.attention)
                .padding(horizontal = 7.dp, vertical = 1.dp), color = q.onAttention, style = QI.Typo.badge)
            folded && working > 0 -> Text("$working working", color = c.text2, style = QI.Typo.secondary)
        }
        ProjectMenu(model, link, state, p.id)
    }
}

/** The project's icon: its color and first letter, on a 22 dp tile. */
@Composable
private fun ProjectTile(p: Project) {
    val tint = hexColor(p.colorHex)
    Box(Modifier.size(QI.Metric.tile).clip(RoundedCornerShape(QI.Metric.radiusTile)).background(tint), contentAlignment = Alignment.Center) {
        Text(p.name.take(1).uppercase(), color = JC.qi.onAccent, style = QI.Typo.badge)
    }
}

/** The last row of a project with ended agents: History and its count. Expands the ended rows in place. */
@Composable
private fun HistoryRow(count: Int, open: Boolean, toggle: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clickable(onClick = toggle).padding(start = 20.dp, end = 20.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Icon(if (open) Icons.Filled.KeyboardArrowDown else Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(18.dp), tint = c.text2)
        Spacer(Modifier.width(QI.Metric.space2))
        Icon(painterResource(R.drawable.ic_history), null, Modifier.size(QI.Metric.glyph), tint = c.text2)
        Spacer(Modifier.width(QI.Metric.space2))
        Text("History", Modifier.weight(1f), color = c.text2, style = QI.Typo.row)
        Text("$count", color = c.text2, style = QI.Typo.secondary)
    }
    HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 20.dp))
}

/** A project's own start actions: New agent, and New coordinator while it has none. */
@Composable
private fun ProjectMenu(model: AppModel, link: MacLink, state: StoreState, projectID: String) {
    var open by remember { mutableStateOf(false) }
    androidx.compose.foundation.layout.Box {
        androidx.compose.material3.IconButton({ open = true }, Modifier.padding(start = 4.dp).size(32.dp)) {
            Icon(androidx.compose.material.icons.Icons.Filled.Add, "New agent in this project", tint = JC.c.text2)
        }
        androidx.compose.material3.DropdownMenu(open, { open = false }) {
            androidx.compose.material3.DropdownMenuItem({ Text("New agent") }, { open = false; model.openFromList(Route.NewAgent(link.id, projectID)) })
            val coordinator = state.coordinator(projectID)
            if (coordinator == null) {
                androidx.compose.material3.DropdownMenuItem({ Text("New coordinator") }, { open = false; model.openFromList(Route.NewAgent(link.id, projectID, coordinator = true)) })
            } else {
                androidx.compose.material3.DropdownMenuItem({ Text("Open coordinator") }, { open = false; model.openFromList(Route.Agent(link.id, coordinator.id)) })
            }
        }
    }
}

/**
 * One agent: its glyph (the coordinator's compass, or the harness mark), title, one line of what it is doing,
 * "+N" while subagents run, and exactly one status mark. No state word. Done, parked and ended rows fade.
 */
@Composable
fun SessionRow(model: AppModel, link: MacLink, state: StoreState, s: Session, ended: Boolean = false) {
    val c = JC.c
    val q = JC.qi
    val harness = state.harness(s.harnessID)
    val failed = state.failureFor(s.id) != null
    val mark = StatusMarks.of(s, failed)
    val faded = ended || StatusMarks.faded(mark)
    val running = AgentsList.runningSubagents(state, s.id)
    Row(Modifier.fillMaxWidth().heightIn(min = QI.Metric.rowHeight).alpha(if (faded) QI.Metric.doneAlpha else 1f)
        .clickable { model.openFromList(Route.Agent(link.id, s.id)) }.padding(start = 20.dp, end = 16.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        if (s.isCoordinator) {
            Box(Modifier.size(28.dp), contentAlignment = Alignment.Center) {
                Icon(painterResource(R.drawable.ic_explore), "Coordinator", Modifier.size(QI.Metric.glyph), tint = q.coordinator)
            }
        } else HarnessMark(harness?.colorHex, harness?.displayName ?: s.harnessID)
        Spacer(Modifier.width(QI.Metric.space3))
        Column(Modifier.weight(1f)) {
            Text(s.displayTitle.ifBlank { harness?.displayName ?: s.harnessID }, color = c.text,
                style = QI.Typo.row, maxLines = 1, overflow = TextOverflow.Ellipsis)
            val sub = state.failureFor(s.id)?.title?.takeIf { it.isNotBlank() }
                ?: state.attentionFor(s.id)?.title?.takeIf { it.isNotBlank() }
                ?: listOf(s.activity, s.lastMessage).firstOrNull { !it.isNullOrBlank() }?.trim()
            if (sub != null) Text(sub, color = c.text2, style = QI.Typo.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (running > 0) {
            Text("+$running", Modifier.clip(RoundedCornerShape(QI.Metric.radiusPill))
                .clickable { model.openFromList(Route.SubagentFeed(link.id, s.id, "", "")) }
                .padding(horizontal = 6.dp, vertical = 4.dp)
                .semantics { contentDescription = "$running subagents running" },
                color = c.text2, style = QI.Typo.chip)
        }
        Spacer(Modifier.width(QI.Metric.space2))
        StatusMarkView(mark, StatusMarks.description(mark, s))
    }
    HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 60.dp))
}

/** Only when something is wrong (on Home), or always (in Settings). */
@Composable
fun ConnectionLine(model: AppModel, link: MacLink, onlyWhenDown: Boolean) {
    val c = JC.c
    val connected by link.transport.connected.collectAsState()
    val notPaired by link.transport.notPaired.collectAsState()
    val rtt by link.transport.rttMs.collectAsState()
    val lastSeen by link.lastSeen.collectAsState()
    val computer by link.computer.collectAsState()
    val name = computer.name
    val kind = if (computer.platform == com.joinercode.android.app.Platform.MAC) "Mac" else "computer"
    if (connected && onlyWhenDown) return
    Column(Modifier.fillMaxWidth().clickable { model.reconnect(link) }.padding(horizontal = 20.dp, vertical = 10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Dot(if (connected) c.text2 else c.red)
            Text(
                when {
                    connected -> "$name connected over Tailscale" + (rtt?.let { ", $it ms" } ?: "")
                    notPaired -> "$name no longer knows this phone"
                    else -> "$name unreachable"
                },
                color = if (connected) c.text2 else c.text, fontSize = 15.sp, fontWeight = if (connected) FontWeight.Normal else FontWeight.SemiBold,
            )
        }
        if (!connected) {
            Text(
                when {
                    notPaired -> "Forget it in Settings, then pair again from the $kind."
                    !model.hasVpn() -> "Tailscale isn't connected on this phone. Turn it on, signed in with the same account as the $kind."
                    lastSeen != null -> "Last seen ${relative(lastSeen!!)}. Check that the $kind is on and Tailscale runs on this phone. Tap to retry."
                    else -> "Connecting. Tailscale must be on here and signed in to the $kind's tailnet."
                },
                color = c.text2, fontSize = 13.sp, modifier = Modifier.padding(top = 4.dp, start = 16.dp),
            )
        }
    }
}

@Composable
fun ScreenTitle(text: String, subtitle: String? = null) {
    Column(Modifier.padding(start = 20.dp, top = 12.dp, bottom = 8.dp)) {
        Text(text, color = JC.c.text, fontSize = 24.sp, fontWeight = FontWeight.SemiBold)
        if (subtitle != null) Text(subtitle, color = JC.c.text2, style = QI.Typo.secondary)
    }
}
