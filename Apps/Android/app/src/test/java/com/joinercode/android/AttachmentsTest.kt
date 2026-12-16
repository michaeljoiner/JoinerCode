package com.joinercode.android

import com.joinercode.android.feed.FeedItem
import com.joinercode.android.feed.ReaderVisibility
import com.joinercode.android.feed.ReadableAttachments
import com.joinercode.android.protocol.ReadableImage
import com.joinercode.android.protocol.ReadableToolCall
import com.joinercode.android.protocol.ReadableTurn
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The cases of Tests/JoinerProtocolTests/ReadableAttachmentsTests.swift. */
class AttachmentsTest {
    private val dir = "/Users/me/Library/Application Support/JoinerCode/attachments"
    private val escapedDir = "/Users/me/Library/Application\\ Support/JoinerCode/attachments"

    @Test fun escapedSpacesAreFoundAndUnescaped() {
        val s = ReadableAttachments.split("is some ui element underneath the dynamic island $escapedDir/pasted-1794801720-52C208.png")
        assertEquals("is some ui element underneath the dynamic island", s.text)
        assertEquals(listOf("$dir/pasted-1794801720-52C208.png"), s.paths)
    }

    @Test fun quotedAndPlainPathsCount() {
        val quoted = ReadableAttachments.split("look \"$dir/a.png\" and '$dir/b.jpg'")
        assertEquals("look and", quoted.text)
        assertEquals(listOf("$dir/a.png", "$dir/b.jpg"), quoted.paths)
        val plain = ReadableAttachments.split("this one $dir/123-Screen Shot.png")
        assertEquals("this one", plain.text)
        assertEquals(listOf("$dir/123-Screen Shot.png"), plain.paths)
    }

    @Test fun severalPathsInOrderEachOnce() {
        val s = ReadableAttachments.split("three shots $escapedDir/p1.png $escapedDir/p2.png $escapedDir/p3.PNG $escapedDir/p1.png")
        assertEquals("three shots", s.text)
        assertEquals(listOf("$dir/p1.png", "$dir/p2.png", "$dir/p3.PNG"), s.paths)
    }

    @Test fun pickedImagesAtTheEndCountOutsideTheFolder() {
        val s = ReadableAttachments.split("compare /Users/me/Desktop/Screen\\ Shot.png /Users/me/notes.txt")
        assertEquals(listOf("/Users/me/Desktop/Screen Shot.png"), s.paths)
        assertEquals("compare /Users/me/notes.txt", s.text)
        val only = ReadableAttachments.split("/Users/me/Desktop/a.png")
        assertTrue(only.text.isEmpty())
        assertEquals(listOf("/Users/me/Desktop/a.png"), only.paths)
    }

    @Test fun otherPathsStayText() {
        for (text in listOf("fix /Users/me/proj/Sources/App.swift please",
            "the icon at /Users/me/proj/icon.png looks off, can you redo it",
            "/goal finish the camera",
            "no paths here")) {
            val s = ReadableAttachments.split(text)
            assertEquals(text, s.text)
            assertTrue(s.paths.isEmpty())
        }
    }

    @Test fun attachmentInTheMiddleOfASentence() {
        val s = ReadableAttachments.split("see $escapedDir/x.png, it's cut off\non the right")
        assertEquals(listOf("$dir/x.png"), s.paths)
        assertEquals("see, it's cut off\non the right", s.text)
    }

    @Test fun toolStepReadingAnOwnerPictureLosesItsImages() {
        val image = ReadableImage("i1", "image/png", 10, 20)
        val read = ReadableTurn("t", "tool", "Read pasted.png", tool = "Read", images = listOf(image), call = ReadableToolCall(path = "$dir/pasted.png"))
        assertNull(ReadableAttachments.hidingOwnerImages(read).images)
        val picked = ReadableTurn("t2", "tool", "Read a.png", tool = "Read", images = listOf(image), call = ReadableToolCall(path = "/Users/me/Desktop/a.png"))
        assertEquals(listOf(image), ReadableAttachments.hidingOwnerImages(picked).images)
        val owner = ReadableTurn("o", "owner", "look /Users/me/Desktop/a.png")
        val owned = ReadableAttachments.ownerImages(listOf(owner))
        assertNull(ReadableAttachments.hidingOwnerImages(picked, owned).images)
        assertEquals(mapOf("/Users/me/Desktop/a.png" to image), ReadableAttachments.readImages(listOf(owner, picked), owned))
    }

    @Test fun feedHidesTheReadPictureUnderTheStep() {
        val image = ReadableImage("i1", "image/png", 10, 20)
        val owner = ReadableTurn("o", "owner", "look /Users/me/Desktop/a.png")
        val picked = ReadableTurn("t", "tool", "Read a.png", tool = "Read", images = listOf(image), call = ReadableToolCall(path = "/Users/me/Desktop/a.png"))
        val items = FeedItem.build(listOf(owner, picked), isSubagent = false, visibility = ReaderVisibility.SHOW_ALL)
        assertNull((items[1] as FeedItem.Tools).turns.single().images)
    }

    @Test fun uploadCommandEncodesLikeSwift() {
        assertEquals("""{"uploadAttachment":{"name":"a.jpg","base64":"AAEC"}}""", com.joinercode.android.protocol.Command.UploadAttachment("a.jpg", "AAEC").toJson().toString())
    }

    @Test fun pathsAreEscapedForAShell() {
        assertEquals("/Users/me/Library/Application\\ Support/JoinerCode/attachments/phone-a\\(1\\)-ab12.jpg",
            ReadableAttachments.escaped("/Users/me/Library/Application Support/JoinerCode/attachments/phone-a(1)-ab12.jpg"))
        assertEquals("hi $escapedDir/phone-a-ab12cd34.jpg",
            com.joinercode.android.ui.OutgoingAttachments.compose(" hi ", listOf("$dir/phone-a-ab12cd34.jpg")))
        assertEquals("$escapedDir/phone-a-ab12cd34.jpg", com.joinercode.android.ui.OutgoingAttachments.compose("", listOf("$dir/phone-a-ab12cd34.jpg")))
    }

    @Test fun phoneSentPicturesAndFilesSplitOffTheText() {
        val sent = com.joinercode.android.ui.OutgoingAttachments.compose("check these",
            listOf("$dir/phone-shot-ab12cd34.jpg", "$dir/phone-report-ef56ab78.pdf"))
        val s = ReadableAttachments.split(sent)
        assertEquals("check these", s.text)
        assertEquals(listOf("$dir/phone-shot-ab12cd34.jpg"), s.paths)
        assertEquals(listOf("$dir/phone-report-ef56ab78.pdf"), s.files)
    }
}
