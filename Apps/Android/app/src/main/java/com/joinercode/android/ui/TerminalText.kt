package com.joinercode.android.ui

import androidx.window.core.layout.WindowSizeClass
import androidx.window.core.layout.computeWindowSizeClass

/**
 * The terminal's text size in sp. Sp follows the system font size, so a larger system font makes the
 * terminal larger too. Without a size picked in Settings or by pinching, it follows the window: 14 on a phone
 * or the cover screen, larger on the inner screen and tablets.
 */
object TerminalText {
    const val MIN = 9f
    const val MAX = 24f

    fun defaultSize(widthDp: Float, heightDp: Float): Float {
        val size = WindowSizeClass.BREAKPOINTS_V1.computeWindowSizeClass(widthDp, heightDp)
        return when {
            size.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_EXPANDED_LOWER_BOUND) -> 16f
            size.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_MEDIUM_LOWER_BOUND) -> 15f
            else -> 14f
        }
    }

    /** The picked size, else the window's default; always within the slider's range. */
    fun size(picked: Float?, widthDp: Float, heightDp: Float): Float = clamp(picked ?: defaultSize(widthDp, heightDp))

    /** Half-sp steps, so a pinch and the slider land on the same values. */
    fun clamp(sp: Float): Float = (Math.round(sp.coerceIn(MIN, MAX) * 2f) / 2f)
}
