package com.joinercode.android

import com.joinercode.android.app.ViewMode
import com.joinercode.android.ui.AgentPane
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Which pane the agent screen shows: a chat session never reaches the terminal. */
class AgentPaneTest {
    @Test fun chatSessionAlwaysShowsTheReader() {
        // Even while the transcript is loading, after the owner last picked Terminal for this harness, or with no Reader yet.
        assertEquals(ViewMode.READER, AgentPane.choose(true, null, false, null, isRunning = true))
        assertEquals(ViewMode.READER, AgentPane.choose(true, true, false, ViewMode.TERMINAL, isRunning = true))
        assertEquals(ViewMode.READER, AgentPane.choose(true, false, false, ViewMode.TERMINAL, isRunning = true))
        assertEquals(ViewMode.READER, AgentPane.choose(true, false, false, null, isRunning = false))
    }

    @Test fun terminalSessionWithATranscriptShowsTheReaderUnlessPicked() {
        assertEquals(ViewMode.READER, AgentPane.choose(false, true, false, null, isRunning = true))
        assertEquals(ViewMode.READER, AgentPane.choose(null, true, false, null, isRunning = true))
        assertEquals(ViewMode.TERMINAL, AgentPane.choose(false, true, false, ViewMode.TERMINAL, isRunning = true))
        // A load error still opens the Reader, which says why.
        assertEquals(ViewMode.READER, AgentPane.choose(false, null, true, null, isRunning = true))
    }

    @Test fun terminalSessionWithoutATranscriptShowsTheTerminal() {
        assertEquals(ViewMode.TERMINAL, AgentPane.choose(false, false, false, null, isRunning = true))
        assertEquals(ViewMode.TERMINAL, AgentPane.choose(null, false, false, null, isRunning = false))
        // Picked Reader on a running session: the Reader opens and explains there is nothing yet.
        assertEquals(ViewMode.READER, AgentPane.choose(false, false, false, ViewMode.READER, isRunning = true))
        // Ended with no transcript: the terminal, whatever was picked.
        assertEquals(ViewMode.TERMINAL, AgentPane.choose(false, false, false, ViewMode.READER, isRunning = false))
    }

    @Test fun stillLoadingIsUndecided() {
        assertNull(AgentPane.choose(false, null, false, null, isRunning = true))
        assertEquals(ViewMode.TERMINAL, AgentPane.choose(false, null, false, ViewMode.TERMINAL, isRunning = true))
    }
}
