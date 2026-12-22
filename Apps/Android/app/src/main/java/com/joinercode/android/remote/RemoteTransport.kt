package com.joinercode.android.remote

import com.joinercode.android.protocol.CommandEnvelope
import com.joinercode.android.protocol.RemoteMessage
import com.joinercode.android.protocol.RemoteResume
import com.joinercode.android.protocol.ServerEvent
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Socket
import kotlin.math.min
import kotlin.math.pow
import kotlin.random.Random

/** ReconnectBackoff (Supervision.swift): 0.25 s first, then 0.5 s doubling to 8 s, with jitter. */
class ReconnectBackoff {
    var attempt = 0
        private set

    fun failed() { attempt = min(attempt + 1, 32) }
    fun sessionEnded(lastedSeconds: Double) { if (lastedSeconds >= 10) attempt = 0 else failed() }
    fun reset() { attempt = 0 }
    fun delaySeconds(random: Double = Random.nextDouble()): Double {
        val ceiling = if (attempt == 0) 0.25 else min(8.0, 0.5 * 2.0.pow(attempt - 1))
        return ceiling * (0.5 + 0.5 * random.coerceIn(0.0, 1.0))
    }
}

/** The `registerPush` messages a phone sends for one computer. */
object PushRegistration {
    /** Valid to every gateway; with an empty token it only means "forget this device's token". */
    const val ENVIRONMENT = "production"

    /** Turns pushes off for this phone on one computer. */
    val off: RemoteMessage.RegisterPush get() = RemoteMessage.RegisterPush(ByteArray(0), ENVIRONMENT)

    /**
     * What to send for a computer: off when its notifications are switched off, the real token when on and the
     * phone has one, and nothing otherwise (Android has no push token until an FCM path exists).
     */
    fun forComputer(notificationsOn: Boolean, token: ByteArray? = null, environment: String = ENVIRONMENT): RemoteMessage.RegisterPush? = when {
        !notificationsOn -> off
        token != null && token.isNotEmpty() -> RemoteMessage.RegisterPush(token, environment)
        else -> null
    }
}

/** Which host to try first, and how to try several without waiting out each dead one in turn. */
object HostRace {
    const val STAGGER_MS = 300L

    /** `hosts` with the one that answered last time first. An unlisted host is ignored; the rest keep the Mac's order. */
    fun ordered(hosts: List<String>, lastGood: String?): List<String> {
        if (lastGood == null || hosts.firstOrNull() == lastGood || lastGood !in hosts) return hosts
        return listOf(lastGood) + hosts.filter { it != lastGood }
    }

    /**
     * Starts [attempt] for each host, the first at once and each later one [staggerMs] after the one before, and
     * returns the first that succeeds. Null when every attempt failed. An attempt that succeeds after the race
     * is decided goes to [release]. Blocking attempts are not waited for: the caller closes what they hold.
     */
    suspend fun <T : Any> race(
        hosts: List<String>,
        staggerMs: Long = STAGGER_MS,
        release: (T) -> Unit = {},
        attempt: suspend (String) -> T,
    ): Pair<String, T>? {
        if (hosts.isEmpty()) return null
        val result = CompletableDeferred<Pair<String, T>?>()
        val remaining = java.util.concurrent.atomic.AtomicInteger(hosts.size)
        val racers = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            hosts.forEachIndexed { i, host ->
                racers.launch {
                    try {
                        if (i > 0) delay(staggerMs * i)
                        val value = attempt(host)
                        if (!result.complete(host to value)) release(value)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        // this host did not answer
                    } finally {
                        if (remaining.decrementAndGet() == 0) result.complete(null)
                    }
                }
            }
            return result.await()
        } finally {
            racers.cancel()
        }
    }
}

/**
 * Closes and removes every socket in a concurrent set that dials add to and remove from meanwhile. Not
 * `toList()`: it reads the size first and threw when the only socket was removed right after (crash 12/21).
 */
internal fun closeAll(sockets: MutableSet<Socket>) {
    for (s in sockets) {
        runCatching { s.close() }
        sockets.remove(s)
    }
}

/**
 * The link to a paired Mac (RemoteTransport.swift). Dials each host in order, runs the IK handshake, sends
 * `hello` with the resume point, and hands every event to [onEvent] in order. Reconnects by itself with
 * backoff, at once on [nudge] (network change, app to the front). Reads block on the socket; the only timer
 * is the keepalive ping, which runs only while [setKeepalive] says someone is watching.
 */
class RemoteTransport(
    private val mac: PairedMac,
    private val deviceKey: ByteArray,
    private val appVersion: String,
    private val scope: CoroutineScope,
    private val onEvent: (ServerEvent) -> Unit,
    private val log: (String) -> Unit = {},
    private val dial: (String, Int, Int) -> Socket = SecureChannel::dial,
    /** The host that answered last time, remembered across runs (the app keeps it in its preferences). */
    private val lastGoodHost: () -> String? = { null },
    private val rememberHost: (String) -> Unit = {},
) {
    enum class Keepalive { OFF, FOREGROUND, BACKGROUND }

    private val _connected = MutableStateFlow(false)
    val connected: StateFlow<Boolean> = _connected
    private val _notPaired = MutableStateFlow(false)
    /** The Mac said it doesn't know this phone (revoked or never paired). Redialing pauses for an hour. */
    val notPaired: StateFlow<Boolean> = _notPaired
    private val _readOnly = MutableStateFlow(false)
    val readOnly: StateFlow<Boolean> = _readOnly
    private val _rttMs = MutableStateFlow<Long?>(null)
    val rttMs: StateFlow<Long?> = _rttMs

    @Volatile private var channel: SecureChannel? = null
    private val dialing: MutableSet<Socket> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    private var runJob: Job? = null
    private var pingJob: Job? = null
    private var watchdog: Job? = null
    @Volatile private var wake: CompletableDeferred<Unit>? = null
    private val backoff = ReconnectBackoff()
    @Volatile private var kicked = false
    @Volatile private var welcomed = false
    private var runID: String? = null
    @Volatile private var lastSeq = 0L
    @Volatile private var lastInbound = 0L
    @Volatile private var lastPing = 0L
    @Volatile private var keepalive = Keepalive.OFF
    private var pingCounter = 0L
    private val pingSent = HashMap<Long, Long>()

    /** One viewer per session: where its terminal bytes go. Guarded by itself. */
    private val viewers = HashMap<String, TerminalViewer>()
    /** Sessions the Mac streams on [attachedOn], the current connection. Guarded by [attachLock]. */
    private val attachedOnMac = HashSet<String>()
    private var attachedOn: SecureChannel? = null
    private val attachLock = Mutex()

    private class TerminalViewer(val bytes: (ByteArray) -> Unit, val end: (String) -> Unit)

    /** The Mac ended a session's stream: "limit" (too many terminals open), "ended", or another short reason. */
    class TerminalEnded(val reason: String) : Exception("terminal ended: $reason")

    @Synchronized
    fun start() {
        if (runJob?.isActive == true) return
        runJob = scope.launch(Dispatchers.IO) { run() }
    }

    @Synchronized
    fun stop() {
        runJob?.cancel(); runJob = null
        pingJob?.cancel(); pingJob = null
        watchdog?.cancel(); watchdog = null
        wake?.complete(Unit)
        closeDialing()
        channel?.close(); channel = null
        _connected.value = false
    }

    private fun closeDialing() = closeAll(dialing)

    val isRunning: Boolean @Synchronized get() = runJob?.isActive == true

    /** Probes a live link with a short deadline; retries a down link now. */
    fun nudge() {
        if (channel != null) {
            probe(8_000)
        } else {
            backoff.reset()
            kicked = true
            wake?.complete(Unit)
            if (!welcomed) closeDialing()
        }
    }

    /** Pings every 15 s in the foreground (10 s to answer); every 60 s while a background service keeps the link (the Mac drops a link silent for two minutes). */
    @Synchronized
    fun setKeepalive(mode: Keepalive) {
        val was = keepalive
        keepalive = mode
        pingJob?.cancel(); pingJob = null
        if (mode != Keepalive.OFF) startPinging()
        if (mode == Keepalive.FOREGROUND && was != Keepalive.FOREGROUND) nudge()
    }

    /**
     * The session's terminal: the Mac's saved output, then live bytes, while collected. After a reconnect
     * the flow gets a reset (ESC c) and the replay again. Ends with [TerminalEnded] when the Mac stops it.
     * A second collector for the same session takes over and gets the replay.
     */
    fun attach(sessionID: String): Flow<ByteArray> = callbackFlow {
        val me = TerminalViewer(bytes = { trySend(it) }, end = { close(TerminalEnded(it)) })
        val replaced = synchronized(viewers) { viewers.put(sessionID, me) != null }
        syncAttach(sessionID, replay = replaced)
        awaitClose {
            val last = synchronized(viewers) { if (viewers[sessionID] === me) { viewers.remove(sessionID); true } else false }
            if (last) syncAttach(sessionID, replay = false)
        }
    }.buffer(Channel.UNLIMITED)

    /**
     * Brings the Mac in line with who watches `sessionID` now. Calls come from unordered coroutines (leaving
     * a terminal and opening it again fire both), so this reads the current viewer instead of trusting order.
     */
    private fun syncAttach(sessionID: String, replay: Boolean) {
        scope.launch(Dispatchers.IO) {
            attachLock.withLock {
                var again = replay
                while (true) {
                    val ch = channel ?: return@withLock   // the next connection attaches every watched session
                    if (attachedOn !== ch) { attachedOn = ch; attachedOnMac.clear() }
                    val watched = synchronized(viewers) { viewers.containsKey(sessionID) }
                    val streaming = sessionID in attachedOnMac
                    val m = when {
                        watched && streaming && again -> {
                            again = false
                            attachedOnMac.remove(sessionID)
                            RemoteMessage.Detach(sessionID)
                        }
                        watched && !streaming -> {
                            again = false
                            attachedOnMac.add(sessionID)
                            deliverTerminal(sessionID, RESET)   // the replay paints from a reset screen
                            RemoteMessage.Attach(sessionID)
                        }
                        !watched && streaming -> { attachedOnMac.remove(sessionID); RemoteMessage.Detach(sessionID) }
                        else -> return@withLock
                    }
                    runCatching { ch.send(m) }
                }
            }
        }
    }

    private fun deliverTerminal(sessionID: String, bytes: ByteArray) {
        synchronized(viewers) { viewers[sessionID] }?.bytes?.invoke(bytes)
    }

    /**
     * What this phone tells the computer about pushes, sent right after every welcome and at once when it
     * changes while connected. [PushRegistration.off] (an empty token) makes the gateway forget this device's
     * push token while it stays paired; null sends nothing. Gateways from before that drop it without an answer,
     * which is fine: the phone also keeps that computer's notifications quiet on its own side.
     */
    @Volatile var pushRegistration: RemoteMessage.RegisterPush? = null
        set(value) {
            field = value
            val ch = channel ?: return
            if (value != null) scope.launch(Dispatchers.IO) { runCatching { ch.send(value) } }
        }

    fun send(envelope: CommandEnvelope) {
        val ch = channel ?: throw RemoteException("not connected to the computer")
        ch.send(RemoteMessage.CommandMsg(envelope))
    }

    private suspend fun run() {
        while (currentCoroutineContext().isActive) {
            welcomed = false
            kicked = false
            var refused = false
            var welcomedAt = 0L
            val hosts = HostRace.ordered(mac.hosts, lastGoodHost())
            val won = HostRace.race(hosts, release = { ch: SecureChannel -> ch.close() }) { host ->
                withContext(Dispatchers.IO) {
                    val socket = dial(host, mac.port, 10_000)
                    dialing.add(socket)
                    try {
                        SecureChannel.connect(socket, ChannelMode.NORMAL, deviceKey, mac.macKey)
                    } catch (e: Exception) {
                        runCatching { socket.close() }
                        log("remote: $host: ${e.message}")
                        throw e
                    } finally {
                        dialing.remove(socket)
                    }
                }
            }
            // The losers still dialing are of no use now.
            closeDialing()
            if (won != null) {
                rememberHost(won.first)
                try {
                    welcomedAt = session(won.second)
                } catch (e: NotPairedException) {
                    refused = true
                    _notPaired.value = true
                } catch (e: Exception) {
                    log("remote: ${won.first}: ${e.message}")
                }
            }
            if (!currentCoroutineContext().isActive) break
            if (welcomedAt > 0) backoff.sessionEnded((System.currentTimeMillis() - welcomedAt) / 1000.0)
            else if (!kicked) backoff.failed()
            if (kicked) continue
            val pause = if (refused) 3600.0 else backoff.delaySeconds()
            val w = CompletableDeferred<Unit>().also { wake = it }
            withTimeoutOrNull((pause * 1000).toLong()) { w.await() }
            wake = null
        }
    }

    private class NotPairedException : Exception()

    private companion object {
        val RESET = byteArrayOf(0x1b, 0x63)
    }

    /** Runs one connection until it ends. Returns when it was welcomed (millis), or throws. */
    private fun session(ch: SecureChannel): Long {
        val resume = runID?.let { RemoteResume(it, lastSeq) }
        ch.setReadTimeout(10_000)
        ch.send(RemoteMessage.Hello(appVersion, resume, accepts = listOf(RemoteMessage.DEFLATE)))
        val first = try { ch.receiveFrame() } catch (e: Exception) { ch.close(); throw e }
        val m = (first as? RemoteFrame.Message)?.message
        if (m is RemoteMessage.Error && m.message == RemoteMessage.NOT_PAIRED) { ch.close(); throw NotPairedException() }
        if (m !is RemoteMessage.Welcome) { ch.close(); throw RemoteException(if (m is RemoteMessage.Error) m.message else "unexpected answer") }
        ch.setReadTimeout(0)
        _notPaired.value = false
        _readOnly.value = m.readOnly
        m.features?.let { onEvent(ServerEvent.Welcome("", m.wireVersion, it)) }
        if (!m.resumed || runID != m.runID) lastSeq = 0
        runID = m.runID
        val at = System.currentTimeMillis()
        lastInbound = at
        lastPing = 0
        channel = ch
        welcomed = true
        _connected.value = true
        log("remote: connected (resumed ${m.resumed})")
        synchronized(this) { if (keepalive != Keepalive.OFF && pingJob == null) startPinging() }
        reattach()
        pushRegistration?.let { r -> runCatching { ch.send(r) } }
        try {
            while (!ch.closed) {
                val data = ch.receive()
                lastInbound = System.currentTimeMillis()
                val frame = runCatching { RemoteFrame.decode(RemoteFrame.unpacked(data)) }.getOrNull() ?: continue
                when (frame) {
                    is RemoteFrame.Message -> handle(frame.message)
                    is RemoteFrame.Terminal -> deliverTerminal(frame.sessionID, frame.bytes)
                }
            }
        } catch (e: Exception) {
            log("remote: link ended: ${e.message}")
        } finally {
            synchronized(this) {
                pingJob?.cancel(); pingJob = null
                watchdog?.cancel(); watchdog = null
                pingSent.clear()
            }
            if (channel === ch) channel = null
            ch.close()
            _connected.value = false
        }
        return at
    }

    private fun handle(m: RemoteMessage) {
        when (m) {
            is RemoteMessage.Event -> {
                if (m.seq != 0L) {
                    if (m.seq <= lastSeq) return
                    lastSeq = m.seq
                }
                onEvent(m.event)
            }
            is RemoteMessage.AttachFailed -> {
                scope.launch(Dispatchers.IO) { attachLock.withLock { attachedOnMac.remove(m.sessionID) } }
                synchronized(viewers) { viewers.remove(m.sessionID) }?.end?.invoke(m.reason)
            }
            is RemoteMessage.Pong -> synchronized(this) {
                pingSent.remove(m.id)?.let { _rttMs.value = System.currentTimeMillis() - it }
            }
            // The Mac flipped this phone's read-only switch while the link was open: it welcomes us again.
            is RemoteMessage.Welcome -> {
                _readOnly.value = m.readOnly
                // The gateway sends the daemon's features in a later welcome, once the daemon has sent its own.
                m.features?.let { onEvent(ServerEvent.Welcome("", m.wireVersion, it)) }
            }
            else -> Unit
        }
    }

    /** A new connection streams every watched session again, each from a reset screen. */
    private fun reattach() {
        synchronized(viewers) { viewers.keys.toList() }.forEach { syncAttach(it, replay = false) }
    }

    private fun startPinging() {
        if (channel == null) return
        pingJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                val mode = keepalive
                val now = System.currentTimeMillis()
                val quiet = now - lastInbound < 15_000 && now - lastPing < 60_000
                if (!(mode == Keepalive.FOREGROUND && quiet)) probe(if (mode == Keepalive.FOREGROUND) 10_000 else 30_000)
                delay(if (mode == Keepalive.FOREGROUND) 15_000 else 60_000)
            }
        }
    }

    /** Sends a ping and closes the link if nothing at all arrives before the deadline. */
    private fun probe(timeoutMs: Long) {
        val ch = channel ?: return
        val sentAt = System.currentTimeMillis()
        val id = synchronized(this) {
            pingCounter += 1
            pingSent[pingCounter] = sentAt
            pingCounter
        }
        lastPing = sentAt
        scope.launch(Dispatchers.IO) { runCatching { ch.send(RemoteMessage.Ping(id)) } }
        synchronized(this) {
            if (watchdog?.isActive == true) return
            watchdog = scope.launch(Dispatchers.IO) {
                delay(timeoutMs)
                // A big reply still arriving holds the pong behind it and counts as inbound only once
                // whole: a record since the ping says the link is alive, so it isn't cut (and the reply lost).
                if (lastInbound < sentAt && ch.lastRecordAt < sentAt) {
                    log("remote: no answer to a ping, reconnecting")
                    ch.close()
                }
            }
        }
    }
}
