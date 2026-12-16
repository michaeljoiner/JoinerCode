package com.joinercode.android.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.feed.Delivery
import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.FeedModel
import com.joinercode.android.feed.PeerKind
import com.joinercode.android.feed.PeerRun
import com.joinercode.android.feed.PendingMessage
import com.joinercode.android.feed.PreviewablePaths
import com.joinercode.android.feed.ReadableAttachments
import com.joinercode.android.protocol.ReadableImage
import com.joinercode.android.feed.ToolInfo
import com.joinercode.android.protocol.ReadableToolName
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.ToolKind
import com.joinercode.android.store.ClientStore
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** What every row needs to fetch pictures and files. */
class FeedContext(val store: ClientStore, val sessionID: String, val subagentID: String?, val feed: FeedModel, val selfName: String?) {
    /** Every picture of the conversation in order, for the full screen viewer to page through. Read on tap, so not state. */
    var gallery: List<ReadableImage> = emptyList()
}

@Composable
fun FeedRow(item: FeedItem, run: PeerRun?, stamp: Instant?, isLast: Boolean, ctx: FeedContext, clean: Boolean,
            ownerPictures: Map<String, ReadableImage> = emptyMap()) {
    Column(Modifier.fillMaxWidth()) {
        if (stamp != null) ChatTimestamp(stamp, Modifier.padding(bottom = 12.dp))
        when (item) {
            is FeedItem.Owner -> OwnerBubble(item.turn, run ?: PeerRun(), ctx, ownerPictures)
            is FeedItem.Brief -> TaskBrief(item.turn)
            is FeedItem.Agent -> AgentText(item.turn, ctx)
            is FeedItem.Tools -> ToolGroup(item.turns, isLast, ctx, clean)
            is FeedItem.Plan -> PlanCard(item.turn)
            is FeedItem.Question -> QuestionRow(item.turn)
            is FeedItem.Proposal -> PlanProposalRow(item.turn)
            is FeedItem.Event -> EventRow(item.turn)
            is FeedItem.Peer -> PeerCard(item.turn, run ?: PeerRun())
            is FeedItem.Thinking -> LiveThinking(item.turn)
        }
    }
}

private fun copy(context: Context, text: String) {
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("JoinerCode", text))
}

// MARK: Messages look

/** Places a bubble at one edge, at most 75% of the row wide (PeerWidth in ReadablePeers.swift). */
@Composable
fun BubbleRow(outgoing: Boolean, extra: Int = 0, content: @Composable () -> Unit) {
    Layout(content, Modifier.fillMaxWidth()) { measurables, constraints ->
        val w = constraints.maxWidth
        val limit = minOf(w, (w * 0.75f).toInt() + extra)
        val p = measurables.first().measure(Constraints(maxWidth = limit))
        layout(w, p.height) { p.place(if (outgoing) w - p.width else 0, 0) }
    }
}

/** A rounded bubble with a tighter corner where the tail would be, on the last bubble of a run. */
fun bubbleShape(outgoing: Boolean, tail: Boolean) =
    if (!tail) RoundedCornerShape(18.dp)
    else if (outgoing) RoundedCornerShape(18.dp, 18.dp, 5.dp, 18.dp)
    else RoundedCornerShape(18.dp, 18.dp, 18.dp, 5.dp)

@Composable
fun Bubble(outgoing: Boolean, tail: Boolean, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    val c = JC.c
    Box(modifier.clip(bubbleShape(outgoing, tail)).background(if (outgoing) c.outgoing else c.incoming).padding(horizontal = 13.dp, vertical = 8.dp)) {
        content()
    }
}

@Composable
private fun BubbleText(text: String, outgoing: Boolean) {
    val c = JC.c
    MarkdownText(text, color = if (outgoing) c.onAccent else c.text)
}

@Composable
fun ChatTimestamp(at: Instant, modifier: Modifier = Modifier) {
    val zone = ZoneId.systemDefault()
    val d = at.atZone(zone).toLocalDate()
    val today = LocalDate.now(zone)
    val day = when {
        d == today -> "Today"
        d == today.minusDays(1) -> "Yesterday"
        d.year == today.year -> DateTimeFormatter.ofPattern("EEE, MMM d").format(d)
        else -> DateTimeFormatter.ofPattern("MMM d, yyyy").format(d)
    }
    Text("$day ${if (day == "Today" || day == "Yesterday") "" else "at "}${timeText(at)}", modifier.fillMaxWidth(),
        color = JC.c.text2, fontSize = 11.sp, textAlign = TextAlign.Center)
}

@Composable
private fun DeliveryLine(words: String, failed: Boolean = false, retry: (() -> Unit)? = null, dismiss: (() -> Unit)? = null) {
    val c = JC.c
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(words, color = if (failed) c.red else c.text2, fontSize = 12.sp, fontWeight = if (words == "Delivered") FontWeight.SemiBold else FontWeight.Normal)
        retry?.let { Text("Send again", Modifier.clickable(onClick = it), color = c.link, fontSize = 12.sp, fontWeight = FontWeight.SemiBold) }
        dismiss?.let { Text("Dismiss", Modifier.clickable(onClick = it), color = c.text2, fontSize = 12.sp) }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun OwnerBubble(turn: ReadableTurn, run: PeerRun, ctx: FeedContext, ownerPictures: Map<String, ReadableImage>) {
    val context = LocalContext.current
    val c = JC.c
    // Pictures sent from the Mac's composer arrive as their paths after the text: they show as pictures.
    val split = remember(turn.text) { ReadableAttachments.split(turn.text) }
    // Claude Code writes "[Image #1]" where a picture was pasted; the picture itself shows above the text.
    val text = if (turn.images.isNullOrEmpty()) split.text else split.text.replace(Regex(" ?\\[Image #\\d+]"), "").trim()
    val images = (turn.images ?: emptyList()) + split.paths.mapNotNull { ownerPictures[it] }
    // Attached pictures the agent hasn't opened yet: the phone has no copy to show.
    val unseen = split.paths.count { ownerPictures[it] == null }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(3.dp)) {
        if (images.isNotEmpty()) ImageStrip(ctx.store, ctx.sessionID, ctx.subagentID, images, ctx.gallery)
        if (split.files.isNotEmpty()) FileChips(ctx.store, ctx.sessionID, split.files)
        if (unseen > 0) {
            Text(if (unseen == 1) "1 picture on the computer" else "$unseen pictures on the computer",
                Modifier.clip(RoundedCornerShape(50)).background(c.surface).padding(horizontal = 12.dp, vertical = 6.dp),
                color = c.text2, fontSize = 13.sp)
        }
        if (text.isNotEmpty()) {
            BubbleRow(outgoing = true) {
                Bubble(true, run.last, Modifier.combinedClickable(onClick = {}, onLongClick = { copy(context, text) })) {
                    BubbleText(text, true)
                }
            }
        }
        if (run.last && run.delivered) Box(Modifier.padding(end = 6.dp)) { DeliveryLine("Delivered") }
    }
}

/** A message sent from this phone that the conversation doesn't show yet, with what became of it. */
@Composable
fun PendingBubble(p: PendingMessage, feed: FeedModel) {
    val scope = rememberCoroutineScope()
    val failed = p.failed
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End) {
        // A message with attachments carries their Mac paths after the text; show the words and a count instead.
        val split = remember(p.text) { ReadableAttachments.split(p.text) }
        val attached = split.paths.size + split.files.size
        if (attached > 0) {
            Text(if (attached == 1) "1 attachment" else "$attached attachments",
                Modifier.padding(bottom = 3.dp).clip(RoundedCornerShape(50)).background(JC.c.surface).padding(horizontal = 12.dp, vertical = 6.dp),
                color = JC.c.text2, fontSize = 13.sp)
        }
        if (attached == 0 || split.text.isNotEmpty()) BubbleRow(outgoing = true) {
            Row(verticalAlignment = Alignment.Bottom) {
                Bubble(true, true, Modifier.weight(1f, fill = false)) { BubbleText(if (attached > 0) split.text else p.text, true) }
                if (failed) Icon(Icons.Filled.Warning, "Not delivered", Modifier.padding(start = 6.dp).size(20.dp), tint = JC.c.red)
            }
        }
        Box(Modifier.padding(top = 3.dp, end = 6.dp)) {
            DeliveryLine(if (failed && !p.reason.isNullOrBlank()) "${p.delivery.words}. ${p.reason}" else p.delivery.words, failed,
                retry = if (failed) ({ scope.launch { feed.resend(p.id) } }) else null,
                dismiss = if (failed || p.delivery == Delivery.CHECKING) ({ feed.dropPending(p.id) }) else null)
        }
    }
}

private fun peerColor(name: String, c: JCColors): Color {
    // Identity, drawn only at glyph size (the avatar), never as text.
    if (name.lowercase() == "coordinator") return c.qi.coordinator
    if (name == "subagent") return c.accent
    val palette = listOf(c.accent, c.qi.coordinator, c.qi.textMuted)
    val n = name.fold(0) { acc, ch -> (acc * 31 + ch.code) and 0xFFFF }
    return palette[n % palette.size]
}

/** Agent-to-agent messages as chat bubbles; broadcasts and JoinerCode's notes as plain rows; digests fold. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PeerCard(turn: ReadableTurn, run: PeerRun) {
    val c = JC.c
    val context = LocalContext.current
    val peer = turn.event?.peer ?: turn.call?.peer
    val outgoing = peer?.outgoing == true
    val failed = outgoing && turn.failed
    val isReport = peer?.agentID != null
    val name = if (isReport) "Subagent" else peer?.name ?: "Another agent"
    val text = if (outgoing) (turn.call?.input ?: turn.text) else turn.text
    var open by remember { mutableStateOf(false) }
    val long = text.length > 520 || text.count { it == '\n' } > 12
    val shown = if (!long || open) text else text.lines().take(12).joinToString("\n").let { if (it.length > 520) it.take(520) + "…" else it }
    when (PeerKind.of(peer)) {
        PeerKind.DIGEST -> DigestRow(turn)
        PeerKind.NOTICE -> Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).padding(12.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(if (outgoing) "Sent to every agent" else "From JoinerCode", color = c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                Text(timeText(turn.at), color = c.text2, fontSize = 12.sp)
                if (failed) Text("Not delivered", color = c.red, fontSize = 12.sp)
            }
            MarkdownText(shown, Modifier.padding(top = 6.dp), fontSize = 15)
            if (long) TextButton({ open = !open }) { Text(if (open) "Show less" else "Show more", color = c.accent) }
        }
        PeerKind.CHAT -> Column(Modifier.fillMaxWidth(), horizontalAlignment = if (outgoing) Alignment.End else Alignment.Start) {
            if (run.first) {
                Text(if (outgoing) "to " + (run.recipients ?: name) else name, color = c.text2, fontSize = 12.sp, maxLines = 1,
                    modifier = Modifier.padding(start = if (outgoing) 0.dp else 46.dp, end = if (outgoing) 14.dp else 0.dp, bottom = 3.dp))
            }
            BubbleRow(outgoing, extra = if (outgoing) 0 else 32) {
                Row(verticalAlignment = Alignment.Bottom) {
                    if (!outgoing) {
                        if (run.last) {
                            Box(Modifier.size(26.dp).clip(if (isReport) RoundedCornerShape(8.dp) else CircleShape).background(peerColor(if (isReport) "subagent" else name, c)),
                                contentAlignment = Alignment.Center) {
                                Text(if (isReport) "↳" else name.take(1).uppercase(), color = c.onAccent, fontSize = 12.sp, fontWeight = FontWeight.Bold)
                            }
                        } else Spacer(Modifier.width(26.dp))
                        Spacer(Modifier.width(6.dp))
                    }
                    Bubble(outgoing, run.last, Modifier.weight(1f, fill = false).combinedClickable(onClick = { if (long) open = !open }, onLongClick = { copy(context, text) })) {
                        Column {
                            BubbleText(shown, outgoing)
                            if (long) Text(if (open) "Show less" else "Show more", Modifier.padding(top = 4.dp),
                                color = if (outgoing) c.onAccent else c.link, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                        }
                    }
                    if (failed) Icon(Icons.Filled.Warning, "Not delivered", Modifier.padding(start = 6.dp).size(20.dp), tint = c.red)
                }
            }
            if (outgoing && run.last && (failed || run.delivered)) {
                Box(Modifier.padding(top = 3.dp, end = 14.dp)) { DeliveryLine(if (failed) "Not delivered" else "Delivered", failed) }
            }
        }
    }
}

@Composable
private fun DigestRow(turn: ReadableTurn) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    val lines = turn.text.lines().map { it.trim().removePrefix("- ") }.filter { it.isNotEmpty() }
    Column(Modifier.fillMaxWidth().clickable { open = !open }.padding(vertical = 4.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Update", color = c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            if (!open) lines.firstOrNull()?.let { Text(it, Modifier.weight(1f, fill = false), color = c.text2.copy(alpha = 0.8f), fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
            if (!open && lines.size > 1) Text("+${lines.size - 1}", color = c.text2, fontSize = 11.sp)
        }
        if (open) lines.forEach { Text(it, Modifier.padding(start = 12.dp, top = 3.dp), color = c.text, fontSize = 13.sp) }
    }
}

// MARK: Agent text and steps

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun AgentText(turn: ReadableTurn, ctx: FeedContext) {
    val c = JC.c
    val context = LocalContext.current
    var open by rememberSaveable(turn.id) { mutableStateOf(false) }
    val lines = remember(turn.text) { turn.text.count { it == '\n' } + 1 }
    val long = lines > 30
    val shown = if (!long || open) turn.text else turn.text.lines().take(30).joinToString("\n")
    val files = remember(turn.text) { if (turn.streaming == true) emptyList() else PreviewablePaths.find(turn.text) }
    Column(Modifier.fillMaxWidth().animateContentSize().combinedClickable(onClick = {}, onLongClick = { copy(context, turn.text) }),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        MarkdownText(shown)
        if (long) TextButton({ open = !open }) { Text(if (open) "Show less" else "Show more", color = c.accent) }
        turn.images?.takeIf { it.isNotEmpty() }?.let { ImageStrip(ctx.store, ctx.sessionID, ctx.subagentID, it, ctx.gallery) }
        if (files.isNotEmpty()) FileChips(ctx.store, ctx.sessionID, files)
    }
}

@Composable
private fun TaskBrief(turn: ReadableTurn) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).clickable { open = !open }.padding(12.dp)) {
        Text("Task", color = c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        Text(turn.text, color = c.text, fontSize = 15.sp, maxLines = if (open) Int.MAX_VALUE else 4, overflow = TextOverflow.Ellipsis)
    }
}

/** A run of steps: one dim line in the clean view ("Read 2 files, ran 1 command"), a card in detail. */
@Composable
private fun ToolGroup(turns: List<ReadableTurn>, isLast: Boolean, ctx: FeedContext, clean: Boolean) {
    val c = JC.c
    val failures = turns.count { it.failed }
    // A failed step stands open in the shorter views, so the error is in view.
    var open by rememberSaveable(turns.first().id) { mutableStateOf(failures > 0 && clean) }
    val images = turns.flatMap { it.images ?: emptyList() }
    // A group whose newest step is still running turns, with how long it has run, instead of showing it is done.
    val running = turns.lastOrNull()?.takeIf { it.streaming == true }
    Column(Modifier.fillMaxWidth().animateContentSize(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.clickable { open = !open }.padding(vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
            if (running != null) { SpinningRing(c.accent, 12.dp); Spacer(Modifier.width(6.dp)) }
            Text(if (clean) ToolInfo.label(turns) else "${turns.size} ${if (turns.size == 1) "step" else "steps"}: " + ToolInfo.label(turns),
                Modifier.weight(1f, fill = false), color = c.text2, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (running != null) { Spacer(Modifier.width(6.dp)); ElapsedText(running.at) }
            if (failures > 0) Text("  $failures failed", color = c.red, fontSize = 13.sp)
            Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(18.dp).rotate(if (open) 0f else -90f), tint = c.text2)
        }
        if (!open && isLast && !clean) turns.lastOrNull()?.let { Text(ToolInfo.line(it), color = c.text2, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        if (open) {
            Column(Modifier.padding(start = 6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                turns.forEach { ToolLine(it, ctx) }
            }
        }
        if (images.isNotEmpty()) ImageStrip(ctx.store, ctx.sessionID, ctx.subagentID, images, ctx.gallery)
    }
}

@Composable
private fun ToolLine(t: ReadableTurn, ctx: FeedContext) {
    val c = JC.c
    val scope = rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    var full by remember { mutableStateOf<ReadableTurn?>(null) }
    val shown = full ?: t
    val call = shown.call
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.clickable { open = !open }.padding(vertical = 3.dp), verticalAlignment = Alignment.CenterVertically) {
            if (t.streaming == true) Box(Modifier.width(22.dp)) { SpinningRing(c.accent, 12.dp) }
            else Text(toolGlyph(t.tool), Modifier.width(22.dp), color = c.text2, fontSize = 13.sp, fontFamily = FontFamily.Monospace)
            Text(ToolInfo.line(t), Modifier.weight(1f), color = if (t.failed) c.red else c.text, fontSize = 14.sp, maxLines = if (open) 6 else 1, overflow = TextOverflow.Ellipsis)
            if (t.streaming == true) { Spacer(Modifier.width(8.dp)); ElapsedText(t.at) }
        }
        if (open) {
            Column(Modifier.padding(start = 22.dp, top = 4.dp, bottom = 6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                call?.input?.takeIf { it.isNotBlank() && ReadableToolName.kind(t.tool) == ToolKind.COMMAND }?.let { CodeBox("$ $it", maxLines = 12) }
                call?.path?.let { Text(it, color = c.text2, fontSize = 12.sp, fontFamily = FontFamily.Monospace) }
                call?.patch?.takeIf { it.isNotEmpty() }?.let { DiffBox(it, maxLines = 200) }
                (call?.output ?: t.detail)?.takeIf { it.isNotBlank() }?.let { ToolOutput(it, maxLines = 40) }
                if (call?.outputCut == true && full == null) {
                    TextButton({ scope.launch { full = ctx.feed.fullOutput(t.id) } }) { Text("Show all output", color = c.accent) }
                }
            }
        }
    }
}

/** Marks a line of tool output as the daemon's doom-loop warning (DoomLoopDetector.swift). */
const val LOOP_DETECTOR_PREFIX = "[JoinerCode loop detector]"

/** Tool output as a code box; loop detector warnings are set apart in the warning colours so a stuck agent stands out. */
@Composable
fun ToolOutput(text: String, modifier: Modifier = Modifier, maxLines: Int = Int.MAX_VALUE) {
    if (!text.contains(LOOP_DETECTOR_PREFIX)) { CodeBox(text, modifier, maxLines); return }
    val c = JC.c
    val styled = remember(text, c.amber) {
        buildAnnotatedString {
            text.lines().forEachIndexed { i, line ->
                if (i > 0) append('\n')
                if (line.trimStart().startsWith(LOOP_DETECTOR_PREFIX)) {
                    withStyle(SpanStyle(color = c.amber, fontWeight = FontWeight.SemiBold, background = c.amber.copy(alpha = 0.12f))) { append(line) }
                } else append(line)
            }
        }
    }
    Text(styled, modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.codeFill).padding(12.dp),
        color = c.text, fontFamily = FontFamily.Monospace, fontSize = 13.sp, maxLines = maxLines, overflow = TextOverflow.Ellipsis)
}

/** The agent's thinking as it streams: one updating line, not folded into a finished run until it ends. */
@Composable
private fun LiveThinking(turn: ReadableTurn) {
    val c = JC.c
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        SpinningRing(c.text2)
        Text(turn.text.ifBlank { "Thinking" }, color = c.text2, fontSize = 13.sp, fontStyle = FontStyle.Italic, maxLines = 3, overflow = TextOverflow.Ellipsis)
    }
}

/** A patch's lines, added in green and removed in red, cut after `maxLines` with a count of the rest. */
@Composable
fun DiffBox(hunks: List<com.joinercode.android.protocol.ReadablePatchHunk>, maxLines: Int) {
    val c = JC.c
    val lines = hunks.flatMap { it.lines }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(c.codeFill).padding(10.dp)) {
        lines.take(maxLines).forEach { l ->
            Text(l, color = when { l.startsWith("+") -> c.green; l.startsWith("-") -> c.red; else -> c.text2 },
                fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (lines.size > maxLines) Text("${lines.size - maxLines} more lines", color = c.text2, fontSize = 12.sp)
    }
}

private fun toolGlyph(tool: String?): String = when (ReadableToolName.kind(tool)) {
    ToolKind.EDIT -> "✎"
    ToolKind.COMMAND -> "$"
    ToolKind.READ -> "≡"
    ToolKind.SEARCH, ToolKind.WEB -> "⌕"
    ToolKind.AGENT -> "↳"
    ToolKind.THINKING -> "…"
    ToolKind.MCP -> "◆"
    else -> "•"
}

@Composable
private fun PlanCard(turn: ReadableTurn) {
    val c = JC.c
    val todos = turn.call?.todos ?: emptyList()
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).padding(12.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Text("Plan", color = c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        todos.forEach { t ->
            Row(verticalAlignment = Alignment.Top) {
                Text(when (t.status) { "completed" -> "✓"; "in_progress" -> "◐"; else -> "○" }, Modifier.width(20.dp),
                    color = when (t.status) { "completed" -> c.green; "in_progress" -> c.accent; else -> c.text2 }, fontSize = 14.sp)
                Text(t.text, color = if (t.status == "completed") c.text2 else c.text, fontSize = 14.sp)
            }
        }
    }
}

@Composable
private fun QuestionRow(turn: ReadableTurn) {
    val c = JC.c
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        turn.call?.questions?.forEach { q ->
            Text(q.question, color = c.text, fontSize = 15.sp, fontWeight = FontWeight.Medium)
            q.options.forEach { o ->
                val picked = q.picked(o)
                Text((if (picked) "● " else "○ ") + o.label, color = if (picked) c.accent else c.text2, fontSize = 14.sp)
            }
            if (q.answer != null && q.options.none { q.picked(it) }) Text("Answered: ${q.answer}", color = c.accent, fontSize = 14.sp)
        }
    }
}

@Composable
private fun PlanProposalRow(turn: ReadableTurn) {
    val c = JC.c
    var open by rememberSaveable(turn.id) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(c.surface).padding(12.dp)) {
        Text("Proposed plan", color = c.text2, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        val text = turn.call?.input ?: ""
        MarkdownText(if (open) text else text.lines().take(10).joinToString("\n"), Modifier.padding(top = 6.dp), fontSize = 15)
        if (text.lines().size > 10) TextButton({ open = !open }) { Text(if (open) "Show less" else "Show more", color = c.accent) }
    }
}

@Composable
private fun EventRow(turn: ReadableTurn) {
    val c = JC.c
    var open by remember { mutableStateOf(false) }
    val body = turn.event?.body
    val color = when (turn.event?.style) { "error" -> c.red; "warning" -> c.amber; else -> c.text2 }
    Column(Modifier.fillMaxWidth().clickable(enabled = body != null) { open = !open }) {
        Text(turn.text, color = color, fontSize = 13.sp, fontFamily = if (turn.event?.style == "command") FontFamily.Monospace else FontFamily.Default)
        if (open && body != null) CodeBox(body, Modifier.padding(top = 6.dp), maxLines = 40)
    }
}

