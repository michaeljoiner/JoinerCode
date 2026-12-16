package com.joinercode.android.terminal

/** The bytes a key sends to the agent's terminal, as a string for `sendInput`. */
object TerminalKeys {
    enum class Key { ESC, TAB, SHIFT_TAB, ENTER, UP, DOWN, LEFT, RIGHT, CTRL_C, BACKSPACE }

    const val ESC = "\u001b"

    fun key(k: Key, modes: TerminalModes): String = when (k) {
        Key.ESC -> ESC
        Key.TAB -> "\t"
        Key.SHIFT_TAB -> ESC + "[Z"
        Key.ENTER -> "\r"
        Key.CTRL_C -> "\u0003"
        Key.BACKSPACE -> "\u007f"
        Key.UP -> arrow('A', modes)
        Key.DOWN -> arrow('B', modes)
        Key.RIGHT -> arrow('C', modes)
        Key.LEFT -> arrow('D', modes)
    }

    /** Application cursor mode (DECCKM) sends `ESC O x`; normal mode `ESC [ x`. */
    private fun arrow(c: Char, modes: TerminalModes) = if (modes.applicationCursor) "${ESC}O$c" else "$ESC[$c"

    /** Ctrl with a character: letters and `@[\]^_` to their control codes, `?` to DEL. Others go as they are. */
    fun ctrl(c: Char): String = when (val u = c.uppercaseChar()) {
        in 'A'..'Z', '@', '[', '\\', ']', '^', '_' -> (u.code and 0x1f).toChar().toString()
        ' ' -> "\u0000"
        '?' -> "\u007f"
        else -> c.toString()
    }

    /** Typed text: a newline is Enter. With Ctrl held, the first character takes it. */
    fun typed(text: String, ctrl: Boolean): String {
        if (text.isEmpty()) return ""
        val body = text.replace("\r\n", "\r").replace('\n', '\r')
        return if (ctrl) ctrl(body[0]) + body.substring(1) else body
    }

    /** A paste, bracketed when the agent asked for it (mode 2004) so it isn't read as typed keys. */
    fun paste(text: String, modes: TerminalModes): String {
        val body = text.replace("\r\n", "\r").replace('\n', '\r')
        return if (modes.bracketedPaste) "$ESC[200~$body$ESC[201~" else body
    }
}
