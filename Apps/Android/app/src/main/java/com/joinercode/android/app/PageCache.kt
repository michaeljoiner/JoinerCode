package com.joinercode.android.app

import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import kotlinx.serialization.builtins.ListSerializer
import java.io.File

/**
 * Pages kept on this phone: the last list, and every page opened here, so they still open while the computer is
 * asleep or out of reach. One folder per computer in the app's private files, gone when the computer is forgotten.
 * Reads and writes files: call it off the main thread.
 */
class PageCache(filesDir: File, computerID: String) {
    private val dir = File(filesDir, "pages/" + safe(computerID))

    fun list(): List<SavedPage> = runCatching { JoinerWire.json.decodeFromString(LIST, File(dir, LIST_FILE).readText()) }.getOrDefault(emptyList())

    /** Saves the list and drops copies of pages that were deleted or saved again since. */
    fun save(pages: List<SavedPage>) {
        write(LIST_FILE, JoinerWire.json.encodeToString(LIST, pages))
        val keep = pages.map(::fileName).toSet() + LIST_FILE
        dir.listFiles()?.filter { it.name !in keep }?.forEach { it.delete() }
    }

    /** The `FilePreview` JSON of a page opened before. */
    fun content(page: SavedPage): String? = runCatching { File(dir, fileName(page)).readText() }.getOrNull()

    fun save(json: String, page: SavedPage) = write(fileName(page), json)

    fun clear() { dir.deleteRecursively() }

    /** Through a second file, so a write cut short never leaves half a page. */
    private fun write(name: String, text: String) {
        runCatching {
            dir.mkdirs()
            val part = File(dir, "$name.part")
            part.writeText(text)
            if (!part.renameTo(File(dir, name))) part.delete()
        }
    }

    companion object {
        private const val LIST_FILE = "list.json"
        private val LIST = ListSerializer(SavedPage.serializer())

        private fun safe(s: String) = s.filter { it.isLetterOrDigit() || it == '-' || it == '_' }

        /** A page saved again has a new time and size, so its old copy is never shown as the new one. */
        fun fileName(p: SavedPage) = "${safe(p.id)}-${p.updatedAt.epochSecond}-${p.size}.json"
    }
}
