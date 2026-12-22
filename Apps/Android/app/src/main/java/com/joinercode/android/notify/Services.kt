package com.joinercode.android.notify

import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import com.joinercode.android.JoinerApp
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

/**
 * "Stay connected": a foreground service whose only job is to keep the process, and with it the links to
 * every computer whose notifications are on, alive while the app is closed. No wake lock: the sockets and a
 * ping a minute each (a computer closes a link silent for two minutes); if the phone dozes past that, the
 * links reconnect when it wakes.
 */
class ConnectionService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val model = (application as JoinerApp).model
        val kept = model.links.value.map { it.computer.value }.filter { it.notifications }
        val names = kept.map { it.name }
        startForeground(Notifier.ID_LINK, model.notifier.linkNotification(names), ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING)
        if (!model.stayConnected.value || kept.isEmpty()) { stopSelf(); return START_STICKY }
        // The ongoing notification doubles as the running-agents summary: it re-posts only when the counts change.
        val keptIDs = kept.map { it.id }.toSet()
        summary?.cancel()
        summary = model.scope.launch {
            val stores = model.links.value.filter { it.id in keptIDs }.map { it.store.state }
            if (stores.isEmpty()) return@launch
            combine(stores) { all ->
                val running = all.sumOf { st -> st.sessions.count { it.isRunning && (it.sessionState == SessionState.WORKING || it.sessionState == SessionState.STARTING) } }
                val needs = all.flatMap { it.needsYou }
                val oldest = needs.minByOrNull { it.first.createdAt }
                Summary(running, needs.size, oldest?.second?.displayTitle, oldest?.first?.createdAt)
            }.distinctUntilChanged().collect { (running, needing, oldest, since) ->
                getSystemService(NotificationManager::class.java).notify(Notifier.ID_LINK, model.notifier.linkNotification(names, running, needing, oldest, since))
            }
        }
        return START_STICKY
    }

    private data class Summary(val running: Int, val needing: Int, val oldest: String?, val since: java.time.Instant?)

    private var summary: Job? = null

    override fun onDestroy() {
        summary?.cancel()
        super.onDestroy()
    }
}

/** Deny, a low-risk Allow, or a question's choice, from the notification shade. */
class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val model = (context.applicationContext as JoinerApp).model
        val attentionID = intent.getStringExtra(EXTRA_ATTENTION) ?: return
        // From before many computers: no computer in the intent, so the one in front.
        val link = model.link(intent.getStringExtra(EXTRA_COMPUTER)) ?: model.currentLink ?: return
        val tag = Notifier.tag(link.id, attentionID)
        val version = intent.getIntExtra(EXTRA_VERSION, 1)
        val optionID = intent.getStringExtra(EXTRA_OPTION) ?: return
        val verb = intent.getStringExtra(EXTRA_VERB) ?: "deny"
        val summary = intent.getStringExtra(EXTRA_SUMMARY) ?: "The request"
        val pending = goAsync()
        model.scope.launch {
            try {
                context.getSystemService(android.app.NotificationManager::class.java).cancel(tag, Notifier.ID_ATTENTION)
                val name = link.computer.value.name
                if (!model.waitUntilConnected(link, 10_000)) {
                    model.notifier.result(tag, "Couldn't reach $name", "Check that $name is on, then open JoinerCode to try again.")
                    return@launch
                }
                try {
                    link.store.request(Command.Answer(attentionID, version, optionID, null), 15_000)
                    model.notifier.result(tag, when (verb) { "allow" -> "Allowed"; "deny" -> "Denied"; else -> "Answered" }, summary)
                } catch (e: RequestError) {
                    val m = e.message?.lowercase() ?: ""
                    if (m.contains("already resolved") || m.contains("stale")
                        || m.contains("no longer open") || m.contains("no longer on")) {
                        model.notifier.result(tag, "Already answered", "$summary was answered on $name or another device.")
                    } else {
                        model.notifier.result(tag, "Not sent", "$summary: ${e.message}")
                    }
                }
            } finally {
                model.applyLifecycle()
                pending.finish()
            }
        }
    }

    companion object {
        private const val EXTRA_COMPUTER = "computer"
        private const val EXTRA_ATTENTION = "attention"
        private const val EXTRA_VERSION = "version"
        private const val EXTRA_OPTION = "option"
        private const val EXTRA_VERB = "verb"
        private const val EXTRA_SUMMARY = "summary"

        fun intent(context: Context, computerID: String, a: Attention, optionID: String, verb: String): PendingIntent {
            val i = Intent(context, NotificationActionReceiver::class.java).apply {
                putExtra(EXTRA_COMPUTER, computerID)
                putExtra(EXTRA_ATTENTION, a.id)
                putExtra(EXTRA_VERSION, a.version)
                putExtra(EXTRA_OPTION, optionID)
                putExtra(EXTRA_VERB, verb)
                putExtra(EXTRA_SUMMARY, com.joinercode.android.approvals.RequestSummary.of(a).rowTitle)
            }
            return PendingIntent.getBroadcast(context, (computerID + a.id + verb + optionID).hashCode(), i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
    }
}
