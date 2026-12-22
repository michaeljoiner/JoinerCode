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
import androidx.compose.foundation.border
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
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
fun SpinningRing(color: Color, size: Dp = QI.Metric.markSpinner, stroke: Dp? = null) {
    val t = rememberInfiniteTransition(label = "ring")
    val angle = t.animateFloat(0f, 360f, infiniteRepeatable(tween(1100, easing = LinearEasing), RepeatMode.Restart), label = "angle")
    Canvas(Modifier.size(size)) {
        val w = stroke?.toPx() ?: (this.size.minDimension * 0.16f)
        drawArc(color.copy(alpha = QI.Metric.markSpinnerTrackAlpha), 0f, 360f, false, style = Stroke(w))
        drawArc(color, angle.value, 100f, false, style = Stroke(w, cap = StrokeCap.Round))
    }
}

/**
 * The one status mark on an agent row (5.3.2): a spinner while working, an attention dot with its halo when
 * it needs you, a muted check when done, an error dot when it failed, an hourglass while held, a pause glyph
 * when parked. Color only for needs you and failures.
 */
@Composable
fun StatusMarkView(mark: StatusMark, description: String?) {
    val q = JC.qi
    val sem = Modifier.semantics { if (description != null) contentDescription = description }
    val box = QI.Metric.markDot + QI.Metric.markHalo * 2
    when (mark) {
        StatusMark.NONE -> Unit
        StatusMark.SPINNER -> Box(sem.size(box), contentAlignment = Alignment.Center) {
            SpinningRing(q.accent, QI.Metric.markSpinner, QI.Metric.markSpinnerStroke)
        }
        StatusMark.ATTENTION -> Box(sem.size(box), contentAlignment = Alignment.Center) {
            Box(Modifier.size(box).clip(CircleShape).background(q.attentionHalo))
            Box(Modifier.size(QI.Metric.markDot).clip(CircleShape).background(q.attention))
        }
        StatusMark.FAILED -> Box(sem.size(box), contentAlignment = Alignment.Center) {
            Box(Modifier.size(QI.Metric.markDot).clip(CircleShape).background(q.error))
        }
        StatusMark.CHECK -> Icon(Icons.Filled.Check, null, sem.size(box), tint = q.textMuted)
        StatusMark.HOURGLASS -> Canvas(sem.size(box)) {
            val w = size.width; val h = size.height; val line = w * 0.1f
            val top = Path().apply { moveTo(w * 0.22f, h * 0.12f); lineTo(w * 0.78f, h * 0.12f); lineTo(w * 0.5f, h * 0.5f); close() }
            val bottom = Path().apply { moveTo(w * 0.5f, h * 0.5f); lineTo(w * 0.78f, h * 0.88f); lineTo(w * 0.22f, h * 0.88f); close() }
            drawPath(top, q.textMuted, style = Stroke(line))
            drawPath(bottom, q.textMuted)
        }
        StatusMark.PAUSE -> Canvas(sem.size(box)) {
            val w = size.width; val h = size.height
            drawRect(q.textMuted, Offset(w * 0.24f, h * 0.18f), Size(w * 0.18f, h * 0.64f))
            drawRect(q.textMuted, Offset(w * 0.58f, h * 0.18f), Size(w * 0.18f, h * 0.64f))
        }
    }
}

/** A small rounded label: the state chip ("Needs you", "Failed") or quiet status text. */
@Composable
fun StateChipView(chip: StateChip) {
    val q = JC.qi
    val (ink, edge) = when (chip) {
        StateChip.NEEDS_YOU -> q.attentionText to q.attention.copy(alpha = 0.4f)
        StateChip.FAILED -> q.errorText to q.error.copy(alpha = 0.4f)
        else -> q.textMuted to q.separator
    }
    Text(chip.text, Modifier.border(1.dp, edge, RoundedCornerShape(QI.Metric.radiusPill))
        .padding(horizontal = 8.dp, vertical = 2.dp), style = QI.Typo.chip, color = ink, maxLines = 1)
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
                        drawRect(c.qi.bg.copy(alpha = 0.55f), topLeft = center.copy(x = center.x - r * 0.38f, y = center.y - r * 0.38f),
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
            color = if (limited != null) c.text2 else state.labelColor(c),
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

/** A list section label, in sentence case in code and drawn uppercase (5.1.2). */
@Composable
fun SectionLabel(text: String, color: Color = JC.c.text2, modifier: Modifier = Modifier) {
    Text(text.uppercase(), modifier = modifier, color = color, style = QI.Typo.section, letterSpacing = 0.6.sp)
}

@Composable
fun PrimaryButton(text: String, modifier: Modifier = Modifier, tint: Color = JC.c.accent, ink: Color = JC.c.onAccent,
                  enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.heightIn(min = QI.Metric.buttonHeight), enabled = enabled, shape = RoundedCornerShape(QI.Metric.radiusButton),
        colors = ButtonDefaults.buttonColors(containerColor = tint, contentColor = ink)) {
        Text(text, style = QI.Typo.button, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
fun NeutralButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.heightIn(min = QI.Metric.buttonHeight), enabled = enabled, shape = RoundedCornerShape(QI.Metric.radiusButton),
        colors = ButtonDefaults.buttonColors(containerColor = JC.qi.control, contentColor = JC.c.text)) {
        Text(text, style = QI.Typo.button, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** The main answer on a card: high contrast and no color, so color stays with the status dots. */
@Composable
fun AnswerButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) =
    PrimaryButton(text, modifier, tint = JC.qi.text, ink = JC.qi.bg, enabled = enabled, onClick = onClick)

/** The answer that can't be undone, next to a main Deny. */
@Composable
fun DangerOutlineButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) {
    androidx.compose.material3.OutlinedButton(onClick, modifier.heightIn(min = QI.Metric.buttonHeight), enabled = enabled,
        shape = RoundedCornerShape(QI.Metric.radiusButton), border = androidx.compose.foundation.BorderStroke(1.dp, JC.qi.error),
        colors = ButtonDefaults.outlinedButtonColors(contentColor = JC.qi.errorText)) {
        Text(text, style = QI.Typo.button, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** "now", "4m", "2h", "3d": an age in a row. */
fun compactAge(at: Instant, now: Instant = Instant.now()): String {
    val s = Duration.between(at, now).seconds
    return when { s < 60 -> "now"; s < 3600 -> "${s / 60}m"; s < 86_400 -> "${s / 3600}h"; else -> "${s / 86_400}d" }
}

@Composable
fun GhostButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, modifier.fillMaxWidth().heightIn(min = QI.Metric.buttonHeight), enabled = enabled, shape = RoundedCornerShape(QI.Metric.radiusButton),
        colors = ButtonDefaults.buttonColors(containerColor = JC.qi.control, contentColor = JC.c.text)) {
        Text(text, Modifier.fillMaxWidth(), textAlign = TextAlign.Start, style = QI.Typo.row)
    }
}

@Composable
fun Dot(color: Color, size: Dp = 8.dp) = Box(Modifier.size(size).clip(CircleShape).background(color))

@Composable
fun CodeBox(text: String, modifier: Modifier = Modifier, maxLines: Int = Int.MAX_VALUE) {
    Text(text, modifier.fillMaxWidth().clip(RoundedCornerShape(QI.Metric.radiusCard)).background(JC.c.codeFill).padding(12.dp),
        color = JC.c.text, style = QI.Typo.code,
        maxLines = maxLines, overflow = TextOverflow.Ellipsis)
}
