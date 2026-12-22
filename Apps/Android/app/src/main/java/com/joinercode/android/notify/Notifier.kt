package com.joinercode.android.notify

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import com.joinercode.android.MainActivity
import com.joinercode.android.R
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.Computer
import com.joinercode.android.app.MacLink
import com.joinercode.android.approvals.PermissionButtons
import com.joinercode.android.approvals.QuestionChoices
import com.joinercode.android.approvals.RequestSummary
import com.joinercode.android.protocol.AgentNotification
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.store.StoreState
import java.time.Instant

/**
 * Local notifications from the live links. The computers push through APNs only, so these appear while a
 * link is up: with the app open in another app's shadow, or always with "Stay connected" on. An attention
 * raised while the app is in front shows in the app instead; a resolved one takes its notification away.
 * Each is tagged with its computer, names that computer when there are two or more, and opens it on tap.
 * A computer whose notifications are off in Settings posts nothing.
 */
class Notifier(private val context: Context, private val model: AppModel) {
    private val manager = context.getSystemService(NotificationManager::class.java)

    init {
        manager.createNotificationChannel(NotificationChannel(CH_NEEDS, "Agents that need you", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Permission requests, questions and proposals from your agents."
        })
        manager.createNotificationChannel(NotificationChannel(CH_AGENT, "Agent notifications", NotificationManager.IMPORTANCE_DEFAULT).apply {
            description = "What an agent asks its terminal to tell you, such as a finished build."
        })
        manager.createNotificationChannel(NotificationChannel(CH_BUILDS, "Remote builds", NotificationManager.IMPORTANCE_DEFAULT).apply {
            description = "A build on a build computer that failed, or a long one that finished."
        })
        manager.createNotificationChannel(NotificationChannel(CH_LINK, "Connection to your computers", NotificationManager.IMPORTANCE_MIN).apply {
            description = "Shown while Stay connected keeps the link open."
            setShowBadge(false)
        })
    }

    /** Each computer's remote jobs at the last look, so a job that just failed or finished says so once. */
    private val lastJobs = HashMap<String, MutableMap<String, RemoteJob>>()

    private val alerted: AlertedRequests = context.getSharedPreferences("alerted", Context.MODE_PRIVATE).let { p ->
        AlertedRequests(p.getString("requests", null)) { p.edit().putString("requests", it).apply() }
    }

    private val allowed: Boolean
        get() = context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    fun onEvent(link: MacLink, event: ServerEvent, state: StoreState) {
        val c = link.computer.value
        val posting = !model.foreground && c.notifications
        when (event) {
            is ServerEvent.AttentionRaised -> if (event.attention.asksOwner) announce(c, event.attention, state, posting)
            is ServerEvent.AttentionResolved -> manager.cancel(tag(c.id, event.id), ID_ATTENTION)
            is ServerEvent.ProposalUpserted -> {
                val p = event.proposal
                if (!p.isOpen) manager.cancel(tag(c.id, p.id), ID_PROPOSAL)
                else if (posting && p.kind != "notice") postProposal(c, p, state)
            }
            is ServerEvent.ProposalRemoved -> manager.cancel(tag(c.id, event.id), ID_PROPOSAL)
            is ServerEvent.Notification -> if (posting) postAgentNotification(c, event.notification, state)
            is ServerEvent.RemoteJobUpserted -> remoteJobs(c, listOf(event.job), state, replace = false)
            is ServerEvent.Snapshot -> {
                // Jobs that ended while the link was down (an older computer sends none: keep what we had).
                event.state.remoteJobs?.let { remoteJobs(c, it, state, replace = true) }
                // Requests answered while the link was down.
                val open = event.state.attention.map { tag(c.id, it.id) }.toSet()
                manager.activeNotifications.filter { it.id == ID_ATTENTION && it.tag?.startsWith(tag(c.id, "")) == true && it.tag !in open }
                    .forEach { manager.cancel(it.tag, ID_ATTENTION) }
                // Requests raised while it was down.
                event.state.attention.filter { it.asksOwner }.forEach { announce(c, it, state, posting) }
            }
            else -> Unit
        }
    }

    /**
     * One alert per request, across reconnects. A request that comes again (its next question, a replay) only
     * updates a notification that is still showing. With the app in front it counts as seen.
     */
    private fun announce(c: Computer, a: Attention, state: StoreState, posting: Boolean) {
        val tag = tag(c.id, a.id)
        val first = alerted.first(tag)
        if (!posting) return
        if (first || manager.activeNotifications.any { it.id == ID_ATTENTION && it.tag == tag }) postAttention(c, a, state)
    }

    /**
     * Posts a notice for each job in [jobs] that failed or finished a long run since the last look. The first look
     * at a computer only remembers. Posted while the app is in front too: nothing else on the phone says a
     * build failed. [replace] is a whole list (a snapshot); otherwise [jobs] are updates to the list.
     */
    private fun remoteJobs(c: Computer, jobs: List<RemoteJob>, state: StoreState, replace: Boolean) {
        val notices = synchronized(lastJobs) {
            val before = lastJobs[c.id]
            val out = RemoteJobNotices.notices(before?.values, jobs, Instant.now(),
                project = { id -> state.project(id)?.name }, agent = { id -> state.session(id)?.title })
            val next = if (replace || before == null) HashMap() else before
            jobs.forEach { next[it.id] = it }
            // Keep it about the size the store keeps.
            if (next.size > 200) next.values.sortedBy { it.queuedAt }.take(next.size - 200).forEach { next.remove(it.id) }
            lastJobs[c.id] = next
            out
        }
        if (c.notifications) notices.forEach { postRemoteJob(c, it) }
    }

    private fun postRemoteJob(c: Computer, n: RemoteJobNotices.Notice) {
        if (!allowed) return
        val b = Notification.Builder(context, CH_BUILDS)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(n.title)
            .setContentText(n.body)
            .setStyle(Notification.BigTextStyle().bigText(n.body))
            .setCategory(if (n.failed) Notification.CATEGORY_ERROR else Notification.CATEGORY_STATUS)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openIntent(c.id, n.sessionID, null, null, tag(c.id, "job-" + n.jobID).hashCode()))
        computerLabel(c)?.let { b.setSubText(it) }
        manager.notify(tag(c.id, "job-" + n.jobID), ID_JOB, b.build())
    }

    /** Takes away everything one computer posted (forgotten, or its notifications turned off). */
    fun clear(computerID: String) {
        manager.activeNotifications.filter { it.tag?.startsWith(tag(computerID, "")) == true }.forEach { manager.cancel(it.tag, it.id) }
    }

    /** With two or more computers, which one: shown as the notification's subtext. */
    private fun computerLabel(c: Computer): String? = if (model.manyComputers) c.name else null

    /** In front, the app shows everything itself. */
    fun appOpened() {
        manager.activeNotifications.filter { it.id == ID_ATTENTION || it.id == ID_PROPOSAL }.forEach { manager.cancel(it.tag, it.id) }
    }

    fun clearAll() = manager.cancelAll()

    private fun openIntent(computerID: String?, sessionID: String?, attentionID: String?, proposalID: String?, code: Int): PendingIntent {
        val i = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(MainActivity.EXTRA_COMPUTER, computerID)
            putExtra(MainActivity.EXTRA_SESSION, sessionID)
            putExtra(MainActivity.EXTRA_ATTENTION, attentionID)
            putExtra(MainActivity.EXTRA_PROPOSAL, proposalID)
        }
        return PendingIntent.getActivity(context, code, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    private fun postAttention(c: Computer, a: Attention, state: StoreState) {
        if (!allowed) return
        val s = state.session(a.sessionID)
        val title = listOfNotNull(s?.let { state.project(it.projectID)?.name }, s?.displayTitle).joinToString(" · ").ifEmpty { "An agent" }
        val summary = RequestSummary.of(a)
        val body = shadeBody(summary)
        val b = Notification.Builder(context, CH_NEEDS)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(title)
            .setContentText(summary.rowTitle)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setOnlyAlertOnce(true)
            .setAutoCancel(true)
            .setContentIntent(openIntent(c.id, a.sessionID, a.id, null, tag(c.id, a.id).hashCode()))
        computerLabel(c)?.let { b.setSubText(it) }
        for ((option, verb) in shadeActions(a)) {
            b.addAction(Notification.Action.Builder(null, option.label, NotificationActionReceiver.intent(context, c.id, a, option.id, verb)).build())
        }
        manager.notify(tag(c.id, a.id), ID_ATTENTION, b.build())
    }

    /** One per agent: a newer one replaces the last. */
    private fun postAgentNotification(c: Computer, n: AgentNotification, state: StoreState) {
        if (!allowed) return
        val s = state.session(n.sessionID)
        val title = n.title?.takeIf { it.isNotBlank() } ?: s?.displayTitle ?: "An agent"
        val b = Notification.Builder(context, CH_AGENT)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(title)
            .setContentText(n.body)
            .setStyle(Notification.BigTextStyle().bigText(n.body))
            .setAutoCancel(true)
            .setContentIntent(openIntent(c.id, n.sessionID, null, null, tag(c.id, n.sessionID).hashCode()))
        val sub = listOfNotNull(computerLabel(c), s?.displayTitle?.takeIf { n.title != null }).joinToString(" · ")
        if (sub.isNotEmpty()) b.setSubText(sub)
        manager.notify(tag(c.id, n.sessionID), ID_AGENT, b.build())
    }

    private fun postProposal(c: Computer, p: Proposal, state: StoreState) {
        if (!allowed) return
        val title = listOfNotNull(state.project(p.projectID)?.name, p.sessionID?.let { state.session(it)?.title }).joinToString(" · ").ifEmpty { "Proposal" }
        val b = Notification.Builder(context, CH_NEEDS)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(title)
            .setContentText(p.title)
            .setAutoCancel(true)
            .setContentIntent(openIntent(c.id, p.sessionID, null, p.id, tag(c.id, p.id).hashCode()))
        computerLabel(c)?.let { b.setSubText(it) }
        manager.notify(tag(c.id, p.id), ID_PROPOSAL, b.build())
    }

    /** Posted after a shade action, with what became of it. */
    fun result(tag: String, title: String, body: String) {
        if (!allowed) return
        manager.notify(tag, ID_RESULT, Notification.Builder(context, CH_NEEDS)
            .setSmallIcon(R.drawable.ic_stat).setContentTitle(title).setContentText(body).setTimeoutAfter(15_000).build())
    }

    /** The ongoing notification of Stay connected: the one computer by name, or how many. */
    fun linkNotification(names: List<String>, running: Int = 0, needing: Int = 0, oldest: String? = null, since: Instant? = null): Notification =
        Notification.Builder(context, CH_LINK)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(when {
                needing > 0 -> "$needing stopped" + if (running > 0) " · $running working" else ""
                running > 0 -> if (running == 1) "1 agent running" else "$running agents running"
                else -> when (names.size) { 0 -> "Stay connected"; 1 -> "Connected to ${names[0]}"; else -> "Connected to ${names.size} computers" }
            })
            .setContentText(when {
                needing > 0 && oldest != null -> "Oldest: $oldest"
                running > 0 || needing > 0 -> when (names.size) { 1 -> "On ${names[0]}"; else -> "On ${names.size} computers" }
                else -> "Tells you when an agent needs you. Turn off in Settings."
            })
            .setContentIntent(openIntent(null, null, null, null, 0))
            .setOngoing(true)
            // Android shows and moves the age itself.
            .setShowWhen(needing > 0 && since != null)
            .setWhen(since?.toEpochMilli() ?: 0)
            .build()

    companion object {
        /** Notification tags carry the computer, so two computers' ids never collide. */
        fun tag(computerID: String, id: String) = "$computerID/$id"

        /**
         * The buttons a request gets in the shade (at most three). Deny is always safe. Allow only for low-risk
         * requests, as on iOS; the rest open the app, where the fingerprint is asked for. Always allow is only in
         * the app, where its exact rule fits.
         * A question with one answer to pick gets its choices; one with several, or none, opens the app.
         */
        fun shadeActions(a: Attention): List<Pair<AttentionOption, String>> {
            if (a.isPermission) {
                val b = PermissionButtons(a)
                return listOfNotNull(
                    b.deny?.let { it.copy(label = it.label.ifEmpty { "Deny" }) to "deny" },
                    b.allow?.takeIf { a.isLowRisk }?.let { it.copy(label = it.label.ifEmpty { "Allow" }) to "allow" },
                )
            }
            val q = QuestionChoices(a)
            if (q.multiSelect || q.rows.isEmpty() || q.rows.size > 3) return emptyList()
            return q.rows.map { it.option.copy(label = it.label) to "answer" }
        }

        /** What it wants, why, then the exact command or file, each on its line. */
        fun shadeBody(s: RequestSummary): String =
            listOfNotNull(s.headline, s.reason, shadeText(s.body)).filter { it.isNotBlank() }.joinToString("\n")

        private fun shadeText(b: RequestSummary.Body?): String? = when (b) {
            is RequestSummary.Body.Command -> b.text
            is RequestSummary.Body.File -> com.joinercode.android.protocol.HostPath.name(b.path)
            is RequestSummary.Body.Domain -> b.host
            is RequestSummary.Body.Text -> b.text
            null -> null
        }

        const val CH_NEEDS = "needs"
        const val CH_LINK = "link"
        const val CH_AGENT = "agent"
        const val CH_BUILDS = "builds"
        const val ID_ATTENTION = 1
        const val ID_PROPOSAL = 2
        const val ID_RESULT = 3
        const val ID_LINK = 4
        const val ID_AGENT = 5
        const val ID_JOB = 6
    }
}
