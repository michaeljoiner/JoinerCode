package com.joinercode.android

import com.joinercode.android.terminal.TerminalEngine
import com.joinercode.android.terminal.TerminalMirror
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalEngineTest {
    private fun engine(cols: Int = 20, rows: Int = 5) = TerminalEngine(cols, rows, scrollbackLimit = 100)
    private fun TerminalEngine.feed(s: String) = feed(s.toByteArray())
    private fun TerminalEngine.lines() = snapshot().rows.map { it.text }

    @Test fun printsAndBreaksLines() {
        val t = engine()
        t.feed("hello\r\nworld")
        assertEquals(listOf("hello", "world"), t.lines())
        assertEquals(5 to 1, t.cursor)
    }

    @Test fun overwritesAfterCarriageReturnAndCursorMoves() {
        val t = engine()
        t.feed("abcdef\rXY\u001b[2CZ")
        assertEquals("XYcdZf", t.screenText()[0])
        t.feed("\u001b[3;4Hq")
        assertEquals("   q", t.screenText()[2])
        t.feed("\u001b[2A\u001b[1Gr")
        assertEquals("rYcdZf", t.screenText()[0])
    }

    @Test fun erasesLinesAndScreen() {
        val t = engine()
        t.feed("one\r\ntwo\r\nthree\u001b[2;2H\u001b[K")
        assertEquals(listOf("one", "t", "three"), t.screenText().take(3))
        t.feed("\u001b[2J")
        assertTrue(t.lines().isEmpty())
    }

    @Test fun scrollsIntoScrollbackAndKeepsLineIdentity() {
        val t = engine(rows = 3)
        t.feed("a\r\nb\r\nc")
        val firstID = t.snapshot().rows.first().id
        t.feed("\r\nd\r\ne")
        val rows = t.snapshot().rows
        assertEquals(listOf("a", "b", "c", "d", "e"), rows.map { it.text })
        assertEquals(firstID, rows.first().id)
    }

    @Test fun clearScrollbackWithED3() {
        val t = engine(rows = 2)
        t.feed("a\r\nb\r\nc\u001b[3J")
        assertEquals(listOf("b", "c"), t.lines())
    }

    @Test fun wrapsAtTheTerminalWidth() {
        val t = engine(cols = 4)
        t.feed("abcdef")
        assertEquals(listOf("abcd", "ef"), t.screenText().take(2))
    }

    @Test fun takesTheMacSizeFromTheReport() {
        val t = engine(cols = 260, rows = 60)
        t.feed("\u001b[8;30;100t")
        assertEquals(100, t.cols)
        assertEquals(30, t.rows)
    }

    @Test fun sizeReportSplitAcrossChunks() {
        val t = engine(cols = 260, rows = 60)
        t.feed("\u001b[8;3")
        t.feed("0;10")
        t.feed("0tok")
        assertEquals(100, t.cols)
        assertEquals(listOf("ok"), t.lines())
    }

    @Test fun utf8SplitAcrossChunks() {
        val t = engine()
        val bytes = "é✓".toByteArray()
        t.feed(bytes.copyOfRange(0, 1)); t.feed(bytes.copyOfRange(1, 4)); t.feed(bytes.copyOfRange(4, bytes.size))
        assertEquals(listOf("é✓"), t.lines())
    }

    @Test fun sgrColorsBecomeSpans() {
        val t = engine()
        t.feed("a\u001b[31mred\u001b[0m b\u001b[38;2;1;2;3mx\u001b[38;5;200my\u001b[1;7mz")
        val row = t.snapshot().rows.single()
        assertEquals("ared bxyz", row.text)
        val red = row.spans.first { it.start == 1 }
        assertEquals(4, red.end); assertEquals(1, red.fg)
        assertEquals(TerminalEngine.rgb(1, 2, 3), row.spans.first { it.start == 6 }.fg)
        assertEquals(200, row.spans.first { it.start == 7 }.fg)
        val z = row.spans.first { it.start == 8 }
        assertTrue(z.flags and TerminalEngine.BOLD != 0 && z.flags and TerminalEngine.INVERSE != 0)
    }

    @Test fun colonFormTrueColor() {
        val t = engine()
        t.feed("\u001b[38:2::9:8:7mq")
        assertEquals(TerminalEngine.rgb(9, 8, 7), t.snapshot().rows.single().spans.single().fg)
    }

    @Test fun oscAndDcsAreSkipped() {
        val t = engine()
        t.feed("\u001b]0;title\u0007a\u001b]8;;http://x\u001b\\b\u001bPq#0\u001b\\c")
        assertEquals(listOf("abc"), t.lines())
    }

    @Test fun alternateScreenComesBack() {
        val t = engine()
        t.feed("main\u001b[?1049hALT")
        assertEquals(listOf("ALT"), t.lines().map { it.trim() })
        t.feed("\u001b[?1049l")
        assertEquals(listOf("main"), t.lines())
    }

    @Test fun resetEmptiesEverything() {
        val t = engine(rows = 2)
        t.feed("a\r\nb\r\nc\u001bc")
        assertTrue(t.lines().isEmpty())
        t.feed("x")
        assertEquals(listOf("x"), t.lines())
    }

    @Test fun blankRunsFoldAndBoxEdgesTrim() {
        val t = engine(cols = 12, rows = 6)
        t.feed("a\r\n\r\n\r\nb\r\n│ hi      │")
        assertEquals(listOf("a", "", "b", "│ hi"), t.lines())
        val rule = engine(cols = 12)
        rule.feed("────────────")
        assertTrue(rule.snapshot().rows.single().isRule)
    }

    @Test fun insertAndDeleteLinesStayOnScreen() {
        val t = engine(rows = 3)
        t.feed("1\r\n2\r\n3\u001b[1;1H\u001b[L")
        assertEquals(listOf("", "1", "2"), t.screenText())
        t.feed("\u001b[M")
        assertEquals(listOf("1", "2", ""), t.screenText())
        assertFalse(t.lines().contains("3"))
    }

    @Test fun wideCharactersTakeTwoColumns() {
        val t = engine(cols = 5)
        t.feed("日本x")
        assertEquals("日本x", t.screenText()[0])
        assertEquals(4 to 0, t.cursor)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun mirrorPublishesAfterTheStreamEnds() = runTest {
        val mirror = TerminalMirror(paintDelayMs = 10, engineDispatcher = StandardTestDispatcher(testScheduler))
        mirror.run(flow { emit("hi\r\n".toByteArray()); emit("\u001b[32mthere".toByteArray()) })
        val s = mirror.state.value
        assertTrue(s.ended)
        assertEquals(listOf("hi", "there"), s.rows.map { it.text })
    }
}
