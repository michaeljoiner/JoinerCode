package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.app.Route
import com.joinercode.android.protocol.HostPath
import com.joinercode.android.protocol.Account
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.FolderEntry
import com.joinercode.android.protocol.FolderListing
import com.joinercode.android.protocol.NewSessionRequest
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.protocol.SubscriptionPolicy
import com.joinercode.android.store.StoreState
import kotlinx.coroutines.launch

private const val GENERAL_CHOICE = "General (no project)"
private const val GENERAL_DETAIL = "For one-off jobs like tidying a drive"

/** The project's running coordinator, if it has one (ClientStore.coordinator(in:)). */
fun StoreState.coordinator(projectID: String) =
    sessions.firstOrNull { it.projectID == projectID && it.isCoordinator && it.sessionState != SessionState.EXITED }

/**
 * Start an agent or a coordinator (NewAgentView.swift on iPhone, NewAgentLauncher.swift on the Mac).
 * Agent: project, harness and account, model and effort, Git worktree, prompt; sends `newSession` as the
 * iPhone does. Coordinator: Claude Code only, one per project, no worktree; sent as the Mac sends it.
 */
@Composable
fun NewAgentScreen(model: AppModel, link: MacLink, route: Route.NewAgent) {
    val state by link.store.state.collectAsState()
    val links by model.links.collectAsState()
    val computer by link.computer.collectAsState()
    val c = JC.c
    val scope = rememberCoroutineScope()
    var coordinator by rememberSaveable { mutableStateOf(route.coordinator) }
    var projectID by rememberSaveable { mutableStateOf(route.projectID) }
    var harnessID by rememberSaveable { mutableStateOf<String?>(null) }
    var accountID by rememberSaveable { mutableStateOf<String?>(null) }
    // Null follows the project: its own worktree when another agent is live there, the coordinator
    // included (it merges into the main folder), as on the Mac.
    var worktreeChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val worktree = worktreeChoice ?: projectID?.let { id -> state.sessionsIn(id).any { it.sessionState != SessionState.EXITED } } ?: false
    var prompt by rememberSaveable { mutableStateOf("") }
    var starting by remember { mutableStateOf(false) }
    var tournament by remember { mutableStateOf(false) }
    // Where, harness and account fold into one summary row; Options start closed (5.4, 5.5).
    var choosing by rememberSaveable { mutableStateOf(false) }
    var showOptions by rememberSaveable { mutableStateOf(false) }
    val readOnly by link.transport.readOnly.collectAsState()
    var choices by remember { mutableStateOf(mapOf<String, Pair<String?, String?>>()) }
    val added by model.addedProject.collectAsState()
    LaunchedEffect(added) { added?.let { projectID = it; accountID = null; model.addedProject.value = null } }

    val projects = Project.sidebarOrder(state.projects.filter { it.id != "joinercode-scratch" })
    // General (no project) is the first choice. The Mac makes it on the first agent that names it, so it may not be in the list yet.
    val general = projectID == Project.GENERAL_ID || (projectID == null && projects.isEmpty() && !coordinator)
    val project = if (general) state.project(Project.GENERAL_ID) ?: Project(Project.GENERAL_ID, Project.GENERAL_NAME)
        else state.project(projectID ?: "") ?: projects.firstOrNull()
    val installed = state.harnesses.filter { it.installed }
    val harness = if (coordinator) state.harness("claude")?.takeIf { it.installed } else installed.firstOrNull { it.id == harnessID } ?: installed.firstOrNull()
    val accounts = state.accounts.filter { it.harnessID == harness?.id }
    val existingCoordinator = if (general) null else project?.let { state.coordinator(it.id) }
    val blocked = when {
        !coordinator -> null
        state.harness("claude")?.installed != true -> "Needs Claude Code installed on ${computer.name}."
        existingCoordinator != null -> "This project already has a coordinator."
        else -> null
    }
    val account = accountID ?: project?.defaultAccounts?.get(harness?.id ?: "")
    val accountProblem = accounts.firstOrNull { it.id == account }?.let { a -> harness?.let { SubscriptionPolicy.refusal(a, it.id) } }
    fun choice(h: String) = choices[h] ?: model.modelChoice(h, coordinator)

    fun start() {
        val p = project ?: return
        val h = harness ?: return
        starting = true
        val text = prompt.trim()
        val (m, e) = choice(h.id)
        model.saveModelChoice(h.id, coordinator, m, e)
        val modelID = if (h.models.isNullOrEmpty()) null else m
        val effort = if (h.effortLevels.isNullOrEmpty()) null else e
        val request = if (coordinator)
            NewSessionRequest(p.id, "claude", accountID = account, title = "Coordinator", initialPrompt = text.ifEmpty { null },
                useWorktree = false, role = "coordinator", model = modelID, effort = effort)
        else
            NewSessionRequest(p.id, h.id, accountID = account, initialPrompt = text.ifEmpty { null }, tools = p.defaultTools,
                useWorktree = worktree && !general, model = modelID, effort = effort)
        scope.launch {
            val id = model.startSession(link, request)
            starting = false
            // Opens the new conversation in place of the form; the feed opens at its latest message.
            if (id != null) model.replaceTop(Route.Agent(link.id, id))
        }
    }

    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding().imePadding()) {
        TopBar(model, if (coordinator) "New coordinator" else "New agent", null) {}
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            // General has no coordinator: its agents are one-off jobs.
            if (!general) Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                KindCard("Agent", "Works on a task in this project", !coordinator, Modifier.weight(1f)) { coordinator = false; accountID = null }
                KindCard("Coordinator", "Plans the work and starts agents", coordinator, Modifier.weight(1f)) { coordinator = true; accountID = null }
            }

            val summary = listOfNotNull(if (general) GENERAL_CHOICE else project?.name, harness?.displayName,
                state.accounts.firstOrNull { it.id == account && it.harnessID == harness?.id }?.label).joinToString(" · ")
            Disclosure(summary.ifBlank { "Choose where it runs" }, choosing) { choosing = !choosing }
            if (choosing) {
                SectionLabel("Where", modifier = Modifier.padding(top = 8.dp))
                // Two or more computers: the form starts on the page it came from and can move to another.
                if (links.size > 1) {
                    Picker(computer.name, links.map { it.id to it.computer.value.name }) { id ->
                        if (id != link.id) { model.select(id); model.replaceTop(Route.NewAgent(id, coordinator = coordinator)) }
                    }
                }
                val projectChoices = (if (coordinator) emptyList() else listOf(Project.GENERAL_ID to GENERAL_CHOICE)) + projects.map { it.id to it.name }
                Picker(if (general) GENERAL_CHOICE else project?.name ?: "No projects yet", projectChoices, details = mapOf(Project.GENERAL_ID to GENERAL_DETAIL)) {
                    projectID = it; accountID = null
                    if (it == Project.GENERAL_ID) coordinator = false
                }
                if (general) Text(GENERAL_DETAIL, color = c.text2, fontSize = 13.sp)
                TextButton({ model.open(Route.AddProject(link.id)) }) { Text("Add a project…", color = c.accent) }

                SectionLabel(if (coordinator) "Harness" else "Harness and account", modifier = Modifier.padding(top = 4.dp))
                if (coordinator) {
                    Text("The coordinator runs on Claude Code.", color = c.text2, fontSize = 14.sp)
                } else {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        installed.forEach { h ->
                            val on = h.id == harness?.id
                            Column(Modifier.widthIn(min = 92.dp).clip(RoundedCornerShape(14.dp))
                                .border(if (on) 2.dp else 1.dp, if (on) c.accent else c.line, RoundedCornerShape(14.dp))
                                .clickable { harnessID = h.id; accountID = null }.padding(10.dp),
                                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                HarnessMark(h.colorHex, h.displayName)
                                Text(h.displayName, color = c.text, fontSize = 12.sp, maxLines = 1)
                            }
                        }
                    }
                    if (installed.isEmpty()) Text("No harness is installed on ${computer.name}.", color = c.text2, fontSize = 14.sp)
                }
                if (harness?.supportsAccounts == true && accounts.isNotEmpty()) {
                    accounts.forEach { a -> AccountRow(a, harness.id, a.id == account) { accountID = a.id } }
                }
            }

            SectionLabel("Prompt", modifier = Modifier.padding(top = 4.dp))
            val dictation = rememberDictation({ prompt }, { prompt = it })
            OutlinedTextField(prompt, { prompt = it }, Modifier.fillMaxWidth().heightIn(min = 120.dp),
                placeholder = { Text(if (coordinator) "What should the project get done?" else "What should it do?", color = c.text2) },
                shape = RoundedCornerShape(QI.Metric.radiusComposer),
                colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = c.line, focusedBorderColor = c.accent,
                    unfocusedContainerColor = c.surface, focusedContainerColor = c.surface))
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                MicButton(dictation)
                dictation.notice?.let { Text(it, Modifier.padding(start = 10.dp), color = c.text2, fontSize = 13.sp) }
            }

            val h = harness
            val canCompare = !coordinator && !general && project != null && installed.size > 1 && !readOnly &&
                state.supports(com.joinercode.android.protocol.DaemonFeature.CHAT_DRIVERS_V2, evidence = state.seesChatDrivers)
            val hasOptions = h != null && (!h.models.isNullOrEmpty() || !h.effortLevels.isNullOrEmpty() || (!coordinator && !general))
            if (hasOptions || canCompare) Disclosure("Options", showOptions) { showOptions = !showOptions }
            if (showOptions && canCompare) {
                TextButton({ tournament = true }, Modifier.fillMaxWidth(), enabled = prompt.isNotBlank()) { Text("Compare agents (Best of N)…", color = c.accent) }
            }
            if (showOptions && h != null && hasOptions) {
                val (m, e) = choice(h.id)
                h.models?.takeIf { it.isNotEmpty() }?.let { models ->
                    LabeledPicker("Model", models.firstOrNull { it.id == m }?.label ?: m ?: "Default",
                        listOf<Pair<String?, String>>(null to "Default") + models.map { it.id to it.label }) { choices = choices + (h.id to (it to e)) }
                }
                h.effortLevels?.takeIf { it.isNotEmpty() }?.let { levels ->
                    LabeledPicker("Effort", e?.replaceFirstChar { it.uppercase() } ?: "Default",
                        listOf<Pair<String?, String>>(null to "Default") + levels.map { it to it.replaceFirstChar { ch -> ch.uppercase() } }) { choices = choices + (h.id to (m to it)) }
                }
                if (!coordinator && !general) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("Git worktree", Modifier.weight(1f), color = c.text, fontSize = 16.sp)
                        Switch(worktree, { worktreeChoice = it }, colors = SwitchDefaults.colors(checkedTrackColor = c.accent, checkedThumbColor = c.onAccent))
                    }
                }
            }

            (blocked ?: accountProblem)?.let { Text(it, color = c.text, fontSize = 14.sp) }
            if (existingCoordinator != null && coordinator) {
                TextButton({ model.replaceTop(Route.Agent(link.id, existingCoordinator.id)) }) { Text("Go to it", color = c.accent) }
            }
            Spacer(Modifier.heightIn(min = 8.dp))
        }
        Column(Modifier.navigationBarsPadding().padding(horizontal = 20.dp, vertical = 8.dp)) {
            PrimaryButton(if (starting) "Starting…" else if (coordinator) "Start coordinator" else "Start agent", Modifier.fillMaxWidth(),
                enabled = !starting && project != null && harness != null && blocked == null && accountProblem == null) { start() }
        }
    }
    if (tournament && project != null) TournamentStartSheet(model, link, project.id, prompt.trim()) { tournament = false }
}

/** A row that opens and closes what follows it. */
@Composable
private fun Disclosure(text: String, open: Boolean, toggle: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(QI.Metric.radiusButton)).background(c.surface).clickable(onClick = toggle)
        .heightIn(min = QI.Metric.buttonHeight).padding(horizontal = 14.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), color = c.text, style = QI.Typo.row, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Icon(if (open) Icons.Filled.KeyboardArrowUp else Icons.Filled.KeyboardArrowDown, if (open) "Close" else "Open", tint = c.text2)
    }
}

@Composable
private fun KindCard(title: String, detail: String, on: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val c = JC.c
    Column(modifier.clip(RoundedCornerShape(14.dp)).border(if (on) 2.dp else 1.dp, if (on) c.accent else c.line, RoundedCornerShape(14.dp))
        .clickable(onClick = onClick).padding(12.dp)) {
        Text(title, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
        Text(detail, color = c.text2, fontSize = 13.sp)
    }
}

@Composable
private fun AccountRow(a: Account, harness: String, selected: Boolean, onClick: () -> Unit) {
    val c = JC.c
    val why = SubscriptionPolicy.refusal(a, harness)
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(enabled = why == null, onClick = onClick).padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(a.label, color = if (why == null) c.text else c.text2, fontSize = 16.sp)
            Text("${SubscriptionPolicy.providerName(a)} · ${SubscriptionPolicy.authName(a)}", color = c.text2, fontSize = 13.sp)
            Text(why ?: usageText(a), color = c.text2, fontSize = 13.sp)
        }
        if (selected) Icon(Icons.Filled.Check, "Selected", tint = c.accent)
    }
}

private fun usageText(a: Account): String {
    val u = a.usage ?: return "Usage unknown"
    val f = u.fraction ?: return "Usage unknown"
    if (f >= 1) return "Limit reached" + (u.resetsAt?.let { ", resets ${timeText(it)}" } ?: "")
    return "${Math.round(f * 100)}% of ${u.windowLabel} used"
}

@Composable
private fun Picker(current: String, options: List<Pair<String, String>>, details: Map<String, String> = emptyMap(), pick: (String) -> Unit) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).clickable(enabled = options.isNotEmpty()) { open = true }
            .padding(horizontal = 14.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(current, Modifier.weight(1f), color = c.text, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text("Change", color = c.accent, fontSize = 14.sp)
        }
        DropdownMenu(open, { open = false }) {
            options.forEach { (id, name) ->
                DropdownMenuItem({
                    Column {
                        Text(name)
                        details[id]?.let { Text(it, color = JC.c.text2, fontSize = 12.sp) }
                    }
                }, { open = false; pick(id) })
            }
        }
    }
}

@Composable
private fun LabeledPicker(label: String, current: String, options: List<Pair<String?, String>>, pick: (String?) -> Unit) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().clickable { open = true }.padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(label, Modifier.weight(1f), color = c.text, fontSize = 16.sp)
            Text(current, color = c.text2, fontSize = 15.sp)
        }
        DropdownMenu(open, { open = false }) {
            options.forEach { (id, name) -> DropdownMenuItem({ Text(name) }, { open = false; pick(id) }) }
        }
    }
}

/**
 * Add a project from the phone (AddProjectView.swift): browse the computer's folders inside its home folder
 * and add one, or make a new folder for a new project. The computer does the work (`listFolders`, `addProject`).
 */
@Composable
fun AddProjectScreen(model: AppModel, link: MacLink) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    val scope = rememberCoroutineScope()
    var stack by remember { mutableStateOf(listOf<String?>(null)) }
    val path = stack.last()
    var listing by remember { mutableStateOf<FolderListing?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var working by remember { mutableStateOf(false) }
    var naming by remember { mutableStateOf(false) }
    LaunchedEffect(path) {
        listing = null
        runCatching { link.store.request(Command.ListFolders(path), FolderListing.serializer(), 15_000) }
            .onSuccess { listing = it; problem = null }.onFailure { problem = it.message ?: "Couldn't list folders." }
    }
    androidx.activity.compose.BackHandler(enabled = stack.size > 1) { stack = stack.dropLast(1) }

    fun add(p: String, create: Boolean) {
        working = true; problem = null
        scope.launch {
            runCatching { link.store.request(Command.AddProject(p, create), Project.serializer(), 20_000) }
                .onSuccess { project ->
                    // Back to the start form underneath, or into a new one, on the added project.
                    if (model.routes.value.dropLast(1).lastOrNull() is Route.NewAgent) { model.addedProject.value = project.id; model.back() }
                    else model.replaceTop(Route.NewAgent(link.id, project.id))
                }
                .onFailure { problem = it.message ?: "Couldn't add the project." }
            working = false
        }
    }

    val l = listing
    val here = l?.path
    val title = if (path == null) "Add project" else if (l != null && l.parent == null) "Home" else HostPath.name(path)
    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        TopBar(model, title, path) {}
        LazyColumn(Modifier.weight(1f).navigationBarsPadding()) {
            problem?.let { item { Text(it, Modifier.padding(20.dp), color = c.red, fontSize = 14.sp) } }
            if (l == null && problem == null) item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) } }
            if (l != null) {
                if (path == null) {
                    item { SectionLabel("Start in", modifier = Modifier.padding(start = 20.dp, top = 8.dp, bottom = 4.dp)) }
                    items(l.shortcuts, key = { it.path }) { e -> FolderRow(e) { stack = stack + e.path } }
                } else if (here != null) {
                    val existing = state.projects.firstOrNull { HostPath.same(it.rootPath, here) }
                    item {
                        Column(Modifier.padding(horizontal = 8.dp)) {
                            when {
                                existing != null -> Text("Already a project: ${existing.name}", Modifier.padding(12.dp), color = c.text2)
                                l.parent != null -> TextButton({ add(here, false) }, enabled = !working) {
                                    Text("Add “$title” as a project", color = c.accent, fontWeight = FontWeight.SemiBold, fontSize = 16.sp)
                                }
                            }
                            TextButton({ naming = true }, enabled = !working) { Text("New folder here…", color = c.accent, fontSize = 16.sp) }
                        }
                    }
                    item { SectionLabel("Folders", modifier = Modifier.padding(start = 20.dp, top = 8.dp, bottom = 4.dp)) }
                    if (l.folders.isEmpty()) item { Text("No folders in here.", Modifier.padding(20.dp), color = c.text2) }
                    items(l.folders, key = { it.path }) { e -> FolderRow(e) { stack = stack + e.path } }
                }
            }
        }
    }
    if (naming) {
        var name by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { naming = false },
            title = { Text("New project folder") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Creates the folder on the computer and adds it as a project.")
                    OutlinedTextField(name, { name = it }, singleLine = true, label = { Text("Name") })
                }
            },
            confirmButton = {
                TextButton({ naming = false; val n = name.trim(); if (n.isNotEmpty() && here != null) add(HostPath.join(here, n, state.host?.os), true) }) { Text("Create") }
            },
            dismissButton = { TextButton({ naming = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun FolderRow(e: FolderEntry, onClick: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 20.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(e.name, color = c.text, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            kindLabel(e.kind)?.let { Text(it, color = c.text2, fontSize = 12.sp) }
        }
        if (e.projectID != null) Text("Project", color = c.accent, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.width(4.dp))
    }
    HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 20.dp))
}

private fun kindLabel(k: String?): String? = when (k) {
    "ios" -> "Apple app"
    "android" -> "Android app"
    "ios+android" -> "iOS and Android"
    "web" -> "Web"
    "mac" -> "Swift package"
    "mixed" -> "App and web"
    else -> null
}
