package com.joinercode.android.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import com.joinercode.android.protocol.SessionState

/**
 * The app's original color names, kept so the screens that use them restyle without edits. Every
 * value is a Quiet Inbox token (Tokens.kt); `qi` carries the full token set.
 */
@Immutable
data class JCColors(
    val bg: Color,
    val surface: Color,
    val line: Color,
    val text: Color,
    val text2: Color,
    val accent: Color,
    val onAccent: Color,
    val amber: Color,
    val amberInk: Color,
    val orange: Color,
    val purple: Color,
    val green: Color,
    val red: Color,
    val codeFill: Color,
    val outgoing: Color,
    val incoming: Color,
    val link: Color,
    val dark: Boolean,
    val qi: QIColors,
)

private fun jcFrom(q: QIColors, dark: Boolean) = JCColors(
    bg = q.bg, surface = q.control, line = q.separator, text = q.text, text2 = q.textMuted,
    accent = q.accent, onAccent = q.onAccent, amber = q.attention, amberInk = q.onAttention,
    orange = q.attention, purple = q.coordinator, green = q.done, red = q.error, codeFill = q.panel,
    outgoing = q.accent, incoming = q.panel, link = q.accent, dark = dark, qi = q,
)

val DarkJC = jcFrom(QI.Dark, dark = true)

val LightJC = jcFrom(QI.Light, dark = false)

val LocalJC = staticCompositionLocalOf { DarkJC }

object JC {
    val c: JCColors @Composable get() = LocalJC.current
    /** The Quiet Inbox colors for the current theme. */
    val qi: QIColors @Composable get() = LocalJC.current.qi
}

/** Material's type scale, from QI.Typo. */
val QITypography = Typography(
    bodyLarge = QI.Typo.row,
    bodyMedium = QI.Typo.readerBody,
    bodySmall = QI.Typo.secondary,
    titleMedium = QI.Typo.rowStrong,
    titleSmall = QI.Typo.section,
    labelLarge = QI.Typo.button,
    labelMedium = QI.Typo.chip,
    labelSmall = QI.Typo.badge,
)

@Composable
fun JoinerTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val jc = if (dark) DarkJC else LightJC
    val q = jc.qi
    val scheme = if (dark) darkColorScheme(
        primary = q.accent, onPrimary = q.onAccent, background = q.bg, onBackground = q.text,
        surface = q.bg, onSurface = q.text, surfaceVariant = q.panel, onSurfaceVariant = q.textMuted,
        surfaceContainer = q.sidebar, surfaceContainerHigh = q.panel, surfaceContainerLow = q.sidebar,
        outline = q.separator, outlineVariant = q.separator, error = q.error, secondary = q.accent, tertiary = q.attention,
        // Selected chips.
        secondaryContainer = q.accent, onSecondaryContainer = q.onAccent,
    ) else lightColorScheme(
        primary = q.accent, onPrimary = q.onAccent, background = q.bg, onBackground = q.text,
        surface = q.bg, onSurface = q.text, surfaceVariant = q.panel, onSurfaceVariant = q.textMuted,
        surfaceContainer = q.sidebar, surfaceContainerHigh = q.panel, surfaceContainerLow = q.sidebar,
        outline = q.separator, outlineVariant = q.separator, error = q.error, secondary = q.accent, tertiary = q.attention,
        // Selected chips.
        secondaryContainer = q.accent, onSecondaryContainer = q.onAccent,
    )
    CompositionLocalProvider(LocalJC provides jc) {
        MaterialTheme(colorScheme = scheme, typography = QITypography, content = content)
    }
}

/**
 * Color for a state's mark, matching the Mac. Color means "needs you" or "failed"; working and
 * starting carry the accent (the spinner). Everything else is quiet.
 */
fun SessionState.color(c: JCColors): Color = when (this) {
    SessionState.NEEDS_INPUT -> c.qi.attention
    SessionState.ERROR -> c.qi.error
    SessionState.WORKING, SessionState.STARTING -> c.qi.accent
    SessionState.DONE, SessionState.READY, SessionState.RATE_LIMITED, SessionState.WAITING_FOR_RESOURCES,
    SessionState.PARKED, SessionState.EXITED -> c.qi.textMuted
}

/** Only "needs you" and an error stand out in words, in the text variants of their colors. */
fun SessionState.labelColor(c: JCColors): Color = when (this) {
    SessionState.NEEDS_INPUT -> c.qi.attentionText
    SessionState.ERROR -> c.qi.errorText
    else -> c.qi.textMuted
}

/** A color from data (project and harness colors). */
fun hexColor(hex: String, fallback: Color = QI.Dark.textMuted): Color {
    val s = hex.trimStart('#')
    if (s.length != 6) return fallback
    val v = s.toLongOrNull(16) ?: return fallback
    return Color(0xFF000000 or v)
}
