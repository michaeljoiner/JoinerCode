package com.joinercode.android

import com.joinercode.android.ui.Fold
import com.joinercode.android.ui.Panes
import com.joinercode.android.ui.WindowShape
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PanesTest {
    // Pixel Fold sizes in dp (420 dpi): cover 411 x 797, inner 841 x 701 with the hinge at 420.5.
    private val cover = WindowShape(411f, 797f)
    private fun inner(state: String = "flat") = WindowShape(841f, 701f,
        Fold(vertical = true, separating = state == "half", halfOpened = state == "half", start = 420.5f, end = 420.5f))

    @Test fun coverScreenIsOneScreenWithABottomBar() {
        val p = Panes.of(cover)
        assertFalse(p.twoPane)
        assertFalse(p.rail)
        assertNull(p.tabletop)
    }

    @Test fun unfoldedSplitsAtTheHingeWithARail() {
        val p = Panes.of(inner())
        assertTrue(p.twoPane)
        assertTrue(p.rail)
        assertEquals(420.5f, p.listEnd)
        assertEquals(0f, p.gap)
        // Flat, the crease isn't in the way: the open agent may take the whole window.
        assertTrue(p.canWiden)
    }

    @Test fun bookPostureKeepsThePanesApartAndNeverWidens() {
        val shape = WindowShape(841f, 701f, Fold(vertical = true, separating = true, halfOpened = true, start = 410f, end = 430f))
        val p = Panes.of(shape)
        assertTrue(p.twoPane)
        assertEquals(410f, p.listEnd)
        assertEquals(20f, p.gap)
        assertFalse(p.canWiden)
        assertNull(p.tabletop)
    }

    @Test fun tabletopPutsTheHingeBetweenTopAndBottom() {
        val shape = WindowShape(701f, 841f, Fold(vertical = false, separating = true, halfOpened = true, start = 420f, end = 421f))
        val p = Panes.of(shape)
        assertEquals(Panes.Tabletop(420f, 1f), p.tabletop)
        // Without an agent open, the list still shows beside the placeholder: 701 dp is a medium width.
        assertTrue(p.twoPane)
        assertEquals(0f, p.gap)
    }

    @Test fun aFlatHorizontalFoldIsNotTabletop() {
        val shape = WindowShape(701f, 841f, Fold(vertical = false, separating = false, halfOpened = false, start = 420f, end = 420f))
        assertNull(Panes.of(shape).tabletop)
    }

    @Test fun aHingeTooCloseToAnEdgeFallsBackToAFixedList() {
        val shape = WindowShape(1000f, 700f, Fold(vertical = true, separating = false, halfOpened = false, start = 900f, end = 900f))
        val p = Panes.of(shape)
        assertTrue(p.twoPane)
        assertEquals(400f, p.listEnd)
        assertEquals(0f, p.gap)
    }

    @Test fun wideTabletWithoutAFoldGetsAFixedList() {
        val p = Panes.of(WindowShape(1280f, 800f))
        assertTrue(p.twoPane)
        assertEquals(440f, p.listEnd)
        assertTrue(p.canWiden)
    }

    @Test fun narrowMediumWindowKeepsOneScreenButUsesTheRail() {
        val p = Panes.of(WindowShape(620f, 900f))
        assertFalse(p.twoPane)
        assertTrue(p.rail)
    }
}
