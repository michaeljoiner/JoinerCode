package com.joinercode.android.feed

/**
 * How much of the work log the Reader shows (ReaderVisibilityMode on the Mac). Errors, approvals and
 * questions stay visible in every mode.
 */
enum class ReaderVisibility(val label: String, val blurb: String) {
    /** Thinking, every tool call and the CLI's notes (the old "detailed" on). */
    SHOW_ALL("Show all", "Thinking, each tool call and the CLI's notes."),

    /** One line per run of successful steps; failures stay on their own (the old "detailed" off). */
    HIDE_SUCCESSFUL("Hide successful", "One line per run of steps. Failed steps stay in view."),

    /** Your messages, the agent's replies, and anything that needs you. */
    ZEN("Zen", "Only your messages, the agent's replies, errors and questions.");

    /** Whether tool runs show their step count and last step, as the detailed view did. */
    val showsEveryStep: Boolean get() = this == SHOW_ALL

    companion object {
        const val KEY = "readerVisibility"
        const val LEGACY_KEY = "detailed"

        val DEFAULT = HIDE_SUCCESSFUL

        /**
         * The saved mode. A stored name wins; otherwise the old "detailed" switch maps to the closest mode
         * (on: every step, off: the clean view, which is Hide successful); nothing saved gives the default.
         */
        fun migrate(stored: String?, legacyDetailed: Boolean?): ReaderVisibility =
            entries.firstOrNull { it.name == stored }
                ?: when (legacyDetailed) { true -> SHOW_ALL; false -> HIDE_SUCCESSFUL; null -> DEFAULT }
    }
}
