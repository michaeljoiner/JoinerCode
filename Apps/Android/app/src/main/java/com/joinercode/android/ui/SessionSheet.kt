package com.joinercode.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.ModelName
import com.joinercode.android.protocol.Session
import com.joinercode.android.store.StoreState
import kotlinx.coroutines.launch

/**
 * The agent's Session sheet: Model, Effort and Permissions in one place ("..." > Session). A pick is sent at
 * once: the model and effort with `setSessionModel`, the mode with `setPermissionMode`.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SessionSheet(model: AppModel, link: MacLink, session: Session, state: StoreState, onDismiss: () -> Unit) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    val harness = state.harness(session.harnessID)
    val currentModel = session.model ?: session.metrics?.model
    val currentEffort = session.effort ?: session.metrics?.effort
    fun setModel(m: String?, e: String?) = scope.launch { model.run(link, Command.SetSessionModel(session.id, m, e)) }
    val modes = session.driverCapabilities?.permissionModes.orEmpty()
        .takeIf { state.supports(DaemonFeature.PERMISSION_MODES, evidence = true) }.orEmpty()
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = JC.qi.panel) {
        Column(Modifier.padding(bottom = 16.dp).navigationBarsPadding().verticalScroll(rememberScrollState())) {
            Text("Session", Modifier.padding(horizontal = 20.dp, vertical = 8.dp), color = c.text, style = QI.Typo.rowStrong)
            harness?.models?.takeIf { it.isNotEmpty() }?.let { models ->
                SectionLabel("Model", modifier = Modifier.padding(start = 20.dp, top = 12.dp, bottom = 4.dp))
                Choice("Default", currentModel == null) { setModel(null, currentEffort) }
                models.forEach { m -> Choice(m.label.ifBlank { ModelName.display(m.id) }, currentModel == m.id) { setModel(m.id, currentEffort) } }
            }
            harness?.effortLevels?.takeIf { it.isNotEmpty() }?.let { levels ->
                SectionLabel("Effort", modifier = Modifier.padding(start = 20.dp, top = 12.dp, bottom = 4.dp))
                Choice("Default", currentEffort == null) { setModel(currentModel, null) }
                levels.forEach { e -> Choice(e.replaceFirstChar { it.uppercase() }, currentEffort == e) { setModel(currentModel, e) } }
            }
            if (modes.isNotEmpty()) {
                SectionLabel("Permissions", modifier = Modifier.padding(start = 20.dp, top = 12.dp, bottom = 4.dp))
                modes.forEach { m ->
                    Choice(permissionModeLabel(m), m == session.permissionMode) {
                        if (m != session.permissionMode) scope.launch { model.run(link, Command.SetPermissionMode(session.id, m)) }
                    }
                }
            }
            if (session.chatMode != true) {
                Text("A change reaches an agent in the terminal when it next starts.", Modifier.padding(horizontal = 20.dp, vertical = 12.dp),
                    color = c.text2, style = QI.Typo.secondary)
            }
        }
    }
}

@Composable
private fun Choice(label: String, on: Boolean, pick: () -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().heightIn(min = QI.Metric.buttonHeight).clickable(onClick = pick).padding(horizontal = 20.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), color = c.text, style = QI.Typo.row)
        if (on) Icon(Icons.Filled.Check, "Selected", tint = c.accent)
    }
}

/** What the status chip stands for, one row each: worktree, branch, changes, pull request, context, cost, model. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun StatusSheet(session: Session, onDismiss: () -> Unit) {
    val c = JC.c
    val uri = LocalUriHandler.current
    val rows = buildList<Triple<String, String, (() -> Unit)?>> {
        session.worktree?.let { w ->
            if (w.path.isNotBlank()) add(Triple("Worktree", abbreviatePath(w.path), null))
            if (w.branch.isNotBlank()) add(Triple("Branch", w.branch, null))
        }
        session.changes?.takeIf { it.filesChanged > 0 || it.insertions > 0 || it.deletions > 0 }?.let {
            add(Triple("Changes", "${it.filesChanged} files, +${it.insertions} -${it.deletions}", null))
        }
        session.pr?.takeIf { it.number > 0 }?.let { pr ->
            val checks = if (pr.checksTotal > 0) ", checks ${pr.checksPassed} of ${pr.checksTotal}" else ""
            add(Triple("Pull request", "#${pr.number}, ${pr.state}$checks", pr.url.takeIf { it.isNotBlank() }?.let { u -> { runCatching { uri.openUri(u) }; Unit } }))
        }
        session.metrics?.contextPercent?.let { add(Triple("Context", "${Math.round(it)}% used", null)) }
        (session.metrics?.cacheHitPercent ?: session.cacheHitRate?.let { it * 100 })?.let { add(Triple("Cache hit", "${Math.round(it)}%", null)) }
        session.metrics?.costUSD?.let { add(Triple("Cost", "$" + String.format(java.util.Locale.US, "%.2f", it), null)) }
        val m = (session.metrics?.model ?: session.model)?.let(ModelName::display)
        val e = session.metrics?.effort ?: session.effort
        if (m != null || e != null) add(Triple("Model and effort", listOfNotNull(m, e).joinToString(" · "), null))
    }
    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = JC.qi.panel) {
        Column(Modifier.padding(bottom = 16.dp).navigationBarsPadding(), verticalArrangement = Arrangement.spacedBy(0.dp)) {
            Text("Status", Modifier.padding(horizontal = 20.dp, vertical = 8.dp), color = c.text, style = QI.Typo.rowStrong)
            if (rows.isEmpty()) Text("Nothing to show yet.", Modifier.padding(20.dp), color = c.text2, style = QI.Typo.secondary)
            rows.forEach { (label, value, action) ->
                Row(Modifier.fillMaxWidth().heightIn(min = QI.Metric.rowHeight).clickable(enabled = action != null) { action?.invoke() }
                    .padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(label, Modifier.weight(1f), color = c.text2, style = QI.Typo.secondary)
                    Text(value, Modifier.weight(2f), color = if (action != null) c.accent else c.text, style = QI.Typo.row,
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                HorizontalDivider(color = c.line, thickness = QI.Metric.hairline, modifier = Modifier.padding(start = 20.dp))
            }
        }
    }
}
