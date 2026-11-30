package com.joinercode.android

import com.joinercode.android.remote.HostRace
import com.joinercode.android.remote.ReconnectBackoff
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HostRaceTest {
    @Test fun lastGoodHostGoesFirst() {
        val hosts = listOf("lan.local", "100.64.0.1", "mac.ts.net")
        assertEquals(listOf("mac.ts.net", "lan.local", "100.64.0.1"), HostRace.ordered(hosts, "mac.ts.net"))
        assertEquals(hosts, HostRace.ordered(hosts, null))
        assertEquals(hosts, HostRace.ordered(hosts, "gone"))
        assertEquals(hosts, HostRace.ordered(hosts, "lan.local"))
    }

    @Test fun raceTakesTheFirstThatAnswers() = runBlocking {
        val won = HostRace.race(listOf("a", "b", "c"), staggerMs = 20) { host ->
            if (host == "a") error("down")
            if (host == "b") delay(5_000)
            host
        }
        assertEquals("c", won?.first)
    }

    @Test fun raceReturnsNullWhenEveryHostFails() = runBlocking {
        val won = HostRace.race<String>(listOf("a", "b"), staggerMs = 5) { error("down") }
        assertNull(won)
    }

    @Test fun deadHostDoesNotHoldUpTheNext() = runBlocking {
        val start = System.currentTimeMillis()
        val won = HostRace.race(listOf("dead", "live"), staggerMs = 50) { host ->
            if (host == "dead") delay(10_000)
            host
        }
        assertEquals("live", won?.first)
        assertTrue(System.currentTimeMillis() - start < 2_000)
    }

    @Test fun backoffCapsAtEightSeconds() {
        val b = ReconnectBackoff()
        assertEquals(0.25, b.delaySeconds(1.0), 1e-9)
        repeat(20) { b.failed() }
        assertEquals(8.0, b.delaySeconds(1.0), 1e-9)
        assertEquals(4.0, b.delaySeconds(0.0), 1e-9)
        b.reset()
        assertEquals(0.25, b.delaySeconds(1.0), 1e-9)
    }
}
