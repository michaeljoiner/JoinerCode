package com.joinercode.android.feed

import com.joinercode.android.protocol.HostPath
import com.joinercode.android.protocol.ReadablePeerText
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.TurnKind
import com.joinercode.android.store.RequestError
import java.time.Instant
import java.util.UUID

/** ReadableFeedMerge.swift: the merge rules the Mac and iPhone Readers share, as plain value code. */
object FeedMerge {
    data class Pending(val id: UUID, val text: String, val at: Instant)

    /** One turn per id, in order, the last copy winning. */
    fun deduplicated(turns: List<ReadableTurn>): List<ReadableTurn> {
        val last = HashMap<String, Int>(turns.size)
        turns.forEachIndexed { i, t -> last[t.id] = i }
        if (last.size == turns.size) return turns
        return turns.filterIndexed { i, t -> last[t.id] == i }
    }

    /**
     * Which pending messages the newly arrived sent turns are. Text first (oldest pending with the same
     * text); a turn that matches none takes the oldest unmatched one sent before it (5 s of slack).
     */
    fun shownPending(pending: List<Pending>, sent: List<ReadableTurn>): Set<UUID> {
        val taken = HashSet<UUID>()
        val unmatched = ArrayList<ReadableTurn>()
        val mine = pending.map { normalized(it.text) }
        for (t in sent) {
            val text = normalized(t.text)
            val i = pending.indices.firstOrNull { i ->
                pending[i].id !in taken && mine[i].isNotEmpty() && (text == mine[i] || text.startsWith(mine[i]))
            }
            if (i != null) taken.add(pending[i].id) else unmatched.add(t)
        }
        for (t in unmatched) {
            pending.firstOrNull { it.id !in taken && !it.at.isAfter(t.at.plusSeconds(5)) }?.let { taken.add(it.id) }
        }
        return taken
    }

    private val imageMarker = Regex(" ?\\[Image #\\d+]")

    /** No "[Image #1]" markers, runs of whitespace as one space. */
    fun normalized(s: String): String = s.replace(imageMarker, "").split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")

    /** Whether a message with this text already shows among `turns` at or after `since` (5 s slack). */
    fun arrived(text: String, since: Instant, turns: List<ReadableTurn>): Boolean {
        val mine = normalized(text)
        if (mine.isEmpty()) return false
        val floor = since.minusSeconds(5)
        for (t in turns.asReversed()) {
            if (t.at.isBefore(floor)) break
            if (!isSent(t)) continue
            val theirs = normalized(t.text)
            if (theirs == mine || theirs.startsWith(mine)) return true
        }
        return false
    }

    /** A line the owner sent: a message, or a slash or `!` command the transcript keeps as a command line. */
    fun isSent(t: ReadableTurn): Boolean =
        (t.turnKind == TurnKind.OWNER && ReadablePeerText.parse(t.text) == null) ||
            (t.event?.style == "command" && (t.text.startsWith("/") || t.text.startsWith("! ")))

    /** No answer is not a no: the message may have arrived. */
    fun deliveryUncertain(e: Throwable): Boolean {
        val m = (e as? RequestError)?.message ?: return false
        return m.contains("did not answer in time") || m.contains("Lost the connection")
    }

    /** The gateway remembered the request ID across a restart and refused to forward it again. */
    fun isAmbiguousReceipt(message: String?): Boolean =
        message?.lowercase()?.contains("may already have arrived") == true

    fun deliveryReceiptUncertain(e: Throwable): Boolean =
        isAmbiguousReceipt((e as? RequestError)?.message)

    sealed interface SendResult {
        data object Sent : SendResult
        data object Queued : SendResult
        data object Uncertain : SendResult
        data class Refused(val why: String) : SendResult
    }

    fun sendResult(error: Throwable): SendResult = if (deliveryUncertain(error)) SendResult.Uncertain else SendResult.Refused(error.message ?: "Failed.")

    sealed interface Arrival {
        data object Arrived : Arrival
        data class Refused(val why: String) : Arrival
        data object Unconfirmed : Arrival
    }

    /**
     * Follows a sent message until the conversation shows it (ReadableFeedMerge.follow): fetches 2 s and
     * 5 s after the send (which also renews the Mac's transcript watch), then waits while the agent works,
     * checking every 20 s, and once more at the end.
     */
    suspend fun follow(
        text: String,
        since: Instant,
        result: SendResult,
        stillPending: () -> Boolean,
        working: () -> Boolean,
        refresh: suspend () -> List<ReadableTurn>,
        sleep: suspend (Long) -> Unit = { kotlinx.coroutines.delay(it) },
    ): Arrival {
        suspend fun seen(): Boolean {
            if (!stillPending()) return true
            val turns = refresh()
            return !stillPending() || arrived(text, since, turns)
        }
        for (wait in listOf(2_000L, 5_000L)) {
            sleep(wait)
            if (seen()) return Arrival.Arrived
        }
        if (result is SendResult.Refused) return Arrival.Refused(result.why)
        if (result == SendResult.Queued) return Arrival.Unconfirmed
        repeat(90) {
            sleep(20_000)
            if (!stillPending()) return Arrival.Arrived
            if (!working()) return if (seen()) Arrival.Arrived else Arrival.Unconfirmed
        }
        return if (seen()) Arrival.Arrived else Arrival.Unconfirmed
    }

    /** Turns whose text (or tool input, output or path) contains `query`, case and accents ignored. */
    fun matches(query: String, turns: List<ReadableTurn>, shown: Set<String>): List<String> {
        val q = fold(query)
        fun has(s: String?) = s != null && fold(s).contains(q)
        return turns.filter { it.id in shown }.filter { t ->
            has(t.text) || has(t.call?.input) || has(t.call?.summary) || has(t.call?.path) || has(t.call?.output) || has(t.event?.body)
        }.map { it.id }
    }

    private fun fold(s: String): String =
        java.text.Normalizer.normalize(s, java.text.Normalizer.Form.NFD).replace(Regex("\\p{Mn}+"), "").lowercase()
}

/**
 * Pictures the owner attached to a message (ReadableAttachments.swift). The Mac composer sends each
 * attachment as its path after the text, escaped for a shell. The Reader shows those pictures on the
 * owner's bubble instead of the path, and leaves them off the tool step where the agent reads one.
 * The phone can't open the Mac's files, so it shows the copy a tool step got back when it read the file.
 */
object ReadableAttachments {
    const val FOLDER = "Library/Application Support/JoinerCode/attachments"
    private const val MARKER = "/$FOLDER/"
    /** Also matches tool lines that print the folder differently (escaped, quoted). */
    private const val LOOSE_MARKER = "JoinerCode/attachments/"
    val imageExtensions = setOf("png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp")

    /** [paths] are the pictures, [files] other things attached (a PDF, a zip) that sit in the attachments folder. */
    data class Split(val text: String, val paths: List<String>, val files: List<String> = emptyList())

    /** Where a Windows computer keeps attachments, separators as slashes. */
    private const val WINDOWS_MARKER = "JoinerCode/attachments/"

    /** A path escaped the way a file dropped on a terminal is (ReadableAttachments.escaped). Phones append uploads this way. */
    fun escaped(path: String): String = HostPath.forShell(path, "mac")

    /** In the attachments folder: the Mac's under Library, or any "JoinerCode\\attachments" folder on Windows. */
    fun isAttachment(path: String) =
        (path.startsWith("/") && path.contains(MARKER)) ||
            (HostPath.isWindows(path) && path.replace('\\', '/').contains("/$WINDOWS_MARKER", ignoreCase = true))

    fun isImage(path: String): Boolean = HostPath.extension(path) in imageExtensions

    /**
     * The pictures in an owner message: image paths in the attachments folder wherever they are, and any
     * absolute image path among the paths that end the message. Escaped, quoted or plain. Others stay text.
     */
    fun split(text: String): Split {
        if (!text.contains('/') && !text.contains('\\')) return Split(text, emptyList())
        val c = text.toCharArray()
        val tokens = ArrayList<Token>()
        var i = 0
        while (i < c.size) {
            val t = if (i == 0 || c[i - 1].isWhitespace()) token(c, i) else null
            if (t != null) { tokens.add(t); i = maxOf(t.end, i + 1) } else i++
        }
        if (tokens.isEmpty()) return Split(text, emptyList())
        var tail = c.size
        val trailing = HashSet<Int>()
        for (k in tokens.indices.reversed()) {
            val t = tokens[k]
            if (!(t.end until tail).all { c[it].isWhitespace() }) break
            trailing.add(k)
            tail = t.start
        }
        val kept = ArrayList<IntRange>()
        val paths = ArrayList<String>()
        val files = ArrayList<String>()
        tokens.forEachIndexed { k, t ->
            if (t.image && (isAttachment(t.path) || k in trailing)) {
                kept.add(t.start until t.end)
                if (t.path !in paths) paths.add(t.path)
            } else if (!t.image && isAttachment(t.path)) {
                kept.add(t.start until t.end)
                if (t.path !in files) files.add(t.path)
            }
        }
        if (kept.isEmpty()) return Split(text, emptyList())
        return Split(removing(kept, c), paths, files)
    }

    /** The image paths `split` finds in each owner message (and slash command line). */
    fun ownerImages(turns: List<ReadableTurn>): Set<String> {
        val out = HashSet<String>()
        for (t in turns) if (t.turnKind == TurnKind.OWNER || (t.turnKind == TurnKind.EVENT && t.event?.style == "command")) out.addAll(split(t.text).paths)
        return out
    }

    /** A tool step that read one of the owner's pictures. */
    fun readsOwnerImage(t: ReadableTurn, owned: Set<String> = emptySet()): Boolean {
        if (t.turnKind != TurnKind.TOOL) return false
        val p = t.call?.path
        if (p != null && (isAttachment(p) || p in owned)) return true
        return listOf(t.call?.path, t.call?.input, t.text).any { it?.contains(LOOSE_MARKER) == true }
    }

    /** The step without the pictures it read back from the owner's message. */
    fun hidingOwnerImages(t: ReadableTurn, owned: Set<String> = emptySet()): ReadableTurn {
        if (t.images.isNullOrEmpty() || !readsOwnerImage(t, owned)) return t
        return t.copy(images = null)
    }

    /** The transcript image a tool step got back when it read each owner picture, by path. */
    fun readImages(turns: List<ReadableTurn>, owned: Set<String>): Map<String, com.joinercode.android.protocol.ReadableImage> {
        val out = LinkedHashMap<String, com.joinercode.android.protocol.ReadableImage>()
        for (t in turns) {
            if (t.turnKind != TurnKind.TOOL) continue
            val p = t.call?.path ?: continue
            val image = t.images?.firstOrNull() ?: continue
            if (p in owned && p !in out) out[p] = image
        }
        return out
    }

    private class Token(val start: Int, val end: Int, val path: String, val image: Boolean)

    private val closing = setOf('.', ',', ';', ':', '!', '?', ')')

    /** "C:\\" or "C:/" at `i`: a Windows path, where a backslash separates instead of escaping. */
    private fun windowsAt(c: CharArray, i: Int) =
        i + 2 < c.size && c[i].isLetter() && c[i].code < 128 && c[i + 1] == ':' && (c[i + 2] == '\\' || c[i + 2] == '/')

    private fun token(c: CharArray, i: Int): Token? {
        if (c[i] == '"' || c[i] == '\'') {
            val q = c[i]
            if (i + 1 >= c.size || !(c[i + 1] == '/' || windowsAt(c, i + 1))) return null
            var end = -1
            for (x in i + 1 until c.size) if (c[x] == q) { end = x; break }
            if (end <= i + 2) return null
            val path = String(c, i + 1, end - i - 1)
            if (path.contains('\n')) return null
            return Token(i, end + 1, path, isImage(path))
        }
        if (windowsAt(c, i)) {
            var j = i
            while (j < c.size && !c[j].isWhitespace()) j++
            val path = String(c, i, j - i)
            return image(path, i, j) ?: Token(i, j, path, false)
        }
        if (c[i] != '/' || i + 1 >= c.size || c[i + 1].isWhitespace()) return null
        val path = StringBuilder()
        var j = i
        while (j < c.size && !c[j].isWhitespace()) {
            if (c[j] == '\\' && j + 1 < c.size) { path.append(c[j + 1]); j += 2 } else { path.append(c[j]); j += 1 }
        }
        image(path.toString(), i, j)?.let { return it }
        val plain = Token(i, j, path.toString(), false)
        if (!(path.endsWith("/Library/Application") || path.contains(MARKER))) return plain
        var longer = path.toString()
        var k = j
        repeat(8) {
            if (k >= c.size || c[k] != ' ') return plain
            var m = k + 1
            val word = StringBuilder()
            while (m < c.size && !c[m].isWhitespace()) { word.append(c[m]); m++ }
            if (word.isEmpty()) return plain
            longer += " $word"
            if (!longer.contains(MARKER)) return plain
            image(longer, i, m)?.let { return it }
            k = m
        }
        return plain
    }

    /** `path` as an image token, after leaving off closing punctuation a sentence put after it. */
    private fun image(path: String, start: Int, end: Int): Token? {
        var p = path
        var e = end
        while (true) {
            if (isImage(p)) return Token(start, e, p, true)
            val last = p.lastOrNull() ?: return null
            if (last !in closing) return null
            p = p.dropLast(1)
            e -= 1
        }
    }

    /** The text without `ranges`, each with the spaces before it (or after it, at a line's start), trimmed. */
    private fun removing(ranges: List<IntRange>, c: CharArray): String {
        val drop = BooleanArray(c.size)
        for (r in ranges) {
            for (x in r) drop[x] = true
            var b = r.first - 1
            while (b >= 0 && (c[b] == ' ' || c[b] == '\t') && !drop[b]) { drop[b] = true; b-- }
            if (b < 0 || c[b] == '\n') {
                var a = r.last + 1
                while (a < c.size && (c[a] == ' ' || c[a] == '\t')) { drop[a] = true; a++ }
            }
        }
        val out = StringBuilder()
        for (x in c.indices) if (!drop[x]) out.append(c[x])
        return out.toString().trim()
    }
}

/** Every picture a conversation shows, in reading order, for paging through in the full screen viewer. */
object FeedGallery {
    fun images(items: List<FeedItem>, ownerPictures: Map<String, com.joinercode.android.protocol.ReadableImage>): List<com.joinercode.android.protocol.ReadableImage> {
        val out = ArrayList<com.joinercode.android.protocol.ReadableImage>()
        val seen = HashSet<String>()
        fun add(list: List<com.joinercode.android.protocol.ReadableImage>?) { list?.forEach { if (seen.add(it.id)) out.add(it) } }
        for (item in items) when (item) {
            // Owner rows show the turn's own pictures, then the ones their attached paths point at (as OwnerBubble does).
            is FeedItem.Owner -> {
                add(item.turn.images)
                add(ReadableAttachments.split(item.turn.text).paths.mapNotNull { ownerPictures[it] })
            }
            is FeedItem.Agent -> add(item.turn.images)
            is FeedItem.Tools -> add(item.turns.flatMap { it.images ?: emptyList() })
            else -> {}
        }
        return out
    }
}
