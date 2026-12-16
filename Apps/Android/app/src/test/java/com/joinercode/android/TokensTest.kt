package com.joinercode.android

import androidx.compose.ui.graphics.toArgb
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.ui.DarkJC
import com.joinercode.android.ui.LightJC
import com.joinercode.android.ui.QI
import com.joinercode.android.ui.QIColors
import com.joinercode.android.ui.color
import org.junit.Assert.assertEquals
import org.junit.Test

/** Pins the Quiet Inbox palette. */
class TokensTest {
    private fun hex(c: androidx.compose.ui.graphics.Color) = c.toArgb() and 0xFFFFFF
    private fun alpha(c: androidx.compose.ui.graphics.Color) = Math.round(c.alpha * 100) / 100f

    private val solid: List<Triple<String, (QIColors) -> androidx.compose.ui.graphics.Color, Pair<Int, Int>>> = listOf(
        Triple("bg", { it.bg }, 0xFFFFFF to 0x1C1C1E),
        Triple("sidebar", { it.sidebar }, 0xF5F5F7 to 0x161618),
        Triple("panel", { it.panel }, 0xFAFAFB to 0x232325),
        Triple("separator", { it.separator }, 0xE5E5EA to 0x2C2C2E),
        Triple("text", { it.text }, 0x1D1D1F to 0xF5F5F7),
        Triple("textMuted", { it.textMuted }, 0x6E6E73 to 0x98989D),
        Triple("accent", { it.accent }, 0x0A7AFF to 0x4DA3FF),
        Triple("onAccent", { it.onAccent }, 0xFFFFFF to 0x0B0B0F),
        Triple("attention", { it.attention }, 0xFF9F0A to 0xFFB340),
        Triple("onAttention", { it.onAttention }, 0x1D1D1F to 0x1D1D1F),
        Triple("attentionText", { it.attentionText }, 0xA85A00 to 0xFFB340),
        Triple("error", { it.error }, 0xE5484D to 0xFF6369),
        Triple("errorText", { it.errorText }, 0xC62A2F to 0xFF6369),
        Triple("done", { it.done }, 0x30A46C to 0x4CC38A),
        Triple("selection", { it.selection }, 0xE8E8ED to 0x2C2C2E),
        Triple("inset", { it.inset }, 0xF0F0F3 to 0x141416),
        Triple("coordinator", { it.coordinator }, 0x7A5AF8 to 0xA78BFA),
    )

    @Test fun paletteHexValues() {
        for ((name, pick, values) in solid) {
            assertEquals("$name light", values.first, hex(pick(QI.Light)))
            assertEquals("$name dark", values.second, hex(pick(QI.Dark)))
            assertEquals("$name light alpha", 1f, alpha(pick(QI.Light)))
            assertEquals("$name dark alpha", 1f, alpha(pick(QI.Dark)))
        }
    }

    @Test fun derivedFills() {
        assertEquals(0.05f, alpha(QI.Light.hover)); assertEquals(0.06f, alpha(QI.Dark.hover))
        assertEquals(0.07f, alpha(QI.Light.control)); assertEquals(0.08f, alpha(QI.Dark.control))
        assertEquals(0x1D1D1F, hex(QI.Light.hover)); assertEquals(0xF5F5F7, hex(QI.Dark.control))
        assertEquals(0.25f, alpha(QI.Dark.attentionHalo)); assertEquals(0xFFB340, hex(QI.Dark.attentionHalo))
        assertEquals(0.14f, alpha(QI.Light.diffAddBg)); assertEquals(0x30A46C, hex(QI.Light.diffAddBg))
        assertEquals(0.14f, alpha(QI.Dark.diffRemoveBg)); assertEquals(0xFF6369, hex(QI.Dark.diffRemoveBg))
    }

    @Test fun oldNamesAreAliases() {
        assertEquals(QI.Dark.attention, DarkJC.amber)
        assertEquals(QI.Dark.accent, DarkJC.accent)
        assertEquals(QI.Dark.textMuted, DarkJC.text2)
        assertEquals(QI.Light.separator, LightJC.line)
        assertEquals(QI.Light.error, LightJC.red)
    }

    @Test fun stateColorsKeepTheBudget() {
        assertEquals(QI.Dark.attention, SessionState.NEEDS_INPUT.color(DarkJC))
        assertEquals(QI.Dark.error, SessionState.ERROR.color(DarkJC))
        assertEquals(QI.Dark.accent, SessionState.WORKING.color(DarkJC))
        assertEquals(QI.Dark.accent, SessionState.STARTING.color(DarkJC))
        for (s in listOf(SessionState.DONE, SessionState.READY, SessionState.RATE_LIMITED,
                SessionState.WAITING_FOR_RESOURCES, SessionState.PARKED, SessionState.EXITED)) {
            assertEquals(s.name, QI.Dark.textMuted, s.color(DarkJC))
        }
    }
}
