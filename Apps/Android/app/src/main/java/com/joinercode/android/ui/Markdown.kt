package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import com.joinercode.android.protocol.SavedPage
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.feed.CommitLatticeMarkdown
import com.joinercode.android.feed.MarkdownBlock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** A small Markdown reader for agent replies: headings, lists, quotes, fenced code, rules and inline styles. */
object Markdown {
    sealed interface Block {
        data class Heading(val level: Int, val text: String) : Block
        data class Paragraph(val text: String) : Block
        data class Item(val marker: String, val depth: Int, val text: String) : Block
        data class Quote(val text: String) : Block
        data class Code(val text: String) : Block
        data object Rule : Block
    }

    private val ordered = Regex("^(\\s*)(\\d+[.)])\\s+(.*)$")
    private val bullet = Regex("^(\\s*)[-*+]\\s+(.*)$")
    private val rule = Regex("^([-*_])(\\s*\\1){2,}$")
    private val linkPattern = java.util.regex.Pattern.compile("\\[([^\\]]+)]\\(([^)\\s]+)\\)")

    fun parse(src: String): List<Block> {
        val out = ArrayList<Block>()
        val para = ArrayList<String>()
        val quote = ArrayList<String>()
        var fence: String? = null
        val code = ArrayList<String>()
        fun flush() {
            if (para.isNotEmpty()) { out.add(Block.Paragraph(para.joinToString("\n"))); para.clear() }
            if (quote.isNotEmpty()) { out.add(Block.Quote(quote.joinToString("\n"))); quote.clear() }
        }
        for (raw in src.replace("\r\n", "\n").split("\n")) {
            val line = raw.replace("\t", "    ")
            val t = line.trim()
            val f = fence
            if (f != null) {
                if (t.startsWith(f) && t.trimStart(f[0]).isBlank()) { out.add(Block.Code(code.joinToString("\n"))); code.clear(); fence = null }
                else code.add(raw)
                continue
            }
            if (t.startsWith("```") || t.startsWith("~~~")) { flush(); fence = t.takeWhile { it == t[0] }; continue }
            if (t.isEmpty()) { flush(); continue }
            if (rule.matches(t)) { flush(); out.add(Block.Rule); continue }
            if (t.startsWith("#")) {
                val level = t.takeWhile { it == '#' }.length
                if (level <= 6 && t.getOrNull(level) == ' ') { flush(); out.add(Block.Heading(level, t.drop(level).trim())); continue }
            }
            if (t.startsWith(">")) { if (para.isNotEmpty()) flush(); quote.add(t.removePrefix(">").trimStart()); continue }
            val bm = bullet.matchEntire(line)
            if (bm != null) { flush(); out.add(Block.Item("•", bm.groupValues[1].length / 2, bm.groupValues[2])); continue }
            val om = ordered.matchEntire(line)
            if (om != null) { flush(); out.add(Block.Item(om.groupValues[2], om.groupValues[1].length / 2, om.groupValues[3])); continue }
            if (quote.isNotEmpty()) flush()
            // A line under a list item continues it.
            val last = out.lastOrNull()
            if (para.isEmpty() && last is Block.Item && raw.startsWith("  ")) { out[out.size - 1] = last.copy(text = last.text + "\n" + t); continue }
            para.add(t)
        }
        if (fence != null) out.add(Block.Code(code.joinToString("\n")))
        flush()
        return out
    }

    /** Inline Markdown: **bold**, *italic*, `code`, ~~strike~~, [links](url) and bare URLs. */
    fun inline(s: String, code: Color, codeBg: Color, link: Color): AnnotatedString = buildAnnotatedString {
        val linkStyle = TextLinkStyles(SpanStyle(color = link, textDecoration = TextDecoration.Underline))
        appendInline(s, 0, s.length, code, codeBg, linkStyle)
    }

    /** Scans `s[lo, hi)` by index; no substrings are cut per character. */
    private fun AnnotatedString.Builder.appendInline(s: String, lo: Int, hi: Int, code: Color, codeBg: Color, linkStyle: TextLinkStyles) {
        var i = lo
        while (i < hi) {
            val ch = s[i]
            when {
                ch == '`' && s.indexOf('`', i + 1).let { it in (i + 1) until hi } -> {
                    val end = s.indexOf('`', i + 1)
                    withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = codeBg, color = code, fontSize = 0.92.em())) { append(s, i + 1, end) }
                    i = end + 1
                }
                (ch == '*' || ch == '_') && i + 1 < hi && s[i + 1] == ch && s.indexOf("$ch$ch", i + 2).let { it in (i + 3) until (hi - 1) } -> {
                    val end = s.indexOf("$ch$ch", i + 2)
                    withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { appendInline(s, i + 2, end, code, codeBg, linkStyle) }
                    i = end + 2
                }
                ch == '~' && i + 1 < hi && s[i + 1] == '~' && s.indexOf("~~", i + 2).let { it in (i + 3) until (hi - 1) } -> {
                    val end = s.indexOf("~~", i + 2)
                    withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { append(s, i + 2, end) }
                    i = end + 2
                }
                (ch == '*' || ch == '_') && hi - i > 2 && s[i + 1] != ' ' && s.indexOf(ch, i + 1).let { it in (i + 2) until hi } &&
                    (i == lo || !s[i - 1].isLetterOrDigit()) -> {
                    val end = s.indexOf(ch, i + 1)
                    withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(s, i + 1, end) }
                    i = end + 1
                }
                ch == '[' && linkPattern.matcher(s).region(i, hi).lookingAt() -> {
                    val m = linkPattern.matcher(s).region(i, hi)
                    m.lookingAt()
                    withLink(LinkAnnotation.Url(m.group(2) ?: "", linkStyle)) { append(m.group(1) ?: "") }
                    i = m.end()
                }
                ch == 'h' && (s.startsWith("http://", i) || s.startsWith("https://", i)) -> {
                    var j = i
                    while (j < hi && !s[j].isWhitespace() && s[j] != ')') j++
                    while (j > i && s[j - 1] in TRAILING) j--
                    val url = s.substring(i, j)
                    withLink(LinkAnnotation.Url(url, linkStyle)) { append(url) }
                    i = j
                }
                ch == 'j' && s.startsWith("joiner-page://", i) -> {
                    var j = i
                    while (j < hi && !s[j].isWhitespace() && s[j] != ')') j++
                    while (j > i && s[j - 1] in TRAILING) j--
                    val url = s.substring(i, j)
                    if (SavedPage.idFromLink(url) != null) withLink(LinkAnnotation.Url(url, linkStyle)) { append(url) } else append(url)
                    i = j
                }
                else -> { append(ch); i++ }
            }
        }
    }

    private val TRAILING = charArrayOf('.', ',', ';', ':')

    private fun Double.em() = (this * 15).sp
}

/** A block as it is drawn: parsed, with its inline styling already built. */
sealed interface RenderedPart {
    data class Heading(val level: Int, val text: AnnotatedString) : RenderedPart
    data class Paragraph(val text: AnnotatedString) : RenderedPart
    data class Item(val marker: String, val depth: Int, val text: AnnotatedString) : RenderedPart
    data class Quote(val text: AnnotatedString) : RenderedPart
    data class Code(val text: String) : RenderedPart
    data object Rule : RenderedPart
}

/** What the block cache keys on besides the text: the colours baked into each AnnotatedString. */
data class MarkdownStyleKey(val code: Color, val codeBg: Color, val link: Color)

/**
 * Parsed, styled blocks keyed by content hash. A closed block is parsed once; only the streaming tail
 * misses. Safe to call from any thread.
 */
class MarkdownBlockCache(private val capacity: Int = 600) {
    private data class Key(val hash: Long, val length: Int, val style: MarkdownStyleKey)

    private val map = object : LinkedHashMap<Key, List<RenderedPart>>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Key, List<RenderedPart>>?) = size > capacity
    }

    @Volatile var hits = 0; private set
    @Volatile var misses = 0; private set

    fun render(block: MarkdownBlock, style: MarkdownStyleKey): List<RenderedPart> {
        val key = Key(block.contentHash, block.raw.length, style)
        synchronized(map) { map[key] }?.let { hits++; return it }
        misses++
        val parts = Markdown.parse(block.raw).map { b ->
            when (b) {
                is Markdown.Block.Heading -> RenderedPart.Heading(b.level, Markdown.inline(b.text, style.code, style.codeBg, style.link))
                is Markdown.Block.Paragraph -> RenderedPart.Paragraph(Markdown.inline(b.text, style.code, style.codeBg, style.link))
                is Markdown.Block.Item -> RenderedPart.Item(b.marker, b.depth, Markdown.inline(b.text, style.code, style.codeBg, style.link))
                is Markdown.Block.Quote -> RenderedPart.Quote(Markdown.inline(b.text, style.code, style.codeBg, style.link))
                is Markdown.Block.Code -> RenderedPart.Code(b.text)
                Markdown.Block.Rule -> RenderedPart.Rule
            }
        }
        synchronized(map) { map[key] = parts }
        return parts
    }
}

private val blockCache = MarkdownBlockCache()

/** Streams one reply's Markdown: closed blocks come from the cache, only the tail is parsed, off the main thread. */
private class MarkdownStream {
    val engine = CommitLatticeMarkdown()
    val lock = Mutex()

    fun render(markdown: String, style: MarkdownStyleKey): List<RenderedPart> {
        engine.update(markdown)
        return engine.blocks.flatMap { blockCache.render(it, style) }
    }
}

@Composable
fun MarkdownText(markdown: String, modifier: Modifier = Modifier, color: Color = JC.c.text, fontSize: Int = 16) {
    val c = JC.c
    val codeBg = c.qi.control
    val style = MarkdownStyleKey(color, codeBg, c.link)
    val stream = remember { MarkdownStream() }
    // Short text is ready on the first frame; longer text is parsed on Dispatchers.Default and swapped in.
    var parts by remember { mutableStateOf(if (markdown.length <= 3000) stream.render(markdown, style) else emptyList()) }
    LaunchedEffect(markdown, style) {
        val next = stream.lock.withLock { withContext(Dispatchers.Default) { stream.render(markdown, style) } }
        if (next != parts) parts = next
    }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for (b in parts) {
            when (b) {
                is RenderedPart.Heading -> Text(b.text, color = color,
                    fontSize = when (b.level) { 1 -> 21.sp; 2 -> 19.sp; else -> 17.sp }, fontWeight = FontWeight.SemiBold)
                is RenderedPart.Paragraph -> Text(b.text, color = color, fontSize = fontSize.sp, lineHeight = (fontSize * 1.38).sp)
                is RenderedPart.Item -> Row(Modifier.padding(start = (b.depth * 16).dp)) {
                    Text(b.marker, Modifier.width(if (b.marker == "•") 16.dp else 26.dp), color = c.text2, fontSize = fontSize.sp)
                    Text(b.text, color = color, fontSize = fontSize.sp, lineHeight = (fontSize * 1.38).sp)
                }
                is RenderedPart.Quote -> Row {
                    Box(Modifier.width(3.dp).height(20.dp).background(c.line))
                    Text(b.text, Modifier.padding(start = 10.dp), color = c.text2, fontSize = fontSize.sp)
                }
                is RenderedPart.Code -> Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(c.codeFill).horizontalScroll(rememberScrollState()).padding(12.dp)) {
                    Text(b.text, color = c.text, fontFamily = FontFamily.Monospace, fontSize = 13.sp)
                }
                RenderedPart.Rule -> Box(Modifier.fillMaxWidth().height(1.dp).background(c.line))
            }
        }
    }
}
