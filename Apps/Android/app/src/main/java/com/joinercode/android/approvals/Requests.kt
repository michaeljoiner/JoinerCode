package com.joinercode.android.approvals

import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import com.joinercode.android.protocol.OptionRole
import com.joinercode.android.protocol.ReadablePatchHunk
import com.joinercode.android.protocol.ReadableToolName
import com.joinercode.android.protocol.ToolKind

/** What a request card says about a permission or a question, worked out once from the attention. */
data class RequestSummary(val verb: String, val title: String?, val body: Body?, val summary: String? = null,
                          val reason: String? = null, val asker: String? = null) {
    /**
     * The card's title: the agent's own description, else what it wants to do. The agent wrote the description,
     * so the command or file always shows under it.
     */
    val headline: String get() = summary ?: when (body) {
        is Body.Command -> "$verb a command"
        is Body.File -> "$verb ${com.joinercode.android.protocol.HostPath.name(body.path)}"
        is Body.Domain -> "$verb ${body.host}"
        else -> title?.takeIf { it.isNotEmpty() } ?: verb
    }

    /** The same on one line, with the start of the command when the agent didn't describe it. */
    val rowTitle: String get() =
        if (summary == null && body is Body.Command) "$verb ${body.text.lineSequence().first()}" else headline

    sealed interface Body {
        /** A shell command, shown as typed. */
        data class Command(val text: String) : Body
        /** A file to write or edit, with the change when the Mac sent it. */
        data class File(val path: String, val hunks: List<ReadablePatchHunk>) : Body
        /** A site the agent wants to reach. */
        data class Domain(val host: String, val url: String? = null) : Body
        /** Anything else: the request's own words. */
        data class Text(val text: String) : Body
    }

    companion object {
        fun of(a: Attention): RequestSummary {
            val r = a.request
            val detail = a.detail?.takeIf { it.isNotEmpty() }
            val who = r?.agentType?.let { "Subagent ($it)" } ?: if (r?.agentID != null) "A subagent" else null
            if (!a.isPermission) {
                val asker = r?.mcpServer ?: who
                return RequestSummary(asker?.let { "$it asks" } ?: "Asks", a.title, detail?.let { Body.Text(it) },
                    reason = r?.reason?.takeIf { it.isNotBlank() }, asker = asker)
            }
            val kind = ReadableToolName.kind(r?.tool)
            val host = r?.domain ?: r?.url
            val body: Body? = when {
                r?.command != null -> Body.Command(r.command)
                r?.path != null -> Body.File(r.path, r.diff?.let { listOf(ReadablePatchHunk(lines = it.lines().filter(String::isNotEmpty))) } ?: emptyList())
                host != null -> Body.Domain(host, r?.url?.takeIf { it != host })
                // A card read from the screen: its detail is the command or the summary the Mac made.
                detail != null -> if (r == null) Body.Command(detail) else Body.Text(detail)
                else -> null
            }
            val action = when {
                body is Body.File && kind == ToolKind.READ -> "wants to read"
                body is Body.File -> "wants to edit"
                body is Body.Domain -> "wants to reach"
                else -> "wants to run"
            }
            return RequestSummary(who?.let { "$it $action" } ?: action.replaceFirstChar { it.uppercase() }, a.title, body,
                summary = r?.summary?.takeIf { it.isNotBlank() }, reason = r?.reason?.takeIf { it.isNotBlank() }, asker = who)
        }
    }
}

/** A permission's buttons by role: Allow, Always allow (when offered), Deny, and anything else. */
class PermissionButtons(a: Attention) {
    val allow: AttentionOption? = a.allowOption
    val deny: AttentionOption? = a.denyOption
    val always: AttentionOption? = a.options.firstOrNull { it.optionRole == OptionRole.ALLOW_ALWAYS }
    val others: List<AttentionOption> = a.options.filter { it.id !in setOfNotNull(allow?.id, always?.id, deny?.id) }
}

/**
 * A question's choices. A multiple-choice question from the Mac marks each option ticked or not ("☑ " or
 * "☐ " before its label) and adds a primary option that submits; the phone shows ticks as checkboxes and the
 * submit option as the main button. A tap on a choice is sent at once, and the Mac sends the card back with
 * the tick moved.
 */
class QuestionChoices(a: Attention) {
    data class Row(val option: AttentionOption, val label: String, val ticked: Boolean)

    val multiSelect: Boolean = a.request?.multiSelect ?: a.options.any { it.label.startsWith(TICKED) || it.label.startsWith(OPEN) }
    /** A hook card's submit option has the id "done"; a card read from the screen marks it primary. */
    val submit: AttentionOption? = if (!multiSelect) null else a.options.firstOrNull { it.id == DONE }
        ?: a.options.firstOrNull { it.isPrimary && !it.label.startsWith(TICKED) && !it.label.startsWith(OPEN) }
    val rows: List<Row> = a.options.filter { it.id != submit?.id }.map { o ->
        when {
            o.label.startsWith(TICKED) -> Row(o, o.label.removePrefix(TICKED), true)
            o.label.startsWith(OPEN) -> Row(o, o.label.removePrefix(OPEN), false)
            else -> Row(o, o.label, false)
        }
    }

    companion object {
        const val TICKED = "☑ "
        const val OPEN = "☐ "
        const val DONE = "done"
    }
}
