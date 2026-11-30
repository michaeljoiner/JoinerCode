package com.joinercode.android.notify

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
import com.joinercode.android.store.RequestError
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
        startForeground(Notifier.ID_LINK, model.notifier.linkNotification(kept.map { it.name }), ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING)
        if (!model.stayConnected.value || kept.isEmpty()) stopSelf()
        return START_STICKY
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
                    if (m.contains("already resolved") || m.contains("stale")) {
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
                putExtra(EXTRA_SUMMARY, a.title)
            }
            return PendingIntent.getBroadcast(context, (computerID + a.id + verb + optionID).hashCode(), i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
    }
}
