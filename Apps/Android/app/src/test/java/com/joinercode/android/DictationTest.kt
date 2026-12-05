package com.joinercode.android

import com.joinercode.android.ui.DictationText
import com.joinercode.android.ui.SessionGate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DictationTest {
    @Test fun joinAddsOneSpace() = assertEquals("hello world", DictationText.join("hello", "world"))
    @Test fun joinIntoEmptyField() = assertEquals("world", DictationText.join("", " world "))
    @Test fun joinAfterTrailingSpace() = assertEquals("hello world", DictationText.join("hello ", "world"))
    @Test fun joinAfterNewline() = assertEquals("hello\nworld", DictationText.join("hello\n", "world"))
    @Test fun blankTranscriptKeepsText() = assertEquals("hello", DictationText.join("hello", "  "))
    @Test fun blankBaseDropsWhitespace() = assertEquals("hi", DictationText.join("  ", "hi"))

    @Test fun staleSessionsAreIgnored() {
        val g = SessionGate()
        val a = g.next()
        assertTrue(g.isCurrent(a))
        val b = g.next()
        assertFalse(g.isCurrent(a))
        assertTrue(g.isCurrent(b))
        g.invalidate()
        assertFalse(g.isCurrent(b))
    }

    @Test fun silenceRestartsOthersStop() {
        assertEquals(DictationText.ErrorAction.Restart, DictationText.classify(DictationText.ERROR_NO_MATCH))
        assertEquals(DictationText.ErrorAction.Restart, DictationText.classify(DictationText.ERROR_SPEECH_TIMEOUT))
        for (e in listOf(DictationText.ERROR_CLIENT, DictationText.ERROR_RECOGNIZER_BUSY, DictationText.ERROR_AUDIO, 99)) {
            assertTrue(DictationText.classify(e) is DictationText.ErrorAction.Stop)
        }
    }
}
