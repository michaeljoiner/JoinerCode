@file:UseSerializers(InstantSerializer::class)

package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.UseSerializers
import java.net.URI
import java.time.Instant

// Links from agents (Sources/JoinerProtocol/Links.swift). The computer works out what a tap points at and
// serves what it leads to piece by piece; everything here is the wire models plus the pure helpers the
// phone needs around them. Needs `DaemonFeature.LINKS`.

/** Where a tap landed: the rows around it as plain text, the tapped row and character, or a known [address]. */
@Serializable
data class LinkTap(
    val rows: List<String> = emptyList(),
    val row: Int = 0,
    val offset: Int = 0,
    val address: String? = null,
) {
    companion object {
        /** Rows to send on each side of the tapped one (`LinkTap.context`). */
        const val CONTEXT = 12

        fun of(address: String) = LinkTap(address = address)

        /** The tapped row with up to [CONTEXT] rows each side, as the terminal shows them. */
        fun around(rows: List<String>, index: Int, offset: Int): LinkTap {
            val from = (index - CONTEXT).coerceAtLeast(0)
            val to = (index + CONTEXT + 1).coerceAtMost(rows.size)
            return LinkTap(rows.subList(from, to), index - from, offset)
        }
    }
}

/** What a link opens. [kind] is `web`, `local`, `file`, `folder` or `missing`. */
@Serializable
data class LinkTarget(
    val kind: String = WEB,
    val url: String? = null,
    val path: String? = null,
    val line: Int? = null,
    val column: Int? = null,
    val title: String? = null,
    /** For a file: how a preview shows it (`FilePreview.kind`). */
    val preview: String? = null,
) {
    companion object {
        const val WEB = "web"
        const val LOCAL = "local"
        const val FILE = "file"
        const val FOLDER = "folder"
        const val MISSING = "missing"
    }
}

/** One link from an agent's replies (`listLinks`). */
@Serializable
data class AgentLink(val target: LinkTarget, val at: Instant = Instant.EPOCH) {
    val id: String get() = target.url ?: target.path ?: ""
}

/** Reply of `listLinkedFolder`. */
@Serializable
data class LinkedFolder(
    val path: String = "",
    val entries: List<Entry> = emptyList(),
    val truncated: Boolean? = null,
) {
    @Serializable
    data class Entry(
        val name: String,
        val path: String,
        val isFolder: Boolean = false,
        val size: Long = 0,
        val modified: Instant = Instant.EPOCH,
        val kind: String? = null,
    )
}

/** Part of a linked file or of a page the computer serves to itself. `maxPixels` scales a picture file down. */
@Serializable
data class LinkedRequest(val address: String, val offset: Long = 0, val length: Long = MAX_LENGTH, val maxPixels: Int? = null) {
    companion object {
        /** The most bytes the computer sends in one call. */
        const val MAX_LENGTH = 2L shl 20
    }
}

/** Reply of `readLinked`: [status] is the HTTP status, [data] base64, [total] the bytes in the whole thing. */
@Serializable
data class LinkedData(
    val status: Int = 200,
    val mediaType: String = "",
    val data: String = "",
    val offset: Long = 0,
    val total: Long = 0,
    val location: String? = null,
)

/** Addresses on the computer: `file:///abs/path` (percent-encoded) and `http://localhost:port/...`. */
object LinkAddress {
    private const val HEX = "0123456789ABCDEF"

    /** `file:///Users/me/a%20b.html` for an absolute path. */
    fun fileUrl(path: String): String {
        val p = path.replace('\\', '/').let { if (it.startsWith("/")) it else "/$it" }
        return "file://" + encodePath(p)
    }

    /** Encodes everything but unreserved characters and `/`. */
    fun encodePath(path: String): String = buildString {
        for (b in path.toByteArray(Charsets.UTF_8)) {
            val c = b.toInt() and 0xff
            if (c < 0x80 && (c.toChar().isLetterOrDigit() || c.toChar() in "-._~/")) append(c.toChar())
            else { append('%'); append(HEX[c shr 4]); append(HEX[c and 15]) }
        }
    }

    /** The absolute path in a `file:` address, decoded; null for anything else. */
    fun filePath(address: String): String? {
        val uri = runCatching { URI(address) }.getOrNull() ?: return null
        if (!uri.scheme.equals("file", ignoreCase = true)) return null
        return uri.path?.takeIf { it.startsWith("/") }
    }

    /** The scheme in lower case, or null for a relative reference ("docs/a.md", "../out/x.html"). */
    fun scheme(address: String): String? {
        val m = Regex("^([A-Za-z][A-Za-z0-9+.-]*):").find(address) ?: return null
        // "C:\\x" is a drive, not a scheme.
        return m.groupValues[1].lowercase().takeIf { it.length > 1 }
    }

    /** The path a `file:` address or a relative reference names, decoded, without query or fragment. */
    fun pathOf(address: String): String? {
        filePath(address)?.let { return it }
        if (scheme(address) != null) return null
        val bare = address.substringBefore('#').substringBefore('?')
        val decoded = runCatching { java.net.URLDecoder.decode(bare.replace("+", "%2B"), "UTF-8") }.getOrDefault(bare)
        return decoded.takeIf { it.isNotEmpty() }
    }

    /** An http(s) address on the computer's own loopback interface (`LinkedRequest.isLocal`). */
    fun isLocal(url: String): Boolean {
        val uri = runCatching { URI(url) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return false
        val host = uri.host?.lowercase()?.trim('[', ']') ?: return false
        return host == "localhost" || host.endsWith(".localhost") || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0"
    }

    /** Where a page may send people: the system browser takes `http`, `https` (not local) and `mailto` only. */
    fun isWebSafe(url: String): Boolean {
        val scheme = runCatching { URI(url).scheme }.getOrNull()?.lowercase() ?: return false
        return when (scheme) {
            "mailto" -> true
            "http", "https" -> !isLocal(url)
            else -> false
        }
    }

    /** The extension in lower case, without the dot, or "". */
    fun extension(path: String): String {
        val name = path.substringAfterLast('/').substringAfterLast('\\')
        val i = name.lastIndexOf('.')
        return if (i <= 0 || i == name.length - 1) "" else name.substring(i + 1).lowercase()
    }

    private val pictures = setOf("png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff")

    /** A picture file the computer can scale (`maxPixels`). SVG is text and stays as it is. */
    fun isPicture(path: String): Boolean = extension(path) in pictures
}

/** `Range` request headers and the `Content-Range` answers to them. */
object ByteRange {
    /** The bytes wanted: [start] to [endInclusive], or open ended (null) until the end of the thing. */
    data class Wanted(val start: Long?, val endInclusive: Long?, val suffix: Long? = null)

    /** `bytes=0-99`, `bytes=100-`, `bytes=-500`. Null for anything else, including several ranges. */
    fun parse(header: String?): Wanted? {
        val h = header?.trim()?.lowercase() ?: return null
        if (!h.startsWith("bytes=")) return null
        val spec = h.removePrefix("bytes=").trim()
        if (spec.contains(',')) return null
        val dash = spec.indexOf('-')
        if (dash < 0) return null
        val a = spec.substring(0, dash).trim()
        val b = spec.substring(dash + 1).trim()
        if (a.isEmpty()) {
            val n = b.toLongOrNull()?.takeIf { it > 0 } ?: return null
            return Wanted(null, null, suffix = n)
        }
        val start = a.toLongOrNull()?.takeIf { it >= 0 } ?: return null
        if (b.isEmpty()) return Wanted(start, null)
        val end = b.toLongOrNull()?.takeIf { it >= start } ?: return null
        return Wanted(start, end)
    }

    /** The span to send out of [total] bytes, as `start` to `endExclusive`; null when it can't be satisfied (416). */
    fun resolve(w: Wanted, total: Long): Pair<Long, Long>? {
        if (total <= 0) return null
        if (w.suffix != null) return (total - w.suffix).coerceAtLeast(0) to total
        val start = w.start ?: return null
        if (start >= total) return null
        val end = ((w.endInclusive ?: (total - 1)).coerceAtMost(total - 1)) + 1
        return start to end
    }

    fun contentRange(start: Long, endExclusive: Long, total: Long) = "bytes $start-${endExclusive - 1}/$total"
}
