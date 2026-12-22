package com.joinercode.android.terminal

import com.joinercode.android.protocol.LinkAddress
import com.joinercode.android.protocol.LinkTap

/**
 * What a tap on a terminal row might be: the pure half of tapping links. The computer decides what a hit
 * really points at (`resolveLink`), and answers nothing for plain words.
 */
object TerminalLinks {
    sealed interface Hit {
        /** An OSC 8 hyperlink: the address is known. */
        data class Hyperlink(val address: String) : Hit
        /** A visible http(s) or mailto address. */
        data class Url(val url: String) : Hit
        /** A visible file or folder path, without a trailing `:line:column`. */
        data class Path(val path: String) : Hit
        /** Any other text: it may be a link's title, which agents print without its address (Codex). */
        data object Text : Hit
    }

    /** What is at [offset] (a UTF-16 offset into the row's text), or null. */
    fun hit(row: TerminalRow, offset: Int): Hit? {
        if (offset < 0 || offset >= row.text.length) return null
        row.links.firstOrNull { offset >= it.start && offset < it.end }?.let { return Hit.Hyperlink(it.address) }
        val token = tokenAt(row.text, offset)
        if (token != null) {
            classify(token)?.let { return it }
        }
        return if (row.text[offset].isWhitespace()) null else Hit.Text
    }

    /** The tap to send for [hit] on row [index] of [rows]. */
    fun tap(rows: List<TerminalRow>, index: Int, offset: Int, hit: Hit): LinkTap =
        if (hit is Hit.Hyperlink) LinkTap.of(hit.address)
        else LinkTap.around(rows.map { it.text }, index, offset)

    // MARK: Words

    private const val OPENERS = "([{<'\"`"
    private const val CLOSERS = ".,;:)]}>'\"`!?"

    /** The run of non-space characters around [offset], trimmed of the punctuation a sentence wraps around it. */
    internal fun tokenAt(text: String, offset: Int): String? {
        if (offset !in text.indices || text[offset].isWhitespace()) return null
        var a = offset
        while (a > 0 && !text[a - 1].isWhitespace()) a--
        var b = offset
        while (b < text.length - 1 && !text[b + 1].isWhitespace()) b++
        var start = a
        var end = b + 1
        while (start < end && text[start] in OPENERS) start++
        while (end > start && text[end - 1] in CLOSERS) end--
        if (offset < start || offset >= end) return null
        return text.substring(start, end)
    }

    private val lineSuffix = Regex(":\\d+(?::\\d+)?$")
    private val bareFile = Regex("^[\\w@%+.\\-]+\\.([A-Za-z0-9]{1,6})$")

    internal fun classify(token: String): Hit? {
        val lower = token.lowercase()
        if (lower.startsWith("http://") || lower.startsWith("https://")) return if (token.length > 8) Hit.Url(token) else null
        if (lower.startsWith("mailto:") && token.length > 7) return Hit.Url(token)
        // A Showcase page the agent printed: opens in the app, not in the browser.
        if (lower.startsWith("joiner-page://")) return if (com.joinercode.android.protocol.SavedPage.idFromLink(token) != null) Hit.Url(token) else null
        val path = token.replace(lineSuffix, "")
        if (path.isEmpty() || path.contains("://") || path.any { it in "*?|<>=" }) return null
        val anchored = path.startsWith("/") || path.startsWith("~/") || path.startsWith("./") || path.startsWith("../")
        if (path.contains('/')) {
            val last = path.trimEnd('/').substringAfterLast('/')
            if (anchored && path.length > 1) return Hit.Path(path)
            if (LinkAddress.extension(last).isNotEmpty() || path.endsWith("/")) return Hit.Path(path)
            return null
        }
        val m = bareFile.matchEntire(path) ?: return null
        return if (m.groupValues[1].lowercase() in knownExtensions) Hit.Path(path) else null
    }

    /** Files a bare name like `report.html` is taken for; also what the fallback preview may open. */
    val knownExtensions: Set<String> = setOf(
        "html", "htm", "md", "markdown", "txt", "json", "csv", "log", "pdf", "png", "jpg", "jpeg", "gif", "webp", "svg",
        "swift", "kt", "kts", "java", "js", "ts", "tsx", "jsx", "css", "py", "rb", "go", "rs", "c", "h", "cpp", "m",
        "yml", "yaml", "toml", "xml", "plist", "sh", "gradle", "sql", "zip", "mov", "mp4",
    )

    /** Files the older computers' `readFile` can preview: what a tap on a visible path may open without `links`. */
    val previewExtensions: Set<String> = setOf(
        "html", "htm", "md", "markdown", "txt", "json", "csv", "log", "pdf", "png", "jpg", "jpeg", "gif", "webp", "svg",
        "swift", "kt", "kts", "java", "js", "ts", "tsx", "jsx", "css", "py", "rb", "go", "rs", "c", "h", "cpp", "m",
        "yml", "yaml", "toml", "xml", "plist", "sh", "gradle", "sql",
    )

    fun previewable(path: String): Boolean = LinkAddress.extension(path) in previewExtensions
}
