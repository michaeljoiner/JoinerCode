package com.joinercode.android.feed

/** How the Reader's list follows a live stream. */
enum class ScrollMode {
    /** Stays at the newest line as text grows. */
    FOLLOW_END,

    /** A message was just sent: the list shows it, then settles into FOLLOW_END once the reply starts. */
    ANCHOR_NEW_TURN,

    /** The reader scrolled up. Nothing moves the list until they jump to the latest or scroll back down. */
    FREE_SCROLLING,
}

/** Pure state for [ScrollMode], so the rules can be tested without a list. */
class ScrollTracker(var mode: ScrollMode = ScrollMode.FOLLOW_END) {
    private var anchorID: String? = null

    /** True when new content should pull the list to the end. Never while the reader is scrolled up. */
    val follows: Boolean get() = mode != ScrollMode.FREE_SCROLLING

    /** The reader dragged away from the end. */
    fun userScrolledAway() { mode = ScrollMode.FREE_SCROLLING; anchorID = null }

    /** The list is at the end again, by the reader's hand or by "Jump to latest". */
    fun reachedEnd() { if (mode == ScrollMode.FREE_SCROLLING) mode = ScrollMode.FOLLOW_END }

    /** "Jump to latest". */
    fun jumpToLatest() { mode = ScrollMode.FOLLOW_END; anchorID = null }

    /** The reader sent a message: show it, whatever they were looking at. */
    fun userSent(rowID: String? = null) { mode = ScrollMode.ANCHOR_NEW_TURN; anchorID = rowID }

    /** New items arrived. Once something other than the owner's own line follows the anchor, the reply is under way. */
    fun itemsChanged(items: List<FeedItem>) {
        if (mode != ScrollMode.ANCHOR_NEW_TURN) return
        val lastOwner = items.indexOfLast { it is FeedItem.Owner && (anchorID == null || it.id == anchorID) }
        if (lastOwner >= 0 && lastOwner < items.lastIndex && items.drop(lastOwner + 1).any { it !is FeedItem.Owner }) {
            mode = ScrollMode.FOLLOW_END; anchorID = null
        }
    }
}
