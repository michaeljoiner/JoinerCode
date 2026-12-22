package com.joinercode.android.links

import com.joinercode.android.protocol.ByteRange
import com.joinercode.android.protocol.LinkAddress
import com.joinercode.android.protocol.LinkedData
import com.joinercode.android.protocol.LinkedRequest
import java.io.IOException
import java.io.InputStream
import java.net.URI
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger

/**
 * Which addresses one page view may reach the computer with, and how they map. A page that is a file gets a
 * private https host of its own (`joiner-page-N.invalid`, a name that never resolves) whose path is the file's
 * absolute path, so relative links inside the page keep working; only `file:` addresses come out of it. A
 * page on the computer's localhost serves its own `http://localhost:port` origin and nothing else.
 */
class PageOrigin private constructor(
    /** What the web view loads first. */
    val startUrl: String,
    private val fileHost: String?,
    private val localOrigin: String?,
) {
    val isFile: Boolean get() = fileHost != null

    /** The address to ask the computer for when the page requests [url]; null when this page may not reach it. */
    fun addressFor(url: String): String? {
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        if (fileHost != null) {
            if (scheme != "https" || !uri.host.equals(fileHost, ignoreCase = true) || uri.port != -1) return null
            val clean = runCatching { uri.normalize() }.getOrNull() ?: return null
            val decoded = clean.path ?: return null
            if (!decoded.startsWith("/") || decoded.split('/').any { it == ".." || it == "." }) return null
            if (decoded.contains('\u0000')) return null
            return "file://" + clean.rawPath
        }
        if (localOrigin != null) {
            if (originOf(uri) != localOrigin) return null
            return stripFragment(url)
        }
        return null
    }

    /** The URL the web view uses for an address this page serves; null for any other. */
    fun urlFor(address: String): String? {
        if (fileHost != null) {
            val path = LinkAddress.filePath(address) ?: return null
            return "https://$fileHost" + LinkAddress.encodePath(path)
        }
        val uri = runCatching { URI(address) }.getOrNull() ?: return null
        return if (localOrigin != null && originOf(uri) == localOrigin) stripFragment(address) else null
    }

    /** True for a request that stays inside this page's own reach, whatever it asks for. */
    fun owns(url: String): Boolean {
        val uri = runCatching { URI(url) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        return if (fileHost != null) scheme == "https" && uri.host.equals(fileHost, ignoreCase = true)
        else localOrigin != null && originOf(uri) == localOrigin
    }

    companion object {
        private val counter = AtomicInteger()

        /** The origin for a page at [address] (`file:///...` or a local http address), or null if it can't be one. */
        fun forAddress(address: String, id: Int = counter.incrementAndGet()): PageOrigin? {
            LinkAddress.filePath(address)?.let { path ->
                val host = "joiner-page-$id.invalid"
                return PageOrigin("https://$host" + LinkAddress.encodePath(path), host, null)
            }
            if (!LinkAddress.isLocal(address)) return null
            val uri = runCatching { URI(address) }.getOrNull() ?: return null
            val origin = originOf(uri) ?: return null
            return PageOrigin(stripFragment(address), null, origin)
        }

        private fun stripFragment(url: String) = url.substringBefore('#')

        /** `scheme://host:port` in lower case, the port filled in. */
        fun originOf(uri: URI): String? {
            val scheme = uri.scheme?.lowercase() ?: return null
            val host = uri.host?.lowercase() ?: return null
            val port = if (uri.port >= 0) uri.port else if (scheme == "https") 443 else 80
            return "$scheme://$host:$port"
        }
    }
}

/** A media type split the way `WebResourceResponse` wants it: "text/html; charset=utf-8" into the type and the charset. */
object MediaTypes {
    fun split(mediaType: String, path: String? = null): Pair<String, String?> {
        val parts = mediaType.split(';').map { it.trim() }
        val type = parts.firstOrNull()?.lowercase()?.takeIf { it.contains('/') } ?: guess(path)
        val charset = parts.drop(1).firstOrNull { it.startsWith("charset=", ignoreCase = true) }
            ?.substringAfter('=')?.trim()?.trim('"')?.takeIf { it.isNotEmpty() }
        return type to charset
    }

    /** For a computer that sent no type. */
    fun guess(path: String?): String = when (path?.let { LinkAddress.extension(it) }) {
        "html", "htm", "xhtml" -> "text/html"
        "css" -> "text/css"
        "js", "mjs" -> "text/javascript"
        "json", "map" -> "application/json"
        "svg" -> "image/svg+xml"
        "png" -> "image/png"
        "jpg", "jpeg" -> "image/jpeg"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        "woff" -> "font/woff"
        "woff2" -> "font/woff2"
        "ttf" -> "font/ttf"
        "otf" -> "font/otf"
        "mp4", "m4v" -> "video/mp4"
        "webm" -> "video/webm"
        "mov" -> "video/quicktime"
        "mp3" -> "audio/mpeg"
        "wav" -> "audio/wav"
        "txt", "md", "log" -> "text/plain"
        "wasm" -> "application/wasm"
        else -> "application/octet-stream"
    }
}

/**
 * An answer to one request of a page, before the web view's own response class wraps it. [body] reads the
 * computer's data a chunk at a time, so nothing larger than a chunk is held.
 */
class ServedResponse(
    val status: Int,
    val reason: String,
    val mediaType: String,
    val encoding: String?,
    val headers: Map<String, String>,
    val body: InputStream,
)

/** What the page asked for. */
class PageRequest(val method: String, val url: String, val headers: Map<String, String>, val mainFrame: Boolean)

/**
 * Answers a page's requests from the computer: every request becomes `readLinked` calls through [read], which
 * blocks (the web view asks from its own threads). At most [MAX_CONCURRENT] calls run at once. [read] throws
 * [IOException] when the page closed or the computer didn't answer.
 */
class PageServer(
    private val origin: PageOrigin,
    private val read: (LinkedRequest) -> LinkedData,
    private val chunk: Long = CHUNK,
) {
    @Volatile var closed = false
        private set
    private val slots = java.util.concurrent.Semaphore(MAX_CONCURRENT)

    fun close() { closed = true }

    /** Null when the request isn't for this page's origin: the web view then loads it itself (a CDN script, `data:`). */
    fun serve(r: PageRequest): ServedResponse? {
        if (!origin.owns(r.url)) return if (mayLoadItself(r.url)) null else text(403, "Forbidden", "That address is out of reach.")
        if (!r.method.equals("GET", ignoreCase = true)) {
            return text(405, "Method Not Allowed", "Only GET works for a page on your computer.", mapOf("Allow" to "GET"))
        }
        val address = origin.addressFor(r.url) ?: return text(403, "Forbidden", "That address is out of reach.")
        if (closed) return text(503, "Service Unavailable", "The page is closed.")
        val picture = !r.mainFrame && origin.isFile && LinkAddress.isPicture(LinkAddress.filePath(address).orEmpty())
        val maxPixels = if (picture) EMBEDDED_PIXELS else null
        val wanted = ByteRange.parse(r.headers.entries.firstOrNull { it.key.equals("Range", ignoreCase = true) }?.value)
        return try {
            build(address, wanted, maxPixels, r.mainFrame)
        } catch (e: IOException) {
            text(502, "Bad Gateway", e.message ?: "Couldn't reach your computer.")
        }
    }

    /** Web addresses the page may fetch on its own, such as a chart library from a CDN. Never the phone's own files or loopback. */
    private fun mayLoadItself(url: String): Boolean {
        val scheme = runCatching { URI(url).scheme }.getOrNull()?.lowercase() ?: return false
        return when (scheme) {
            "data", "blob", "about" -> true
            "https", "http" -> !LinkAddress.isLocal(url)
            else -> false
        }
    }

    private fun fetch(request: LinkedRequest): LinkedData {
        if (closed) throw IOException("The page is closed.")
        slots.acquire()
        try {
            if (closed) throw IOException("The page is closed.")
            return read(request)
        } finally {
            slots.release()
        }
    }

    private fun build(address: String, wanted: ByteRange.Wanted?, maxPixels: Int?, mainFrame: Boolean): ServedResponse {
        var start = wanted?.start ?: 0L
        var knownTotal: Long? = null
        if (wanted?.suffix != null) {
            // A tail needs the size first: ask for one byte.
            val probe = fetch(LinkedRequest(address, 0, 1, maxPixels))
            knownTotal = probe.total
            start = ByteRange.resolve(wanted, probe.total)?.first ?: return unsatisfiable(probe.total)
        }
        val first = fetch(LinkedRequest(address, start, chunk, maxPixels))
        val firstBytes0 = decode(first)
        val total = maxOf(knownTotal ?: first.total, first.offset + firstBytes0.size)
        val (type, charset) = MediaTypes.split(first.mediaType, LinkAddress.filePath(address) ?: address.substringBefore('?'))
        // The computer followed a redirect: a page's main request learns the final address through a refresh.
        val moved = first.location?.takeIf { it != address }?.let { origin.urlFor(it) }
        if (mainFrame && moved != null && first.status in 200..299) {
            return text(200, "OK", "", type = "text/html", encoding = "utf-8",
                body = "<!doctype html><meta http-equiv=\"refresh\" content=\"0;url=${escape(moved)}\">")
        }
        // The web view refuses a 3xx answer outright. This one leaves the computer, so it is offered as a link.
        if (first.status in 300..399) {
            val to = first.location?.takeIf { LinkAddress.isWebSafe(it) } ?: return text(502, "Bad Gateway", "That page moved somewhere this phone can't follow.")
            if (!mainFrame) return text(502, "Bad Gateway", "Moved to $to")
            return text(200, "OK", "", type = "text/html", encoding = "utf-8",
                body = "<!doctype html><meta name=\"viewport\" content=\"width=device-width\"><body style=\"font:17px sans-serif;padding:24px\">" +
                    "This page continues on the web:<p><a href=\"${escape(to)}\">${escape(to)}</a>")
        }
        if (first.status !in 200..299) {
            val bytes = firstBytes0
            return ServedResponse(first.status.coerceIn(400, 599), reason(first.status), type, charset, mapOf("Cache-Control" to "no-store"),
                ChunkStream(bytes, first.offset + bytes.size, total, { o -> fetch(LinkedRequest(address, o, chunk, maxPixels)) }))
        }
        val ranged = wanted?.let { ByteRange.resolve(it, total) }
        if (wanted != null && ranged == null) return unsatisfiable(total)
        val from = ranged?.first ?: 0L
        val to = ranged?.second ?: total
        val firstBytes = if (first.offset == from) firstBytes0 else ByteArray(0)
        val headers = mutableMapOf("Accept-Ranges" to "bytes", "Cache-Control" to "no-store", "Content-Length" to (to - from).toString())
        if (ranged != null) headers["Content-Range"] = ByteRange.contentRange(from, to, total)
        val usable = if (firstBytes.size > to - from) firstBytes.copyOf((to - from).toInt()) else firstBytes
        val stream = ChunkStream(usable, from + usable.size, to) { o -> fetch(LinkedRequest(address, o, chunk, maxPixels)) }
        return ServedResponse(if (ranged != null) 206 else 200, if (ranged != null) "Partial Content" else "OK", type, charset, headers, stream)
    }

    private fun unsatisfiable(total: Long) =
        text(416, "Range Not Satisfiable", "", mapOf("Content-Range" to "bytes */$total"))

    private fun decode(d: LinkedData): ByteArray =
        if (d.data.isEmpty()) ByteArray(0) else try { Base64.getMimeDecoder().decode(d.data) } catch (e: IllegalArgumentException) { throw IOException("The data from your computer was damaged.") }

    private fun text(status: Int, reason: String, message: String, headers: Map<String, String> = emptyMap(),
                     type: String = "text/plain", encoding: String? = "utf-8", body: String = message): ServedResponse {
        val bytes = body.toByteArray(Charsets.UTF_8)
        return ServedResponse(status, reason, type, encoding, headers + ("Cache-Control" to "no-store"),
            ChunkStream(bytes, bytes.size.toLong(), bytes.size.toLong()) { throw IOException("No more data.") })
    }

    private fun escape(s: String) = s.replace("&", "&amp;").replace("\"", "&quot;").replace("<", "&lt;")

    companion object {
        const val MAX_CONCURRENT = 4
        /** Bytes asked for per call while streaming: under the computer's 2 MB cap so a few at once stay small. */
        const val CHUNK = 1L shl 20
        /** Longest side of a picture a page embeds. A picture opened by itself loads in full. */
        const val EMBEDDED_PIXELS = 2400

        fun reason(status: Int): String = when (status) {
            200 -> "OK"; 204 -> "No Content"; 206 -> "Partial Content"
            400 -> "Bad Request"; 401 -> "Unauthorized"; 403 -> "Forbidden"; 404 -> "Not Found"; 405 -> "Method Not Allowed"
            416 -> "Range Not Satisfiable"; 500 -> "Internal Server Error"; 502 -> "Bad Gateway"; 503 -> "Service Unavailable"
            else -> if (status in 400..499) "Client Error" else if (status >= 500) "Server Error" else "OK"
        }
    }
}

/**
 * The bytes from [position] up to [end], the first of them already in hand and the rest fetched with
 * [next] one chunk at a time as the reader gets there. Closing it stops the fetching.
 */
class ChunkStream(first: ByteArray, private var position: Long, private val end: Long, private val next: (Long) -> LinkedData) : InputStream() {
    private var buf = first
    private var at = 0
    @Volatile private var closed = false
    private val decoder = Base64.getMimeDecoder()

    private fun fill(): Boolean {
        if (closed) return false
        while (at >= buf.size) {
            if (position >= end) return false
            val d = next(position)
            if (d.status !in 200..299) throw IOException("Your computer answered ${d.status}.")
            val bytes = try { decoder.decode(d.data) } catch (e: IllegalArgumentException) { throw IOException("The data from your computer was damaged.") }
            if (bytes.isEmpty() || d.offset != position) return false
            buf = if (position + bytes.size > end) bytes.copyOf((end - position).toInt()) else bytes
            at = 0
            position += buf.size
        }
        return true
    }

    override fun read(): Int = if (fill()) buf[at++].toInt() and 0xff else -1

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (!fill()) return -1
        val n = minOf(len, buf.size - at)
        System.arraycopy(buf, at, b, off, n)
        at += n
        return n
    }

    override fun available(): Int = if (closed) 0 else buf.size - at

    override fun close() { closed = true; buf = ByteArray(0); at = 0 }
}
