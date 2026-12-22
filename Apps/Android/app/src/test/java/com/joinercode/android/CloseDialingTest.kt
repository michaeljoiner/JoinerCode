package com.joinercode.android

import com.joinercode.android.remote.closeAll
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import org.junit.Assert.assertTrue
import org.junit.Test

class CloseDialingTest {
    @Test fun closesEverySocket() {
        val set: MutableSet<Socket> = ConcurrentHashMap.newKeySet()
        val sockets = List(3) { Socket() }
        set.addAll(sockets)
        closeAll(set)
        assertTrue(set.isEmpty() && sockets.all { it.isClosed })
    }

    /** A dial that ends while the rest are closed: `toList()` threw NoSuchElementException here. */
    @Test fun survivesADialEndingMeanwhile() {
        val set: MutableSet<Socket> = ConcurrentHashMap.newKeySet()
        val done = AtomicBoolean(false)
        val dialer = thread { val s = Socket(); while (!done.get()) { set.add(s); set.remove(s) } }
        try { repeat(1_000_000) { closeAll(set) } } finally { done.set(true); dialer.join() }
    }
}
