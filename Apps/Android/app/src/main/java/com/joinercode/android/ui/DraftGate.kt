package com.joinercode.android.ui

/**
 * Decides what happens to a message field around a send. The text is taken and the field cleared before
 * the send starts, so an IME that re-commits its composing text afterwards cannot bring the old text back
 * unnoticed, and a failed send only restores the text when the owner has not typed anything new since.
 */
class DraftGate {
    private var generation = 0

    /** A message taken for sending. [generation] tells later callbacks whether they are still current. */
    class Taken(val text: String, internal val generation: Int)

    /** The trimmed text to send, or null when there is nothing to send. The caller clears the field right after. */
    fun take(current: String): Taken? {
        val text = current.trim()
        if (text.isEmpty()) return null
        generation++
        return Taken(text, generation)
    }

    /** True when a failed send may put [taken] back: no newer send has happened and the field is empty. */
    fun canRestore(taken: Taken, current: String): Boolean = taken.generation == generation && current.isEmpty()
}
