package com.joinercode.android

import com.joinercode.android.ui.TerminalText
import org.junit.Assert.assertEquals
import org.junit.Test

class TerminalTextTest {
    @Test fun defaultFollowsTheWindowSizeClass() {
        assertEquals(14f, TerminalText.defaultSize(411f, 797f))   // Pixel Fold cover screen
        assertEquals(15f, TerminalText.defaultSize(701f, 841f))   // inner screen, rotated
        assertEquals(16f, TerminalText.defaultSize(841f, 701f))   // inner screen
    }

    @Test fun aPickedSizeWinsOverTheDefault() {
        assertEquals(18f, TerminalText.size(18f, 411f, 797f))
        assertEquals(14f, TerminalText.size(null, 411f, 797f))
    }

    @Test fun sizesStayInRangeOnHalfSteps() {
        assertEquals(TerminalText.MIN, TerminalText.clamp(3f))
        assertEquals(TerminalText.MAX, TerminalText.clamp(40f))
        assertEquals(13.5f, TerminalText.clamp(13.6f))
        assertEquals(14f, TerminalText.clamp(13.8f))
    }
}
