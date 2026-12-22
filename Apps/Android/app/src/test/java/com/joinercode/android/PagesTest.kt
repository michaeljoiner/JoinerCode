package com.joinercode.android

import com.joinercode.android.app.PageCache
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.protocol.FullState
import com.joinercode.android.store.ClientStore
import com.joinercode.android.terminal.TerminalLinks
import com.joinercode.android.ui.PagesText
import com.joinercode.android.ui.ShowcaseLogic
import com.joinercode.android.ui.ShowcaseMarker
import org.junit.Assert.assertFalse
import java.time.ZoneId
import java.util.Locale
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

    private fun at(n: Long) = Instant.ofEpochSecond(n)
    private fun store() = ClientStore { }

    // ---- decoding: older and newer computers never break it -----------------------------------------

    @Test fun anOlderPageHasNoTypeOrVersion() {
        val p = JoinerWire.json.decodeFromString(SavedPage.serializer(), """{"id":"a","title":"T","kind":"html"}""")
        assertNull(p.knownType); assertNull(p.typeName); assertEquals(1, p.currentVersion); assertNull(p.versions)
    }

    @Test fun aNewerPageWithUnknownThingsStillDecodes() {
        val p = JoinerWire.json.decodeFromString(SavedPage.serializer(),
            """{"id":"a","title":"T","type":"timeline","version":4,"versions":[{"number":4,"at":"2026-11-06T21:20:00Z","size":1,"label":"x"}],"later":{"x":1}}""")
        assertNull(p.knownType); assertNull(p.typeName); assertEquals(4, p.currentVersion)
        assertEquals("Plan", p.copy(type = "plan").typeName)
        val e = ServerEvent.decode(JoinerWire.json.parseToJsonElement("""{"somethingNew":{"x":1}}"""))
        assertTrue(e is ServerEvent.Unknown)
    }

    // ---- store ----------------------------------------------------------------------------------------

    @Test fun eventsInsertMoveAndRemoveRows() {
        val s = store()
        val a = SavedPage("a", "A", updatedAt = at(10)); val b = SavedPage("b", "B", updatedAt = at(20))
        // Before the list is held, an event only notes the time.
        s.apply(ServerEvent.PageUpserted(a))
        assertNull(s.state.value.pages); assertEquals(at(10), s.state.value.latestPageAt)
        // Held by a listing: the state the way loadPages leaves it.
        val h = store()
        h.restore(h.state.value.copy(pages = listOf(a)))
        val s2 = h
        s2.apply(ServerEvent.PageUpserted(b))
        assertEquals(listOf("b", "a"), s2.state.value.pages?.map { it.id })
        s2.apply(ServerEvent.PageUpserted(a.copy(title = "A2", version = 2, updatedAt = at(30))))
        assertEquals(listOf("a", "b"), s2.state.value.pages?.map { it.id })
        assertEquals("A2", s2.state.value.page("a")?.title); assertEquals(at(30), s2.state.value.latestPageAt)
        s2.apply(ServerEvent.PageRemoved("b"))
        assertEquals(listOf("a"), s2.state.value.pages?.map { it.id })
    }

    @Test fun aSnapshotThatNamesANewerSaveMarksTheListStale() {
        val s = store()
        s.restore(s.state.value.copy(pages = listOf(SavedPage("a", "A", updatedAt = at(10)))))
        s.apply(ServerEvent.Snapshot(FullState(latestPageAt = at(10))))
        assertFalse(s.state.value.pagesStale)
        s.apply(ServerEvent.Snapshot(FullState(latestPageAt = at(50))))
        assertTrue(s.state.value.pagesStale)
        assertTrue(s.state.value.hasSnapshot)
    }

    @Test fun showcaseNeedsTheFeatureOrEvidence() {
        val s = store()
        assertFalse(s.state.value.seesShowcase)
        s.apply(ServerEvent.Welcome("1", 1, listOf("pages")))
        assertFalse(s.state.value.seesShowcase)
        s.apply(ServerEvent.Welcome("1", 1, listOf("pages", "showcase")))
        assertTrue(s.state.value.seesShowcase)
        val g = store()
        g.apply(ServerEvent.Snapshot(FullState(latestPageAt = at(1))))
        assertTrue(g.state.value.seesShowcase)
    }

    // ---- the new marker ---------------------------------------------------------------------------------

    @Test fun theDotShowsOnlyForSavesSinceTheListWasOpened() {
        assertFalse(ShowcaseMarker.isNew(at(100), null))
        assertFalse(ShowcaseMarker.isNew(null, at(100)))
        assertFalse(ShowcaseMarker.isNew(at(100), at(100)))
        assertTrue(ShowcaseMarker.isNew(at(101), at(100)))
        // The first time: what is there already is the baseline, and an empty Showcase starts at the beginning of time.
        assertEquals(at(100), ShowcaseMarker.baseline(at(100), null, true))
        assertEquals(Instant.EPOCH, ShowcaseMarker.baseline(null, null, true))
        assertEquals(at(50), ShowcaseMarker.baseline(null, null, true, tellsTimes = false, now = at(50)))
        assertNull(ShowcaseMarker.baseline(at(100), null, false))
        assertNull(ShowcaseMarker.baseline(at(100), at(5), true))
        assertTrue(ShowcaseMarker.isNew(at(1), ShowcaseMarker.baseline(null, null, true)))
        // Opening the list takes the newest save known.
        assertEquals(at(300), ShowcaseMarker.opened(at(200), listOf(SavedPage("a", "A", updatedAt = at(300)))))
        assertEquals(at(200), ShowcaseMarker.opened(at(200), null))
        assertNull(ShowcaseMarker.opened(null, null))
    }

    // ---- rows, filter, versions ---------------------------------------------------------------------------

    @Test fun rowsShowTheVersionFromTheSecondOne() {
        assertEquals("app · Reader", PagesText.detail(page))
        assertEquals("app · Reader · v3", PagesText.detail(page.copy(version = 3)))
        assertEquals("v2", PagesText.detail(SavedPage("x", "X", version = 2)))
        assertEquals("", PagesText.detail(SavedPage("x", "X", version = 1)))
        assertEquals("View Launch plan", PagesText.viewButton(" Launch plan "))
        assertEquals("View page", PagesText.viewButton(null))
    }

    @Test fun theFilterNeedsTwoTypes() {
        val plan = SavedPage("1", "P", type = "plan"); val report = SavedPage("2", "R", type = "report")
        val plain = SavedPage("3", "N"); val odd = SavedPage("4", "O", type = "timeline")
        assertFalse(ShowcaseLogic.showsFilter(listOf(plan, plain, odd)))
        assertFalse(ShowcaseLogic.showsFilter(listOf(plan, plan.copy(id = "5"))))
        assertTrue(ShowcaseLogic.showsFilter(listOf(report, plan, plain)))
        assertEquals(listOf("plan", "report"), ShowcaseLogic.types(listOf(report, plan, plain, odd)))
        assertEquals(listOf("1"), ShowcaseLogic.filtered(listOf(report, plan, plain), "plan").map { it.id })
        // A type that left the list stops filtering.
        assertEquals(3, ShowcaseLogic.filtered(listOf(report, plan, plain), "preview").size)
        assertEquals(3, ShowcaseLogic.filtered(listOf(report, plan, plain), null).size)
    }

    @Test fun aNewerSaveOffersTheNewVersion() {
        val v1 = page.copy(version = 1, updatedAt = at(10))
        assertFalse(ShowcaseLogic.isNewer(null, v1))
        assertFalse(ShowcaseLogic.isNewer(v1.copy(title = "renamed", updatedAt = at(99)), v1))
        assertTrue(ShowcaseLogic.isNewer(v1.copy(version = 2, updatedAt = at(20)), v1))
        // From a computer without versions the save time decides.
        assertTrue(ShowcaseLogic.isNewer(page.copy(updatedAt = at(2_000)), page))
        assertFalse(ShowcaseLogic.isNewer(page, page))
    }

    @Test fun versionLabelsNameTheTime() {
        val zone = ZoneId.of("UTC")
        val now = Instant.parse("2026-12-17T12:00:00Z")
        val today = SavedPage.Version(2, Instant.parse("2026-12-17T10:42:00Z"))
        val label = PagesText.versionLabel(today, now, zone, Locale.US)
        assertTrue(label, label.startsWith("Version 2, 10:42"))
        val older = PagesText.versionLabel(SavedPage.Version(1, Instant.parse("2026-12-10T09:00:00Z")), now, zone, Locale.US)
        assertTrue(older, older.startsWith("Version 1, Dec 10, 2026 9:00"))
    }

    // ---- links ------------------------------------------------------------------------------------------

    @Test fun pageLinksNameAPage() {
        assertEquals("pg-1", SavedPage.idFromLink("joiner-page://pg-1"))
        assertEquals("pg-1", SavedPage.idFromLink("JOINER-PAGE://pg-1/?v=2#x"))
        assertEquals("joiner-page://pg-1", page.link)
        assertNull(SavedPage.idFromLink("joiner-page://"))
        assertNull(SavedPage.idFromLink("joiner-page://a b"))
        assertNull(SavedPage.idFromLink("joiner-page://a_b"))
        assertNull(SavedPage.idFromLink("joiner-page://" + "a".repeat(65)))
        assertNull(SavedPage.idFromLink("https://example.com/joiner-page://a"))
        assertNull(SavedPage.idFromLink("joiner-page:a"))
    }

    @Test fun theTerminalOffersAPageLinkAsALink() {
        assertEquals(TerminalLinks.Hit.Url("joiner-page://pg-1"), TerminalLinks.classify("joiner-page://pg-1"))
        assertNull(TerminalLinks.classify("joiner-page://"))
        assertEquals(TerminalLinks.Hit.Url("https://example.com"), TerminalLinks.classify("https://example.com"))
    }
}
