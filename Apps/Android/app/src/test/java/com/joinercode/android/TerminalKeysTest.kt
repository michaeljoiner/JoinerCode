package com.joinercode.android

import com.joinercode.android.protocol.Command
import com.joinercode.android.store.RequestError
import com.joinercode.android.terminal.TerminalEngine
import com.joinercode.android.terminal.TerminalInput
import com.joinercode.android.terminal.TerminalKeys
import com.joinercode.android.terminal.TerminalKeys.Key
import com.joinercode.android.terminal.TerminalModes
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TerminalKeysTest {
    private val normal = TerminalModes()
    private val app = TerminalModes(applicationCursor = true)

    @Test fun plainKeys() {
        assertEquals("\u001b", TerminalKeys.key(Key.ESC, normal))
        assertEquals("\t", TerminalKeys.key(Key.TAB, normal))
        assertEquals("\r", TerminalKeys.key(Key.ENTER, normal))
        assertEquals("\u0003", TerminalKeys.key(Key.CTRL_C, normal))
        assertEquals("\u007f", TerminalKeys.key(Key.BACKSPACE, normal))
    }

    @Test fun arrowsFollowApplicationCursorMode() {
        assertEquals(listOf("\u001b[A", "\u001b[B", "\u001b[C", "\u001b[D"), listOf(Key.UP, Key.DOWN, Key.RIGHT, Key.LEFT).map { TerminalKeys.key(it, normal) })
        assertEquals(listOf("\u001bOA", "\u001bOB", "\u001bOC", "\u001bOD"), listOf(Key.UP, Key.DOWN, Key.RIGHT, Key.LEFT).map { TerminalKeys.key(it, app) })
    }

    @Test fun engineTracksTheModes() {
        val t = TerminalEngine(20, 5)
        t.feed("\u001b[?1h\u001b[?2004h".toByteArray())
        assertEquals(TerminalModes(applicationCursor = true, bracketedPaste = true), t.snapshot().modes)
        t.feed("\u001b[?1l".toByteArray())
        assertEquals(false, t.snapshot().modes.applicationCursor)
        t.feed("\u001bc".toByteArray())
        assertEquals(TerminalModes(), t.snapshot().modes)
    }

    @Test fun ctrlAppliesToTheFirstCharacter() {
        assertEquals("\u0001", TerminalKeys.ctrl('a'))
        assertEquals("\u0003", TerminalKeys.ctrl('C'))
        assertEquals("\u001b", TerminalKeys.ctrl('['))
        assertEquals("\u0000", TerminalKeys.ctrl(' '))
        assertEquals("\u007f", TerminalKeys.ctrl('?'))
        assertEquals("5", TerminalKeys.ctrl('5'))
        assertEquals("\u0004x", TerminalKeys.typed("dx", ctrl = true))
        assertEquals("ls\r", TerminalKeys.typed("ls\n", ctrl = false))
    }

    @Test fun pasteIsBracketedOnlyWhenAsked() {
        assertEquals("a\rb", TerminalKeys.paste("a\nb", normal))
        assertEquals("\u001b[200~a\rb\u001b[201~", TerminalKeys.paste("a\r\nb", TerminalModes(bracketedPaste = true)))
    }

    @Test fun inputBatchesInOrderAndStopsWhenRefused() = runTest {
        val sent = ArrayList<String>()
        val gate = CompletableDeferred<Unit>()
        var refuse = false
        val input = TerminalInput { s ->
            if (refuse) throw RequestError("not allowed from a phone")
            sent += s
            if (sent.size == 1) gate.await()
        }
        val job = launch { input.run() }
        input.type("a"); yield()
        input.type("b"); input.type("c")
        gate.complete(Unit); yield(); yield()
        assertEquals(listOf("a", "bc"), sent)
        assertNull(input.refused.value)
        refuse = true
        input.type("d"); yield(); yield()
        assertEquals("not allowed from a phone", input.refused.value)
        input.type("e"); yield()
        assertEquals(listOf("a", "bc"), sent)
        job.cancel()
        // The command the pane sends.
        assertEquals("""{"sendInput":{"sessionID":"s1","text":"\u001b"}}""", Command.SendInput("s1", "\u001b").toJson().toString())
    }
}
