package com.joinercode.android

import com.joinercode.android.protocol.HarnessInfo
import com.joinercode.android.protocol.coordinatorChoices
import org.junit.Assert.assertEquals
import org.junit.Test

class CoordinatorChoicesTest {
    private fun h(id: String, can: Boolean?, installed: Boolean = true) = HarnessInfo(id, installed = installed, canCoordinate = can)

    @Test fun offersTheAgentsTheComputerSaysCanCoordinateClaudeFirst() {
        val list = listOf(h("pi", true), h("agy", false), h("codex", true), h("claude", true), h("opencode2", true, installed = false))
        assertEquals(listOf("claude", "codex", "pi"), coordinatorChoices(list).map { it.id })
    }

    @Test fun anOlderComputerOffersClaudeCodeOnly() {
        assertEquals(listOf("claude"), coordinatorChoices(listOf(h("codex", null), h("claude", null))).map { it.id })
    }
}
