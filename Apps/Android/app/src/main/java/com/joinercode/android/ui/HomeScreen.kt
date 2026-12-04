package com.joinercode.android.ui

import androidx.compose.foundation.clickable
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
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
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
import com.joinercode.android.app.Sheet
import com.joinercode.android.protocol.Attention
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
    var query by rememberSaveable { mutableStateOf("") }
    var folded by remember { mutableStateOf(setOf<String>()) }
    var showEnded by remember { mutableStateOf(setOf<String>()) }
    val searching = query.isNotBlank()

    fun matches(s: Session): Boolean {
        val q = query.trim().lowercase()
        if (q.isEmpty()) return true
        return listOf(s.title, state.project(s.projectID)?.name ?: "", s.activity ?: "", state.harness(s.harnessID)?.displayName ?: "")
            .any { it.lowercase().contains(q) }
    }

    val needs = state.needsYou.filter { matches(it.second) }
    val proposals = state.pendingProposals.filter { p -> !searching || p.title.lowercase().contains(query.trim().lowercase()) }
    val needing = state.needsYou.map { it.second.id }.toSet()
    val groups = Project.sidebarOrder(state.projects).mapNotNull { p ->
        val list = state.sessionsIn(p.id).filter { it.id !in needing && matches(it) }.sortedByDescending { it.updatedAt }
        // A project with no agents keeps its header while not searching, so its New agent action stays in reach.
        if (list.isEmpty() && (searching || p.id == "joinercode-scratch" || p.id == Project.GENERAL_ID)) null else Triple(p, list.filter { it.isRunning }, list.filter { !it.isRunning })
    }

    LazyColumn(Modifier.fillMaxSize(), contentPadding = androidx.compose.foundation.layout.PaddingValues(bottom = 96.dp)) {
        if (showTitle) item {
            Text("Agents", Modifier.padding(start = 20.dp, top = 12.dp, bottom = 8.dp), color = c.text, fontSize = 24.sp, fontWeight = FontWeight.SemiBold)
        }
        item {
            OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                placeholder = { Text("Search agents and projects", color = c.text2) }, singleLine = true,
                leadingIcon = { Icon(Icons.Filled.Search, null, tint = c.text2) }, shape = RoundedCornerShape(14.dp),
                colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = c.line, focusedBorderColor = c.accent,
                    unfocusedContainerColor = c.surface, focusedContainerColor = c.surface))
        }
        item { ConnectionLine(model, link, onlyWhenDown = true) }
        if (needs.isNotEmpty() || proposals.isNotEmpty()) {
            item { SectionLabel("Needs you", c.amber, Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp)) }
            items(proposals, key = { "p:" + it.id }) { p ->
                Column(Modifier.padding(horizontal = 20.dp, vertical = 8.dp)) { ProposalCard(model, link, p, compact = true) }
                HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 20.dp))
            }
            items(needs, key = { "a:" + it.first.id }) { (a, s) ->
                SessionRow(state, s, "${state.project(s.projectID)?.name ?: ""} · ${s.title}", a.title, a) { model.sheet.value = Sheet.Approval(link.id, a.id) }
            }
        }
        for ((p, active, ended) in groups) {
            val isFolded = !searching && p.id in folded
            item(key = "h:" + p.id) {
                Row(Modifier.fillMaxWidth().clickable(enabled = !searching) { folded = if (p.id in folded) folded - p.id else folded + p.id }
                    .padding(start = 16.dp, end = 20.dp, top = 18.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(if (isFolded) Icons.AutoMirrored.Filled.KeyboardArrowRight else Icons.Filled.KeyboardArrowDown, null, tint = c.text2)
                    SectionLabel(p.name)
                    Spacer(Modifier.weight(1f))
                    if (isFolded) Text(if (active.isNotEmpty()) "${active.size} active" else "${ended.size} ended", color = c.text2, fontSize = 13.sp)
                    ProjectMenu(model, link, state, p.id)
                }
            }
            if (!isFolded) {
                items(active, key = { it.id }) { s -> SessionRow(state, s, s.title, null, state.attentionFor(s.id)) { model.openFromList(Route.Agent(link.id, s.id)) } }
                if (ended.isNotEmpty()) {
                    val open = searching || p.id in showEnded
                    item(key = "e:" + p.id) {
                        TextButton({ showEnded = if (p.id in showEnded) showEnded - p.id else showEnded + p.id }, Modifier.padding(start = 8.dp)) {
                            Text("${ended.size} ended" + if (open) "" else "…", color = c.text2, fontSize = 13.sp)
                        }
                    }
                    if (open) items(ended, key = { it.id }) { s -> SessionRow(state, s, s.title, null, null) { model.openFromList(Route.Agent(link.id, s.id)) } }
                }
            }
        }
        if (needs.isEmpty() && proposals.isEmpty() && groups.all { it.second.isEmpty() && it.third.isEmpty() }) {
            item {
                Column(Modifier.fillMaxWidth().padding(top = 80.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(if (searching) "No matches" else if (state.hasSnapshot) "No agents yet" else "Connecting to ${computer.name}",
                        color = c.text, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                    Text(if (searching) "Try another search." else if (state.hasSnapshot) "Tap New agent to start one." else "",
                        color = c.text2, fontSize = 14.sp, modifier = Modifier.padding(top = 6.dp))
                }
            }
        }
    }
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

@Composable
fun SessionRow(state: StoreState, s: Session, title: String, subtitle: String?, attention: Attention?, onClick: () -> Unit) {
    val c = JC.c
    val harness = state.harness(s.harnessID)
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 20.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically) {
        HarnessMark(harness?.colorHex, harness?.displayName ?: s.harnessID)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(title, color = c.text, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                fontWeight = if (s.isCoordinator) FontWeight.SemiBold else FontWeight.Normal)
            val sub = subtitle ?: listOf(s.activity, s.lastMessage).firstOrNull { !it.isNullOrBlank() }?.trim()
            if (sub != null) Text(sub, color = if (attention != null) c.amber else c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Spacer(Modifier.width(8.dp))
        StateLabel(s)
    }
    HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 60.dp))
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
            Dot(if (connected) c.green else c.red)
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
fun ScreenTitle(text: String) {
    Text(text, Modifier.padding(start = 20.dp, top = 12.dp, bottom = 8.dp), color = JC.c.text, fontSize = 24.sp, fontWeight = FontWeight.SemiBold)
}
