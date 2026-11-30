package com.joinercode.android.terminal

import com.joinercode.android.remote.RemoteTransport
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class TerminalState(
    val rows: List<TerminalRow> = emptyList(),
    /** The stream finished: the Mac had nothing for this session, the session ended, or it refused ("limit"). */
    val ended: Boolean = false,
    val endReason: String? = null,
    val modes: TerminalModes = TerminalModes(),
    /** Bumps with each new set of rows, for following the end. */
    val revision: Int = 0,
)

/**
 * Feeds one session's terminal bytes into a [TerminalEngine] and publishes its rows, at most every 120 ms
 * while output flows and not at all while it's quiet (TerminalMirror in TerminalPane.swift). Parsing runs on
 * one background thread. Collect [run] only while the screen is visible: it detaches when cancelled.
 */
class TerminalMirror(
    private val paintDelayMs: Long = 120,
    engineDispatcher: CoroutineDispatcher = Dispatchers.Default,
) {
    private val engineContext = engineDispatcher.limitedParallelism(1)
    private val _state = MutableStateFlow(TerminalState())
    val state: StateFlow<TerminalState> = _state

    private var shownRevision = -1

    suspend fun run(bytes: Flow<ByteArray>) = coroutineScope {
        val engine = TerminalEngine()
        shownRevision = -1
        _state.value = TerminalState()
        var paint: Job? = null
        var reason: String? = null
        try {
            bytes.collect { chunk ->
                withContext(engineContext) { engine.feed(chunk) }
                if (paint == null) paint = launch {
                    delay(paintDelayMs)
                    paint = null
                    show(withContext(engineContext) { engine.snapshot() })
                }
            }
        } catch (e: RemoteTransport.TerminalEnded) {
            reason = e.reason
        }
        paint?.cancel()
        show(withContext(engineContext) { engine.snapshot() })
        _state.value = _state.value.copy(ended = true, endReason = reason)
    }

    private fun show(snap: TerminalSnapshot) {
        if (snap.revision == shownRevision) return
        shownRevision = snap.revision
        val s = _state.value
        if (snap.rows == s.rows) { if (snap.modes != s.modes) _state.value = s.copy(modes = snap.modes); return }
        _state.value = s.copy(rows = snap.rows, modes = snap.modes, revision = s.revision + 1)
    }
}
