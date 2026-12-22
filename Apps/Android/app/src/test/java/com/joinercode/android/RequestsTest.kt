package com.joinercode.android

import com.joinercode.android.approvals.PermissionButtons
import com.joinercode.android.approvals.QuestionChoices
import com.joinercode.android.approvals.RequestSummary
import com.joinercode.android.notify.Notifier
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RequestsTest {
    private val permission = Attention("a1", "s1", "permission", "Bash", "rm -rf build", listOf(
        AttentionOption("yes", "Allow", "1", isPrimary = true, role = "allow"),
        AttentionOption("always", "Always allow", "2", role = "allowAlways"),
        AttentionOption("no", "Deny", "\u001b", role = "deny"),
    ))

    @Test fun permissionButtonsByRole() {
        val b = PermissionButtons(permission)
        assertEquals("yes", b.allow?.id)
        assertEquals("always", b.always?.id)
        assertEquals("no", b.deny?.id)
        assertTrue(b.others.isEmpty())
    }

    @Test fun permissionWithoutAlwaysAllow() {
        val b = PermissionButtons(permission.copy(options = permission.options.filter { it.id != "always" }))
        assertNull(b.always)
    }

    @Test fun summaryShowsTheCommand() {
        val s = RequestSummary.of(permission)
        assertEquals("Wants to run", s.verb)
        assertEquals(RequestSummary.Body.Command("rm -rf build"), s.body)
    }

    @Test fun multiSelectQuestionReadsTicks() {
        val q = Attention("q", "s", "question", "Which?", options = listOf(
            AttentionOption("1", "☑ Red"), AttentionOption("2", "☐ Blue"), AttentionOption("done", "Submit", isPrimary = true),
        ))
        val c = QuestionChoices(q)
        assertTrue(c.multiSelect)
        assertEquals("done", c.submit?.id)
        assertEquals(listOf("Red" to true, "Blue" to false), c.rows.map { it.label to it.ticked })
    }

    @Test fun singleSelectQuestionHasNoSubmit() {
        val q = Attention("q", "s", "question", "Which?", options = listOf(AttentionOption("1", "Red", isPrimary = true), AttentionOption("2", "Blue")))
        val c = QuestionChoices(q)
        assertTrue(!c.multiSelect)
        assertNull(c.submit)
        assertEquals(2, c.rows.size)
    }

    @Test fun shadeOffersAllowOnlyForLowRisk() {
        assertEquals(listOf("no"), Notifier.shadeActions(permission).map { it.first.id })
        assertEquals(listOf("no", "yes"), Notifier.shadeActions(permission.copy(risk = "low")).map { it.first.id })
        val q = Attention("q", "s", "question", "Which?", options = listOf(AttentionOption("1", "Red"), AttentionOption("2", "Blue")))
        assertEquals(listOf("answer", "answer"), Notifier.shadeActions(q).map { it.second })
    }

    @Test fun headlineIsTheAgentsWordsAndTheCommandStays() {
        val a = permission.copy(request = com.joinercode.android.protocol.AttentionRequest(tool = "Bash", command = "rm -rf build",
            summary = "Delete the old build folder", reason = "Its products are stale."))
        val s = RequestSummary.of(a)
        assertEquals("Delete the old build folder", s.headline)
        assertEquals("Delete the old build folder\nIts products are stale.\nrm -rf build", Notifier.shadeBody(s))
        // Without the agent's words the title is today's wording and the row carries the command.
        val old = RequestSummary.of(permission)
        assertTrue(old.headline.endsWith("a command"))
        assertTrue(old.rowTitle.endsWith("rm -rf build"))
    }

    @Test fun eachRequestAlertsOnce() {
        var saved = ""
        val a = com.joinercode.android.notify.AlertedRequests(null, cap = 2) { saved = it }
        assertTrue(a.first("m/1")); assertTrue(!a.first("m/1")); assertTrue(a.first("m/2"))
        // After a restart it still knows.
        val b = com.joinercode.android.notify.AlertedRequests(saved, cap = 2) { saved = it }
        assertTrue(!b.first("m/1")); assertTrue(b.first("m/3"))
        assertEquals("m/2\nm/3", saved)
    }
}
