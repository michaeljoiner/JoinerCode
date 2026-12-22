package com.joinercode.android.notify

/**
 * The requests this phone has already announced, so a reconnect, a replayed event or a restarted app never
 * announces one twice. Keeps the newest [cap]; saved through [save].
 */
class AlertedRequests(saved: String?, private val cap: Int = 300, private val save: (String) -> Unit) {
    private val seen = LinkedHashSet(saved?.split('\n')?.filter { it.isNotEmpty() } ?: emptyList())

    /** True the first time a request is seen. */
    @Synchronized fun first(tag: String): Boolean {
        if (!seen.add(tag)) return false
        while (seen.size > cap) seen.remove(seen.first())
        save(seen.joinToString("\n"))
        return true
    }
}
