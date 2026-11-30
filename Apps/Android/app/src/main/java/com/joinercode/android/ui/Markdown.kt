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
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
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
            if (t.matches(Regex("^([-*_])(\\s*\\1){2,}$"))) { flush(); out.add(Block.Rule); continue }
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
        var i = 0
        val linkStyle = TextLinkStyles(SpanStyle(color = link, textDecoration = TextDecoration.Underline))
        while (i < s.length) {
            val rest = s.substring(i)
            when {
                rest.startsWith("`") && rest.indexOf('`', 1) > 0 -> {
                    val end = rest.indexOf('`', 1)
                    withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = codeBg, color = code, fontSize = 0.92.em())) { append(rest.substring(1, end)) }
                    i += end + 1
                }
                (rest.startsWith("**") || rest.startsWith("__")) && rest.indexOf(rest.take(2), 2) > 2 -> {
                    val end = rest.indexOf(rest.take(2), 2)
                    withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(inline(rest.substring(2, end), code, codeBg, link)) }
                    i += end + 2
                }
                rest.startsWith("~~") && rest.indexOf("~~", 2) > 2 -> {
                    val end = rest.indexOf("~~", 2)
                    withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { append(rest.substring(2, end)) }
                    i += end + 2
                }
                (rest.startsWith("*") || rest.startsWith("_")) && rest.length > 2 && rest[1] != ' ' && rest.indexOf(rest[0], 1) > 1 &&
                    (i == 0 || !s[i - 1].isLetterOrDigit()) -> {
                    val end = rest.indexOf(rest[0], 1)
                    withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(rest.substring(1, end)) }
                    i += end + 1
                }
                rest.startsWith("[") && Regex("^\\[([^\\]]+)]\\(([^)\\s]+)\\)").containsMatchIn(rest) -> {
                    val m = Regex("^\\[([^\\]]+)]\\(([^)\\s]+)\\)").find(rest)!!
                    withLink(LinkAnnotation.Url(m.groupValues[2], linkStyle)) { append(m.groupValues[1]) }
                    i += m.value.length
                }
                rest.startsWith("http://") || rest.startsWith("https://") -> {
                    val url = rest.takeWhile { !it.isWhitespace() && it != ')' }.trimEnd('.', ',', ';', ':')
                    withLink(LinkAnnotation.Url(url, linkStyle)) { append(url) }
                    i += url.length
                }
                else -> { append(s[i]); i++ }
            }
        }
    }

    private fun Double.em() = (this * 15).sp
}

@Composable
fun MarkdownText(markdown: String, modifier: Modifier = Modifier, color: Color = JC.c.text, fontSize: Int = 16) {
    val c = JC.c
    val blocks = remember(markdown) { Markdown.parse(markdown) }
    val codeBg = if (c.dark) Color.White.copy(alpha = 0.08f) else Color.Black.copy(alpha = 0.06f)
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for (b in blocks) {
            when (b) {
                is Markdown.Block.Heading -> Text(Markdown.inline(b.text, color, codeBg, c.link), color = color,
                    fontSize = when (b.level) { 1 -> 21.sp; 2 -> 19.sp; else -> 17.sp }, fontWeight = FontWeight.SemiBold)
                is Markdown.Block.Paragraph -> Text(Markdown.inline(b.text, color, codeBg, c.link), color = color, fontSize = fontSize.sp, lineHeight = (fontSize * 1.38).sp)
                is Markdown.Block.Item -> Row(Modifier.padding(start = (b.depth * 16).dp)) {
                    Text(b.marker, Modifier.width(if (b.marker == "•") 16.dp else 26.dp), color = c.text2, fontSize = fontSize.sp)
                    Text(Markdown.inline(b.text, color, codeBg, c.link), color = color, fontSize = fontSize.sp, lineHeight = (fontSize * 1.38).sp)
                }
                is Markdown.Block.Quote -> Row {
                    Box(Modifier.width(3.dp).height(20.dp).background(c.line))
                    Text(Markdown.inline(b.text, color, codeBg, c.link), Modifier.padding(start = 10.dp), color = c.text2, fontSize = fontSize.sp)
                }
                is Markdown.Block.Code -> Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(c.codeFill).horizontalScroll(rememberScrollState()).padding(12.dp)) {
                    Text(b.text, color = c.text, fontFamily = FontFamily.Monospace, fontSize = 13.sp)
                }
                Markdown.Block.Rule -> Box(Modifier.fillMaxWidth().height(1.dp).background(c.line))
            }
        }
    }
}
