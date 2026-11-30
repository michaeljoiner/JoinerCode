package com.joinercode.android.protocol

/** ReadablePeerText.swift: agent-to-agent messages as they reach a transcript as owner text. */
object ReadablePeerText {
    data class Message(val name: String, val body: String, val digest: Boolean, val agentID: String? = null)

    private const val INBOX_PREFIX = "Another Claude session sent a message:"
    private const val INBOX_TAIL = "This came from another Claude session"
    private const val MARKER = "Message from "
    private const val AGENT_LABEL = " (another agent, not the user): "
    private const val SYSTEM_LABEL = "JoinerCode: "
    private const val DIGEST_HEADER = "JoinerCode digest (automatic, not from the user):"
    private const val DIGEST_NUDGE = "Check peers_list and task_list, then decide the next step."

    fun parse(raw: String): List<Message>? {
        var s = raw.trim()
        if (s.startsWith("<agent-message")) return handBack(s)?.let { listOf(it) }
        if (s.startsWith(INBOX_PREFIX)) {
            s = s.removePrefix(INBOX_PREFIX)
            val tail = s.indexOf(INBOX_TAIL)
            if (tail >= 0) s = s.substring(0, tail)
            s = s.trim()
            if (s.startsWith("<agent-message")) return handBack(s)?.let { listOf(it) }
        }
        if (!s.startsWith(MARKER)) return null
        val chunks = ArrayList<String>()
        var rest = s
        while (true) {
            val r = rest.indexOf("\n\n" + MARKER, startIndex = MARKER.length)
            if (r < 0) break
            chunks.add(rest.substring(0, r))
            rest = rest.substring(r + 2)
        }
        chunks.add(rest)
        val out = ArrayList<Message>()
        for (chunk in chunks) out.add(message(chunk) ?: return null)
        return out.ifEmpty { null }
    }

    private fun message(chunk: String): Message? {
        if (!chunk.startsWith(MARKER)) return null
        val after = chunk.substring(MARKER.length)
        if (after.startsWith(SYSTEM_LABEL)) {
            var body = after.substring(SYSTEM_LABEL.length).trim()
            val digest = body.startsWith(DIGEST_HEADER)
            if (digest) body = body.removePrefix(DIGEST_HEADER).replace(DIGEST_NUDGE, "").trim()
            return Message("JoinerCode", body, digest)
        }
        val label = after.indexOf(AGENT_LABEL)
        if (label < 0) return null
        val name = after.substring(0, label)
        var body = after.substring(label + AGENT_LABEL.length).trim()
        for (sig in listOf("$name: ", "$name lane: ", "$name, ")) {
            if (body.lowercase().startsWith(sig.lowercase())) { body = body.substring(sig.length); break }
        }
        return Message(name, body, false)
    }

    internal fun handBack(s: String): Message? {
        val open = s.indexOf('>')
        val idStart = s.indexOf("from=\"")
        if (open < 0 || idStart < 0 || idStart + 6 >= open) return null
        val id = s.substring(idStart + 6, open).takeWhile { it != '"' }
        var body = s.substring(open + 1)
        val close = body.lastIndexOf("</agent-message>")
        if (close >= 0) body = body.substring(0, close)
        var text = body.trim('\n')
        if (text.startsWith("[")) {
            val f = text.indexOf("follows:\n")
            val p = text.indexOf("\n\n")
            val n = text.indexOf("\n")
            text = when {
                f >= 0 -> text.substring(f + 9)
                p >= 0 -> text.substring(p + 2)
                n >= 0 -> text.substring(n + 1)
                else -> text
            }
        }
        val report = text.split("\n").joinToString("\n") { if (it.startsWith("  ")) it.substring(2) else it }.trim()
        if (id.isEmpty()) return null
        return Message("Subagent", report, false, id)
    }
}
