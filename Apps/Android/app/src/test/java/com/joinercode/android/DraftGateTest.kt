package com.joinercode.android

import com.joinercode.android.ui.DraftGate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DraftGateTest {
    @Test fun blankTextIsNotSent() {
        val gate = DraftGate()
        assertNull(gate.take(""))
        assertNull(gate.take("  \n "))
    }

    @Test fun takesTheTrimmedText() {
        assertEquals("hello", DraftGate().take("  hello \n")?.text)
    }

    @Test fun failedSendRestoresIntoAnEmptyField() {
        val gate = DraftGate()
        val taken = gate.take("retry me")!!
        assertTrue(gate.canRestore(taken, ""))
    }

    @Test fun failedSendDoesNotOverwriteNewTyping() {
        val gate = DraftGate()
        val taken = gate.take("old")!!
        assertFalse(gate.canRestore(taken, "new"))
    }

    @Test fun failedSendDoesNotRestoreAfterALaterSend() {
        val gate = DraftGate()
        val first = gate.take("one")!!
        val second = gate.take("two")!!
        assertFalse(gate.canRestore(first, ""))
        assertTrue(gate.canRestore(second, ""))
    }
}
