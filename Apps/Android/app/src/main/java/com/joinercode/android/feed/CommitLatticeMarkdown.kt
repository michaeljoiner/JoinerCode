package com.joinercode.android.feed

/** One top-level Markdown block (MarkdownBlock in CommitLatticeMarkdown.swift). */
data class MarkdownBlock(
    val id: String,
    val kind: Kind,
    val raw: String,
    /** FNV-1a 64 over the UTF-8 bytes of [raw], the same value the Mac computes. */
    val contentHash: Long,
    val committed: Boolean,
) {
    sealed interface Kind {
        data class Heading(val level: Int) : Kind
        data object Paragraph : Kind
        data class CodeBlock(val language: String?) : Kind
        data object List : Kind
        data object Blockquote : Kind
        data object Table : Kind
        data object ThematicBreak : Kind
    }
}

/**
 * Incremental streaming Markdown block splitter, a port of CommitLatticeMarkdown.swift.
 *
 * Each [update] scans only the text past the committed prefix. A block closes on a blank line outside a
 * code fence, a closing fence, an ATX heading or a thematic break; it is then sealed with a stable id and
 * hash and never parsed again. A late reference or footnote definition (`[label]: url`) after blocks were
 * committed falls back to one full re-parse. Not thread safe: use from one coroutine at a time.
 */
class CommitLatticeMarkdown {
    private val sealed = ArrayList<MarkdownBlock>()
    var tail: MarkdownBlock? = null
        private set

    /** Block parses performed, to check that streaming work stays incremental. */
    var blocksParsed = 0
        private set

    /** Full re-parses: only on a non-append edit or a late reference definition. */
    var fullReparses = 0
        private set

    val committed: List<MarkdownBlock> get() = sealed

    private var committedCount = 0
    private var lastText = ""
    private var hasReferenceDef = false

    /** The committed prefix followed by the active tail, if any. */
    val blocks: List<MarkdownBlock> get() = tail?.let { sealed + it } ?: sealed.toList()

    /** Feeds the latest full text of a streaming message. */
    fun update(text: String) {
        if (text == lastText) return
        val canAdvance = committedCount == 0 ||
            (text.length >= committedCount && lastText.length >= committedCount && text.regionMatches(0, lastText, 0, committedCount))
        if (!canAdvance) { fullReparse(text); return }
        if (!hasReferenceDef && sealed.isNotEmpty() && containsReferenceDef(text, committedCount)) {
            hasReferenceDef = true
            fullReparse(text)
            return
        }
        scan(text, committedCount, finalize = false)
        lastText = text
    }

    /** Seals the active tail when streaming ends. */
    fun finish() {
        tail?.let {
            sealed.add(it.copy(committed = true))
            tail = null
            committedCount = lastText.length
        }
    }

    private fun fullReparse(text: String) {
        fullReparses += 1
        sealed.clear()
        tail = null
        committedCount = 0
        scan(text, 0, finalize = false)
        lastText = text
    }

    private fun scan(s: String, from: Int, finalize: Boolean) {
        var cursor = from
        val end = s.length
        while (cursor < end) {
            val afterBlanks = skipBlankLines(s, cursor, end)
            if (afterBlanks > cursor) {
                committedCount = afterBlanks
                cursor = afterBlanks
                if (cursor == end) { tail = null; return }
            }
            val blockStart = cursor
            val one = scanOneBlock(s, blockStart, end)
            val raw = trimNewlines(s, blockStart, one.end)
            if (one.closed || finalize) {
                if (raw.isNotEmpty()) {
                    sealed.add(MarkdownBlock("b${sealed.size}", one.kind, raw, fnv1a(raw), true))
                    blocksParsed += 1
                }
                committedCount = one.end
                cursor = one.end
                tail = null
            } else {
                if (raw.isNotEmpty()) {
                    tail = MarkdownBlock("b${sealed.size}", one.kind, raw, fnv1a(raw), false)
                    blocksParsed += 1
                } else tail = null
                return
            }
        }
    }

    private class Scanned(val kind: MarkdownBlock.Kind, val end: Int, val closed: Boolean)

    private fun lineEnd(s: String, from: Int, end: Int): Int {
        val nl = s.indexOf('\n', from)
        return if (nl < 0 || nl >= end) end else nl
    }

    private fun isBlank(s: String, from: Int, to: Int): Boolean {
        for (i in from until to) { val ch = s[i]; if (ch != ' ' && ch != '\t' && ch != '\r') return false }
        return true
    }

    private fun skipBlankLines(s: String, start: Int, end: Int): Int {
        var cur = start
        while (cur < end) {
            val le = lineEnd(s, cur, end)
            if (!isBlank(s, cur, le)) break
            cur = if (le < end) le + 1 else end
        }
        return cur
    }

    private fun has(s: String, ch: Char, from: Int, to: Int): Boolean {
        for (i in from until to) if (s[i] == ch) return true
        return false
    }

    private fun skipSpaces(s: String, from: Int, to: Int): Int {
        var i = from
        while (i < to && s[i] == ' ') i++
        return i
    }

    private fun scanOneBlock(s: String, start: Int, end: Int): Scanned {
        val firstLineEnd = lineEnd(s, start, end)
        val hasNL = firstLineEnd < end
        val afterFirst = if (hasNL) firstLineEnd + 1 else end
        val ts = skipSpaces(s, start, firstLineEnd)

        parseFenceOpen(s, ts, firstLineEnd)?.let { fence ->
            var cur = afterFirst
            while (cur < end) {
                val le = lineEnd(s, cur, end)
                val next = if (le < end) le + 1 else end
                if (isFenceClose(s, cur, le, fence.char, fence.len)) {
                    return Scanned(MarkdownBlock.Kind.CodeBlock(fence.lang), next, le < end)
                }
                cur = next
            }
            return Scanned(MarkdownBlock.Kind.CodeBlock(fence.lang), end, false)
        }

        headingLevel(s, ts, firstLineEnd)?.let { return Scanned(MarkdownBlock.Kind.Heading(it), afterFirst, hasNL) }
        if (isThematicBreak(s, ts, firstLineEnd)) return Scanned(MarkdownBlock.Kind.ThematicBreak, afterFirst, hasNL)

        val kind = when {
            ts < firstLineEnd && s[ts] == '>' -> MarkdownBlock.Kind.Blockquote
            isListMarker(s, ts, firstLineEnd) -> MarkdownBlock.Kind.List
            has(s, '|', ts, firstLineEnd) -> MarkdownBlock.Kind.Table
            else -> MarkdownBlock.Kind.Paragraph
        }
        var cur = afterFirst
        while (cur < end) {
            val le = lineEnd(s, cur, end)
            if (isBlank(s, cur, le)) return Scanned(kind, if (le < end) le + 1 else end, true)
            val lts = skipSpaces(s, cur, le)
            if (parseFenceOpen(s, lts, le) != null || headingLevel(s, lts, le) != null) return Scanned(kind, cur, true)
            cur = if (le < end) le + 1 else end
        }
        return Scanned(kind, end, false)
    }

    private class Fence(val char: Char, val len: Int, val lang: String?)

    private fun parseFenceOpen(s: String, from: Int, to: Int): Fence? {
        if (from >= to) return null
        val first = s[from]
        if (first != '`' && first != '~') return null
        var i = from
        while (i < to && s[i] == first) i++
        val len = i - from
        if (len < 3) return null
        val rest = s.substring(i, to).trim()
        if (first == '`' && rest.contains('`')) return null
        val lang = rest.split(WHITESPACE).firstOrNull()?.takeIf { it.isNotEmpty() }
        return Fence(first, len, lang)
    }

    private fun isFenceClose(s: String, from: Int, to: Int, char: Char, minLen: Int): Boolean {
        var i = skipSpaces(s, from, to)
        val runStart = i
        while (i < to && s[i] == char) i++
        if (i - runStart < minLen) return false
        return isBlank(s, i, to)
    }

    private fun headingLevel(s: String, from: Int, to: Int): Int? {
        var i = from
        while (i < to && s[i] == '#') i++
        val n = i - from
        if (n < 1 || n > 6) return null
        if (i == to) return n
        return if (s[i] == ' ' || s[i] == '\t') n else null
    }

    private fun isThematicBreak(s: String, from: Int, to: Int): Boolean {
        var first = 0.toChar()
        var count = 0
        for (i in from until to) {
            val ch = s[i]
            if (ch == ' ' || ch == '\t' || ch == '\r') continue
            if (count == 0) { if (ch != '-' && ch != '*' && ch != '_') return false; first = ch }
            else if (ch != first) return false
            count++
        }
        return count >= 3
    }

    private fun isListMarker(s: String, from: Int, to: Int): Boolean {
        if (to - from >= 2 && s[from + 1] == ' ' && (s[from] == '-' || s[from] == '*' || s[from] == '+')) return true
        var i = from
        while (i < to && s[i] in '0'..'9') i++
        val digits = i - from
        if (digits == 0 || digits > 9 || i >= to) return false
        if (s[i] != '.' && s[i] != ')') return false
        return i + 1 < to && s[i + 1] == ' '
    }

    private fun containsReferenceDef(s: String, from: Int): Boolean {
        var pos = from
        while (pos < s.length) {
            var le = s.indexOf('\n', pos)
            if (le < 0) le = s.length
            val t = skipSpaces(s, pos, le)
            if (t < le && s[t] == '[') {
                var close = t
                while (close < le && s[close] != ']') close++
                if (close + 1 < le && s[close + 1] == ':') return true
            }
            pos = le + 1
        }
        return false
    }

    private fun trimNewlines(s: String, from: Int, to: Int): String {
        var a = from
        var b = to
        while (a < b && (s[a] == '\n' || s[a] == '\r')) a++
        while (b > a && (s[b - 1] == '\n' || s[b - 1] == '\r')) b--
        return s.substring(a, b)
    }

    companion object {
        private val WHITESPACE = Regex("\\s+")

        /** Parses a whole text: for settled turns and for checking the streaming result. */
        fun parseFull(text: String): List<MarkdownBlock> {
            val engine = CommitLatticeMarkdown()
            engine.update(text)
            engine.finish()
            return engine.committed.toList()
        }

        /** FNV-1a, 64 bits, over the UTF-8 bytes. */
        fun fnv1a(s: String): Long {
            var h = -3750763034362895579L // 14695981039346656037
            for (b in s.toByteArray(Charsets.UTF_8)) {
                h = h xor (b.toLong() and 0xFF)
                h *= 1099511628211L
            }
            return h
        }
    }
}
