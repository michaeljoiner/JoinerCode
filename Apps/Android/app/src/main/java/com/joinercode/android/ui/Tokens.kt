package com.joinercode.android.ui

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp

/**
 * Quiet Inbox design tokens. The only place in the app that
 * spells a color value; `JCColors` in Theme.kt is built from these. Type and metrics are the phone
 * column. Fonts are the system's (FontFamily.Default and FontFamily.Monospace).
 */
@Immutable
data class QIColors(
    /** Content background, Reader. */
    val bg: Color,
    /** The tab bar and the list background. */
    val sidebar: Color,
    /** Cards, composer, code blocks, popovers. */
    val panel: Color,
    /** Hairlines and 1 px borders. */
    val separator: Color,
    val text: Color,
    /** Secondary text, icons, the done check. */
    val textMuted: Color,
    /** The single accent: selection, focus, links, the working spinner, the selected tab. */
    val accent: Color,
    val onAccent: Color,
    /** Needs you: dot, badge, chip border, the primary button on a card. */
    val attention: Color,
    val onAttention: Color,
    /** Attention-colored text on bg. */
    val attentionText: Color,
    /** Failures: dot, failed chip, failing PR, destructive items. */
    val error: Color,
    val errorText: Color,
    /** Passed marks inside tool lines, diff additions. Not used in lists. */
    val done: Color,
    val selection: Color,
    val hover: Color,
    /** Resting fill of quiet buttons and fields. */
    val control: Color,
    /** Wells inside a panel. */
    val inset: Color,
    val attentionHalo: Color,
    val diffAddBg: Color,
    val diffRemoveBg: Color,
    /** The coordinator's glyph. Identity, not status. */
    val coordinator: Color,
)

object QI {
    private fun qi(
        bg: Long, sidebar: Long, panel: Long, separator: Long, text: Long, textMuted: Long, accent: Long,
        onAccent: Long, attention: Long, onAttention: Long, attentionText: Long, error: Long, errorText: Long,
        done: Long, selection: Long, inset: Long, coordinator: Long, hover: Float, control: Float,
    ): QIColors {
        val t = Color(text)
        return QIColors(
            bg = Color(bg), sidebar = Color(sidebar), panel = Color(panel), separator = Color(separator),
            text = t, textMuted = Color(textMuted), accent = Color(accent), onAccent = Color(onAccent),
            attention = Color(attention), onAttention = Color(onAttention), attentionText = Color(attentionText),
            error = Color(error), errorText = Color(errorText), done = Color(done), selection = Color(selection),
            hover = t.copy(alpha = hover), control = t.copy(alpha = control), inset = Color(inset),
            attentionHalo = Color(attention).copy(alpha = 0.25f), diffAddBg = Color(done).copy(alpha = 0.14f),
            diffRemoveBg = Color(error).copy(alpha = 0.14f), coordinator = Color(coordinator),
        )
    }

    val Light = qi(
        bg = 0xFFFFFFFF, sidebar = 0xFFF5F5F7, panel = 0xFFFAFAFB, separator = 0xFFE5E5EA,
        text = 0xFF1D1D1F, textMuted = 0xFF6E6E73, accent = 0xFF0A7AFF, onAccent = 0xFFFFFFFF,
        attention = 0xFFFF9F0A, onAttention = 0xFF1D1D1F, attentionText = 0xFFA85A00,
        error = 0xFFE5484D, errorText = 0xFFC62A2F, done = 0xFF30A46C, selection = 0xFFE8E8ED,
        inset = 0xFFF0F0F3, coordinator = 0xFF7A5AF8, hover = 0.05f, control = 0.07f,
    )

    val Dark = qi(
        bg = 0xFF1C1C1E, sidebar = 0xFF161618, panel = 0xFF232325, separator = 0xFF2C2C2E,
        text = 0xFFF5F5F7, textMuted = 0xFF98989D, accent = 0xFF4DA3FF, onAccent = 0xFF0B0B0F,
        attention = 0xFFFFB340, onAttention = 0xFF1D1D1F, attentionText = 0xFFFFB340,
        error = 0xFFFF6369, errorText = 0xFFFF6369, done = 0xFF4CC38A, selection = 0xFF2C2C2E,
        inset = 0xFF141416, coordinator = 0xFFA78BFA, hover = 0.06f, control = 0.08f,
    )

    /** Android column of 5.1.2. Titles use the system top bar's. */
    object Typo {
        val family: FontFamily = FontFamily.Default
        val mono: FontFamily = FontFamily.Monospace
        val row = TextStyle(fontFamily = family, fontSize = 16.sp, fontWeight = FontWeight.Normal)
        /** Project names, card titles. */
        val rowStrong = TextStyle(fontFamily = family, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
        /** Subtitles and meta. */
        val secondary = TextStyle(fontFamily = family, fontSize = 13.sp)
        /** List section labels. Written in sentence case; uppercase them when drawn. */
        val section = TextStyle(fontFamily = family, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        /** Reader prose, scaled by the system font scale (sp). */
        val readerBody = TextStyle(
            fontFamily = family, fontSize = 15.sp, lineHeight = 1.5.em,
            lineHeightStyle = LineHeightStyle(LineHeightStyle.Alignment.Center, LineHeightStyle.Trim.None),
        )
        /** Code blocks, tool lines, diffs. */
        val code = TextStyle(fontFamily = mono, fontSize = 12.sp)
        /** Chips, with tabular figures. */
        val chip = TextStyle(fontFamily = family, fontSize = 12.sp, fontFeatureSettings = "tnum")
        val button = TextStyle(fontFamily = family, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
        val badge = TextStyle(fontFamily = family, fontSize = 11.sp, fontWeight = FontWeight.Bold)
    }

    /** Phone column of 5.1.3. */
    object Metric {
        val rowHeight: Dp = 56.dp
        /** One device pixel (Dp.Hairline draws the thinnest line the screen has). */
        val hairline: Dp = Dp.Hairline
        /** Full-width rows with hairline separators. */
        val radiusRow: Dp = 0.dp
        val radiusButton: Dp = 10.dp
        val radiusCard: Dp = 12.dp
        val radiusComposer: Dp = 12.dp
        /** The project icon. */
        val radiusTile: Dp = 6.dp
        /** Chips and badges. */
        val radiusPill: Dp = 999.dp
        val space1: Dp = 4.dp
        val space2: Dp = 8.dp
        val space3: Dp = 12.dp
        val space4: Dp = 16.dp
        val space5: Dp = 24.dp
        /** The project icon. */
        val tile: Dp = 22.dp
        /** Harness and coordinator glyphs. */
        val glyph: Dp = 18.dp
        val markDot: Dp = 8.dp
        /** The ring around the dot when it means needs you. */
        val markHalo: Dp = 3.dp
        val markSpinner: Dp = 12.dp
        val markSpinnerStroke: Dp = 1.6.dp
        /** The spinner's track is accent at this alpha; its head is accent. */
        const val markSpinnerTrackAlpha: Float = 0.3f
        /** A done row, whole. */
        const val doneAlpha: Float = 0.62f
        val buttonHeight: Dp = 48.dp
        /** The Reader runs full width with this side padding. */
        val readerSidePadding: Dp = 16.dp
        val cardPaddingVertical: Dp = 12.dp
        val cardPaddingHorizontal: Dp = 14.dp
    }
}
