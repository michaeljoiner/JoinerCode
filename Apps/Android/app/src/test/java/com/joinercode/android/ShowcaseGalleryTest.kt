package com.joinercode.android

import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.ui.ShowcaseGallery
import org.junit.Assert.assertEquals
import org.junit.Test

class ShowcaseGalleryTest {
    private fun entry(id: String, day: Int, type: String?, project: String?, computer: String = "mac", title: String = "Page $id") =
        ShowcaseGallery.Entry(computer, "Mac mini", JoinerWire.json.decodeFromString(SavedPage.serializer(), buildString {
            append("""{"id":"$id","title":"$title","path":"a.html","kind":"html","size":10,"createdAt":"2026-12-0${day}T00:00:00Z","updatedAt":"2026-12-0${day}T00:00:00Z"""")
            type?.let { append(""","type":"$it"""") }
            project?.let { append(""","projectName":"$it"""") }
            append("}")
        }))

    private val all = listOf(entry("a", 1, "plan", "Tennis"), entry("b", 3, "report", "trail", computer = "pc", title = "Launch checks"), entry("c", 2, null, null))

    @Test fun everyComputerTogetherNewestFirst() {
        assertEquals(listOf("pc/b", "mac/c", "mac/a"), ShowcaseGallery.listed(all).map { it.id })
        assertEquals(listOf("Tennis", "trail"), ShowcaseGallery.projects(all))
    }

    @Test fun filtersCombineAndAStaleOneIsIgnored() {
        assertEquals(listOf("a"), ShowcaseGallery.filtered(all, "plan", null, "").map { it.page.id })
        assertEquals(emptyList<String>(), ShowcaseGallery.filtered(all, "plan", "trail", "").map { it.page.id })
        assertEquals(listOf("b"), ShowcaseGallery.filtered(all, null, null, " LAUNCH ").map { it.page.id })
        assertEquals(3, ShowcaseGallery.filtered(all, "screenshots", "Gone", "").size)
    }

    @Test fun theComputerShowsOnlyWithSeveral() {
        assertEquals("Tennis", ShowcaseGallery.source(all[0], showsComputer = false))
        assertEquals("Tennis · Mac mini", ShowcaseGallery.source(all[0], showsComputer = true))
        assertEquals("", ShowcaseGallery.source(all[2], showsComputer = false))
    }
}
