package com.joinercode.android

import com.joinercode.android.feed.PreviewablePaths
import com.joinercode.android.feed.ReadableAttachments
import com.joinercode.android.protocol.HostPath
import com.joinercode.android.ui.OutgoingAttachments
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Paths from a Windows computer next to the Mac ones the app already handled. */
class HostPathTest {
    private val app = "C:\\Users\\sam\\Websites\\App"
    private val winAttachments = "C:\\Users\\sam\\AppData\\Local\\JoinerCode\\attachments"

    @Test fun namesFromEitherSeparator() {
        assertEquals("App", HostPath.name(app))
        assertEquals("App", HostPath.name("$app\\"))
        assertEquals("App", HostPath.name("C:/Users/sam/Websites/App"))
        assertEquals("App", HostPath.name("/Users/me/Websites/App/"))
        assertEquals("C:", HostPath.name("C:\\"))
        assertEquals("/", HostPath.name("/"))
        assertEquals("Builds", HostPath.name("\\\\studio-pc\\share\\Builds"))
        assertEquals("App", HostPath.name("App"))
    }

    @Test fun parents() {
        assertEquals("C:\\Users\\sam\\Websites", HostPath.parent(app))
        assertEquals("C:\\", HostPath.parent("C:\\Users"))
        assertNull(HostPath.parent("C:\\"))
        assertEquals("/Users/me", HostPath.parent("/Users/me/App"))
        assertEquals("/", HostPath.parent("/Users"))
        assertNull(HostPath.parent("/"))
    }

    @Test fun joinKeepsTheFoldersSeparator() {
        assertEquals("C:\\Users\\sam\\Websites\\New", HostPath.join("C:\\Users\\sam\\Websites", "New"))
        assertEquals("C:\\Users\\sam\\Websites\\New", HostPath.join("C:\\Users\\sam\\Websites\\", "New", "windows"))
        assertEquals("C:\\New", HostPath.join("C:\\", "New"))
        assertEquals("D:\\New", HostPath.join("D:", "New", "windows"))
        assertEquals("/Users/o/Code/new", HostPath.join("/Users/o/Code", "new"))
        assertEquals("/Users/o/Code/new", HostPath.join("/Users/o/Code/", "new", "mac"))
        assertEquals("/new", HostPath.join("/", "new"))
    }

    @Test fun windowsPathsCompareWithoutCaseOrSeparatorStyle() {
        assertTrue(HostPath.same(app, "c:/users/SAM/websites/app/"))
        assertFalse(HostPath.same("/Users/me/App", "/users/me/app"))
        assertTrue(HostPath.same("/Users/me/App/", "/Users/me/App"))
        assertTrue(HostPath.windows(null, "windows"))
        assertTrue(HostPath.windows(app, null))
        assertFalse(HostPath.windows("/Users/me", "mac"))
    }

    @Test fun abbreviatesHomeFolders() {
        assertEquals("~\\Websites\\App\\Program.cs", HostPath.abbreviate("$app\\Program.cs"))
        assertEquals("~", HostPath.abbreviate("C:\\Users\\sam"))
        assertEquals("~/x/y.swift", HostPath.abbreviate("/Users/me/x/y.swift"))
        assertEquals("~/src", HostPath.abbreviate("/home/me/src"))
        assertEquals("D:\\Data\\x.txt", HostPath.abbreviate("D:\\Data\\x.txt"))
    }

    @Test fun extensions() {
        assertEquals("png", HostPath.extension("$winAttachments\\shot.PNG"))
        assertEquals("", HostPath.extension("C:\\Users\\sam\\.gitconfig"))
        assertEquals("", HostPath.extension("C:\\Users\\sam\\Makefile"))
        assertEquals("cs", HostPath.extension("C:\\a.b\\Program.cs"))
    }

    @Test fun shellForms() {
        assertEquals(app, HostPath.forShell(app, "windows"))
        assertEquals("\"C:\\Users\\sam\\My Shots\\a.png\"", HostPath.forShell("C:\\Users\\sam\\My Shots\\a.png", "windows"))
        assertEquals("\"C:\\Users\\sam\\R&D\\a.png\"", HostPath.forShell("C:\\Users\\sam\\R&D\\a.png", null))
        assertEquals("/Users/me/Application\\ Support/a.png", HostPath.forShell("/Users/me/Application Support/a.png", "mac"))
    }

    @Test fun composeUsesTheComputersShell() {
        val shot = "$winAttachments\\pasted-1794801720-52C208.png"
        assertEquals("look $shot", OutgoingAttachments.compose(" look ", listOf(shot), "windows"))
        val spaced = "C:\\Users\\Sam Lee\\AppData\\Local\\JoinerCode\\attachments\\a.png"
        assertEquals("look \"$spaced\"", OutgoingAttachments.compose("look", listOf(spaced), "windows"))
        assertEquals("/Users/me/Application\\ Support/a.png", OutgoingAttachments.compose("", listOf("/Users/me/Application Support/a.png"), "mac"))
    }

    @Test fun windowsAttachmentsSplitOutOfOwnerMessages() {
        val shot = "$winAttachments\\pasted-1794801720-52C208.png"
        val s = ReadableAttachments.split("the button is cut off $shot")
        assertEquals("the button is cut off", s.text)
        assertEquals(listOf(shot), s.paths)

        val spaced = "C:\\Users\\Sam Lee\\AppData\\Local\\JoinerCode\\attachments\\a.png"
        val quoted = ReadableAttachments.split("see \"$spaced\"")
        assertEquals("see", quoted.text)
        assertEquals(listOf(spaced), quoted.paths)

        val pdf = "$winAttachments\\spec.pdf"
        val file = ReadableAttachments.split("read this $pdf")
        assertEquals(listOf(pdf), file.files)
        assertTrue(ReadableAttachments.isAttachment(pdf))
        assertTrue(ReadableAttachments.isImage(shot))
        assertFalse(ReadableAttachments.isAttachment("C:\\Users\\sam\\Desktop\\a.png"))
    }

    @Test fun windowsFilesArePreviewable() {
        val found = PreviewablePaths.find("Wrote C:\\Users\\sam\\Websites\\App\\out\\index.html and docs\\README.md")
        assertEquals(listOf("C:\\Users\\sam\\Websites\\App\\out\\index.html", "docs\\README.md"), found)
    }
}
