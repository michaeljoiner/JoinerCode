package com.joinercode.android.ui

import androidx.window.core.layout.WindowSizeClass
import androidx.window.core.layout.computeWindowSizeClass

/**
 * A fold or hinge, in dp from the window's top-left corner. A vertical one runs top to bottom and splits left
 * from right; `start` and `end` are its edges across that axis (x for vertical, y for horizontal).
 */
data class Fold(val vertical: Boolean, val separating: Boolean, val halfOpened: Boolean, val start: Float, val end: Float)

/** The window in dp, and its fold when there is one. */
data class WindowShape(val width: Float, val height: Float, val fold: Fold? = null)

/** Where the screens go for one window shape. Pure, so the decisions are unit tested. */
data class Panes(
    /** The list (agents, inbox or settings) and the open screen side by side. */
    val twoPane: Boolean,
    /** A navigation rail on the left instead of the bottom bar. */
    val rail: Boolean,
    /** Two panes: where the rail and list end, in dp from the window's left edge. */
    val listEnd: Float = 0f,
    /** Two panes: the hinge's width, kept empty between the list and the open screen. */
    val gap: Float = 0f,
    /** The open screen may take the whole window: nothing splits it, or the fold lies flat. */
    val canWiden: Boolean = false,
    /** Half opened with the hinge across: the agent's screen above it, its keys and message box below. */
    val tabletop: Tabletop? = null,
) {
    data class Tabletop(val top: Float, val gap: Float)

    companion object {
        const val RAIL = 80f
        private const val MIN_LIST = 240f
        private const val MIN_DETAIL = 340f
        private const val MIN_TABLETOP_TOP = 200f
        private const val MIN_TABLETOP_BOTTOM = 160f

        fun of(w: WindowShape): Panes {
            val size = WindowSizeClass.BREAKPOINTS_V1.computeWindowSizeClass(w.width, w.height)
            val tabletop = w.fold
                ?.takeIf { !it.vertical && it.halfOpened && it.start >= MIN_TABLETOP_TOP && w.height - it.end >= MIN_TABLETOP_BOTTOM }
                ?.let { Tabletop(it.start, it.end - it.start) }
            if (!size.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_MEDIUM_LOWER_BOUND)) {
                return Panes(twoPane = false, rail = false, tabletop = tabletop)
            }
            // A vertical hinge with room on both sides: the list ends at it and the open screen starts after it.
            val hinge = w.fold?.takeIf { it.vertical && it.start - RAIL >= MIN_LIST && w.width - it.end >= MIN_DETAIL }
            if (hinge != null) {
                return Panes(true, true, hinge.start, hinge.end - hinge.start, canWiden = !hinge.separating, tabletop = tabletop)
            }
            val listEnd = (w.width * 0.4f).coerceIn(RAIL + 260f, RAIL + 360f)
            if (w.width - listEnd < MIN_DETAIL) return Panes(twoPane = false, rail = true, tabletop = tabletop)
            return Panes(true, true, listEnd, 0f, canWiden = true, tabletop = tabletop)
        }
    }
}
