package com.joinercode.android.terminal

import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * Keys on their way to the agent's terminal, in order. Keys typed while one send is in flight go together
 * in the next, so fast typing costs one round trip per batch, not per key. The Mac refusing input (an older
 * gateway, or a read-only phone) turns [refused] on and drops what is queued.
 */
class TerminalInput(private val send: suspend (String) -> Unit) {
    private val queue = Channel<String>(Channel.UNLIMITED)
    private val _refused = MutableStateFlow<String?>(null)
    val refused: StateFlow<String?> = _refused

    fun type(bytes: String) {
        if (bytes.isNotEmpty() && _refused.value == null) queue.trySend(bytes)
    }

    /** Sends until cancelled. Run it while the pane is on screen. */
    suspend fun run() {
        while (true) {
            val batch = StringBuilder(queue.receive())
            while (true) batch.append(queue.tryReceive().getOrNull() ?: break)
            try {
                send(batch.toString())
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                if (isRefusal(e.message)) {
                    _refused.value = e.message
                }
                // Don't submit an incomplete command with a queued Return after a missed batch.
                do { val more = queue.tryReceive().isSuccess } while (more)
            }
        }
    }

    companion object {
        /** The gateway's words for a command a phone may not send. */
        fun isRefusal(message: String?): Boolean {
            val m = message?.lowercase() ?: return false
            return m.contains("not allowed") || m.contains("read-only")
        }
    }
}
