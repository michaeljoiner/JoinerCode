package com.joinercode.android

import com.joinercode.android.app.PageCache
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.ui.PagesText
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.file.Files
import java.time.Instant

class PagesTest {
    private val page = SavedPage("pg-1", "Report", "/a/report.html", size = 10, updatedAt = Instant.ofEpochSecond(1_000), projectName = "app", agentTitle = "Reader")

    /** A page opened once opens again with the computer away; one saved again since is fetched anew. */
    @Test fun openedPagesStayUntilTheyChange() {
        val dir = Files.createTempDirectory("pages").toFile()
        try {
            val cache = PageCache(dir, "ab:cd/../x")
            assertTrue(cache.list().isEmpty())
            cache.save(listOf(page))
            cache.save("""{"kind":"html"}""", page)
            val again = PageCache(dir, "ab:cd/../x")
            assertEquals(listOf(page), again.list())
            assertEquals("""{"kind":"html"}""", again.content(page))
            // Another computer's pages are its own.
            assertNull(PageCache(dir, "other").content(page))

            val newer = page.copy(updatedAt = Instant.ofEpochSecond(2_000))
            again.save(listOf(newer))
            assertNull(again.content(newer))
            assertNull(again.content(page))
            again.clear()
            assertTrue(again.list().isEmpty())
        } finally { dir.deleteRecursively() }
    }

    @Test fun rowsNameTheirProjectAndAgent() {
        assertEquals("app · Reader", PagesText.source(page))
        assertEquals("app", PagesText.source(page.copy(agentTitle = " ")))
    }
}
