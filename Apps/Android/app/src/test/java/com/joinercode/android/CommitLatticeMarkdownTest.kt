package com.joinercode.android

import com.joinercode.android.feed.CommitLatticeMarkdown
import com.joinercode.android.feed.MarkdownBlock
import com.joinercode.android.ui.Markdown
import com.joinercode.android.ui.MarkdownBlockCache
import com.joinercode.android.ui.MarkdownStyleKey
import com.joinercode.android.ui.QI
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CommitLatticeMarkdownTest {
    private fun sample(sections: Int): String {
        val parts = arrayListOf("# Performance Report\n")
        for (i in 0 until sections) {
            parts.add(
                """
                ## Section $i

                Here is a realistic paragraph explaining change $i in `Sources/JoinerMCP/MCPServer.swift` with **bold** and *italic* runs across multiple words.

                ```swift
                func step$i(_ x: Int) -> Int {
                    // Blank line inside code fence must NOT split the block!

                    return x &* ${i + 1}
                }
                ```

                - Bullet one for section $i
                - Bullet two for section $i

                > Quoted verification note for section $i.

                | Metric | Before | After |
                | --- | --- | --- |
                | Tokens | 27761 | 665 |

                ---
                """.trimIndent()
            )
        }
        return parts.joinToString("\n\n")
    }

    @Test fun streamingMatchesFullParseExactly() {
        val doc = sample(6)
        val expected = CommitLatticeMarkdown.parseFull(doc)
        val engine = CommitLatticeMarkdown()
        var n = 0
        while (n < doc.length) {
            n = minOf(doc.length, n + 47)
            engine.update(doc.substring(0, n))
        }
        engine.finish()
        assertEquals(0, engine.fullReparses)
        assertEquals(expected, engine.committed)
        assertTrue(engine.committed.any { (it.kind as? MarkdownBlock.Kind.CodeBlock)?.language == "swift" })
        assertTrue(engine.committed.any { it.kind == MarkdownBlock.Kind.Table })
        assertTrue(engine.committed.any { it.kind == MarkdownBlock.Kind.List })
        assertTrue(engine.committed.any { it.kind == MarkdownBlock.Kind.Blockquote })
        assertTrue(engine.committed.any { it.kind == MarkdownBlock.Kind.ThematicBreak })
        assertTrue(engine.committed.any { it.kind == MarkdownBlock.Kind.Heading(2) })
    }

    @Test fun blankLineInsideAFenceDoesNotSplit() {
        val blocks = CommitLatticeMarkdown.parseFull("```kotlin\nval a = 1\n\nval b = 2\n```\n\nafter")
        assertEquals(2, blocks.size)
        assertEquals(MarkdownBlock.Kind.CodeBlock("kotlin"), blocks[0].kind)
        assertEquals(listOf("b0", "b1"), blocks.map { it.id })
    }

    @Test fun lateReferenceDefinitionTriggersOneFallbackReparse() {
        val engine = CommitLatticeMarkdown()
        val p1 = "See [the docs][d] for details.\n\nSecond paragraph.\n\n"
        engine.update(p1)
        assertEquals(2, engine.committed.size)
        assertEquals(0, engine.fullReparses)
        engine.update(p1 + "[d]: https://example.com\n")
        engine.finish()
        assertEquals(1, engine.fullReparses)
        assertEquals(3, engine.committed.size)
    }

    @Test fun nonAppendEditReparses() {
        val engine = CommitLatticeMarkdown()
        engine.update("one\n\ntwo\n\nthree")
        engine.update("uno\n\ntwo\n\nthree and more")
        assertEquals(1, engine.fullReparses)
        assertEquals("uno", engine.blocks.first().raw)
    }

    @Test fun committedBlocksAreNeverReparsedWhileStreaming() {
        val doc = sample(20)
        val engine = CommitLatticeMarkdown()
        var n = 0
        var chunks = 0
        while (n < doc.length) { n = minOf(doc.length, n + 60); engine.update(doc.substring(0, n)); chunks++ }
        engine.finish()
        // One parse per sealed block plus one per chunk for the tail: far below chunks * blocks.
        val full = CommitLatticeMarkdown.parseFull(doc).size
        assertTrue("parsed ${engine.blocksParsed}", engine.blocksParsed <= chunks + full)
        assertTrue(engine.blocksParsed < chunks * full / 4)
    }

    @Test fun hashIsFnv1a64() {
        // Known FNV-1a 64 values.
        assertEquals(-3750763034362895579L, CommitLatticeMarkdown.fnv1a(""))
        assertEquals(-5808556873153909620L, CommitLatticeMarkdown.fnv1a("a"))
    }

    @Test fun blockCacheParsesEachClosedBlockOnce() {
        val cache = MarkdownBlockCache()
        val style = MarkdownStyleKey(QI.Light.text, QI.Light.textMuted, QI.Light.accent)
        val b = CommitLatticeMarkdown.parseFull("Hello **world**\n\nSecond").first()
        cache.render(b, style); cache.render(b, style); cache.render(b, style)
        assertEquals(1, cache.misses)
        assertEquals(2, cache.hits)
    }

    @Test fun inlineScansByIndex() {
        val out = Markdown.inline("a **b *c* d** `e` ~~f~~ [g](http://x.y) http://z.w/p.", QI.Light.text, QI.Light.textMuted, QI.Light.accent)
        assertEquals("a b c d e f g http://z.w/p.", out.text)
        assertEquals("trailing ** and _ lone", Markdown.inline("trailing ** and _ lone", QI.Light.text, QI.Light.textMuted, QI.Light.accent).text)
    }
}
