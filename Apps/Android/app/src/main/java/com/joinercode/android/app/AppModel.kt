package com.joinercode.android.app

import com.joinercode.android.feed.ReaderVisibility
import android.app.Application
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.provider.Settings
import android.util.Log
import com.joinercode.android.BuildConfig
import com.joinercode.android.notify.ConnectionService
import com.joinercode.android.notify.Notifier
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.remote.PairedMac
import com.joinercode.android.remote.PairingPayload
import com.joinercode.android.remote.PairingSession
import com.joinercode.android.remote.PushEnvelope
import com.joinercode.android.remote.X25519
import com.joinercode.android.remote.PushRegistration
import com.joinercode.android.remote.RemoteTransport
import com.joinercode.android.store.ClientStore
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Instant

/**
 * One paired computer: its link and the state mirrored from it. Every paired computer has one, and all of
 * them stay connected while the app is in front.
 */
class MacLink(val mac: PairedMac, val transport: RemoteTransport, val store: ClientStore, computer: Computer) {
    val id: String get() = mac.id
    internal val _computer = MutableStateFlow(computer)
    /** Name, platform and switches; changes when the owner renames it or turns its notifications off. */
    val computer: StateFlow<Computer> = _computer
    /** When the link last went up or down, for "Last seen". */
    val lastSeen = MutableStateFlow<Instant?>(null)
    internal var jobs: List<Job> = emptyList()
}

/** The phone tabs, in the order they show. */
enum class Tab { INBOX, AGENTS, SHOWCASE, SETTINGS }

enum class ViewMode(val title: String) { READER("Reader"), TERMINAL("Terminal") }

/** A screen on top of the tabs. Each one but Add computer belongs to one computer. */
sealed interface Route {
    val computer: String?

    data class Agent(override val computer: String, val sessionID: String) : Route
    data class SubagentFeed(override val computer: String, val sessionID: String, val subagentID: String, val title: String) : Route
    /** The files an agent made, newest first. */
    data class AgentFiles(override val computer: String, val sessionID: String) : Route
    /** The start form: an agent, or the project's coordinator, on the computer whose page it was opened from. */
    data class NewAgent(override val computer: String, val projectID: String? = null, val coordinator: Boolean = false) : Route
    /** Browse the computer's folders and add one as a project. */
    data class AddProject(override val computer: String) : Route
    /** A computer's status: connection, what it is, its switches, rename and forget. Pages through the computers. */
    data class ComputerStatus(override val computer: String) : Route
    /** A remote build's log, followed while it runs. */
    data class RemoteJobLog(override val computer: String, val jobID: String) : Route
    /** Pair one more computer. */
    data object AddComputer : Route { override val computer: String? get() = null }
}

sealed interface Sheet {
    val computer: String
    data class Approval(override val computer: String, val attentionID: String) : Sheet
    data class ProposalSheet(override val computer: String, val proposalID: String) : Sheet
}

/** A pairing in progress, with the device key it runs on (the computer's own when it is already paired). */
class PendingPairing(private val session: PairingSession, val deviceKey: ByteArray) {
    val code: String get() = session.code
    /** Blocking: the paired computer and its push key once the owner confirms on the computer. */
    fun awaitResult(): PairedComputer = session.awaitResult().let { (mac, push) -> PairedComputer(mac, push, deviceKey) }
    fun cancel() = session.cancel()
}

class PairedComputer(val mac: PairedMac, val pushKey: ByteArray, val deviceKey: ByteArray)

/**
 * App-wide state and actions (AppModel.swift's role): pairing, the links' lifecycle, navigation, answers.
 * Lives as long as the process; screens observe its flows. Every paired computer has its own link; screens
 * get the one they show as a parameter, and [current] is the computer whose page is in front.
 */
class AppModel(private val app: Application) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val secrets = Secrets(app)
    private val prefs = app.getSharedPreferences("settings", Context.MODE_PRIVATE)

    private val _links = MutableStateFlow<List<MacLink>>(emptyList())
    /** One link per paired computer, in the owner's order. */
    val links: StateFlow<List<MacLink>> = _links

    /** The id of the computer whose page is in front (Agents, the computer screen, New agent). */
    val current = MutableStateFlow(prefs.getString(CURRENT, null))

    /** Debug builds: the stand-in computers on loopback are showing. Nothing about them is saved. */
    @Volatile var demo = false
        private set

    /** Pages of this computer kept on the phone. */
    fun pageCache(computerID: String) = PageCache(app.filesDir, computerID)

    /** Pictures of pages for the Showcase tab. */
    val thumbnails by lazy { PageThumbnails(app) }

    /** Per computer, the newest Showcase save the owner has seen (epoch millis). Kept for the Showcase dot. */
    private val showcaseSeen = MutableStateFlow(prefs.all.mapNotNull { (k, v) ->
        if (k.startsWith(SHOWCASE_SEEN) && v is Long) k.removePrefix(SHOWCASE_SEEN) to v else null
    }.toMap())

    fun showcaseSeenAt(computerID: String): java.time.Instant? = showcaseSeen.value[computerID]?.let(java.time.Instant::ofEpochMilli)

    /** The newest save seen on [computerID], or null before the first time this phone saw its Showcase. */
    fun showcaseSeen(computerID: String): Flow<java.time.Instant?> =
        showcaseSeen.map { m -> m[computerID]?.let(java.time.Instant::ofEpochMilli) }.distinctUntilChanged()

    /** Remembers that saves up to [at] were seen. Never moves back. */
    fun markShowcaseSeen(computerID: String, at: java.time.Instant) {
        val millis = at.toEpochMilli()
        val old = showcaseSeen.value[computerID]
        if (old != null && old >= millis) return
        showcaseSeen.value = showcaseSeen.value + (computerID to millis)
        if (!demo) prefs.edit().putLong(SHOWCASE_SEEN + computerID, millis).apply()
    }

    val tab = MutableStateFlow(Tab.AGENTS)
    val routes = MutableStateFlow<List<Route>>(emptyList())
    val sheet = MutableStateFlow<Sheet?>(null)
    private val _banner = MutableStateFlow<String?>(null)
    val banner: StateFlow<String?> = _banner

    /** Keep the links (and notifications) while the app is closed, through a foreground service. Off by default. */
    val stayConnected = MutableStateFlow(prefs.getBoolean("stayConnected", false))
    /** Show all, Hide successful or Zen, as the Mac's Reader. Reads the old "detailed" switch once if no mode was saved. */
    val visibility = MutableStateFlow(
        ReaderVisibility.migrate(
            prefs.getString(ReaderVisibility.KEY, null),
            if (prefs.contains(ReaderVisibility.LEGACY_KEY)) prefs.getBoolean(ReaderVisibility.LEGACY_KEY, false) else null,
        ))

    /** The terminal's text size in sp, from Settings or a pinch; null follows the window (TerminalText). */
    val terminalTextSize = MutableStateFlow(prefs.getFloat("terminalTextSize", 0f).takeIf { it > 0f })

    @Volatile var foreground = false
        private set

    /** Set by the activity: asks for the fingerprint or screen lock. */
    var authenticator: (suspend (String) -> Boolean)? = null

    val notifier = Notifier(app, this)
    private var bannerJob: Job? = null

    init {
        reload()
        watchNetwork()
    }

    fun link(id: String?): MacLink? = id?.let { i -> _links.value.firstOrNull { it.id == i } }

    /** The computer in front, or the first one when none is picked yet. */
    val currentLink: MacLink? get() = link(current.value) ?: _links.value.firstOrNull()

    /** Two or more computers: lists group by computer and notifications say which one. */
    val manyComputers: Boolean get() = _links.value.size > 1

    fun select(id: String) {
        if (current.value == id) return
        current.value = id
        if (!demo) prefs.edit().putString(CURRENT, id).apply()
    }

    /**
     * Matches the links to the stored list: a computer whose pairing is unchanged keeps its link (and its
     * connection), a new or re-paired one gets a new link, a forgotten one is closed. Order follows the list.
     */
    private fun reload() {
        val stored = secrets.computers.all()
        val old = _links.value.associateBy { it.id }
        val next = stored.map { s ->
            val computer = Computer.of(s)
            old[s.mac.id]?.takeIf { it.mac == s.mac && !demo }?.also { it._computer.value = computer }
                ?: attach(computer, secrets.computers.deviceKey(s.mac.id) ?: return@map null)
        }.filterNotNull()
        for (l in old.values) if (next.none { it === l }) close(l)
        demo = false
        _links.value = next
        if (link(current.value) == null) current.value = next.firstOrNull()?.id
        applyLifecycle()
    }

    private fun attach(computer: Computer, key: ByteArray): MacLink {
        val mac = computer.mac
        lateinit var transport: RemoteTransport
        val store = ClientStore { transport.send(it) }
        transport = RemoteTransport(mac, key, BuildConfig.VERSION_NAME, scope, onEvent = store::apply,
            log = { if (BuildConfig.DEBUG) Log.d(TAG, "${mac.name}: $it") },
            lastGoodHost = { prefs.getString("lastGoodHost.${mac.id}", null) },
            rememberHost = { host -> if (prefs.getString("lastGoodHost.${mac.id}", null) != host) prefs.edit().putString("lastGoodHost.${mac.id}", host).apply() })
        transport.pushRegistration = PushRegistration.forComputer(computer.notifications)
        val l = MacLink(mac, transport, store, computer)
        l.jobs = listOf(
            scope.launch {
                var was = false
                transport.connected.collect { up ->
                    if (!up) store.connectionLost()
                    if (up || was) l.lastSeen.value = Instant.now()
                    was = up
                }
            },
            scope.launch { store.events.collect { notifier.onEvent(l, it, store.state.value) } },
        )
        return l
    }

    private fun close(l: MacLink) {
        l.jobs.forEach { it.cancel() }
        l.transport.setKeepalive(RemoteTransport.Keepalive.OFF)
        l.transport.stop()
    }

    // MARK: Lifecycle

    fun onForeground() {
        foreground = true
        notifier.appOpened()
        applyLifecycle()
    }

    fun onBackground() {
        foreground = false
        applyLifecycle()
    }

    /**
     * Foreground: every link connected with 20 s pings. Background: only with Stay connected (60 s pings),
     * and only the computers whose notifications are on; the rest close, as on iOS.
     */
    fun applyLifecycle() {
        val keep = stayConnected.value
        var kept = 0
        for (l in _links.value) {
            when {
                foreground -> { l.transport.start(); l.transport.setKeepalive(RemoteTransport.Keepalive.FOREGROUND) }
                keep && l.computer.value.notifications -> { l.transport.start(); l.transport.setKeepalive(RemoteTransport.Keepalive.BACKGROUND) }
                else -> { l.transport.setKeepalive(RemoteTransport.Keepalive.OFF); l.transport.stop() }
            }
            if (l.computer.value.notifications) kept++
        }
        val intent = Intent(app, ConnectionService::class.java)
        val service = keep && kept > 0
        if (service && foreground) runCatching { app.startForegroundService(intent) }
        if (!service) app.stopService(intent)
    }

    fun setStayConnected(on: Boolean) {
        stayConnected.value = on
        prefs.edit().putBoolean("stayConnected", on).apply()
        applyLifecycle()
    }

    fun setVisibility(mode: ReaderVisibility) {
        visibility.value = mode
        prefs.edit().putString(ReaderVisibility.KEY, mode.name).remove(ReaderVisibility.LEGACY_KEY).apply()
    }

    /** Shows a new terminal text size at once; `save` writes it (a pinch saves once, when the fingers lift). Null resets. */
    fun setTerminalTextSize(sp: Float?, save: Boolean = true) {
        terminalTextSize.value = sp
        if (!save) return
        if (sp == null) prefs.edit().remove("terminalTextSize").apply() else prefs.edit().putFloat("terminalTextSize", sp).apply()
    }

    fun reconnect(link: MacLink) { link.transport.nudge() }

    /** A new network (Wi-Fi to cellular, Tailscale coming up) probes or redials at once instead of waiting out a backoff. */
    private fun watchNetwork() {
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return
        var current: Network? = null
        cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val changed = current != null && current != network
                current = network
                for (l in _links.value) if (changed || !l.transport.connected.value) scope.launch { l.transport.nudge() }
            }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                // Tailscale's VPN coming up or going down changes the default network's transports.
                val vpn = caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                if (vpn != lastVpn) { lastVpn = vpn; scope.launch { _links.value.forEach { it.transport.nudge() } } }
            }
            private var lastVpn: Boolean? = null
        })
    }

    suspend fun waitUntilConnected(link: MacLink, timeoutMs: Long): Boolean {
        link.transport.start()
        return withTimeoutOrNull(timeoutMs) { link.transport.connected.first { it } } != null
    }

    /**
     * Debug builds: two stand-in computers on loopback (src/debug DemoMac), a Mac and a Windows PC, in place
     * of the paired ones until the app restarts. Never saved.
     */
    fun startDemo() {
        if (!BuildConfig.DEBUG || demo) return
        val macs = runCatching {
            val d = Class.forName("com.joinercode.android.DemoMac").getField("INSTANCE").get(null)
            @Suppress("UNCHECKED_CAST")
            d.javaClass.getMethod("startAll").invoke(d) as List<PairedMac>
        }.getOrNull() ?: return
        _links.value.forEach(::close)
        demo = true
        val next = macs.map { attach(Computer(it), X25519.generatePrivateKey()) }
        _links.value = next
        current.value = next.firstOrNull()?.id
        routes.value = emptyList(); sheet.value = null
        applyLifecycle()
    }

    // MARK: Computers

    /** A blank name goes back to the computer's own. */
    fun rename(id: String, name: String?) = editComputer(id, { secrets.computers.rename(id, name) }) {
        it.copy(displayName = name?.trim()?.takeIf { n -> n.isNotEmpty() })
    }

    fun setNotifications(id: String, on: Boolean) {
        editComputer(id, { secrets.computers.setNotifications(id, on) }) { it.copy(notifications = on) }
        if (!on) notifier.clear(id)
        // Off: the computer forgets this phone's push token (and is told again on each reconnect). On: no token
        // to send back on Android yet, so stop sending the off message.
        link(id)?.transport?.pushRegistration = PushRegistration.forComputer(on)
    }

    /** Moves a computer one place earlier (-1) or later (+1) in the pages and lists. */
    fun move(id: String, by: Int) {
        val list = _links.value
        val from = list.indexOfFirst { it.id == id }
        if (from < 0) return
        val to = (from + by).coerceIn(0, list.size - 1)
        if (demo) _links.value = list.toMutableList().apply { add(to, removeAt(from)) }
        else { secrets.computers.move(id, to); reload() }
    }

    private fun editComputer(id: String, save: () -> Unit, change: (Computer) -> Computer) {
        if (demo) link(id)?.let { it._computer.value = change(it.computer.value) }
        else { save(); reload() }
    }

    // MARK: Pairing

    val deviceName: String
        get() = Settings.Global.getString(app.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() } ?: Build.MODEL

    /** True when a VPN (the Tailscale app, on a phone) carries the active network. */
    fun hasVpn(): Boolean {
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return false
        val n = cm.activeNetwork ?: return false
        return cm.getNetworkCapabilities(n)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
    }

    /** The offer only lists tailnet addresses and no VPN is up: nothing could reach them. */
    class NoTailnet(val hosts: List<String>, val port: Int) : Exception("No Tailscale connection on this phone")

    /**
     * A computer already paired pairs again with the key it knows, so it updates its record of this phone;
     * a new computer gets a new device key of its own.
     */
    suspend fun startPairing(qr: String, onAttempt: (String) -> Unit = {}): PendingPairing {
        val payload = PairingPayload.parse(qr) ?: throw IllegalArgumentException("That isn't a JoinerCode pairing code.")
        Log.i(TAG, "pairing: offer from ${payload.macName} (${payload.os ?: "mac"}), hosts ${payload.hosts}, port ${payload.port}, vpn ${hasVpn()}")
        if (payload.hosts.all { PairingSession.isTailnetHost(it) } && !hasVpn()) {
            Log.i(TAG, "pairing: no VPN active, tailnet hosts unreachable")
            throw NoTailnet(payload.hosts, payload.port)
        }
        return withContext(Dispatchers.IO) {
            val key = secrets.computers.keyForPairing(payload.computerID)
            val session = PairingSession.start(payload, deviceName, Build.MODEL, key, Instant.now().epochSecond,
                onAttempt = { h -> scope.launch { onAttempt(h) } }, log = { Log.i(TAG, it) })
            PendingPairing(session, key)
        }
    }

    /** Saves the computer (updating it when it was already paired) and shows its page. Ends the demo. */
    fun completePairing(p: PairedComputer) {
        secrets.computers.upsertPaired(p.mac, p.deviceKey, p.pushKey)
        if (demo) { _links.value.forEach(::close); _links.value = emptyList() }
        reload()
        select(p.mac.id)
        tab.value = Tab.AGENTS
        routes.value = routes.value.filter { it != Route.AddComputer }
    }

    /** Asks the computer to forget this phone (best effort), then forgets that computer and its keys here. Others stay. */
    fun forget(id: String) {
        val old = link(id) ?: return
        scope.launch {
            withTimeoutOrNull(3_000) { runCatching { old.store.request(Command.RevokeDevice(old.mac.deviceID), 3_000) } }
            old.transport.stop()
        }
        // Out of the list first, so the reload below doesn't close the link before the revoke goes out.
        old.jobs.forEach { it.cancel() }
        _links.value = _links.value.filter { it.id != id }
        notifier.clear(id)
        routes.value = routes.value.filter { it.computer != id }
        if (sheet.value?.computer == id) sheet.value = null
        if (demo) {
            if (link(current.value) == null) current.value = _links.value.firstOrNull()?.id
            applyLifecycle()
        } else {
            secrets.computers.forget(id)
            scope.launch(Dispatchers.IO) { pageCache(id).clear() }
            prefs.edit().remove(SHOWCASE_SEEN + id).apply()
            showcaseSeen.value = showcaseSeen.value - id
            reload()
        }
        if (_links.value.isEmpty()) {
            routes.value = emptyList(); sheet.value = null
            app.stopService(Intent(app, ConnectionService::class.java))
            notifier.clearAll()
        }
    }

    /**
     * A push as delivered ("e" sealed, "c" the computer's id when it sends one), opened with that
     * computer's push key, or with each key in turn when it doesn't say. Ready for an FCM path.
     */
    fun openPush(data: Map<String, String?>): PushEnvelope.Opened? = PushEnvelope.open(data, secrets.computers.pushKeys())

    // MARK: Banner

    fun show(message: String) {
        _banner.value = message
        bannerJob?.cancel()
        bannerJob = scope.launch { delay(3_500); _banner.value = null }
    }

    // MARK: Navigation

    fun open(route: Route) { routes.value = routes.value + route }

    /** Set by the UI: the list and the open screen show side by side (an unfolded or wide window). */
    var twoPane = false

    /** From the list: beside it, the pick replaces what's open; on a phone-sized window, it goes on top. */
    fun openFromList(route: Route) { if (twoPane) routes.value = listOf(route) else open(route) }

    /** The start form on the computer whose page is in front. */
    fun newAgent(projectID: String? = null, coordinator: Boolean = false) {
        val id = currentLink?.id ?: return
        openFromList(Route.NewAgent(id, projectID, coordinator))
    }

    /** Replaces the screen on top (the start form becomes the new agent's conversation). */
    fun replaceTop(route: Route) { routes.value = routes.value.dropLast(1) + route }

    /** The project a just-added project hands to the start form under it. */
    val addedProject = MutableStateFlow<String?>(null)

    /** Starts a session on that computer; returns its id, or shows why not. */
    suspend fun startSession(link: MacLink, request: com.joinercode.android.protocol.NewSessionRequest): String? {
        return try {
            val json = link.store.request(Command.NewSession(request), 30_000) ?: throw RequestError("Empty reply.")
            val id = kotlinx.serialization.json.Json.parseToJsonElement(json).let { (it as kotlinx.serialization.json.JsonObject)["sessionID"] }
            (id as? kotlinx.serialization.json.JsonPrimitive)?.content ?: throw RequestError("The computer didn't say which agent it started.")
        } catch (e: Exception) {
            show(e.message ?: "Couldn't start it."); null
        }
    }

    /** The last model and effort picked on this phone, per harness and role (ModelPreference on iOS). */
    fun modelChoice(harness: String, coordinator: Boolean): Pair<String?, String?> {
        val k = if (coordinator) "coordinator.$harness" else harness
        return prefs.getString("model.$k", null) to prefs.getString("effort.$k", null)
    }
    fun saveModelChoice(harness: String, coordinator: Boolean, model: String?, effort: String?) {
        val k = if (coordinator) "coordinator.$harness" else harness
        prefs.edit().putString("model.$k", model).putString("effort.$k", effort).apply()
    }
    /** Reader or Terminal, as last picked for this harness ("viewMode.<harness>", as on the iPhone). */
    fun viewMode(harness: String): ViewMode? = prefs.getString("viewMode.$harness", null)?.let { v -> ViewMode.entries.firstOrNull { it.name == v } }
    fun setViewMode(harness: String, mode: ViewMode) = prefs.edit().putString("viewMode.$harness", mode.name).apply()

    fun back(): Boolean {
        if (sheet.value != null) { sheet.value = null; return true }
        if (routes.value.isEmpty()) return false
        routes.value = routes.value.dropLast(1)
        return true
    }

    /**
     * From a notification: that computer's page and the agent, with its request on top. Notifications from
     * before many computers carry no computer; they open on the one in front.
     */
    fun openFromNotification(computer: String?, sessionID: String?, attentionID: String?, proposalID: String?) {
        val id = link(computer)?.id ?: currentLink?.id ?: return
        select(id)
        tab.value = Tab.AGENTS
        if (sessionID != null) routes.value = listOf(Route.Agent(id, sessionID))
        sheet.value = when {
            attentionID != null -> Sheet.Approval(id, attentionID)
            proposalID != null -> Sheet.ProposalSheet(id, proposalID)
            else -> sheet.value
        }
    }

    // MARK: Actions

    private suspend fun authenticate(reason: String): Boolean = authenticator?.invoke(reason) ?: false

    /** "your Mac" with one computer, its name with several, for prompts that say where something happens. */
    fun where(link: MacLink): String {
        val c = link.computer.value
        return if (manyComputers) c.name else "your ${if (c.platform == Platform.MAC) "Mac" else "computer"}"
    }

    /** Anything that grants something on a permission that isn't low risk asks for the fingerprint or screen lock first. */
    suspend fun answer(link: MacLink, a: Attention, option: AttentionOption?, text: String? = null): Boolean {
        val allowing = option?.let { a.isAllowing(it) } ?: false
        if (a.isPermission && allowing && !a.isLowRisk && !authenticate("Allow this command on ${where(link)}")) return false
        return try {
            link.store.request(Command.Answer(a.id, a.version, option?.id, text), 15_000)
            true
        } catch (e: kotlinx.coroutines.CancellationException) {
            // The card left the screen (the request closed) while the reply was on its way: not a failure.
            throw e
        } catch (e: Exception) {
            show(e.message ?: "Not sent.")
            false
        }
    }

    suspend fun resolve(link: MacLink, p: Proposal, approve: Boolean): Boolean {
        if (approve && !p.approvesWithOneTap) {
            val reason = if (p.kind == "ship") "Ship this work from ${where(link)}" else "Approve this change on ${where(link)}"
            if (!authenticate(reason)) return false
        }
        return try {
            link.store.request(Command.ResolveProposal(p.id, approve), 45_000)
            true
        } catch (e: RequestError) {
            if (approve && e.message == RequestError.TIMEOUT) { show("Approved. ${where(link).replaceFirstChar { it.uppercase() }} is still starting it."); true }
            else { show(e.message ?: "Failed."); false }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            show(e.message ?: "Failed."); false
        }
    }

    /** Sends a command to that computer and shows its error, if any. `secured` asks for the fingerprint first. */
    suspend fun run(link: MacLink, command: Command, secured: String? = null): Boolean {
        if (secured != null && !authenticate(secured)) return false
        return try {
            link.store.request(command, 20_000); true
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            show(e.message ?: "Failed."); false
        }
    }

    companion object {
        const val TAG = "JoinerCode"
        private const val CURRENT = "currentComputer"
        private const val SHOWCASE_SEEN = "showcaseSeen."
    }
}
