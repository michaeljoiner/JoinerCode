package com.joinercode.android

import com.joinercode.android.app.ViewMode
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.HarnessInfo
import com.joinercode.android.protocol.ModelChoice
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionDriverCapabilities
import com.joinercode.android.store.StoreState
import com.joinercode.android.ui.AgentMenuSpec
import com.joinercode.android.ui.AgentMenuSpec.Group
import com.joinercode.android.ui.AgentMenuSpec.Item
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The agent "..." menu: groups in the shared order, items that don't apply left out. */
class AgentMenuTest {
    private val claude = HarnessInfo("claude", "Claude Code", installed = true, models = listOf(ModelChoice("opus", "Opus")),
        effortLevels = listOf("low", "high"), chatDriver = "claudePipe", startsInChat = true)
    private val generic = HarnessInfo("generic", "Shell", installed = true)
    private val caps = SessionDriverCapabilities(interrupt = true, resume = true, checkpoints = true, canHandoffToTerminal = true,
        permissionModes = listOf("default", "plan"), compact = true, liveModel = true)
    private val state = StoreState(harnesses = listOf(claude, generic), hasSnapshot = true,
        features = setOf(DaemonFeature.CHAT_DRIVERS_V2, DaemonFeature.CHAT_FIRST, DaemonFeature.PERMISSION_MODES, DaemonFeature.TELEMETRY_REPORT))

    private fun items(s: Session, readOnly: Boolean = false, subagents: Int = 0, pane: ViewMode? = ViewMode.READER, st: StoreState = state) =
        AgentMenuSpec.sections(s, st, readOnly, subagents, pane)

    private fun flat(sections: List<AgentMenuSpec.Section>) = sections.flatMap { it.items }

    @Test fun chatSessionHasTheThreeGroupsInOrder() {
        val s = Session("a", harnessID = "claude", state = "working", chatMode = true, driverCapabilities = caps)
        val sections = items(s, subagents = 2)
        assertEquals(listOf(Group.CONTROL, Group.VIEW, Group.SESSION), sections.map { it.group })
        assertEquals(listOf(Item.STOP, Item.RESTART, Item.COMPACT, Item.HAND_OFF, Item.FORK), sections[0].items)
        assertEquals(listOf(Item.STEPS, Item.SUBAGENTS, Item.OPEN_IN_TERMINAL), sections[1].items)
        assertEquals(listOf(Item.MODEL, Item.PERMISSIONS, Item.CHECKPOINTS, Item.FILES, Item.USAGE, Item.RENAME), sections[2].items)
        // A chat session has no way to the terminal pane other than Open in Terminal.
        assertFalse(Item.SHOW_TERMINAL in flat(sections))
        assertFalse(Item.BACK_TO_CHAT in flat(sections))
    }

    @Test fun terminalSessionWithADriverOffersBackToChat() {
        val s = Session("a", harnessID = "claude", state = "working", chatMode = false, driverCapabilities = caps)
        val all = flat(items(s, pane = ViewMode.TERMINAL))
        assertTrue(Item.BACK_TO_CHAT in all)
        assertFalse(Item.OPEN_IN_TERMINAL in all)
        assertTrue(Item.SHOW_READER in all)
        assertTrue(Item.SHOW_TERMINAL in flat(items(s, pane = ViewMode.READER)))
    }

    @Test fun genericSessionHasNoChatItems() {
        val s = Session("g", harnessID = "generic", state = "working")
        val all = flat(items(s, pane = ViewMode.TERMINAL))
        assertFalse(Item.BACK_TO_CHAT in all)
        assertFalse(Item.OPEN_IN_TERMINAL in all)
        assertFalse(Item.COMPACT in all)
        assertFalse(Item.MODEL in all)
        assertFalse(Item.CHECKPOINTS in all)
        assertEquals(listOf(Item.STOP, Item.RESTART), items(s)[0].items)
    }

    @Test fun endedSessionOffersResumeOnly() {
        val s = Session("e", harnessID = "claude", state = "exited", chatMode = true, driverCapabilities = caps)
        val sections = items(s)
        assertEquals(listOf(Item.RESUME), sections.first { it.group == Group.CONTROL }.items)
        val all = flat(sections)
        assertFalse(Item.STOP in all)
        assertFalse(Item.OPEN_IN_TERMINAL in all)
        assertFalse(Item.MODEL in all)
        assertTrue(Item.FILES in all)
    }

    @Test fun coordinatorHasNoRename() {
        val s = Session("a", harnessID = "claude", state = "working", role = "coordinator", driverCapabilities = caps)
        assertFalse(Item.RENAME in flat(items(s)))
        assertEquals("Coordinator", s.copy(title = "upda").displayTitle)
    }

    @Test fun watchOnlyPhoneCanOnlyLook() {
        val s = Session("a", harnessID = "claude", state = "working", chatMode = true, driverCapabilities = caps)
        val sections = items(s, readOnly = true)
        assertFalse(sections.any { it.group == Group.CONTROL })
        val all = flat(sections)
        assertFalse(Item.RENAME in all)
        assertFalse(Item.PERMISSIONS in all)
        assertTrue(Item.STEPS in all)
    }

    @Test fun olderDaemonKeepsTheClaudeOnlyCompact() {
        val old = StoreState(harnesses = listOf(claude.copy(chatDriver = null, startsInChat = null)), hasSnapshot = true,
            features = setOf(DaemonFeature.CHAT_DRIVERS_V2))
        val s = Session("a", harnessID = "claude", state = "working", driverCapabilities = caps.copy(compact = null))
        assertTrue(Item.COMPACT in flat(items(s, st = old)))
    }

    @Test fun coordinatorMenu() {
        val s = Session("c", harnessID = "claude", state = "working", role = "coordinator")
        val all = flat(items(s, pane = ViewMode.TERMINAL))
        assertTrue(Item.STOP in all)
        assertTrue(Item.SHOW_READER in all)
        assertFalse(Item.OPEN_IN_TERMINAL in all)
        assertFalse(Item.BACK_TO_CHAT in all)
    }
}
