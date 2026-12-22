package com.joinercode.android

import com.joinercode.android.links.ChunkStream
import com.joinercode.android.links.MediaTypes
import com.joinercode.android.links.PageOrigin
import com.joinercode.android.links.PageRequest
import com.joinercode.android.links.PageServer
import com.joinercode.android.protocol.AgentLink
import com.joinercode.android.protocol.ByteRange
import com.joinercode.android.protocol.LinkAddress
import com.joinercode.android.protocol.LinkTap
import com.joinercode.android.protocol.LinkTarget
import com.joinercode.android.protocol.LinkedData
import com.joinercode.android.protocol.LinkedRequest
import com.joinercode.android.terminal.TerminalEngine
import com.joinercode.android.terminal.TerminalLinks
import com.joinercode.android.terminal.TerminalLinks.Hit
import com.joinercode.android.ui.AgentFileList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

class LinksTest {
    // ---- ranges ----------------------------------------------------------------------------------

    @Test fun parsesRanges() {
        assertEquals(ByteRange.Wanted(0, 99), ByteRange.parse("bytes=0-99"))
        assertEquals(ByteRange.Wanted(100, null), ByteRange.parse("bytes=100-"))
        assertEquals(ByteRange.Wanted(null, null, suffix = 500), ByteRange.parse("bytes=-500"))
        assertNull(ByteRange.parse("bytes=0-1,5-6"))
        assertNull(ByteRange.parse("bytes=9-3"))
        assertNull(ByteRange.parse("items=0-1"))
        assertNull(ByteRange.parse(null))
    }

    @Test fun resolvesRangesAgainstTheSize() {
        assertEquals(0L to 100L, ByteRange.resolve(ByteRange.Wanted(0, 99), 1000))
        assertEquals(900L to 1000L, ByteRange.resolve(ByteRange.Wanted(900, null), 1000))
        assertEquals(500L to 1000L, ByteRange.resolve(ByteRange.Wanted(null, null, 500), 1000))
        assertEquals(0L to 10L, ByteRange.resolve(ByteRange.Wanted(null, null, 500), 10))
        assertEquals(0L to 1000L, ByteRange.resolve(ByteRange.Wanted(0, 5000), 1000))
        assertNull(ByteRange.resolve(ByteRange.Wanted(1000, null), 1000))
        assertEquals("bytes 0-99/1000", ByteRange.contentRange(0, 100, 1000))
    }

    // ---- addresses -------------------------------------------------------------------------------

    @Test fun mapsFileAddresses() {
        assertEquals("file:///Users/o/My%20Page/a%C3%A9.html", LinkAddress.fileUrl("/Users/o/My Page/aé.html"))
        assertEquals("/Users/o/My Page/aé.html", LinkAddress.filePath("file:///Users/o/My%20Page/a%C3%A9.html"))
        assertNull(LinkAddress.filePath("https://example.com/a"))
        assertEquals("docs/a b.md", LinkAddress.pathOf("docs/a%20b.md#top"))
        assertEquals("/x/y.html", LinkAddress.pathOf("file:///x/y.html"))
        assertNull(LinkAddress.pathOf("https://example.com/y.html"))
    }

    @Test fun tellsLocalFromWeb() {
        assertTrue(LinkAddress.isLocal("http://localhost:3000/a"))
        assertTrue(LinkAddress.isLocal("http://127.0.0.1:8080"))
        assertTrue(LinkAddress.isLocal("http://app.localhost/"))
        assertFalse(LinkAddress.isLocal("https://example.com"))
        assertTrue(LinkAddress.isWebSafe("https://example.com/a"))
        assertTrue(LinkAddress.isWebSafe("mailto:a@b.c"))
        assertFalse(LinkAddress.isWebSafe("http://localhost:3000"))
        assertFalse(LinkAddress.isWebSafe("file:///etc/passwd"))
        assertFalse(LinkAddress.isWebSafe("javascript:alert(1)"))
        assertFalse(LinkAddress.isWebSafe("intent://x#Intent;end"))
        assertNull(LinkAddress.scheme("docs/a.md"))
        assertNull(LinkAddress.scheme("C:\\x\\y.md"))
        assertEquals("https", LinkAddress.scheme("HTTPS://x"))
    }

    @Test fun filePagesGetAPrivateHost() {
        val o = PageOrigin.forAddress("file:///Users/o/My%20Page/index.html", 7)!!
        assertEquals("https://joiner-page-7.invalid/Users/o/My%20Page/index.html", o.startUrl)
        assertEquals("file:///Users/o/My%20Page/img/a.png", o.addressFor("https://joiner-page-7.invalid/Users/o/My%20Page/img/a.png?v=2#x"))
        assertEquals("file:///app.js", o.addressFor("https://joiner-page-7.invalid/app.js"))
        // Relative links climbing out are folded before they map; a climb past the root can't be asked for.
        assertEquals("file:///Users/o/b.png", o.addressFor("https://joiner-page-7.invalid/Users/o/My%20Page/../b.png"))
        assertNull(o.addressFor("https://joiner-page-7.invalid/%2e%2e/etc/passwd"))
        assertNull(o.addressFor("https://joiner-page-8.invalid/Users/o/a.png"))
        assertNull(o.addressFor("http://joiner-page-7.invalid/Users/o/a.png"))
        assertNull(o.addressFor("http://localhost:3000/"))
        assertEquals("https://joiner-page-7.invalid/Users/o/a%20b.png", o.urlFor("file:///Users/o/a%20b.png"))
        assertNull(o.urlFor("http://localhost:3000/"))
    }

    @Test fun localPagesGetOnlyTheirOwnOrigin() {
        val o = PageOrigin.forAddress("http://localhost:3000/docs?x=1#top", 1)!!
        assertEquals("http://localhost:3000/docs?x=1", o.startUrl)
        assertEquals("http://localhost:3000/app.js", o.addressFor("http://localhost:3000/app.js#a"))
        assertNotNull(o.addressFor("HTTP://LOCALHOST:3000/a"))
        assertNull(o.addressFor("http://localhost:4000/app.js"))
        assertNull(o.addressFor("http://127.0.0.1:3000/app.js"))
        assertNull(o.addressFor("https://localhost:3000/app.js"))
        assertNull(o.addressFor("file:///etc/passwd"))
        assertNull(PageOrigin.forAddress("https://example.com/", 1))
        assertNull(PageOrigin.forAddress("docs/a.html", 1))
    }

    @Test fun splitsMediaTypes() {
        assertEquals("text/html" to "utf-8", MediaTypes.split("text/html; charset=utf-8"))
        assertEquals("image/png" to null, MediaTypes.split("image/png"))
        assertEquals("text/css" to "iso-8859-1", MediaTypes.split("Text/CSS;charset=\"iso-8859-1\""))
        assertEquals("text/javascript" to null, MediaTypes.split("", "/a/app.js"))
        assertEquals("application/octet-stream" to null, MediaTypes.split("", "/a/b.bin"))
    }

    // ---- serving ---------------------------------------------------------------------------------

    private val bytes = ByteArray(2500) { (it % 251).toByte() }

    /** A computer holding [bytes] at /a/clip.mp4 (and a picture), answering in chunks of at most [cap]. */
    private fun server(origin: PageOrigin, calls: MutableList<LinkedRequest> = mutableListOf(), cap: Long = 1000, chunk: Long = 1000) =
        PageServer(origin, read = { r ->
            calls += r
            if (!r.address.endsWith("clip.mp4") && !r.address.endsWith("a.png")) return@PageServer LinkedData(404, "text/plain", "", 0, 0)
            val from = r.offset.toInt().coerceAtMost(bytes.size)
            val to = minOf(bytes.size.toLong(), r.offset + minOf(r.length, cap)).toInt()
            LinkedData(200, if (r.address.endsWith("png")) "image/png" else "video/mp4",
                Base64.getEncoder().encodeToString(bytes.copyOfRange(from, to)), from.toLong(), bytes.size.toLong())
        }, chunk = chunk)

    private val origin = PageOrigin.forAddress("file:///a/index.html", 3)!!
    private fun get(url: String, headers: Map<String, String> = emptyMap(), main: Boolean = false) = PageRequest("GET", url, headers, main)

    @Test fun streamsAWholeFileInChunks() {
        val calls = mutableListOf<LinkedRequest>()
        val r = server(origin, calls).serve(get("https://joiner-page-3.invalid/a/clip.mp4"))!!
        assertEquals(200, r.status)
        assertEquals("video/mp4", r.mediaType)
        assertEquals("2500", r.headers["Content-Length"])
        assertEquals("bytes", r.headers["Accept-Ranges"])
        assertEquals(1, calls.size)
        assertTrue(r.body.readBytes().contentEquals(bytes))
        assertEquals(listOf(0L, 1000L, 2000L), calls.map { it.offset })
    }

    @Test fun answersRangesWith206() {
        val calls = mutableListOf<LinkedRequest>()
        val r = server(origin, calls).serve(get("https://joiner-page-3.invalid/a/clip.mp4", mapOf("range" to "bytes=1200-1699")))!!
        assertEquals(206, r.status)
        assertEquals("bytes 1200-1699/2500", r.headers["Content-Range"])
        assertEquals("500", r.headers["Content-Length"])
        assertTrue(r.body.readBytes().contentEquals(bytes.copyOfRange(1200, 1700)))
        assertEquals(1200L, calls.first().offset)
    }

    @Test fun answersOpenAndSuffixRanges() {
        val open = server(origin).serve(get("https://joiner-page-3.invalid/a/clip.mp4", mapOf("Range" to "bytes=2000-")))!!
        assertEquals("bytes 2000-2499/2500", open.headers["Content-Range"])
        assertTrue(open.body.readBytes().contentEquals(bytes.copyOfRange(2000, 2500)))
        val tail = server(origin).serve(get("https://joiner-page-3.invalid/a/clip.mp4", mapOf("Range" to "bytes=-100")))!!
        assertEquals(206, tail.status)
        assertEquals("bytes 2400-2499/2500", tail.headers["Content-Range"])
        assertTrue(tail.body.readBytes().contentEquals(bytes.copyOfRange(2400, 2500)))
        val past = server(origin).serve(get("https://joiner-page-3.invalid/a/clip.mp4", mapOf("Range" to "bytes=9000-")))!!
        assertEquals(416, past.status)
    }

    @Test fun onlyEmbeddedPicturesAreScaled() {
        val calls = mutableListOf<LinkedRequest>()
        val s = server(origin, calls)
        s.serve(get("https://joiner-page-3.invalid/a/a.png"))
        s.serve(get("https://joiner-page-3.invalid/a/a.png", main = true))
        s.serve(get("https://joiner-page-3.invalid/a/clip.mp4"))
        assertEquals(listOf(2400, null, null), calls.map { it.maxPixels })
    }

    @Test fun carriesTheComputersStatus() {
        val r = server(origin).serve(get("https://joiner-page-3.invalid/a/missing.css"))!!
        assertEquals(404, r.status)
        assertEquals("Not Found", r.reason)
    }

    @Test fun refusesWhatIsNotAGet() {
        val s = server(origin)
        for (m in listOf("POST", "PUT", "OPTIONS", "DELETE", "HEAD")) {
            assertEquals(m, 405, s.serve(PageRequest(m, "https://joiner-page-3.invalid/a/clip.mp4", emptyMap(), false))!!.status)
        }
    }

    @Test fun keepsPagesToTheirOwnReach() {
        val s = server(origin)
        // A CDN or an inline resource loads by itself; the phone's own files and loopback never do.
        assertNull(s.serve(get("https://cdn.example.com/chart.js")))
        assertNull(s.serve(get("data:text/plain,hi")))
        assertEquals(403, s.serve(get("file:///data/data/app/secret"))!!.status)
        assertEquals(403, s.serve(get("content://media/external/1"))!!.status)
        assertEquals(403, s.serve(get("http://localhost:8080/"))!!.status)
        assertEquals(403, s.serve(get("https://joiner-page-3.invalid/%2e%2e/x"))!!.status)
        val local = PageOrigin.forAddress("http://localhost:3000/", 1)!!
        assertEquals(403, server(local).serve(get("http://localhost:4000/app.js"))!!.status)
        assertEquals(403, server(local).serve(get("http://127.0.0.1:3000/app.js"))!!.status)
        assertNull(server(local).serve(get("https://cdn.example.com/chart.js")))
    }

    @Test fun aClosedPageAsksNothing() {
        val calls = mutableListOf<LinkedRequest>()
        val s = server(origin, calls)
        s.close()
        assertEquals(503, s.serve(get("https://joiner-page-3.invalid/a/clip.mp4"))!!.status)
        assertTrue(calls.isEmpty())
    }

    @Test fun aFailedCallIsABadGateway() {
        val s = PageServer(origin, read = { throw java.io.IOException("Lost the connection.") })
        val r = s.serve(get("https://joiner-page-3.invalid/a/clip.mp4"))!!
        assertEquals(502, r.status)
        assertEquals("Lost the connection.", String(r.body.readBytes()))
    }

    /** Android's web view throws on a 3xx answer. */
    @Test fun aRedirectToTheWebBecomesALink() {
        val origin = PageOrigin.forAddress("http://localhost:3000/", 1)!!
        fun serve(location: String?, main: Boolean) =
            PageServer(origin, read = { LinkedData(302, "text/html", "", 0, 0, location) }).serve(PageRequest("GET", "http://localhost:3000/", emptyMap(), main))!!
        val page = serve("https://example.com/in?a=1&b=2", true)
        assertEquals(200, page.status)
        assertTrue(String(page.body.readBytes()).contains("href=\"https://example.com/in?a=1&amp;b=2\""))
        assertEquals(502, serve("https://example.com/a.js", false).status)
        assertEquals(502, serve("javascript:alert(1)", true).status)
        assertEquals(502, serve(null, true).status)
    }

    @Test fun closingTheStreamStopsFetching() {
        val calls = mutableListOf<LinkedRequest>()
        val r = server(origin, calls).serve(get("https://joiner-page-3.invalid/a/clip.mp4"))!!
        val buf = ByteArray(10)
        r.body.read(buf)
        r.body.close()
        assertEquals(-1, r.body.read(buf))
        assertEquals(1, calls.size)
    }

    @Test fun holdsOneChunkAtATime() {
        // Reading a byte at a time never holds more than one chunk.
        val calls = mutableListOf<LinkedRequest>()
        val stream = server(origin, calls).serve(get("https://joiner-page-3.invalid/a/clip.mp4"))!!.body
        var n = 0
        while (stream.read() >= 0) n++
        assertEquals(2500, n)
        assertTrue(calls.all { it.length <= 1000 })
    }

    @Test fun chunkStreamStopsAtAShortAnswer() {
        val s = ChunkStream(ByteArray(0), 0, 100) { LinkedData(200, "x", "", 0, 100) }
        assertEquals(-1, s.read())
    }

    // ---- terminal --------------------------------------------------------------------------------

    private fun rows(feed: String, cols: Int = 80): List<com.joinercode.android.terminal.TerminalRow> {
        val t = TerminalEngine(cols, 10, 100)
        t.feed(feed.toByteArray())
        return t.snapshot().rows
    }

    private val esc = "\u001b"

    @Test fun engineKeepsHyperlinks() {
        val r = rows("see $esc]8;;file:///a/b.html$esc\\the page$esc]8;;$esc\\ now $esc]8;id=1;https://x.dev/y\u0007docs$esc]8;;\u0007!")[0]
        assertEquals("see the page now docs!", r.text)
        assertEquals(listOf("file:///a/b.html", "https://x.dev/y"), r.links.map { it.address })
        assertEquals("the page", r.text.substring(r.links[0].start, r.links[0].end))
        assertEquals("docs", r.text.substring(r.links[1].start, r.links[1].end))
    }

    @Test fun hyperlinkSplitAcrossChunks() {
        val t = TerminalEngine(80, 10, 100)
        for (part in listOf("go $esc]8;;http://local", "host:3000/a$esc", "\\here$esc]8;;", "$esc\\ ok")) t.feed(part.toByteArray())
        val r = t.snapshot().rows[0]
        assertEquals("go here ok", r.text)
        assertEquals("http://localhost:3000/a", r.links.single().address)
        assertEquals("here", r.text.substring(r.links.single().start, r.links.single().end))
    }

    @Test fun otherOscStringsAreStillDropped() {
        val r = rows("a$esc]0;window title\u0007b$esc]7;file:///x\u0007c")[0]
        assertEquals("abc", r.text)
        assertTrue(r.links.isEmpty())
    }

    @Test fun hyperlinkFollowsWideCharsAndErase() {
        val r = rows("$esc]8;;http://a/$esc\\日本語$esc]8;;$esc\\ x")[0]
        assertEquals("日本語 x", r.text)
        assertEquals("日本語", r.text.substring(r.links[0].start, r.links[0].end))
        val erased = rows("$esc]8;;http://a/$esc\\gone$esc]8;;$esc\\$esc[2K")
        assertTrue(erased.isEmpty())
    }

    @Test fun hitsHyperlinksUrlsPathsAndTitles() {
        val r = rows("$esc]8;;file:///a/b.html$esc\\Showcase$esc]8;;$esc\\ at https://x.dev/y, ./out/a.png:12:3 and $esc[4mReview all$esc[24m ok")[0]
        val t = r.text
        assertEquals(Hit.Hyperlink("file:///a/b.html"), TerminalLinks.hit(r, 2))
        assertEquals(Hit.Url("https://x.dev/y"), TerminalLinks.hit(r, t.indexOf("x.dev")))
        assertEquals(Hit.Path("./out/a.png"), TerminalLinks.hit(r, t.indexOf("out/a")))
        assertEquals(Hit.Text, TerminalLinks.hit(r, t.indexOf("Review")))
        assertNull(TerminalLinks.hit(r, t.indexOf(" at ")))
        assertEquals(Hit.Text, TerminalLinks.hit(r, t.indexOf("ok")))
        assertNull(TerminalLinks.hit(r, t.length + 5))
        assertNull(TerminalLinks.hit(r, -1))
    }

    @Test fun plainWordsAreNotPaths() {
        fun hit(text: String, at: String) = TerminalLinks.hit(rows(text)[0], text.indexOf(at))
        assertEquals(Hit.Text, hit("Build and/or test it", "and/or"))
        assertEquals(Hit.Text, hit("see e.g. this", "e.g."))
        assertEquals(Hit.Text, hit("version 1.2.3 shipped", "1.2.3"))
        assertEquals(Hit.Path("report.html"), hit("wrote report.html.", "report"))
        assertEquals(Hit.Path("Sources/App/Main.swift"), hit("edit (Sources/App/Main.swift:40)", "Main"))
        assertEquals(Hit.Path("/Users/o/out/"), hit("in /Users/o/out/ now", "Users"))
        assertEquals(Hit.Url("https://a.dev/x"), hit("open <https://a.dev/x>.", "a.dev"))
    }

    @Test fun tapsCarryTheRowsAroundIt() {
        val all = (0 until 40).map { "row $it" }
        val tap = LinkTap.around(all, 20, 4)
        assertEquals(25, tap.rows.size)
        assertEquals("row 20", tap.rows[tap.row])
        assertEquals(4, tap.offset)
        assertNull(tap.address)
        val top = LinkTap.around(all, 2, 0)
        assertEquals(15, top.rows.size)
        assertEquals(2, top.row)
        val bottom = LinkTap.around(all, 39, 1)
        assertEquals(13, bottom.rows.size)
        assertEquals("row 39", bottom.rows[bottom.row])
        val r = rows("$esc]8;;docs/a.md$esc\\a$esc]8;;$esc\\")
        assertEquals("docs/a.md", TerminalLinks.tap(r, 0, 0, Hit.Hyperlink("docs/a.md")).address)
    }

    @Test fun fallbackOpensOnlyWhatReadFilePreviews() {
        assertTrue(TerminalLinks.previewable("out/index.html"))
        assertTrue(TerminalLinks.previewable("/a/Notes.MD"))
        assertFalse(TerminalLinks.previewable("/a/app.zip"))
        assertFalse(TerminalLinks.previewable("/a/Makefile"))
    }

    // ---- lists -----------------------------------------------------------------------------------

    @Test fun wordsALinkRow() {
        val at = java.time.Instant.EPOCH
        val titled = AgentLink(LinkTarget(LinkTarget.WEB, url = "https://example.com:8443/a", title = "Docs"), at)
        assertEquals("Docs", AgentFileList.linkTitle(titled))
        assertEquals("example.com:8443", AgentFileList.linkDetail(titled))
        val file = AgentLink(LinkTarget(LinkTarget.FILE, path = "/Users/o/app/out/index.html", title = "Gallery"), at)
        assertEquals("index.html", AgentFileList.linkDetail(file))
        val bare = AgentLink(LinkTarget(LinkTarget.FILE, path = "/Users/o/app/out/index.html"), at)
        assertEquals("index.html", AgentFileList.linkTitle(bare))
        assertEquals("out", AgentFileList.linkDetail(bare))
        val local = AgentLink(LinkTarget(LinkTarget.LOCAL, url = "http://localhost:3000/"), at)
        assertEquals("localhost:3000", AgentFileList.linkTitle(local))
        assertEquals("", AgentFileList.linkDetail(local))
        assertNotNull(AgentLink(LinkTarget(LinkTarget.FOLDER, path = "/a/b"), at).id)
    }
}
