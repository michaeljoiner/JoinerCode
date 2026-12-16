@file:UseSerializers(InstantSerializer::class)

package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.UseSerializers
import java.time.Instant

// Readable.swift and ReadableToolNames.swift: a session as chat turns.

enum class TurnKind { OWNER, AGENT, TOOL, EVENT }

@Serializable
data class ReadableTurn(
    val id: String,
    val kind: String = "tool",
    val text: String = "",
    val detail: String? = null,
    val failed: Boolean = false,
    val at: Instant = Instant.EPOCH,
    val tool: String? = null,
    val images: List<ReadableImage>? = null,
    val call: ReadableToolCall? = null,
    val streaming: Boolean? = null,
    val event: ReadableEvent? = null,
    val textFrom: Int? = null,
) {
    /** A kind this build doesn't know reads as a tool step, as in Swift. */
    val turnKind: TurnKind get() = when (kind) {
        "owner" -> TurnKind.OWNER
        "agent" -> TurnKind.AGENT
        "event" -> TurnKind.EVENT
        else -> TurnKind.TOOL
    }
}

@Serializable
data class ReadableEvent(val style: String = "info", val body: String? = null, val peer: ReadablePeer? = null)

@Serializable
data class ReadablePeer(
    val name: String = "",
    val direction: String = "incoming",
    val digest: Boolean? = null,
    val agentID: String? = null,
) {
    val outgoing: Boolean get() = direction == "outgoing"
}

@Serializable
data class ReadableImage(val id: String, val mediaType: String = "image/png", val width: Int? = null, val height: Int? = null)

/** Reply to `uploadAttachment`: where the Mac saved the file (AttachmentUpload in AttachmentFolder.swift). */
@Serializable
data class AttachmentUpload(val path: String) {
    companion object {
        /** Largest file a phone may send, in bytes before base64. */
        const val MAX_BYTES = 12 shl 20
    }
}

@Serializable
data class ReadableImageData(val mediaType: String = "", val data: String = "")

@Serializable
data class ReadablePatchHunk(val oldStart: Int = 0, val newStart: Int = 0, val lines: List<String> = emptyList())

@Serializable
data class ReadableTodo(val text: String = "", val status: String = "pending")

@Serializable
data class ReadableQuestionOption(val label: String = "", val description: String? = null)

@Serializable
data class ReadableQuestion(
    val question: String = "",
    val header: String? = null,
    val options: List<ReadableQuestionOption> = emptyList(),
    val multiSelect: Boolean? = null,
    val answer: String? = null,
) {
    fun picked(option: ReadableQuestionOption): Boolean {
        val a = answer ?: return false
        if (a == option.label) return true
        return multiSelect == true && a.split(", ").contains(option.label)
    }
}

@Serializable
data class ReadableToolCall(
    val input: String? = null,
    val summary: String? = null,
    val path: String? = null,
    val patch: List<ReadablePatchHunk>? = null,
    val output: String? = null,
    val truncated: Boolean? = null,
    val todos: List<ReadableTodo>? = null,
    val subagentID: String? = null,
    val peer: ReadablePeer? = null,
    val outputCut: Boolean? = null,
    val questions: List<ReadableQuestion>? = null,
)

@Serializable
data class ReadableTurnsPage(
    val available: Boolean = false,
    val turns: List<ReadableTurn> = emptyList(),
    val cursor: String? = null,
    val reason: String? = null,
    val hasEarlier: Boolean? = null,
    val revision: String? = null,
    val order: List<String>? = null,
) {
    /**
     * The whole page a delta page stands for, from the turns the reader holds. Null when a turn it needs
     * isn't held or added text doesn't fit the held text (`textFrom` counts UTF-8 bytes): ask again
     * without `since`. A page that isn't a delta comes back as it is.
     */
    fun expanded(held: List<ReadableTurn>): ReadableTurnsPage? {
        val order = order ?: return this
        val mine = HashMap<String, ReadableTurn>(held.size)
        for (t in held) mine[t.id] = t
        val changed = turns.associateBy { it.id }
        val out = ArrayList<ReadableTurn>(order.size)
        for (id in order) {
            val c = changed[id]
            if (c != null) {
                val from = c.textFrom
                if (from != null) {
                    val old = mine[id] ?: return null
                    if (old.text.toByteArray(Charsets.UTF_8).size != from) return null
                    out.add(c.copy(text = old.text + c.text, textFrom = null))
                } else {
                    out.add(c)
                }
            } else {
                out.add(mine[id] ?: return null)
            }
        }
        return copy(turns = out, order = null)
    }
}

/** Cursor values for `readableTurns` (ReadableCursor in Readable.swift). */
object ReadableCursor {
    const val EARLIER_LIMIT = 150
    fun before(id: String) = "before:$id"
    fun delta(since: String?, after: String?) = "delta:" + (since ?: "") + ":" + (after ?: "")

    /** Turns a phone asks for on a first page (`ReadableCursor.phoneFirstPage` in Readable.swift). */
    const val PHONE_FIRST_PAGE = 50

    /**
     * [delta] that also caps a first page (no `since`, no `after`) at [limit] turns, the rest coming with
     * [before] (`hasEarlier`). The cap rides where `since` goes, as `~50`: an older Mac reads it as a
     * revision it doesn't know and sends its whole first page, as before.
     */
    fun delta(since: String?, after: String?, limit: Int?): String =
        if (since == null && after == null && limit != null && limit > 0) delta("~$limit", null) else delta(since, after)
    fun output(turnID: String) = "output:$turnID"
}

enum class ToolKind { EDIT, COMMAND, READ, SEARCH, WEB, AGENT, PLAN, THINKING, QUESTION, PLAN_PROPOSAL, MCP, OTHER }

object ReadableToolName {
    const val THINKING = "Thinking"
    const val QUESTION = "AskUserQuestion"
    const val PLAN_PROPOSAL = "ExitPlanMode"
    const val PLAN = "TodoWrite"

    fun canonical(name: String): String = when (name) {
        "bash", "shell", "shell_command", "exec_command", "container.exec", "local_shell" -> "Bash"
        "read", "view_image" -> "Read"
        "write" -> "Write"
        "edit", "patch", "apply_patch" -> "Edit"
        "multiedit" -> "MultiEdit"
        "grep" -> "Grep"
        "glob", "list", "codesearch" -> "Glob"
        "webfetch" -> "WebFetch"
        "websearch", "web_search" -> "WebSearch"
        "task" -> "Task"
        "todowrite", "todoread", "update_plan" -> PLAN
        else -> name
    }

    fun kind(name: String?): ToolKind {
        if (name == null) return ToolKind.OTHER
        val c = canonical(name)
        return when {
            c in setOf("Edit", "MultiEdit", "Write", "NotebookEdit") -> ToolKind.EDIT
            c == "Bash" -> ToolKind.COMMAND
            c == "Read" -> ToolKind.READ
            c == "Grep" || c == "Glob" -> ToolKind.SEARCH
            c == "WebFetch" || c == "WebSearch" -> ToolKind.WEB
            c == "Task" || c == "Agent" -> ToolKind.AGENT
            c == PLAN -> ToolKind.PLAN
            c == THINKING -> ToolKind.THINKING
            c == QUESTION -> ToolKind.QUESTION
            c == PLAN_PROPOSAL -> ToolKind.PLAN_PROPOSAL
            c.startsWith("mcp__") -> ToolKind.MCP
            else -> ToolKind.OTHER
        }
    }

    fun mcpServer(name: String?): String? {
        if (name == null || !name.startsWith("mcp__")) return null
        val rest = name.removePrefix("mcp__")
        val server = rest.substringBefore("__")
        return server.ifEmpty { null }
    }
}

/** "claude-opus-5-5" as "Opus 5.5" (ModelName.display). */
object ModelName {
    fun display(id: String): String {
        val wide = id.endsWith("[1m]")
        val parts = id.replace("[1m]", "").split("-").toMutableList()
        if (parts.firstOrNull() != "claude" || parts.size < 3) return id
        parts.removeAt(0)
        val last = parts.last()
        if (last.length == 8 && last.toIntOrNull() != null) parts.removeAt(parts.size - 1)
        val name = parts.takeWhile { it.toIntOrNull() == null }.map { it.replaceFirstChar { c -> c.uppercase() } }
        val version = parts.dropWhile { it.toIntOrNull() == null }.joinToString(".")
        return name.joinToString(" ") + (if (version.isEmpty()) "" else " $version") + (if (wide) " (1M context)" else "")
    }
}
