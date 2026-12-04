package com.joinercode.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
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
import com.joinercode.android.protocol.AgentFile
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.HostPath
import com.joinercode.android.store.RequestError as StoreRequestError
import kotlinx.serialization.builtins.ListSerializer

/** What the Files list says and how it orders and words its rows. Pure, so the tests can pin it. */
object AgentFileList {
    const val EMPTY = "No files yet. Pages, reports and pictures the agent makes show up here."
    const val TOO_OLD = "Your computer's JoinerCode is too old to list files."
    const val WRITTEN_HINT = "Written by the agent"

    /** Short on purpose: a Mac that doesn't know the command never answers. */
    const val TIMEOUT_MS = 8_000L

    fun newestFirst(files: List<AgentFile>): List<AgentFile> = files.sortedByDescending { it.modified }

    /** The folder's own name, for the line under the file name ("report.html" in ".../app/out" shows "out"). */
    fun folder(path: String): String = HostPath.parent(path)?.let { HostPath.name(it) }.orEmpty()

    fun size(bytes: Long): String = when {
        bytes < 1_000 -> "$bytes B"
        bytes < 1_000_000 -> "${Math.round(bytes / 1_000.0)} KB"
        bytes < 1_000_000_000 -> String.format(java.util.Locale.US, "%.1f MB", bytes / 1_000_000.0)
        else -> String.format(java.util.Locale.US, "%.1f GB", bytes / 1_000_000_000.0)
    }

    /** The words for a failed request: a timeout means the Mac is too old to know the command. */
    fun problem(e: Throwable): String =
        if (e.message == StoreRequestError.TIMEOUT) TOO_OLD else (e.message ?: "Couldn't load the files.")
}

@Composable
fun AgentFilesScreen(model: AppModel, link: MacLink, sessionID: String) {
    val c = JC.c
    val state by link.store.state.collectAsState()
    var files by remember { mutableStateOf<List<AgentFile>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    var open by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(sessionID, attempt) {
        problem = null
        runCatching { link.store.request(Command.ListAgentFiles(sessionID), ListSerializer(AgentFile.serializer()), AgentFileList.TIMEOUT_MS) }
            .onSuccess { files = AgentFileList.newestFirst(it) }
            .onFailure { problem = AgentFileList.problem(it) }
    }
    Column(Modifier.fillMaxSize().background(c.bg).statusBarsPadding()) {
        TopBar(model, "Files", state.session(sessionID)?.title) {}
        val list = files
        when {
            problem != null -> Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(problem!!, color = c.text2, textAlign = TextAlign.Center)
                if (problem != AgentFileList.TOO_OLD) TextButton({ attempt += 1 }) { Text("Try again", color = c.accent) }
            }
            list == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) }
            list.isEmpty() -> Text(AgentFileList.EMPTY, Modifier.fillMaxWidth().padding(32.dp), color = c.text2, textAlign = TextAlign.Center)
            else -> LazyColumn {
                items(list, key = { it.path }) { f ->
                    Row(Modifier.fillMaxWidth().clickable { open = f.path }.padding(horizontal = 20.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        FileGlyph(c.accent, 20.dp)
                        Column(Modifier.weight(1f).padding(start = 12.dp)) {
                            Text(HostPath.name(f.path), color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            val where = AgentFileList.folder(f.path)
                            Text(listOf(where, AgentFileList.size(f.size)).filter { it.isNotEmpty() }.joinToString(" · "),
                                color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (f.written == true) Text(AgentFileList.WRITTEN_HINT, color = c.text2, fontSize = 12.sp)
                        }
                        Text(relative(f.modified), Modifier.padding(start = 8.dp), color = c.text2, fontSize = 13.sp)
                    }
                    HorizontalDivider(color = c.line, modifier = Modifier.padding(start = 52.dp))
                }
            }
        }
    }
    open?.let { FilePreviewDialog(link.store, sessionID, it) { open = null } }
}
