package com.joinercode.android

import com.joinercode.android.feed.Delivery
import com.joinercode.android.protocol.AgentFile
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.Project
import com.joinercode.android.store.RequestError
import com.joinercode.android.ui.AgentFileList
import com.joinercode.android.ui.OpenIn
import com.joinercode.android.ui.TerminalDelivery
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant

class AgentFilesTest {
    @Test fun newestFirst() {
        val a = AgentFile("/x/a.md", 1, Instant.parse("2026-01-01T00:00:00Z"))
        val b = AgentFile("/x/b.md", 1, Instant.parse("2026-02-01T00:00:00Z"))
        assertEquals(listOf("/x/b.md", "/x/a.md"), AgentFileList.newestFirst(listOf(a, b)).map { it.path })
    }

    @Test fun rowWords() {
        assertEquals("out", AgentFileList.folder("/Users/o/Code/app/out/chart.png"))
        assertEquals("", AgentFileList.folder("chart.png"))
        assertEquals("512 B", AgentFileList.size(512))
        assertEquals("18 KB", AgentFileList.size(18_432))
        assertEquals("1.5 MB", AgentFileList.size(1_500_000))
    }

    @Test fun oldComputerTimeoutReadsAsTooOld() {
        assertEquals(AgentFileList.TOO_OLD, AgentFileList.problem(RequestError(RequestError.TIMEOUT)))
        assertEquals("Lost the connection to the daemon.", AgentFileList.problem(RequestError(RequestError.LOST)))
    }

    @Test fun openInNames() {
        assertEquals("plan.docx", OpenIn.safeName("/Users/o/Desktop/plan.docx"))
        assertEquals("plan.docx", OpenIn.safeName("C:\\Users\\o\\plan.docx"))
        assertEquals("evil_.._x.sh", OpenIn.safeName("/a/evil/../evil_.._x.sh".substringAfterLast("evil/")))
        assertEquals("file", OpenIn.safeName("/a/..."))
        assertEquals("application/octet-stream", OpenIn.mediaType(FilePreview(kind = "file")))
        assertEquals("video/mp4", OpenIn.mediaType(FilePreview(kind = "file", mediaType = "video/mp4")))
    }

    @Test fun terminalDeliveryWords() {
        assertEquals("Delivered", TerminalDelivery.words(Delivery.DELIVERED))
        assertEquals("Sent to computer", TerminalDelivery.words(Delivery.SENT))
        assertEquals("Waits until the agent is idle", TerminalDelivery.words(Delivery.QUEUED))
        assertEquals("Not delivered", TerminalDelivery.words(Delivery.NOT_DELIVERED))
    }

    @Test fun generalProjectId() {
        assertEquals("joinercode-general", Project.GENERAL_ID)
    }
}
