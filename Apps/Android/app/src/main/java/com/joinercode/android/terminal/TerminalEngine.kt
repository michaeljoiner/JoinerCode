package com.joinercode.android.terminal

/**
 * The off-screen terminal behind the phone's read-only terminal view (TerminalEngine in
 * Apps/iOS/Terminal/TerminalPane.swift, which uses SwiftTerm; this is a small VT parser of its own).
 *
 * The agent draws for the Mac's window and the phone never resizes the PTY, so the bytes land in a terminal
 * of the Mac's size: the Mac reports it as `ESC [ 8 ; rows ; cols t` ahead of the replay and on every resize.
 * Until then it is wider than any Mac window. [snapshot] turns the lines into rows the phone wraps at its own
 * width, with the agent's colors.
 *
 * Not thread safe: feed and snapshot from one coroutine.
 */
class TerminalEngine(cols: Int = DEFAULT_COLS, rows: Int = DEFAULT_ROWS, private val scrollbackLimit: Int = SCROLLBACK) {
    var cols = cols
        private set
    var rows = rows
        private set

    /** Counts the chunks fed: the view compares it with the one it drew. */
    var revision = 0
        private set

    private var nextID = 0L
    private val history = ArrayDeque<Line>()
    private var main = Array(rows) { newLine() }
    private var alt = Array(rows) { newLine() }
    private var alternate = false
    private val screen get() = if (alternate) alt else main

    private var x = 0
    private var y = 0
    private var pendingWrap = false
    private var autowrap = true
    /** DECCKM: arrows send `ESC O A` instead of `ESC [ A`. */
    var applicationCursor = false
        private set
    /** Mode 2004: a paste is wrapped in `ESC [ 200 ~` and `ESC [ 201 ~`. */
    var bracketedPaste = false
        private set
    private var top = 0
    private var bottom = rows - 1
    private var fg = DEFAULT
    private var bg = DEFAULT
    private var flags = 0
    private var saved = Cursor(0, 0, DEFAULT, DEFAULT, 0)
    private var lastChar = ' '.code
    /** Inside IL or DL: lines pushed out of the region are dropped, not kept. */
    private var editing = false

    private data class Cursor(val x: Int, val y: Int, val fg: Int, val bg: Int, val flags: Int)

    // Parser state, kept across chunks so a sequence split between two frames still reads.
    private var state = State.GROUND
    private val params = StringBuilder()
    private var intermediates = 0
    private var utf8Need = 0
    private var utf8Code = 0
    /** The OSC string being read (as bytes, so a UTF-8 address survives), and whether it outgrew [OSC_MAX]. */
    private val osc = java.io.ByteArrayOutputStream()
    private var oscTooLong = false
    /** The OSC 8 hyperlink the text being printed belongs to, null outside one. */
    private var link: String? = null

    private enum class State { GROUND, ESC, ESC_SKIP, CSI, OSC, OSC_ESC, STRING, STRING_ESC }

    private fun newLine(): Line = Line(nextID++, cols)

    // MARK: Feeding

    fun feed(bytes: ByteArray) {
        revision += 1
        for (b in bytes) step(b.toInt() and 0xff)
    }

    private fun step(b: Int) {
        when (state) {
            State.GROUND -> ground(b)
            State.ESC -> escape(b)
            State.ESC_SKIP -> state = State.GROUND
            State.CSI -> csiByte(b)
            State.OSC -> when (b) {
                0x07 -> endOsc()
                0x1b -> state = State.OSC_ESC
                else -> if (osc.size() < OSC_MAX) osc.write(b) else oscTooLong = true
            }
            State.OSC_ESC -> if (b == '\\'.code) endOsc() else { oscTooLong = true; state = State.ESC; escape(b) }
            State.STRING -> if (b == 0x1b) state = State.STRING_ESC
            State.STRING_ESC -> state = if (b == '\\'.code) State.GROUND else State.STRING
        }
    }

    private fun ground(b: Int) {
        if (utf8Need > 0) {
            if (b and 0xc0 == 0x80) {
                utf8Code = (utf8Code shl 6) or (b and 0x3f)
                utf8Need -= 1
                if (utf8Need == 0) print(utf8Code)
                return
            }
            utf8Need = 0
            print(0xfffd)
        }
        when {
            b == 0x1b -> state = State.ESC
            b < 0x20 -> control(b)
            b == 0x7f -> Unit
            b < 0x80 -> print(b)
            b and 0xe0 == 0xc0 -> { utf8Need = 1; utf8Code = b and 0x1f }
            b and 0xf0 == 0xe0 -> { utf8Need = 2; utf8Code = b and 0x0f }
            b and 0xf8 == 0xf0 -> { utf8Need = 3; utf8Code = b and 0x07 }
            else -> print(0xfffd)
        }
    }

    private fun control(b: Int) {
        when (b) {
            0x0d -> { x = 0; pendingWrap = false }
            0x0a, 0x0b, 0x0c -> lineFeed()
            0x08 -> { if (x > 0) x -= 1; pendingWrap = false }
            0x09 -> { x = minOf(cols - 1, (x / 8 + 1) * 8); pendingWrap = false }
            else -> Unit   // BEL, shift in and out
        }
    }

    private fun escape(b: Int) {
        state = State.GROUND
        when (b.toChar()) {
            '[' -> { state = State.CSI; params.setLength(0); intermediates = 0 }
            ']' -> { state = State.OSC; osc.reset(); oscTooLong = false }
            'P', 'X', '^', '_' -> state = State.STRING
            '(', ')', '*', '+', '#', '%', ' ' -> state = State.ESC_SKIP
            '7' -> saveCursor()
            '8' -> restoreCursor()
            'D' -> lineFeed()
            'E' -> { x = 0; lineFeed() }
            'M' -> reverseIndex()
            'c' -> reset()
            else -> Unit
        }
    }

    /** `8;params;address` opens a hyperlink, `8;;` closes it. Every other OSC (titles, colors, cwd) is dropped. */
    private fun endOsc() {
        state = State.GROUND
        if (oscTooLong) { oscTooLong = false; osc.reset(); return }
        val s = osc.toString(Charsets.UTF_8)
        osc.reset()
        if (!s.startsWith("8;")) return
        val rest = s.substring(2)
        val semi = rest.indexOf(';')
        if (semi < 0) return
        link = rest.substring(semi + 1).ifEmpty { null }
    }

    private fun csiByte(b: Int) {
        when {
            b == 0x1b -> state = State.ESC
            b < 0x20 -> control(b)
            b in 0x20..0x2f -> intermediates = b
            b in 0x30..0x3f -> if (params.length < 64) params.append(b.toChar())
            b in 0x40..0x7e -> { state = State.GROUND; csi(b.toChar()) }
            else -> state = State.GROUND
        }
    }

    // MARK: Printing

    private fun print(code: Int) {
        val w = charWidth(code)
        if (w == 0) return
        if (pendingWrap && autowrap) { x = 0; lineFeed() }
        pendingWrap = false
        if (x + w > cols) { if (autowrap) { x = 0; lineFeed() } else x = cols - w }
        val line = screen[y]
        line.set(x, code, fg, bg, flags, link)
        if (w == 2 && x + 1 < cols) line.set(x + 1, WIDE_TAIL, fg, bg, flags, link)
        lastChar = code
        x += w
        if (x >= cols) { x = cols - 1; pendingWrap = true }
    }

    private fun lineFeed() {
        pendingWrap = false
        if (y == bottom) scrollUp(1) else if (y < rows - 1) y += 1
    }

    private fun reverseIndex() {
        pendingWrap = false
        if (y == top) scrollDown(1) else if (y > 0) y -= 1
    }

    /** Lines leave the region's top; on the main screen with the region at the top they go to the scrollback. */
    private fun scrollUp(n: Int) {
        val s = screen
        repeat(minOf(n, bottom - top + 1)) {
            val gone = s[top]
            for (i in top until bottom) s[i] = s[i + 1]
            s[bottom] = newLine().also { it.clear(0, cols, bg) }
            if (!alternate && !editing && top == 0) keep(gone)
        }
    }

    private fun scrollDown(n: Int) {
        val s = screen
        repeat(minOf(n, bottom - top + 1)) {
            for (i in bottom downTo top + 1) s[i] = s[i - 1]
            s[top] = newLine().also { it.clear(0, cols, bg) }
        }
    }

    private fun keep(line: Line) {
        line.freeze()
        history.addLast(line)
        while (history.size > scrollbackLimit) history.removeFirst()
    }

    // MARK: Control sequences

    private fun csi(final: Char) {
        val private = params.firstOrNull()?.let { it == '?' || it == '>' || it == '<' || it == '=' } == true
        val p = parse(if (private) params.substring(1) else params.toString())
        fun arg(i: Int, def: Int = 1): Int = p.getOrNull(i)?.firstOrNull()?.takeIf { it > 0 } ?: def
        if (intermediates != 0) return   // DECSCUSR and friends: nothing to draw
        when (final) {
            'A' -> moveTo(x, maxOf(if (y >= top) top else 0, y - arg(0)))
            'B', 'e' -> moveTo(x, minOf(if (y <= bottom) bottom else rows - 1, y + arg(0)))
            'C', 'a' -> moveTo(x + arg(0), y)
            'D' -> moveTo(x - arg(0), y)
            'E' -> moveTo(0, minOf(bottom, y + arg(0)))
            'F' -> moveTo(0, maxOf(top, y - arg(0)))
            'G', '`' -> moveTo(arg(0) - 1, y)
            'H', 'f' -> moveTo(arg(1) - 1, arg(0) - 1)
            'd' -> moveTo(x, arg(0) - 1)
            'J' -> if (!private) eraseDisplay(p.firstOrNull()?.firstOrNull() ?: 0)
            'K' -> if (!private) eraseLine(p.firstOrNull()?.firstOrNull() ?: 0)
            '@' -> screen[y].insert(x, arg(0), bg)
            'P' -> screen[y].delete(x, arg(0), bg)
            'X' -> screen[y].clear(x, minOf(cols, x + arg(0)), bg)
            'L' -> if (y in top..bottom) withRegion(y, bottom) { scrollDown(arg(0)) }
            'M' -> if (y in top..bottom) withRegion(y, bottom) { scrollUp(arg(0)) }
            'S' -> if (!private) scrollUp(arg(0))
            'T' -> if (!private) scrollDown(arg(0))
            'b' -> repeat(minOf(arg(0), cols * rows)) { print(lastChar) }
            'r' -> if (!private) setRegion(arg(0) - 1, arg(1, rows) - 1)
            'm' -> if (!private) sgr(p)
            'h' -> if (private) mode(p, true)
            'l' -> if (private) mode(p, false)
            's' -> if (!private) saveCursor()
            'u' -> if (!private) restoreCursor()
            't' -> if (p.size >= 3 && p[0].firstOrNull() == 8) {
                val r = p[1].firstOrNull() ?: 0
                val c = p[2].firstOrNull() ?: 0
                if (c in 10..1000 && r in 4..1000) resize(c, r)
            }
            else -> Unit
        }
    }

    /** Groups split on `;`, each with its `:` sub-parameters. Empty values read as 0. */
    private fun parse(s: String): List<IntArray> {
        if (s.isEmpty()) return emptyList()
        return s.split(';').map { group ->
            group.split(':').map { v -> v.toIntOrNull()?.coerceIn(0, 99_999) ?: 0 }.toIntArray()
        }
    }

    private fun moveTo(nx: Int, ny: Int) {
        x = nx.coerceIn(0, cols - 1)
        y = ny.coerceIn(0, rows - 1)
        pendingWrap = false
    }

    private inline fun withRegion(t: Int, b: Int, body: () -> Unit) {
        val (ot, ob) = top to bottom
        top = t; bottom = b
        // Lines inserted or deleted inside the screen never go to the scrollback.
        editing = true
        try { body() } finally { editing = false; top = ot; bottom = ob }
        x = 0
    }

    private fun setRegion(t: Int, b: Int) {
        val tt = t.coerceIn(0, rows - 1)
        val bb = b.coerceIn(0, rows - 1)
        if (tt >= bb) return
        top = tt; bottom = bb
        moveTo(0, 0)
    }

    private fun eraseDisplay(mode: Int) {
        val s = screen
        when (mode) {
            0 -> { s[y].clear(x, cols, bg); for (i in y + 1 until rows) s[i].clear(0, cols, bg) }
            1 -> { for (i in 0 until y) s[i].clear(0, cols, bg); s[y].clear(0, x + 1, bg) }
            2 -> for (i in 0 until rows) s[i].clear(0, cols, bg)
            3 -> history.clear()
        }
    }

    private fun eraseLine(mode: Int) {
        val line = screen[y]
        when (mode) {
            0 -> line.clear(x, cols, bg)
            1 -> line.clear(0, x + 1, bg)
            2 -> line.clear(0, cols, bg)
        }
    }

    private fun mode(p: List<IntArray>, on: Boolean) {
        for (g in p) when (g.firstOrNull()) {
            1 -> applicationCursor = on
            7 -> autowrap = on
            2004 -> bracketedPaste = on
            47, 1047 -> setAlternate(on, clear = on)
            1049 -> {
                if (on) { saveCursor(); setAlternate(true, clear = true) } else { setAlternate(false, clear = false); restoreCursor() }
            }
            else -> Unit
        }
    }

    private fun setAlternate(on: Boolean, clear: Boolean) {
        if (on == alternate) return
        alternate = on
        if (on && clear) for (l in alt) l.clear(0, cols, DEFAULT)
        top = 0; bottom = rows - 1
        pendingWrap = false
    }

    private fun saveCursor() { saved = Cursor(x, y, fg, bg, flags) }

    private fun restoreCursor() {
        moveTo(saved.x, saved.y)
        fg = saved.fg; bg = saved.bg; flags = saved.flags
    }

    private fun sgr(p: List<IntArray>) {
        if (p.isEmpty()) { fg = DEFAULT; bg = DEFAULT; flags = 0; return }
        var i = 0
        while (i < p.size) {
            val g = p[i]
            when (val v = g.firstOrNull() ?: 0) {
                0 -> { fg = DEFAULT; bg = DEFAULT; flags = 0 }
                1 -> flags = flags or BOLD
                2 -> flags = flags or DIM
                3 -> flags = flags or ITALIC
                4 -> flags = if (g.size > 1 && g[1] == 0) flags and UNDERLINE.inv() else flags or UNDERLINE
                7 -> flags = flags or INVERSE
                8 -> flags = flags or INVISIBLE
                9 -> flags = flags or STRIKE
                21 -> flags = flags or UNDERLINE
                22 -> flags = flags and (BOLD or DIM).inv()
                23 -> flags = flags and ITALIC.inv()
                24 -> flags = flags and UNDERLINE.inv()
                27 -> flags = flags and INVERSE.inv()
                28 -> flags = flags and INVISIBLE.inv()
                29 -> flags = flags and STRIKE.inv()
                in 30..37 -> fg = v - 30
                39 -> fg = DEFAULT
                in 40..47 -> bg = v - 40
                49 -> bg = DEFAULT
                in 90..97 -> fg = v - 90 + 8
                in 100..107 -> bg = v - 100 + 8
                38, 48 -> {
                    // Either one group with `:` parts (38:2::r:g:b, 38:5:n) or `;` separated values.
                    val parts = if (g.size > 1) g.drop(1) else p.drop(i + 1).map { it.firstOrNull() ?: 0 }
                    val (color, used) = extendedColor(parts)
                    if (g.size == 1) i += used
                    if (color != null) { if (v == 38) fg = color else bg = color }
                }
                else -> Unit
            }
            i += 1
        }
    }

    /** The color after 38 or 48, and how many values it took. */
    private fun extendedColor(parts: List<Int>): Pair<Int?, Int> = when (parts.firstOrNull()) {
        5 -> (parts.getOrNull(1)?.coerceIn(0, 255)) to 2
        2 -> {
            // 38:2:<colorspace>:r:g:b carries an extra (often empty) value that the `;` form leaves out.
            val rgb = if (parts.size >= 5) parts.subList(2, 5) else parts.drop(1).take(3)
            if (rgb.size == 3) rgb(rgb[0], rgb[1], rgb[2]) to 4 else null to parts.size
        }
        else -> null to 1
    }

    // MARK: Size and reset

    /** Takes the Mac's size. Shrinking keeps the cursor's line: the lines above it leave first (to the scrollback on the main screen). */
    fun resize(newCols: Int, newRows: Int) {
        if (newCols == cols && newRows == rows) return
        val drop = maxOf(0, y - (newRows - 1))
        main = refit(main, newCols, newRows, if (alternate) 0 else drop, toHistory = true)
        alt = refit(alt, newCols, newRows, if (alternate) drop else 0, toHistory = false)
        cols = newCols; rows = newRows
        top = 0; bottom = rows - 1
        moveTo(x, y - drop)
        saved = saved.copy(x = saved.x.coerceIn(0, cols - 1), y = saved.y.coerceIn(0, rows - 1))
    }

    private fun refit(old: Array<Line>, newCols: Int, newRows: Int, drop: Int, toHistory: Boolean): Array<Line> {
        if (toHistory) for (i in 0 until drop) keep(old[i])
        return Array(newRows) { i ->
            val j = i + drop
            if (j < old.size) old[j].also { it.resize(newCols) } else Line(nextID++, newCols)
        }
    }

    /** ESC c: an empty screen and scrollback, as before the replay that follows it. Keeps the size. */
    fun reset() {
        history.clear()
        main = Array(rows) { newLine() }
        alt = Array(rows) { newLine() }
        alternate = false
        x = 0; y = 0; pendingWrap = false; autowrap = true
        applicationCursor = false; bracketedPaste = false
        top = 0; bottom = rows - 1
        fg = DEFAULT; bg = DEFAULT; flags = 0; link = null
        saved = Cursor(0, 0, DEFAULT, DEFAULT, 0)
    }

    // MARK: Snapshot

    /** Every line from the top of the scrollback to the bottom of the screen, blank runs folded to one. */
    fun snapshot(): TerminalSnapshot {
        val out = ArrayList<TerminalRow>(minOf(history.size + rows, 2_000))
        fun add(l: Line) {
            val row = l.row()
            if (row.isBlank && (out.lastOrNull()?.isBlank != false)) return
            out.add(row)
        }
        if (!alternate) history.forEach(::add)
        screen.forEach(::add)
        while (out.lastOrNull()?.isBlank == true) out.removeAt(out.size - 1)
        return TerminalSnapshot(revision, out, TerminalModes(applicationCursor, bracketedPaste))
    }

    /** The screen as plain text, one string per row, for tests. */
    fun screenText(): List<String> = screen.map { it.plain() }

    val cursor: Pair<Int, Int> get() = x to y

    companion object {
        const val DEFAULT_COLS = 260
        const val DEFAULT_ROWS = 60
        const val SCROLLBACK = 1500
        private const val OSC_MAX = 4096

        /** fg and bg: DEFAULT, a palette index 0 to 255, or [RGB_FLAG] with the 24-bit color. */
        const val DEFAULT = -1
        const val RGB_FLAG = 0x1000000
        const val BOLD = 1
        const val DIM = 2
        const val ITALIC = 4
        const val UNDERLINE = 8
        const val INVERSE = 16
        const val INVISIBLE = 32
        const val STRIKE = 64

        internal const val WIDE_TAIL = -2

        fun rgb(r: Int, g: Int, b: Int) = RGB_FLAG or ((r and 0xff) shl 16) or ((g and 0xff) shl 8) or (b and 0xff)

        /** Columns a code point takes: 0 for combining marks and joiners, 2 for wide East Asian and emoji. */
        fun charWidth(c: Int): Int = when {
            c in 0x300..0x36f || c in 0x200b..0x200f || c in 0xfe00..0xfe0f || c == 0x20e3 -> 0
            c in 0x1100..0x115f || c in 0x2e80..0xa4cf || c in 0xac00..0xd7a3 || c in 0xf900..0xfaff ||
                c in 0xfe30..0xfe4f || c in 0xff00..0xff60 || c in 0xffe0..0xffe6 ||
                c in 0x1f300..0x1f64f || c in 0x1f900..0x1f9ff || c in 0x20000..0x3fffd -> 2
            else -> 1
        }
    }
}

/** A run of cells with one look, as offsets into the row's text. */
data class TerminalSpan(val start: Int, val end: Int, val fg: Int, val bg: Int, val flags: Int)

/** One line ready to draw. `id` stays with the line as the buffer scrolls. */
data class TerminalRow(
    val id: Long, val text: String, val spans: List<TerminalSpan>, val isRule: Boolean, val isBlank: Boolean,
    /** OSC 8 hyperlinks in the row, as offsets into [text]. */
    val links: List<TerminalLink> = emptyList(),
)

/** A run of text the agent marked as a hyperlink (OSC 8). */
data class TerminalLink(val start: Int, val end: Int, val address: String)

/** The modes that change what keys send. */
data class TerminalModes(val applicationCursor: Boolean = false, val bracketedPaste: Boolean = false)

data class TerminalSnapshot(val revision: Int, val rows: List<TerminalRow>, val modes: TerminalModes = TerminalModes())

/** One terminal line's cells. Lines in the scrollback are frozen to their used length. */
internal class Line(val id: Long, cols: Int) {
    private var chars = IntArray(cols) { ' '.code }
    private var fg = IntArray(cols) { TerminalEngine.DEFAULT }
    private var bg = IntArray(cols) { TerminalEngine.DEFAULT }
    private var flags = IntArray(cols)
    private var links = arrayOfNulls<String>(cols)
    private var cached: TerminalRow? = null

    fun set(i: Int, c: Int, f: Int, b: Int, fl: Int, link: String? = null) {
        if (i !in chars.indices) return
        chars[i] = c; fg[i] = f; bg[i] = b; flags[i] = fl; links[i] = link
        cached = null
    }

    fun clear(from: Int, to: Int, b: Int) {
        for (i in from.coerceAtLeast(0) until to.coerceAtMost(chars.size)) {
            chars[i] = ' '.code; fg[i] = TerminalEngine.DEFAULT; bg[i] = b; flags[i] = 0; links[i] = null
        }
        cached = null
    }

    fun insert(at: Int, n: Int, b: Int) {
        if (at !in chars.indices) return
        val k = minOf(n, chars.size - at)
        for (i in chars.size - 1 downTo at + k) copy(i - k, i)
        clear(at, at + k, b)
    }

    fun delete(at: Int, n: Int, b: Int) {
        if (at !in chars.indices) return
        val k = minOf(n, chars.size - at)
        for (i in at until chars.size - k) copy(i + k, i)
        clear(chars.size - k, chars.size, b)
    }

    private fun copy(from: Int, to: Int) {
        chars[to] = chars[from]; fg[to] = fg[from]; bg[to] = bg[from]; flags[to] = flags[from]; links[to] = links[from]
    }

    fun resize(cols: Int) {
        val n = chars.size
        if (cols == n) return
        chars = chars.copyOf(cols); fg = fg.copyOf(cols); bg = bg.copyOf(cols); flags = flags.copyOf(cols); links = links.copyOf(cols)
        for (i in n until cols) { chars[i] = ' '.code; fg[i] = TerminalEngine.DEFAULT; bg[i] = TerminalEngine.DEFAULT }
        cached = null
    }

    /** Drops the blank cells at the end: nothing writes to a scrollback line again. */
    fun freeze() {
        var n = chars.size
        while (n > 0 && chars[n - 1] == ' '.code && bg[n - 1] == TerminalEngine.DEFAULT && flags[n - 1] and TerminalEngine.INVERSE == 0) n--
        if (n < chars.size) resize(n)
    }

    fun plain(): String = buildString { for (c in chars) if (c != TerminalEngine.WIDE_TAIL) appendCodePoint(c) }.trimEnd()

    fun row(): TerminalRow = cached ?: convert().also { cached = it }

    private fun isPadding(i: Int) = chars[i] == ' '.code && bg[i] == TerminalEngine.DEFAULT && flags[i] and TerminalEngine.INVERSE == 0

    private fun convert(): TerminalRow {
        var end = chars.size
        while (end > 0 && (isPadding(end - 1) || chars[end - 1] == TerminalEngine.WIDE_TAIL)) end--
        // A box's right edge sits at the Mac's width: drop it and the padding before it.
        if (end >= 3 && chars[end - 1] in verticalEdges && chars[end - 2] == ' '.code) {
            end -= 1
            while (end > 0 && isPadding(end - 1)) end--
        }
        var visible = 0
        var boxes = 0
        for (i in 0 until end) {
            val c = chars[i]
            if (c == ' '.code || c == TerminalEngine.WIDE_TAIL) continue
            visible++
            if (c in 0x2500..0x257f) boxes++
        }
        if (visible == 0) return TerminalRow(id, "", emptyList(), isRule = false, isBlank = true)
        val text = StringBuilder(end)
        val spans = ArrayList<TerminalSpan>()
        var runStart = 0
        var runFg = fg[0]; var runBg = bg[0]; var runFlags = flags[0]
        val found = ArrayList<TerminalLink>()
        var linkStart = 0
        var linkNow: String? = null
        for (i in 0 until end) {
            val c = chars[i]
            if (c == TerminalEngine.WIDE_TAIL) continue
            if (links[i] != linkNow) {
                linkNow?.let { if (text.length > linkStart) found.add(TerminalLink(linkStart, text.length, it)) }
                linkNow = links[i]; linkStart = text.length
            }
            if (fg[i] != runFg || bg[i] != runBg || flags[i] != runFlags) {
                if (text.length > runStart) spans.add(TerminalSpan(runStart, text.length, runFg, runBg, runFlags))
                runStart = text.length; runFg = fg[i]; runBg = bg[i]; runFlags = flags[i]
            }
            if (flags[i] and TerminalEngine.INVISIBLE != 0) text.append(' ') else text.appendCodePoint(c)
        }
        if (text.length > runStart) spans.add(TerminalSpan(runStart, text.length, runFg, runBg, runFlags))
        linkNow?.let { if (text.length > linkStart) found.add(TerminalLink(linkStart, text.length, it)) }
        val plainRuns = spans.filter { it.fg != TerminalEngine.DEFAULT || it.bg != TerminalEngine.DEFAULT || it.flags != 0 }
        return TerminalRow(id, text.toString(), plainRuns, isRule = visible >= 8 && boxes == visible, isBlank = false, links = found)
    }

    private companion object {
        val verticalEdges = setOf(0x2502, 0x2503, 0x2551, 0x254e, 0x254f, 0x2506, 0x2507, 0x250a, 0x250b)
    }
}
