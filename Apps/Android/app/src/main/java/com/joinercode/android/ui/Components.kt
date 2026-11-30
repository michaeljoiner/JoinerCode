package com.joinercode.android.ui

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionState
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/** A turning ring while the agent works; it only animates while on screen. */
@Composable
fun SpinningRing(color: Color, size: Dp = 13.dp) {
    val t = rememberInfiniteTransition(label = "ring")
    val angle = t.animateFloat(0f, 360f, infiniteRepeatable(tween(1100, easing = LinearEasing), RepeatMode.Restart), label = "angle")
    Canvas(Modifier.size(size)) {
        val w = this.size.minDimension * 0.16f
        drawArc(color.copy(alpha = 0.25f), 0f, 360f, false, style = Stroke(w))
        drawArc(color, angle.value, 100f, false, style = Stroke(w, cap = StrokeCap.Round))
    }
}

/** What an agent is doing at a glance: shapes differ as well as colours, as on the Mac. */
@Composable
fun StateBadge(state: SessionState, size: Dp = 13.dp) {
    val c = JC.c
    when (state) {
        SessionState.WORKING -> SpinningRing(c.accent, size)
        SessionState.STARTING -> SpinningRing(c.accent.copy(alpha = 0.55f), size)
        else -> {
            val color = state.color(c)
            Canvas(Modifier.size(size)) {
                val r = this.size.minDimension / 2
                when (state) {
                    SessionState.READY -> drawCircle(color, r * 0.85f, style = Stroke(r * 0.28f))
                    SessionState.EXITED, SessionState.PARKED -> {
                        drawCircle(color, r)
                        drawRect(Color.Black.copy(alpha = 0.55f), topLeft = center.copy(x = center.x - r * 0.38f, y = center.y - r * 0.38f),
                            size = androidx.compose.ui.geometry.Size(r * 0.76f, r * 0.76f))
                    }
                    else -> drawCircle(color, r)
                }
            }
        }
    }
}

@Composable
fun StateLabel(session: Session) {
    val c = JC.c
    val state = session.sessionState
    val limited = limitLabel(session)
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        StateBadge(state)
        Text(
            limited ?: state.label,
            fontSize = 13.sp,
            fontWeight = if (state == SessionState.NEEDS_INPUT || state == SessionState.ERROR) FontWeight.SemiBold else FontWeight.Normal,
            color = if (limited != null) c.orange else state.labelColor(c),
            maxLines = 1,
        )
    }
}

/** "Limit, resets 9:40 PM", or "Limit reached" when no time is known. */
fun limitLabel(s: Session): String? {
    if (s.sessionState == SessionState.EXITED) return null
    val hold = s.usageLimit ?: return null
    return hold.until?.let { "Limit, resets ${timeText(it)}" } ?: "Limit reached"
}

private val shortTime = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)

fun timeText(at: Instant): String = shortTime.format(at.atZone(ZoneId.systemDefault()))

/** "now", "5 min ago", "3 h ago", else the date. */
fun relative(at: Instant, now: Instant = Instant.now()): String {
    val s = Duration.between(at, now).seconds
    return when {
        s < 60 -> "now"
        s < 3600 -> "${s / 60} min ago"
        s < 86_400 -> "${s / 3600} h ago"
        else -> DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).format(at.atZone(ZoneId.systemDefault()))
    }
}

/** A harness's mark: its colour and first letter (the iPhone draws logos; this keeps the app small). */
@Composable
fun HarnessMark(colorHex: String?, glyph: String, size: Dp = 28.dp) {
    val tint = hexColor(colorHex ?: "#808080")
    Box(Modifier.size(size).clip(RoundedCornerShape(size * 0.28f)).background(tint.copy(alpha = 0.18f)), contentAlignment = Alignment.Center) {
        Text(glyph.take(1).uppercase(), color = tint, fontWeight = FontWeight.Bold, fontSize = (size.value * 0.45f).sp)
    }
}

@Composable
fun SectionLabel(text: String, color: Color = JC.c.text2, modifier: Modifier = Modifier) {
    Text(text, modifier = modifier, color = color, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
}

@Composable
fun PrimaryButton(text: String, modifier: Modifier = Modifier, tint: Color = JC.c.accent, ink: Color = JC.c.onAccent,
                  enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.heightIn(min = 50.dp), enabled = enabled, shape = RoundedCornerShape(16.dp),
        colors = ButtonDefaults.buttonColors(containerColor = tint, contentColor = ink)) {
        Text(text, fontWeight = FontWeight.SemiBold, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
fun NeutralButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.heightIn(min = 50.dp), enabled = enabled, shape = RoundedCornerShape(16.dp),
        colors = ButtonDefaults.buttonColors(containerColor = JC.c.surface, contentColor = JC.c.text)) {
        Text(text, fontWeight = FontWeight.SemiBold, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
fun GhostButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.fillMaxWidth().heightIn(min = 46.dp), enabled = enabled, shape = RoundedCornerShape(14.dp),
        colors = ButtonDefaults.buttonColors(containerColor = JC.c.surface, contentColor = JC.c.text)) {
        Text(text, Modifier.fillMaxWidth(), textAlign = TextAlign.Start, fontSize = 16.sp)
    }
}

@Composable
fun Dot(color: Color, size: Dp = 8.dp) = Box(Modifier.size(size).clip(CircleShape).background(color))

@Composable
fun CodeBox(text: String, modifier: Modifier = Modifier, maxLines: Int = Int.MAX_VALUE) {
    Text(text, modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(JC.c.codeFill).padding(12.dp),
        color = JC.c.text, fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace, fontSize = 13.sp,
        maxLines = maxLines, overflow = TextOverflow.Ellipsis)
}
