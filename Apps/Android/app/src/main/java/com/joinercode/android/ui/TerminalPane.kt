package com.joinercode.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.MacLink
import androidx.compose.runtime.rememberUpdatedState
import com.joinercode.android.protocol.Session
import com.joinercode.android.terminal.TerminalEngine
import com.joinercode.android.terminal.TerminalMirror
import com.joinercode.android.terminal.TerminalRow
import kotlinx.coroutines.launch
import android.view.HapticFeedbackConstants
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import com.joinercode.android.protocol.SessionState
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.geometry.Offset
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import kotlinx.coroutines.withTimeoutOrNull
import com.joinercode.android.terminal.TerminalLinks
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import com.joinercode.android.protocol.Command
import com.joinercode.android.terminal.TerminalInput
import com.joinercode.android.terminal.TerminalKeys

/** The terminal's screen and its key row, which the agent screen places apart when half opened like a laptop. */
class TerminalParts(val screen: @Composable (Modifier) -> Unit, val keys: @Composable () -> Unit)

/**
 * The agent's terminal, laid out for the phone (TerminalPane.swift). The bytes go into an off-screen terminal
 * of the Mac's size, so a TUI's redraws land where the agent meant, and its lines show as text that wraps at
 * the pane's width, with the agent's colors, at the size set in Settings or by pinching: an unfolded pane shows more of each line, and the Mac's PTY is
 * never resized (the Mac's own window owns its size). Streams only while the screen is started: leaving it or
 * sending the app to the background detaches, and coming back replays the Mac's saved output. Unless the phone
 * is watch only, Direct keys opens a keyboard that sends each keystroke to the agent.
 */
@Composable
fun rememberTerminalParts(model: AppModel, link: MacLink, session: Session,
                          directKeys: Boolean, setDirectKeys: (Boolean) -> Unit,
                          canSuggest: Boolean, onCommand: (String) -> Unit): TerminalParts {
    val mirror = remember(session.id) { TerminalMirror() }
    var attempt by remember { mutableIntStateOf(0) }
    val owner = LocalLifecycleOwner.current
    // A restarted agent is a new run: start from a fresh screen.
    val runKey = "${session.id}#${session.runs ?: 0}#${session.startedAt}#$attempt"
    LaunchedEffect(runKey, owner) {
        owner.repeatOnLifecycle(Lifecycle.State.STARTED) { mirror.run(link.transport.attach(session.id)) }
    }
    // Settings and a pinch share one size; the window picks it until either sets one.
    val picked by model.terminalTextSize.collectAsState()
    val window = currentWindowShape()
    val fontSize = TerminalText.size(picked, window.width, window.height)
    val currentSize by rememberUpdatedState(fontSize)
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val atEnd by remember { derivedStateOf { listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset < 40 } }

    val readOnly by link.transport.readOnly.collectAsState()
    // A new input when the Mac flips read-only, so a refusal from before the flip doesn't keep the keys hidden.
    val online by link.transport.connected.collectAsState()
    val input = remember(runKey, readOnly, online, session.isRunning) { TerminalInput { link.store.request(Command.SendInput(session.id, it), 15_000) } }
    val refused by input.refused.collectAsState()
    LaunchedEffect(input) { input.run() }
    val interactive = online && !readOnly && refused == null && session.isRunning
    val focusManager = LocalFocusManager.current
    val commands = when {
        directKeys || !canSuggest || session.sessionState !in listOf(SessionState.READY, SessionState.DONE) -> emptyList()
        session.harnessID == "claude" -> listOf("/usage", "/model", "/compact", "/resume")
        session.harnessID == "codex" -> listOf("/status", "/model", "/compact", "/resume")
        else -> emptyList()
    }
    LaunchedEffect(interactive) { if (!interactive) setDirectKeys(false) }
    var ctrl by remember(input) { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val view = LocalView.current
    val opener = LocalLinkOpener.current
    val tapLink: (TerminalRow, Int) -> Boolean = tap@{ row, offset ->
        val hit = TerminalLinks.hit(row, offset) ?: return@tap false
        val o = opener ?: return@tap false
        val rows = mirror.state.value.rows
        val index = rows.indexOfFirst { it.id == row.id }
        if (index < 0) return@tap false
        if (!o.busy) {
            if (hit != TerminalLinks.Hit.Text) view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
            o.tapTerminal(rows, index, offset, hit)
        }
        // On plain text the tap still does what it always did, such as ending a selection.
        hit != TerminalLinks.Hit.Text
    }
    fun type(bytes: String) {
        if (!link.transport.connected.value || link.transport.readOnly.value || !session.isRunning) return
        view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        input.type(bytes)
        scope.launch { listState.scrollToItem(0) }
    }

    return TerminalParts(
        screen = { modifier ->
            val s by mirror.state.collectAsState()
            LaunchedEffect(s.revision) { if (atEnd) listState.scrollToItem(0) }
            Box(modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Color.Black)
                .pointerInput(Unit) {
                    // Two fingers change the text size; one finger scrolls as usual.
                    awaitEachGesture {
                        awaitFirstDown(requireUnconsumed = false)
                        var scale = 1f
                        var start = currentSize
                        var pinched = false
                        do {
                            val event = awaitPointerEvent()
                            if (event.changes.count { it.pressed } >= 2) {
                                val zoom = event.calculateZoom()
                                if (zoom != 1f) {
                                    if (!pinched) { pinched = true; start = currentSize }
                                    scale *= zoom
                                    model.setTerminalTextSize(TerminalText.clamp(start * scale), save = false)
                                    event.changes.forEach { it.consume() }
                                }
                            }
                        } while (event.changes.any { it.pressed })
                        if (pinched) model.setTerminalTextSize(currentSize)
                    }
                }) {
                SelectionContainer {
                    LazyColumn(Modifier.fillMaxSize(), state = listState, reverseLayout = true,
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp)) {
                        items(s.rows.asReversed(), key = { it.id }) { row -> TerminalLineText(row, fontSize, tapLink) }
                    }
                }
                if (s.rows.isEmpty()) {
                    Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (s.ended) {
                            Text(if (s.endReason == "limit") "Too many terminals are open on this phone." else "No terminal output from the computer.",
                                color = Color(0xFFAEAEB2), fontSize = 14.sp, textAlign = TextAlign.Center)
                            TextButton({ attempt += 1 }) { Text("Try again", color = JC.c.accent, fontWeight = FontWeight.SemiBold) }
                        } else {
                            CircularProgressIndicator(Modifier.size(22.dp), color = Color(0xFFAEAEB2), strokeWidth = 2.dp)
                        }
                    }
                }
                if (!atEnd && s.rows.isNotEmpty()) {
                    Row(Modifier.align(Alignment.BottomEnd).padding(10.dp).clip(RoundedCornerShape(50)).background(Color(0xFF2C2C2E))
                        .clickable { scope.launch { listState.animateScrollToItem(0) } }.padding(9.dp)) {
                        Icon(Icons.Filled.KeyboardArrowDown, "Jump to latest", Modifier.size(18.dp), tint = Color.White)
                    }
                }
                // Invisible, under the terminal: it only holds the keyboard's focus.
                if (interactive) androidx.compose.runtime.key(runKey) {
                    KeyCatcher(focus, setDirectKeys) { typed ->
                        type(TerminalKeys.typed(typed, ctrl))
                        ctrl = false
                    }
                }
            }
        },
        keys = {
            if (interactive) {
                val modes = { mirror.state.value.modes }
                KeyRow(ctrl, onCtrl = { view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP); ctrl = !ctrl },
                    key = { ctrl = false; type(TerminalKeys.key(it, modes())) },
                    text = { ctrl = false; type(it) },
                    paste = { ctrl = false; type(TerminalKeys.paste(it, modes())) },
                    directKeys = directKeys, working = session.sessionState == SessionState.WORKING,
                    commands = commands, onCommand = onCommand,
                    keyboard = {
                        if (directKeys) {
                            focusManager.clearFocus()
                            keyboard?.hide()
                        } else {
                            focus.requestFocus()
                            keyboard?.show()
                        }
                    })
            } else if (refused != null && !readOnly) {
                Text("This computer doesn't take keys from this phone. Messages still work.", Modifier.padding(top = 6.dp, start = 4.dp),
                    color = JC.c.text2, fontSize = 12.sp)
            }
        },
    )
}

/**
 * An invisible text field that holds the keyboard's focus. It keeps one space as a sentinel, so a backspace
 * on "nothing" still shows up as a change, and sends everything else that appears as typed text.
 */
@Composable
private fun KeyCatcher(focus: FocusRequester, onFocus: (Boolean) -> Unit, onText: (String) -> Unit) {
    var value by remember { mutableStateOf(SENTINEL) }
    BasicTextField(value, { new ->
        val t = new.text
        when {
            t.isEmpty() -> onText(TerminalKeys.key(TerminalKeys.Key.BACKSPACE, com.joinercode.android.terminal.TerminalModes()))
            t != SENTINEL.text -> onText(if (t.startsWith(" ")) t.substring(1) else t)
        }
        value = SENTINEL
    }, Modifier.size(1.dp).alpha(0f).focusRequester(focus).onFocusChanged { onFocus(it.isFocused) },
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii))
}

private val SENTINEL = TextFieldValue(" ", TextRange(1))

/** Only slash commands fill the draft. Every other key goes straight to the terminal. */
@Composable
private fun KeyRow(ctrl: Boolean, onCtrl: () -> Unit, key: (TerminalKeys.Key) -> Unit, text: (String) -> Unit,
                   paste: (String) -> Unit, directKeys: Boolean, working: Boolean,
                   commands: List<String>, onCommand: (String) -> Unit, keyboard: () -> Unit) {
    val c = JC.c
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    @Composable fun chip(label: String, description: String = label, on: Boolean = false, action: () -> Unit) {
        Text(label, Modifier.clip(RoundedCornerShape(8.dp)).background(if (on) c.accent else c.surface)
            .semantics { contentDescription = description }
            .clickable(onClick = action).padding(horizontal = 12.dp, vertical = 8.dp),
            color = if (on) c.onAccent else c.text, fontSize = 14.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold)
    }
    Row(Modifier.fillMaxWidth().padding(top = 6.dp).horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        chip(if (directKeys) "Direct keys · Done" else "Direct keys",
            if (directKeys) "Return to draft" else "Send each key immediately", on = directKeys, action = keyboard)
        chip(if (working) "Esc · Interrupt" else "Esc", "Escape") { key(TerminalKeys.Key.ESC) }
        commands.forEach { command -> chip(command, "Insert $command into draft") { onCommand(command) } }
        chip("tab", "Tab") { key(TerminalKeys.Key.TAB) }
        chip("⇧ tab", "Shift Tab") { key(TerminalKeys.Key.SHIFT_TAB) }
        chip("ctrl", "Control", on = ctrl, action = onCtrl)
        chip("←", "Left") { key(TerminalKeys.Key.LEFT) }
        chip("↑", "Up") { key(TerminalKeys.Key.UP) }
        chip("↓", "Down") { key(TerminalKeys.Key.DOWN) }
        chip("→", "Right") { key(TerminalKeys.Key.RIGHT) }
        chip("⏎", "Enter") { key(TerminalKeys.Key.ENTER) }
        chip("^C", "Control C") { key(TerminalKeys.Key.CTRL_C) }
        for (digit in 1..9) chip(digit.toString()) { text(digit.toString()) }
        chip("paste", "Paste") {
            scope.launch {
                val t = clipboard.getClipEntry()?.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
                if (!t.isNullOrEmpty()) paste(t)
            }
        }
    }
}

@Composable
private fun TerminalLineText(row: TerminalRow, fontSize: Float, onTap: (TerminalRow, Int) -> Boolean) {
    val text = remember(row) { TerminalColors.annotated(row) }
    var layout by remember { mutableStateOf<TextLayoutResult?>(null) }
    val tap = rememberUpdatedState(onTap)
    // A short press that ends where it began, on a link, opens it. Everything else (scrolling, a long press
    // that selects, a pinch, a tap on plain text) is left alone: the tap isn't consumed unless it hit a link.
    val linkTap = if (row.isBlank || row.isRule) Modifier else Modifier.pointerInput(row) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            val up = withTimeoutOrNull(viewConfiguration.longPressTimeoutMillis) { waitForUpOrCancellation() } ?: return@awaitEachGesture
            if ((up.position - down.position).getDistance() > viewConfiguration.touchSlop) return@awaitEachGesture
            val l = layout ?: return@awaitEachGesture
            val offset = TerminalColors.offsetAt(l, up.position) ?: return@awaitEachGesture
            if (tap.value(row, offset)) up.consume()
        }
    }
    if (row.isRule) {
        // Rules and box edges are drawn the Mac's width: one clipped line, never three wrapped ones.
        Text(text, Modifier.fillMaxWidth(), color = TerminalColors.foreground, fontFamily = FontFamily.Monospace,
            fontSize = fontSize.sp, lineHeight = (fontSize * 1.25f).sp, maxLines = 1, softWrap = false, overflow = TextOverflow.Clip)
    } else {
        Text(if (text.isEmpty()) AnnotatedString(" ") else text, Modifier.fillMaxWidth().then(linkTap), color = TerminalColors.foreground,
            fontFamily = FontFamily.Monospace, fontSize = fontSize.sp, lineHeight = (fontSize * 1.25f).sp, onTextLayout = { layout = it })
    }
}

/** The agent's colors on a black background, as on the iPhone. */
object TerminalColors {
    val foreground = Color(0xFFF5F5F7)
    /** The terminal's own background, for terminal output shown outside the pane (build logs, the text size sample). */
    val background = Color(0xFF000000)
    /** Notes inside terminal output ("No output yet."). */
    val dim = foreground.copy(alpha = 0.62f)

    /** The 16 ANSI colors, tuned for a black background and the app's palette. */
    private val ansi16 = listOf(
        0x000000, 0xFF6961, 0x30D158, 0xFFD60A, 0x64A0FF, 0xDA8FFF, 0x64D2FF, 0xD1D1D6,
        0x808085, 0xFF8A80, 0x5BE584, 0xFFE066, 0x8AB4FF, 0xE5A8FF, 0x9AE3FF, 0xFFFFFF,
    )
    private val levels = intArrayOf(0, 95, 135, 175, 215, 255)

    /** Null for the default color. */
    fun color(c: Int): Color? = when {
        c == TerminalEngine.DEFAULT -> null
        c and TerminalEngine.RGB_FLAG != 0 -> Color(0xFF000000 or (c and 0xFFFFFF).toLong())
        c < 16 -> Color(0xFF000000 or ansi16[c].toLong())
        c >= 232 -> { val v = 8 + 10 * (c - 232); Color(v, v, v) }
        else -> { val i = c - 16; Color(levels[i / 36], levels[(i / 6) % 6], levels[i % 6]) }
    }

    /** The character under [p] in a laid out row, or null when the touch is beside the text. */
    fun offsetAt(layout: TextLayoutResult, p: Offset): Int? {
        if (layout.layoutInput.text.isEmpty() || p.y < 0f || p.y > layout.size.height) return null
        val line = layout.getLineForVerticalPosition(p.y)
        if (p.x < layout.getLineLeft(line) || p.x > layout.getLineRight(line)) return null
        return layout.getOffsetForPosition(p).takeIf { it < layout.layoutInput.text.length }
    }

    fun annotated(row: TerminalRow): AnnotatedString = buildAnnotatedString {
        append(row.text)
        // Hyperlinks the agent marked read as links: underlined.
        for (l in row.links) addStyle(SpanStyle(textDecoration = TextDecoration.Underline), l.start, l.end)
        for (span in row.spans) {
            var fg = color(span.fg)
            var bg = color(span.bg)
            if (span.flags and TerminalEngine.INVERSE != 0) {
                val f = fg ?: foreground
                fg = bg ?: Color.Black
                bg = f
            }
            val dim = span.flags and TerminalEngine.DIM != 0
            val ink = when {
                fg != null && dim -> fg.copy(alpha = 0.6f)
                fg != null -> fg
                dim -> foreground.copy(alpha = 0.6f)
                else -> Color.Unspecified
            }
            val deco = listOfNotNull(
                TextDecoration.Underline.takeIf { span.flags and TerminalEngine.UNDERLINE != 0 },
                TextDecoration.LineThrough.takeIf { span.flags and TerminalEngine.STRIKE != 0 },
            )
            addStyle(SpanStyle(
                color = ink,
                background = bg ?: Color.Unspecified,
                fontWeight = if (span.flags and TerminalEngine.BOLD != 0) FontWeight.Bold else null,
                fontStyle = if (span.flags and TerminalEngine.ITALIC != 0) FontStyle.Italic else null,
                textDecoration = if (deco.isEmpty()) null else TextDecoration.combine(deco),
            ), span.start, span.end)
        }
    }
}
