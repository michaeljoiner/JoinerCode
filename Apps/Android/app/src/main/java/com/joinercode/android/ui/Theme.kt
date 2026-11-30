package com.joinercode.android.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import com.joinercode.android.protocol.SessionState

/** The palette of Apps/iOS/Shared/Palette.swift (the Mac's), with a light counterpart. */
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
)

val DarkJC = JCColors(
    bg = Color(0xFF0B0B0C), surface = Color.White.copy(alpha = 0.07f), line = Color.White.copy(alpha = 0.12f),
    text = Color(0xFFF5F5F7), text2 = Color(0xFFEBEBF5).copy(alpha = 0.62f),
    accent = Color(0xFF64D2FF), onAccent = Color(0xFF04202B),
    amber = Color(0xFFFFB340), amberInk = Color(0xFF241500), orange = Color(0xFFFF9F0A), purple = Color(0xFFBF5AF2),
    green = Color(0xFF30D158), red = Color(0xFFFF453A), codeFill = Color.Black.copy(alpha = 0.35f),
    outgoing = Color(0xFF0A84FF), incoming = Color(0xFF3A3A3C), link = Color(0xFF64D2FF), dark = true,
)

val LightJC = JCColors(
    bg = Color(0xFFF7F7F8), surface = Color.Black.copy(alpha = 0.05f), line = Color.Black.copy(alpha = 0.10f),
    text = Color(0xFF1C1C1E), text2 = Color(0xFF3C3C43).copy(alpha = 0.68f),
    accent = Color(0xFF0A7EA8), onAccent = Color.White,
    amber = Color(0xFFE69500), amberInk = Color(0xFF241500), orange = Color(0xFFE07800), purple = Color(0xFF9B3FD0),
    green = Color(0xFF1E9E45), red = Color(0xFFE5332A), codeFill = Color.Black.copy(alpha = 0.05f),
    outgoing = Color(0xFF007AFF), incoming = Color(0xFFE9E9EB), link = Color(0xFF0060CC), dark = false,
)

val LocalJC = staticCompositionLocalOf { DarkJC }

object JC {
    val c: JCColors @Composable get() = LocalJC.current
}

@Composable
fun JoinerTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val jc = if (dark) DarkJC else LightJC
    val scheme = if (dark) darkColorScheme(
        primary = jc.accent, onPrimary = jc.onAccent, background = jc.bg, onBackground = jc.text,
        surface = jc.bg, onSurface = jc.text, surfaceVariant = Color(0xFF1C1C1E), onSurfaceVariant = jc.text2,
        surfaceContainer = Color(0xFF161618), surfaceContainerHigh = Color(0xFF1C1C1E), surfaceContainerLow = Color(0xFF121214),
        outline = jc.line, outlineVariant = jc.line, error = jc.red, secondary = jc.accent, tertiary = jc.amber,
    ) else lightColorScheme(
        primary = jc.accent, onPrimary = jc.onAccent, background = jc.bg, onBackground = jc.text,
        surface = jc.bg, onSurface = jc.text, onSurfaceVariant = jc.text2,
        surfaceContainer = Color(0xFFEFEFF2), surfaceContainerHigh = Color.White, surfaceContainerLow = Color(0xFFF2F2F5),
        outline = jc.line, outlineVariant = jc.line, error = jc.red, secondary = jc.accent, tertiary = jc.amber,
    )
    CompositionLocalProvider(LocalJC provides jc) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}

/** Accent colour for a state, matching the Mac. */
fun SessionState.color(c: JCColors): Color = when (this) {
    SessionState.NEEDS_INPUT -> c.amber
    SessionState.WORKING -> c.accent
    SessionState.DONE -> c.green
    SessionState.ERROR -> c.red
    SessionState.RATE_LIMITED -> c.orange
    SessionState.WAITING_FOR_RESOURCES -> c.purple
    SessionState.STARTING -> c.accent.copy(alpha = 0.6f)
    SessionState.READY -> c.green.copy(alpha = 0.8f)
    SessionState.PARKED, SessionState.EXITED -> c.text2
}

/** Only the states that ask for something are coloured in words. */
fun SessionState.labelColor(c: JCColors): Color = when (this) {
    SessionState.NEEDS_INPUT, SessionState.ERROR, SessionState.DONE -> color(c)
    else -> c.text2
}

fun hexColor(hex: String, fallback: Color = Color.Gray): Color {
    val s = hex.trimStart('#')
    if (s.length != 6) return fallback
    val v = s.toLongOrNull(16) ?: return fallback
    return Color(0xFF000000 or v)
}
